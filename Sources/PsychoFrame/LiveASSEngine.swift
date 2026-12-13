import CoreGraphics
import CoreText
import CReelDeps
import Foundation
import ReelCore
import ReelEngine
import Synchronization

/// Output of one isolated subtitle render pass.
struct RenderedSubtitleOutput: Sendable {
    let bitmap: SubtitleBitmap?
    let rects: [RenderedSubtitleRect]
    let renderWidth: Int
    let renderHeight: Int
    let dynamicRangePolicy: SubtitleDynamicRangePolicy
}

/// Decoded embedded subtitle payload read off the main actor for a single container stream.
enum LoadedEmbeddedSubtitlePayload: Sendable {
    case text(EmbeddedTextTrackSpec)
    case bitmap(BitmapSubtitleTimeline)
    case dvd(PacketStore, CodecParameters, MediaTime, MediaSource, URL?)
}

/// Decoded embedded text event retaining optional Matroska `ReadOrder` for faithful libass ordering.
struct EmbeddedTextEvent: Sendable, Hashable {
    let start: MediaTime
    let end: MediaTime
    let fields: String
    let readOrder: Int?
}

/// Decoded embedded text track retained in memory so `clearRegisteredFonts()` can rebuild the
/// private `ASS_Library` cleanly without re-reading disk.
struct EmbeddedTextTrackSpec: Sendable {
    let header: String
    let format: SubtitleFormat
    let events: [EmbeddedTextEvent]
}

/// Per-instance `libass` log sink. Routed through CReelDeps's `_Thread_local` thread sink so two
/// concurrent controllers never share or mix diagnostic messages.
private final class IsolatedASSMessageSink: Sendable {
    private struct State {
        var missingGlyphs = 0
        var fonts: [String] = []
        var fallbacks: [String] = []
    }

    private let state = Mutex(State())

    var snapshot: (missingGlyphs: Int, fonts: [String], fallbacks: [String]) {
        state.withLock { ($0.missingGlyphs, $0.fonts, $0.fallbacks) }
    }

    func reset() {
        state.withLock { $0 = State() }
    }

    func record(level: Int32, message: String) {
        _ = level
        if message.hasPrefix("Glyph "), message.contains("not found") {
            state.withLock { $0.missingGlyphs += 1 }
            return
        }
        guard message.hasPrefix("fontselect:"), let arrow = message.range(of: "-> ") else { return }
        let parts = message[arrow.upperBound...].components(separatedBy: ", ")
        var face = parts.last ?? ""
        if face.isEmpty || face == "(none)" {
            face = URL(filePath: parts.first ?? "").lastPathComponent
        }
        let requested = message.range(of: "(").map { start -> String in
            let rest = message[start.upperBound...]
            return String(rest.prefix { $0 != "," })
        }
        state.withLock { current in
            if !face.isEmpty, !current.fonts.contains(face) {
                current.fonts.append(face)
            }
            if let requested {
                let normalizedReq = requested.lowercased().replacingOccurrences(of: " ", with: "")
                let normalizedFace = face.lowercased().replacingOccurrences(of: " ", with: "")
                if !normalizedReq.isEmpty, !normalizedFace.hasPrefix(normalizedReq), !current.fallbacks.contains(requested) {
                    current.fallbacks.append(requested)
                }
            }
        }
    }
}

private let isolatedASSMessageHandler: reel_ass_message_handler = { level, message, sink in
    guard let message, let sink else { return }
    Unmanaged<IsolatedASSMessageSink>.fromOpaque(sink)
        .takeUnretainedValue()
        .record(level: level, message: String(cString: message))
}

/// Non-Sendable owner of one controller's private `ASS_Library`, `ASS_Renderer`, and `ASS_Track`
/// pointers. Owned exclusively by `PsychoFrameSubtitleEngine` so `deinit` deterministically tears
/// down tracks, renderer, and library in strict libass destruction order.
private final class ASSContext {
    let library: OpaquePointer
    var renderer: OpaquePointer?
    let sink = IsolatedASSMessageSink()
    let defaultFamily: String

    var liveTracks: [LiveASSSlot: UnsafeMutablePointer<ASS_Track>] = [:]
    var embeddedTextTrack: UnsafeMutablePointer<ASS_Track>?
    var defaultStyleName: UnsafeMutablePointer<CChar>?
    var defaultStyleFont: UnsafeMutablePointer<CChar>?

    init() throws {
        guard let lib = ass_library_init() else {
            throw SubtitleError.libraryUnavailable
        }
        reel_ass_install_message_handler(lib, isolatedASSMessageHandler)
        ass_set_extract_fonts(lib, 1)

        guard let ren = ass_renderer_init(lib) else {
            ass_library_done(lib)
            throw SubtitleError.rendererUnavailable
        }
        self.library = lib
        self.renderer = ren
        self.defaultFamily = Self.cachedFallbackFamily
        configureBaseRenderer()
    }

    deinit {
        freeAllTracks()
        if let renderer {
            ass_renderer_done(renderer)
            self.renderer = nil
        }
        ass_library_done(library)
        free(defaultStyleName)
        free(defaultStyleFont)
    }

    func withSink<Result>(_ body: () throws -> Result) rethrows -> Result {
        reel_ass_set_thread_sink(Unmanaged.passUnretained(sink).toOpaque())
        defer { reel_ass_set_thread_sink(nil) }
        return try body()
    }

    func freeAllTracks() {
        for track in liveTracks.values {
            ass_free_track(track)
        }
        liveTracks.removeAll()
        if let embeddedTextTrack {
            ass_free_track(embeddedTextTrack)
            self.embeddedTextTrack = nil
        }
    }

    func recreateRenderer() throws {
        if let existing = renderer {
            ass_renderer_done(existing)
            renderer = nil
        }
        guard let ren = ass_renderer_init(library) else {
            throw SubtitleError.rendererUnavailable
        }
        renderer = ren
        configureBaseRenderer()
    }

    func clearFontsAndTracks() {
        // libass contract: all ASS_Track and ASS_Renderer instances associated with the library
        // must be released before ass_clear_fonts().
        freeAllTracks()
        if let existing = renderer {
            ass_renderer_done(existing)
            renderer = nil
        }
        ass_clear_fonts(library)
    }

    func addMemoryFont(name: String, data: Data) {
        guard !data.isEmpty else { return }
        let safeName = name.isEmpty ? "font.ttf" : name
        withSink {
            safeName.withCString { cName in
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    ass_add_font(library, cName, base, Int32(data.count))
                }
            }
        }
    }

    func parseMemoryScript(_ script: String) throws -> UnsafeMutablePointer<ASS_Track> {
        var bytes = Array(script.utf8)
        if bytes.isEmpty {
            guard let empty = ass_new_track(library) else {
                throw SubtitleError.parseFailed("ass_new_track returned nil")
            }
            return empty
        }
        let parsed: UnsafeMutablePointer<ASS_Track>? = withSink {
            bytes.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return nil }
                return base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { cPtr in
                    "UTF-8".withCString { codepage in
                        ass_read_memory(library, cPtr, buffer.count, codepage)
                    }
                }
            }
        }
        guard let parsed else {
            throw SubtitleError.parseFailed("ass_read_memory returned nil")
        }
        return parsed
    }

    func buildEmbeddedTextTrack(_ spec: EmbeddedTextTrackSpec) throws -> UnsafeMutablePointer<ASS_Track> {
        guard let track = ass_new_track(library) else {
            throw SubtitleError.parseFailed("ass_new_track returned nil")
        }
        var header = spec.header.isEmpty ? Self.fallbackASSHeader(fontFamily: defaultFamily) : spec.header
        if !header.contains("[Events]") {
            if !header.hasSuffix("\n") { header.append("\n") }
            header.append("\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n")
        }
        withSink {
            var headerBytes = Array(header.utf8)
            headerBytes.withUnsafeMutableBufferPointer { buffer in
                buffer.baseAddress?.withMemoryRebound(to: CChar.self, capacity: buffer.count) { ptr in
                    ass_process_codec_private(track, ptr, Int32(buffer.count))
                }
            }
            for (index, event) in spec.events.enumerated() {
                let startMs = Int64(event.start.milliseconds.rounded())
                let durationMs = max(0, Int64(event.end.milliseconds.rounded()) - startMs)
                guard durationMs > 0 else { continue }
                let readOrder = event.readOrder ?? (index + 1)
                var chunk = Array("\(readOrder),\(event.fields)".utf8)
                chunk.withUnsafeMutableBufferPointer { buffer in
                    buffer.baseAddress?.withMemoryRebound(to: CChar.self, capacity: buffer.count) { ptr in
                        ass_process_chunk(track, ptr, Int32(buffer.count), startMs, durationMs)
                    }
                }
            }
        }
        return track
    }

    func applyStyleMode(usesDefaultStyle: Bool, track: UnsafeMutablePointer<ASS_Track>) {
        guard let renderer else { return }
        if !usesDefaultStyle {
            // Pure ASS/SSA fidelity: zero style overrides, exact PlayRes/LayoutRes/vector/karaoke/CJK.
            ass_set_selective_style_override_enabled(renderer, Int32(ASS_OVERRIDE_DEFAULT.rawValue))
            return
        }
        let userScale = 288.0 / SubtitleStyle.referenceHeight
        let playResX = Double(track.pointee.PlayResX > 0 ? track.pointee.PlayResX : 384)
        let playResY = Double(track.pointee.PlayResY > 0 ? track.pointee.PlayResY : 288)
        free(defaultStyleName)
        free(defaultStyleFont)
        defaultStyleName = strdup("Default")
        defaultStyleFont = strdup(defaultFamily)

        var style = ASS_Style()
        style.Name = defaultStyleName
        style.FontName = defaultStyleFont
        style.FontSize = SubtitleStyle.baseSize * userScale
        style.PrimaryColour = 0xFFFF_FF00
        style.SecondaryColour = 0xFFFF_FF00
        style.OutlineColour = 0x0000_0000
        style.BackColour = UInt32(((1.0 - SubtitleStyle.shadowOpacity) * 255.0).rounded())
        style.Bold = Int32(SubtitleStyle.fontWeight)
        style.ScaleX = 1.0
        style.ScaleY = 1.0
        style.BorderStyle = 1
        style.Outline = SubtitleStyle.outline * userScale
        style.Shadow = SubtitleStyle.shadowOffset * userScale
        style.Blur = SubtitleStyle.blur * userScale
        style.Alignment = 2
        style.MarginV = Int32((SubtitleStyle.bottomMargin * playResY / SubtitleStyle.referenceHeight).rounded())
        let side = Int32((playResX * (1.0 - SubtitleStyle.maximumLineWidthFraction) / 2.0).rounded())
        style.MarginL = side
        style.MarginR = side
        style.Encoding = 1
        ass_set_selective_style_override(renderer, &style)
        let bits = ASS_OVERRIDE_BIT_STYLE.rawValue
            | ASS_OVERRIDE_BIT_MARGINS.rawValue
            | ASS_OVERRIDE_BIT_BLUR.rawValue
            | ASS_OVERRIDE_BIT_ALIGNMENT.rawValue
        ass_set_selective_style_override_enabled(renderer, Int32(bits))
    }

    private func configureBaseRenderer() {
        guard let renderer else { return }
        withSink {
            defaultFamily.withCString { family in
                ass_set_fonts(renderer, nil, family, Int32(ASS_FONTPROVIDER_CORETEXT.rawValue), nil, 1)
            }
            ass_set_hinting(renderer, ASS_HINTING_NONE)
            ass_set_shaper(renderer, ASS_SHAPING_COMPLEX)
            ass_set_font_scale(renderer, 1.0)
            ass_set_line_position(renderer, 0.0)
            ass_set_use_margins(renderer, 0)
        }
    }

    /// Cached once per process (system fonts checked purely in memory; zero disk writes).
    private static let cachedFallbackFamily: String = resolveDrawableFallbackFamily()

    /// Selects a drawable system fallback family strictly in memory (zero disk writes, never touches
    /// `REEL_HOME` or `PingFangFaces` disk cache).
    private static func resolveDrawableFallbackFamily() -> String {
        let candidates = ["Hiragino Sans GB", "Hiragino Sans", "Helvetica Neue", "Arial"]
        for family in candidates where isFreeTypeDrawable(family) {
            return family
        }
        return "Helvetica Neue"
    }

    private static func isFreeTypeDrawable(_ family: String) -> Bool {
        let font = CTFontCreateWithName(family as CFString, 12, nil)
        let resolved = CTFontCopyFamilyName(font) as String
        guard resolved.caseInsensitiveCompare(family) == .orderedSame,
              let tables = CTFontCopyAvailableTables(font, []) else {
            return false
        }
        let drawable: Set<UInt32> = [fourCC("glyf"), fourCC("CFF "), fourCC("CFF2")]
        for index in 0..<CFArrayGetCount(tables) {
            let tag = UInt32(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(tables, index)))
            if drawable.contains(tag) { return true }
        }
        return false
    }

    private static func fourCC(_ text: String) -> UInt32 {
        text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func fallbackASSHeader(fontFamily: String) -> String {
        """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 384
        PlayResY: 288
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,\(fontFamily),18,&H00FFFFFF,&H00FFFFFF,&H00000000,&H99000000,0,0,0,0,100,100,0,0,1,1,0.56,2,19,19,16,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """
    }
}

/// Isolated per-controller subtitle engine owning its own `ASS_Library`, `ASS_Renderer`, dual
/// resident in-memory `.primary`/`.secondary` `ASS_Track` buffers, custom/embedded memory fonts,
/// and optional embedded text/bitmap tracks. Zero shared global mutable state and zero disk writes.
actor PsychoFrameSubtitleEngine {
    private struct FontEntry: Sendable {
        let name: String
        let data: Data
    }

    private struct AppliedRendererConfig: Equatable {
        let renderWidth: Int
        let renderHeight: Int
        let storageWidth: Int
        let storageHeight: Int
        let usesDefaultStyle: Bool
    }

    private struct SingleTrackCache {
        let trackAddress: Int
        let config: AppliedRendererConfig
        let includesRects: Bool
        let output: RenderedSubtitleOutput
    }

    private let context: ASSContext
    private let referenceWhiteNits: Double
    private var liveScripts: [LiveASSSlot: String] = [:]
    private var activeSlot: LiveASSSlot = .primary
    private var embeddedTextSpec: EmbeddedTextTrackSpec?
    private var embeddedBitmapTimeline: BitmapSubtitleTimeline?
    private var dvdSubtitles: DVDSubtitleStream?
    private var embeddedFonts: [FontEntry] = []
    private var registeredFonts: [FontEntry] = []
    private var visibility = SubtitleVisibility(embedded: true, liveOverride: true)
    private var appliedConfig: AppliedRendererConfig?
    private var singleTrackCache: SingleTrackCache?
    private var liveParseCount = 0

    @concurrent
    static func make(
        referenceWhiteNits: Double = PsychoFrameConfiguration.defaultSubtitleReferenceWhiteNits,
        activeSlot: LiveASSSlot = .primary,
        visibility: SubtitleVisibility = SubtitleVisibility(embedded: true, liveOverride: true)
    ) async throws -> PsychoFrameSubtitleEngine {
        try Task.checkCancellation()
        return try PsychoFrameSubtitleEngine(
            referenceWhiteNits: referenceWhiteNits,
            activeSlot: activeSlot,
            visibility: visibility
        )
    }

    init(
        referenceWhiteNits: Double = PsychoFrameConfiguration.defaultSubtitleReferenceWhiteNits,
        activeSlot: LiveASSSlot = .primary,
        visibility: SubtitleVisibility = SubtitleVisibility(embedded: true, liveOverride: true)
    ) throws {
        self.context = try ASSContext()
        self.referenceWhiteNits = referenceWhiteNits
        self.activeSlot = activeSlot
        self.visibility = visibility
    }

    // MARK: - Live Dual-Slot ASS Overrides

    func setLiveASSOverride(_ script: String?, slot: LiveASSSlot) throws {
        let parsed = try script.map(context.parseMemoryScript)
        if let existing = context.liveTracks.removeValue(forKey: slot) {
            ass_free_track(existing)
        }
        guard let script, let parsed else {
            liveScripts.removeValue(forKey: slot)
            invalidateRenderCache()
            return
        }
        context.liveTracks[slot] = parsed
        liveScripts[slot] = script
        liveParseCount += 1
        invalidateRenderCache()
    }

    func setActiveLiveASSSlot(_ slot: LiveASSSlot) {
        guard activeSlot != slot else { return }
        activeSlot = slot
        invalidateRenderCache()
    }

    func currentActiveSlot() -> LiveASSSlot {
        activeSlot
    }

    // MARK: - Dynamic & Embedded Fonts

    func setEmbeddedFonts(_ fonts: [(name: String, data: Data)]) throws {
        let incoming = fonts.filter { !$0.data.isEmpty }.map { FontEntry(name: $0.name, data: $0.data) }
        if embeddedFonts.count == incoming.count,
           zip(embeddedFonts, incoming).allSatisfy({ $0.name == $1.name && $0.data == $1.data }) {
            return
        }
        let hadExisting = !embeddedFonts.isEmpty
        embeddedFonts = incoming
        if hadExisting {
            try rebuildLibraryPreservingTracks()
        } else if !incoming.isEmpty {
            for font in incoming {
                context.addMemoryFont(name: font.name, data: font.data)
            }
            try context.recreateRenderer()
            invalidateRenderCache()
        }
    }

    func registerFonts(_ fonts: [(name: String, data: Data)]) throws {
        guard !fonts.isEmpty else { return }
        for (name, data) in fonts where data.isEmpty {
            throw SubtitleError.emptyFontData(name)
        }
        var replacedExisting = false
        for (name, data) in fonts {
            if let existingIdx = registeredFonts.firstIndex(where: { $0.name == name }) {
                registeredFonts[existingIdx] = FontEntry(name: name, data: data)
                replacedExisting = true
            } else {
                registeredFonts.append(FontEntry(name: name, data: data))
            }
        }
        if replacedExisting {
            try rebuildLibraryPreservingTracks()
        } else {
            for (name, data) in fonts {
                context.addMemoryFont(name: name, data: data)
            }
            try context.recreateRenderer()
            invalidateRenderCache()
        }
    }

    func clearRegisteredFonts() throws {
        guard !registeredFonts.isEmpty else { return }
        registeredFonts.removeAll()
        try rebuildLibraryPreservingTracks()
    }

    // MARK: - Embedded Tracks & Visibility

    func setEmbeddedTrack(_ payload: LoadedEmbeddedSubtitlePayload?) throws {
        if let existing = context.embeddedTextTrack {
            ass_free_track(existing)
            context.embeddedTextTrack = nil
        }
        embeddedTextSpec = nil
        embeddedBitmapTimeline = nil
        dvdSubtitles = nil

        if let payload {
            switch payload {
            case .text(let spec):
                embeddedTextSpec = spec
                context.embeddedTextTrack = try context.buildEmbeddedTextTrack(spec)
            case .dvd(let packets, let parameters, let origin, let source, let cssPath):
                dvdSubtitles = try DVDSubtitleStream(packets: packets, parameters: parameters, origin: origin,
                                                     source: source, cssPath: cssPath)
            case .bitmap(let timeline):
                embeddedBitmapTimeline = timeline
            }
        }
        invalidateRenderCache()
    }

    func setVisibility(embedded: Bool, liveOverride: Bool) {
        let next = SubtitleVisibility(embedded: embedded, liveOverride: liveOverride)
        guard next != visibility else { return }
        visibility = next
        invalidateRenderCache()
    }

    func hasActiveVisibleSubtitles() -> Bool {
        let hasLive = visibility.liveOverride && context.liveTracks[activeSlot] != nil
        let hasEmbedded = visibility.embedded && (context.embeddedTextTrack != nil || embeddedBitmapTimeline != nil || dvdSubtitles != nil)
        return hasLive || hasEmbedded
    }

    func diagnostics() -> SubtitleEngineDiagnostics {
        let sink = context.sink.snapshot
        let matrix: ASSYCbCrMatrixHeader?
        if let liveTrack = context.liveTracks[activeSlot] {
            matrix = ASSYCbCrMatrixHeader(liveTrack.pointee.YCbCrMatrix)
        } else if let embeddedTrack = context.embeddedTextTrack {
            matrix = ASSYCbCrMatrixHeader(embeddedTrack.pointee.YCbCrMatrix)
        } else {
            matrix = nil
        }
        return SubtitleEngineDiagnostics(
            missingGlyphs: sink.missingGlyphs,
            selectedFonts: sink.fonts,
            fallbackFamilies: sink.fallbacks,
            liveParseCount: liveParseCount,
            activeSlot: activeSlot,
            activeYCbCrMatrix: matrix,
            embeddedFontCount: embeddedFonts.count,
            registeredFontCount: registeredFonts.count
        )
    }

    // MARK: - Rendering & Off-Clock Compositing

    func renderFrame(
        atMs timestampMs: Int64,
        geometry: SubtitleRenderGeometry,
        isVideoHDR: Bool,
        includeBoundingRects: Bool,
        allowCache: Bool = true,
        captureTimeline: BitmapSubtitleTimeline? = nil
    ) -> RenderedSubtitleOutput {
        let policy = SubtitleDynamicRangePolicy(referenceWhiteNits: referenceWhiteNits, isVideoHDR: isVideoHDR)
        let renderW = max(1, geometry.renderSize.width)
        let renderH = max(1, geometry.renderSize.height)
        let storageW = max(1, geometry.storageSize.width)
        let storageH = max(1, geometry.storageSize.height)
        let clampedMs = max(0, timestampMs)

        let embeddedText = visibility.embedded ? context.embeddedTextTrack : nil
        let embeddedBitmap = visibility.embedded ? (captureTimeline ?? dvdSubtitles?.readAvailable() ?? embeddedBitmapTimeline) : nil
        let liveTrack = visibility.liveOverride ? context.liveTracks[activeSlot] : nil

        if embeddedText == nil, embeddedBitmap == nil, liveTrack == nil {
            return RenderedSubtitleOutput(
                bitmap: nil,
                rects: [],
                renderWidth: renderW,
                renderHeight: renderH,
                dynamicRangePolicy: policy
            )
        }

        let sRGBScale = policy.sRGBChannelScale

        // Fast path: single ASS track (either live override only, or embedded text only).
        if allowCache, embeddedBitmap == nil {
            if let liveTrack, embeddedText == nil {
                return renderSingleASSTrack(
                    liveTrack,
                    usesDefaultStyle: false,
                    atMs: clampedMs,
                    renderW: renderW,
                    renderH: renderH,
                    storageW: storageW,
                    storageH: storageH,
                    policy: policy,
                    sRGBScale: sRGBScale,
                    includeBoundingRects: includeBoundingRects,
                    allowCache: true
                )
            }
            if let embeddedText, liveTrack == nil {
                let usesDefault = embeddedTextSpec?.format.usesDefaultStyle ?? false
                return renderSingleASSTrack(
                    embeddedText,
                    usesDefaultStyle: usesDefault,
                    atMs: clampedMs,
                    renderW: renderW,
                    renderH: renderH,
                    storageW: storageW,
                    storageH: storageH,
                    policy: policy,
                    sRGBScale: sRGBScale,
                    includeBoundingRects: includeBoundingRects,
                    allowCache: true
                )
            }
        }

        // General path: composite embedded (bitmap or text) and/or live override, or off-clock render.
        if !allowCache {
            singleTrackCache = nil
        }

        var pieces: [(CGImage, PixelRect)] = []
        var collectedRects: [RenderedSubtitleRect] = []

        if let embeddedBitmap {
            let time = MediaTime.milliseconds(clampedMs)
            if let set = embeddedBitmap.active(at: time), !set.rects.isEmpty {
                let videoRect = PixelRect(x: 0, y: 0, width: renderW, height: renderH)
                for item in set.rects {
                    let placed = BitmapSubtitles.place(
                        item.rect,
                        canvasWidth: set.canvasWidth,
                        canvasHeight: set.canvasHeight,
                        videoRect: videoRect
                    )
                    guard !placed.isEmpty else { continue }
                    let scaledImage = sRGBScale < 0.999
                        ? Self.scaleImageLuminance(item.image, scale: sRGBScale) ?? item.image
                        : item.image
                    pieces.append((scaledImage, placed))
                    if includeBoundingRects {
                        collectedRects.append(Self.makeRenderedRect(
                            from: placed,
                            renderW: renderW,
                            renderH: renderH,
                            storageW: storageW,
                            storageH: storageH
                        ))
                    }
                }
            }
        } else if let embeddedText {
            let usesDefault = embeddedTextSpec?.format.usesDefaultStyle ?? false
            let rendered = renderSingleASSTrack(
                embeddedText,
                usesDefaultStyle: usesDefault,
                atMs: clampedMs,
                renderW: renderW,
                renderH: renderH,
                storageW: storageW,
                storageH: storageH,
                policy: policy,
                sRGBScale: sRGBScale,
                includeBoundingRects: includeBoundingRects,
                allowCache: false
            )
            if let bmp = rendered.bitmap {
                pieces.append((bmp.image, bmp.rect))
            }
            if includeBoundingRects {
                collectedRects.append(contentsOf: rendered.rects)
            }
        }

        if let liveTrack {
            let rendered = renderSingleASSTrack(
                liveTrack,
                usesDefaultStyle: false,
                atMs: clampedMs,
                renderW: renderW,
                renderH: renderH,
                storageW: storageW,
                storageH: storageH,
                policy: policy,
                sRGBScale: sRGBScale,
                includeBoundingRects: includeBoundingRects,
                allowCache: false
            )
            if let bmp = rendered.bitmap {
                pieces.append((bmp.image, bmp.rect))
            }
            if includeBoundingRects {
                collectedRects.append(contentsOf: rendered.rects)
            }
        }

        let combined: SubtitleBitmap?
        if pieces.isEmpty {
            combined = nil
        } else if pieces.count == 1 {
            combined = SubtitleBitmap(image: pieces[0].0, rect: pieces[0].1)
        } else {
            combined = Self.mergePieces(pieces)
        }

        return RenderedSubtitleOutput(
            bitmap: combined,
            rects: includeBoundingRects ? collectedRects : [],
            renderWidth: renderW,
            renderHeight: renderH,
            dynamicRangePolicy: policy
        )
    }

    /// Off-clock compositing onto a decoded `CGImage` without mutating any live playback state.
    func composite(onto baseImage: CGImage, atMs timestampMs: Int64, isVideoHDR: Bool) async throws -> CGImage {
        // An off-clock still can be outside the live packet window.
        var captureTimeline: BitmapSubtitleTimeline?
        if visibility.embedded, let dvd = dvdSubtitles {
            let payload = try await ContainerSubtitleLoader.loadEmbeddedTrack(
                from: dvd.source, streamIndex: dvd.streamIndex, format: .vobsub, title: nil, language: nil,
                videoOrigin: dvd.origin, dvdCSSLibraryPath: dvd.cssPath, captureTime: .milliseconds(timestampMs)
            )
            guard dvd === dvdSubtitles else { throw CancellationError() }
            if case .bitmap(let timeline) = payload { captureTimeline = timeline }
        }
        let geometry = SubtitleRenderGeometry.exactFrame(width: baseImage.width, height: baseImage.height)
        let output = renderFrame(
            atMs: timestampMs,
            geometry: geometry,
            isVideoHDR: isVideoHDR,
            includeBoundingRects: false,
            allowCache: false,
            captureTimeline: captureTimeline
        )
        guard let bitmap = output.bitmap else { return baseImage }
        return Self.compose(frame: baseImage, subtitle: bitmap) ?? baseImage
    }

    // MARK: - Internal Helpers

    private func invalidateRenderCache() {
        singleTrackCache = nil
        appliedConfig = nil
    }

    private func rebuildLibraryPreservingTracks() throws {
        context.clearFontsAndTracks()
        for font in embeddedFonts {
            context.addMemoryFont(name: font.name, data: font.data)
        }
        for font in registeredFonts {
            context.addMemoryFont(name: font.name, data: font.data)
        }
        try context.recreateRenderer()
        context.sink.reset()
        for (slot, script) in liveScripts {
            context.liveTracks[slot] = try context.parseMemoryScript(script)
        }
        if let spec = embeddedTextSpec {
            context.embeddedTextTrack = try context.buildEmbeddedTextTrack(spec)
        }
        invalidateRenderCache()
    }

    private func applyRendererConfig(
        renderW: Int,
        renderH: Int,
        storageW: Int,
        storageH: Int,
        usesDefaultStyle: Bool,
        track: UnsafeMutablePointer<ASS_Track>
    ) {
        guard let renderer = context.renderer else { return }
        let desired = AppliedRendererConfig(
            renderWidth: renderW,
            renderHeight: renderH,
            storageWidth: storageW,
            storageHeight: storageH,
            usesDefaultStyle: usesDefaultStyle
        )
        guard desired != appliedConfig else { return }
        appliedConfig = desired
        context.withSink {
            ass_set_frame_size(renderer, Int32(renderW), Int32(renderH))
            ass_set_storage_size(renderer, Int32(storageW), Int32(storageH))
            ass_set_margins(renderer, 0, 0, 0, 0)
            ass_set_use_margins(renderer, 0)
            ass_set_pixel_aspect(renderer, 1.0)
            ass_set_font_scale(renderer, 1.0)
            ass_set_line_position(renderer, 0.0)
            context.applyStyleMode(usesDefaultStyle: usesDefaultStyle, track: track)
        }
    }

    private func renderSingleASSTrack(
        _ track: UnsafeMutablePointer<ASS_Track>,
        usesDefaultStyle: Bool,
        atMs timestampMs: Int64,
        renderW: Int,
        renderH: Int,
        storageW: Int,
        storageH: Int,
        policy: SubtitleDynamicRangePolicy,
        sRGBScale: Double,
        includeBoundingRects: Bool,
        allowCache: Bool
    ) -> RenderedSubtitleOutput {
        let currentConfig = AppliedRendererConfig(
            renderWidth: renderW,
            renderHeight: renderH,
            storageWidth: storageW,
            storageHeight: storageH,
            usesDefaultStyle: usesDefaultStyle
        )
        applyRendererConfig(
            renderW: renderW,
            renderH: renderH,
            storageW: storageW,
            storageH: storageH,
            usesDefaultStyle: usesDefaultStyle,
            track: track
        )
        var changed: Int32 = 0
        let images: UnsafeMutablePointer<ASS_Image>? = context.renderer.flatMap { renderer in
            context.withSink {
                ass_render_frame(renderer, track, timestampMs, &changed)
            }
        }
        let trackAddress = Int(bitPattern: track)

        if allowCache, changed == 0,
           let cached = singleTrackCache,
           cached.trackAddress == trackAddress,
           cached.config == currentConfig,
           cached.output.dynamicRangePolicy == policy,
           cached.includesRects == includeBoundingRects {
            return cached.output
        }

        let blended = Self.blendASSImages(images, frameWidth: renderW, frameHeight: renderH, sRGBScale: sRGBScale)
        let rects = includeBoundingRects
            ? Self.extractBoundingRects(
                from: images,
                renderW: renderW,
                renderH: renderH,
                storageW: storageW,
                storageH: storageH
            )
            : []

        let output = RenderedSubtitleOutput(
            bitmap: blended,
            rects: rects,
            renderWidth: renderW,
            renderHeight: renderH,
            dynamicRangePolicy: policy
        )
        if allowCache {
            singleTrackCache = SingleTrackCache(
                trackAddress: trackAddress,
                config: currentConfig,
                includesRects: includeBoundingRects,
                output: output
            )
        } else {
            singleTrackCache = nil
        }
        return output
    }

    // MARK: - Pixel Blending & Bounding Rect Extraction

    private static func blendASSImages(
        _ head: UnsafeMutablePointer<ASS_Image>?,
        frameWidth: Int,
        frameHeight: Int,
        sRGBScale: Double
    ) -> SubtitleBitmap? {
        guard let head else { return nil }
        var rawUnion: PixelRect?
        var tightUnion: PixelRect?
        var node: UnsafeMutablePointer<ASS_Image>? = head
        while let current = node {
            let value = current.pointee
            let opacity = 255 - (value.color & 0xFF)
            if value.w > 0, value.h > 0, opacity > 0 {
                let raw = PixelRect(x: Int(value.dst_x), y: Int(value.dst_y), width: Int(value.w), height: Int(value.h))
                rawUnion = rawUnion.map { $0.union(raw) } ?? raw
                if let tight = Self.tightBounds(of: value) {
                    tightUnion = tightUnion.map { $0.union(tight) } ?? tight
                }
            }
            node = value.next
        }
        guard let rawBounds = rawUnion, let rawTight = tightUnion else { return nil }
        func clamp(_ r: PixelRect) -> PixelRect {
            let minX = max(0, r.x)
            let minY = max(0, r.y)
            let maxX = min(frameWidth, r.maxX)
            let maxY = min(frameHeight, r.maxY)
            return PixelRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        }
        let bounds = clamp(rawBounds)
        let tightBounds = clamp(rawTight)
        guard !bounds.isEmpty, !tightBounds.isEmpty else { return nil }

        let bytesPerRow = bounds.width * 4
        let byteCount = bytesPerRow * bounds.height
        guard let data = CFDataCreateMutable(nil, byteCount) else { return nil }
        CFDataSetLength(data, byteCount)
        guard let pixels = CFDataGetMutableBytePtr(data) else { return nil }

        node = head
        while let current = node {
            let val = current.pointee
            let opacity = 255 - (val.color & 0xFF)
            if val.w > 0, val.h > 0, opacity > 0,
               Int(val.dst_x) >= bounds.x,
               Int(val.dst_y) >= bounds.y,
               Int(val.dst_x + val.w) <= bounds.maxX,
               Int(val.dst_y + val.h) <= bounds.maxY {
                reel_blend_ass_image(current, pixels, bytesPerRow, Int32(bounds.x), Int32(bounds.y))
            }
            node = val.next
        }

        if sRGBScale < 0.999 {
            let factor = UInt32((sRGBScale * 256.0).rounded())
            for offset in stride(from: 0, to: byteCount, by: 4) {
                let alpha = pixels[offset + 3]
                if alpha == 0 { continue }
                pixels[offset] = UInt8(min(255, (UInt32(pixels[offset]) * factor + 128) >> 8))
                pixels[offset + 1] = UInt8(min(255, (UInt32(pixels[offset + 1]) * factor + 128) >> 8))
                pixels[offset + 2] = UInt8(min(255, (UInt32(pixels[offset + 2]) * factor + 128) >> 8))
            }
        }

        if tightBounds == bounds {
            guard let image = makeSRGBPremultipliedImage(data: data, width: bounds.width, height: bounds.height, bytesPerRow: bytesPerRow) else {
                return nil
            }
            return SubtitleBitmap(image: image, rect: bounds)
        }

        let tightStride = tightBounds.width * 4
        let tightByteCount = tightStride * tightBounds.height
        guard let tightData = CFDataCreateMutable(nil, tightByteCount) else { return nil }
        CFDataSetLength(tightData, tightByteCount)
        guard let tightPixels = CFDataGetMutableBytePtr(tightData) else { return nil }
        let dx = tightBounds.x - bounds.x
        let dy = tightBounds.y - bounds.y
        for row in 0..<tightBounds.height {
            let src = pixels.advanced(by: (dy + row) * bytesPerRow + dx * 4)
            let dst = tightPixels.advanced(by: row * tightStride)
            memcpy(dst, src, tightStride)
        }
        guard let image = makeSRGBPremultipliedImage(data: tightData, width: tightBounds.width, height: tightBounds.height, bytesPerRow: tightStride) else {
            return nil
        }
        return SubtitleBitmap(image: image, rect: tightBounds)
    }

    private struct CueRectGroup {
        var bounds: PixelRect
        var lastType: Int32
        var charRects: [PixelRect]
    }

    /// Derives cue-level `RenderedSubtitleRect` entries from libass's `ASS_Image` linked list so
    /// single multi-layer cues (shadow + outline + fill) coalesce cleanly into one rect while
    /// distinct cues (both spatially separated and colliding/overlapping) remain separate rects.
    private static func extractBoundingRects(
        from head: UnsafeMutablePointer<ASS_Image>?,
        renderW: Int,
        renderH: Int,
        storageW: Int,
        storageH: Int
    ) -> [RenderedSubtitleRect] {
        guard let head, renderW > 0, renderH > 0 else { return [] }
        var groups: [CueRectGroup] = []
        var node: UnsafeMutablePointer<ASS_Image>? = head
        while let current = node {
            let val = current.pointee
            node = val.next
            guard val.w > 0, val.h > 0 else { continue }
            let opacity = 255 - (val.color & 0xFF)
            guard opacity > 0 else { continue }

            guard let tight = Self.tightBounds(of: val) else { continue }
            let minX = max(0, tight.x)
            let minY = max(0, tight.y)
            let maxX = min(renderW, tight.maxX)
            let maxY = min(renderH, tight.maxY)
            guard maxX > minX, maxY > minY else { continue }

            let rect = PixelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            // ASS_Image.type raw values: CHARACTER = 0, OUTLINE = 1, SHADOW = 2.
            let typeRaw = Int32(val.type)

            if groups.isEmpty {
                groups.append(CueRectGroup(bounds: rect, lastType: typeRaw, charRects: typeRaw == 0 ? [rect] : []))
                continue
            }

            let lastIdx = groups.count - 1
            let currentGroup = groups[lastIdx]

            var startNewGroup = false
            if typeRaw > currentGroup.lastType {
                // Transition from character (0) back up to outline (1) or shadow (2) indicates a new event.
                startNewGroup = true
            } else if typeRaw == 0, currentGroup.lastType == 0 {
                // Consecutive character bitmaps: separate overlapping cues or spatially disjoint cues.
                let collidesWithExistingChar = currentGroup.charRects.contains { existing in
                    Self.overlapFraction(rect, existing) > 0.15
                }
                if collidesWithExistingChar || Self.isSpatiallyDisjoint(rect, from: currentGroup.bounds) {
                    startNewGroup = true
                }
            } else if Self.isSpatiallyDisjoint(rect, from: currentGroup.bounds) {
                startNewGroup = true
            }

            if startNewGroup {
                groups.append(CueRectGroup(bounds: rect, lastType: typeRaw, charRects: typeRaw == 0 ? [rect] : []))
            } else {
                groups[lastIdx].bounds = currentGroup.bounds.union(rect)
                groups[lastIdx].lastType = typeRaw
                if typeRaw == 0 {
                    groups[lastIdx].charRects.append(rect)
                }
            }
        }

        return groups.map { group in
            makeRenderedRect(
                from: group.bounds,
                renderW: renderW,
                renderH: renderH,
                storageW: storageW,
                storageH: storageH
            )
        }
    }

    /// Strips zero-alpha SIMD tile padding from an `ASS_Image` bitmap while staying strictly
    /// within the guaranteed `stride * (h - 1) + w` allocation bounds.
    private static func tightBounds(of image: ASS_Image) -> PixelRect? {
        let w = Int(image.w)
        let h = Int(image.h)
        let stride = Int(image.stride)
        guard w > 0, h > 0, let mask = image.bitmap else { return nil }

        var top = 0
        while top < h {
            let row = mask.advanced(by: top * stride)
            var found = false
            for x in 0..<w where row[x] != 0 {
                found = true
                break
            }
            if found { break }
            top += 1
        }
        guard top < h else { return nil }

        var bottom = h - 1
        while bottom > top {
            let row = mask.advanced(by: bottom * stride)
            var found = false
            for x in 0..<w where row[x] != 0 {
                found = true
                break
            }
            if found { break }
            bottom -= 1
        }

        var left = 0
        scanLeft: while left < w {
            for y in top...bottom where mask[y * stride + left] != 0 {
                break scanLeft
            }
            left += 1
        }

        var right = w - 1
        scanRight: while right > left {
            for y in top...bottom where mask[y * stride + right] != 0 {
                break scanRight
            }
            right -= 1
        }

        return PixelRect(
            x: Int(image.dst_x) + left,
            y: Int(image.dst_y) + top,
            width: right - left + 1,
            height: bottom - top + 1
        )
    }

    private static func overlapFraction(_ a: PixelRect, _ b: PixelRect) -> Double {
        let interMinX = max(a.x, b.x)
        let interMinY = max(a.y, b.y)
        let interMaxX = min(a.maxX, b.maxX)
        let interMaxY = min(a.maxY, b.maxY)
        guard interMaxX > interMinX, interMaxY > interMinY else { return 0 }
        let interArea = Double((interMaxX - interMinX) * (interMaxY - interMinY))
        let minArea = Double(min(a.width * a.height, b.width * b.height))
        guard minArea > 0 else { return 0 }
        return interArea / minArea
    }

    private static func isSpatiallyDisjoint(_ a: PixelRect, from b: PixelRect) -> Bool {
        let gapX = max(0, max(a.x - b.maxX, b.x - a.maxX))
        let gapY = max(0, max(a.y - b.maxY, b.y - a.maxY))
        let refHeight = max(12, max(a.height, b.height))
        let refWidth = max(12, max(a.width, b.width))
        if gapY > Int(Double(refHeight) * 1.25) { return true }
        if gapX > Int(Double(min(refWidth, refHeight)) * 2.5) { return true }
        return false
    }

    private static func makeRenderedRect(
        from rect: PixelRect,
        renderW: Int,
        renderH: Int,
        storageW: Int,
        storageH: Int
    ) -> RenderedSubtitleRect {
        let nx = Double(rect.x) / Double(renderW)
        let ny = Double(rect.y) / Double(renderH)
        let nw = Double(rect.width) / Double(renderW)
        let nh = Double(rect.height) / Double(renderH)
        let normalized = CGRect(x: nx, y: ny, width: nw, height: nh)
        let video = CGRect(
            x: nx * Double(storageW),
            y: ny * Double(storageH),
            width: nw * Double(storageW),
            height: nh * Double(storageH)
        )
        return RenderedSubtitleRect(videoRect: video, normalizedRect: normalized)
    }

    private static func mergePieces(_ pieces: [(CGImage, PixelRect)]) -> SubtitleBitmap? {
        guard var bounds = pieces.first?.1 else { return nil }
        for (_, rect) in pieces.dropFirst() {
            bounds = bounds.union(rect)
        }
        guard !bounds.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: bounds.width,
                  height: bounds.height,
                  bitsPerComponent: 8,
                  bytesPerRow: bounds.width * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        for (image, rect) in pieces {
            ctx.draw(image, in: CGRect(x: rect.x - bounds.x, y: bounds.maxY - rect.maxY, width: rect.width, height: rect.height))
        }
        guard let merged = ctx.makeImage() else { return nil }
        return SubtitleBitmap(image: merged, rect: bounds)
    }

    private static func scaleImageLuminance(_ image: CGImage, scale: Double) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        guard let data = CFDataCreateMutable(nil, byteCount) else { return nil }
        CFDataSetLength(data, byteCount)
        guard let pixels = CFDataGetMutableBytePtr(data),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: pixels,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let factor = UInt32((scale * 256.0).rounded())
        for offset in stride(from: 0, to: byteCount, by: 4) {
            if pixels[offset + 3] == 0 { continue }
            pixels[offset] = UInt8(min(255, (UInt32(pixels[offset]) * factor + 128) >> 8))
            pixels[offset + 1] = UInt8(min(255, (UInt32(pixels[offset + 1]) * factor + 128) >> 8))
            pixels[offset + 2] = UInt8(min(255, (UInt32(pixels[offset + 2]) * factor + 128) >> 8))
        }
        return makeSRGBPremultipliedImage(data: data, width: width, height: height, bytesPerRow: bytesPerRow)
    }

    private static func makeSRGBPremultipliedImage(data: CFData, width: Int, height: Int, bytesPerRow: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func compose(frame: CGImage, subtitle: SubtitleBitmap) -> CGImage? {
        let width = frame.width
        let height = frame.height
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        let rect = subtitle.rect
        ctx.draw(subtitle.image, in: CGRect(x: rect.x, y: height - rect.maxY, width: rect.width, height: rect.height))
        return ctx.makeImage()
    }
}

// MARK: - Off-Main-Actor Container Font Attachment & Embedded Subtitle Loaders

enum ContainerSubtitleLoader {
    private static let fontExtensions: Set<String> = ["ttf", "otf", "ttc", "otc", "pfb", "pfa"]

    /// Extracts embedded font attachments (`AVMEDIA_TYPE_ATTACHMENT`) from an MKV/container purely
    /// in memory without touching disk.
    @concurrent
    static func extractEmbeddedFonts(
        from source: MediaSource,
        dvdCSSLibraryPath: URL? = nil
    ) async throws -> [(name: String, data: Data)] {
        try await PsychoFrameTools.withReader(source, dvdCSSLibraryPath: dvdCSSLibraryPath) { reader in
            var fonts: [(name: String, data: Data)] = []
            for index in 0..<reader.streamCount {
                try Task.checkCancellation()
                guard let stream = reader.stream(index),
                      let codecpar = stream.pointee.codecpar,
                      codecpar.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT,
                      let extradata = codecpar.pointee.extradata,
                      codecpar.pointee.extradata_size > 0 else { continue }
                let filename = metadataValue(stream.pointee.metadata, key: "filename") ?? "attachment-\(index).ttf"
                let mime = metadataValue(stream.pointee.metadata, key: "mimetype")?.lowercased() ?? ""
                let ext = URL(filePath: filename).pathExtension.lowercased()
                let isFontCodec = codecpar.pointee.codec_id == AV_CODEC_ID_TTF || codecpar.pointee.codec_id == AV_CODEC_ID_OTF
                let isFontMime = mime.contains("font") || mime.contains("truetype") || mime.contains("opentype") || mime.contains("sfnt")
                let isFontExt = fontExtensions.contains(ext)
                guard isFontCodec || isFontMime || isFontExt else { continue }
                let bytes = Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
                fonts.append((name: filename, data: bytes))
            }
            return fonts
        }
    }

    /// Reads custom `FontSource` payloads off the main actor.
    @concurrent
    static func resolveFontSources(_ sources: [FontSource]) async throws -> [(name: String, data: Data)] {
        var resolved: [(name: String, data: Data)] = []
        resolved.reserveCapacity(sources.count)
        for source in sources {
            try Task.checkCancellation()
            switch source {
            case .fileURL(let url):
                guard url.isFileURL else { throw TimelineError.invalidArgument }
                let data = try Data(contentsOf: url)
                guard !data.isEmpty else { throw SubtitleError.emptyFontData(url.lastPathComponent) }
                resolved.append((name: url.lastPathComponent, data: data))
            case .data(let name, let data):
                guard !data.isEmpty else { throw SubtitleError.emptyFontData(name) }
                resolved.append((name: name.isEmpty ? "custom.ttf" : name, data: data))
            }
        }
        return resolved
    }

    /// Decodes one embedded text or bitmap subtitle stream off the main actor using an isolated
    /// `AVFormatContext` and `SubtitleDecoder` (zero global state, zero disk writes).
    @concurrent
    static func loadEmbeddedTrack(
        from source: MediaSource,
        streamIndex: Int,
        format: SubtitleFormat,
        title: String?,
        language: String?,
        videoOrigin: MediaTime,
        dvdCSSLibraryPath: URL? = nil,
        captureTime: MediaTime? = nil
    ) async throws -> LoadedEmbeddedSubtitlePayload {
        try await PsychoFrameTools.withReader(source, dvdCSSLibraryPath: dvdCSSLibraryPath) { reader in
            guard let stream = reader.stream(streamIndex),
                  let codecpar = stream.pointee.codecpar,
                  codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE else {
                throw TimelineError.invalidTrack
            }
            if let captureTime {
                // Keep video packets to bound the read even when subtitles are sparse.
                let start = captureTime + videoOrigin - .seconds(60)
                if start > .zero { try reader.seek(toKeyframe: start) }
            } else {
                for index in 0..<reader.streamCount where index != streamIndex {
                    reader.stream(index)?.pointee.discard = AVDISCARD_ALL
                }
            }
            let decoder = try SubtitleDecoder(
                parameters: codecpar,
                streamIndex: streamIndex,
                timeBase: Rational(stream.pointee.time_base.num, stream.pointee.time_base.den),
                fileName: source.displayFileName,
                title: title,
                language: language
            )
            let shiftOrigin = videoOrigin > .zero ? videoOrigin : .zero
            if decoder.isBitmap {
                var timeline = BitmapSubtitleTimeline()
                while let packet = try reader.readPacket() {
                    try Task.checkCancellation()
                    if let captureTime, packet.streamIndex == reader.videoStreamIndex,
                       let pts = packet.time, pts > captureTime + shiftOrigin + .seconds(1) { break }
                    guard packet.streamIndex == streamIndex else { continue }
                    if var set = try? decoder.decodeBitmap(packet) {
                        if shiftOrigin > .zero, set.start >= shiftOrigin {
                            set.start = set.start - shiftOrigin
                            if let end = set.end {
                                set.end = max(set.start, end - shiftOrigin)
                            }
                        }
                        timeline.insert(set)
                    }
                }
                return .bitmap(timeline)
            } else {
                let isMatroskaASS = format == .ass && reader.formatName.contains("matroska")
                var events: [SubtitleTextEvent] = []
                var readOrders: [Int?] = []
                while let packet = try reader.readPacket() {
                    try Task.checkCancellation()
                    guard packet.streamIndex == streamIndex else { continue }
                    // Matroska S_TEXT/ASS packets store event duration solely in BlockDuration;
                    // 0-duration packets never render in ASS and must not become 5-second default cues.
                    if isMatroskaASS, packet.rawDuration <= 0 { continue }
                    let sourcePacket = SubtitleSourcePacket(packet)
                    let packetReadOrder = format == .ass ? parseMatroskaASSReadOrder(from: sourcePacket.data) : nil
                    guard let update = try? decoder.decodeText(sourcePacket) else { continue }
                    switch update {
                    case .added(let added):
                        events.append(contentsOf: added)
                        readOrders.append(contentsOf: Array(repeating: packetReadOrder, count: added.count))
                    case .replaced(let replaced, _):
                        events = replaced
                        readOrders = Array(repeating: nil, count: replaced.count)
                    }
                }
                let normalized = normalizeEmbeddedTextEvents(
                    events,
                    readOrders: readOrders,
                    shiftOrigin: shiftOrigin
                )
                return .text(EmbeddedTextTrackSpec(header: decoder.header, format: format, events: normalized))
            }
        }
    }

    private struct DedupeKey: Hashable {
        let startMs: Int64
        let endMs: Int64
        let fields: String
    }

    /// Normalizes timeline origin uniformly, strips trailing line breaks, deduplicates repeated
    /// packets, and preserves distinct Matroska `ReadOrder` values without dropping lines from
    /// muxers that emit duplicate `ReadOrder = 0` values.
    static func normalizeEmbeddedTextEvents(
        _ events: [SubtitleTextEvent],
        readOrders: [Int?],
        shiftOrigin: MediaTime
    ) -> [EmbeddedTextEvent] {
        var deduped: [EmbeddedTextEvent] = []
        deduped.reserveCapacity(events.count)
        var seen: Set<DedupeKey> = []
        seen.reserveCapacity(events.count)

        for (index, rawEvent) in events.enumerated() {
            let start: MediaTime
            let end: MediaTime
            if shiftOrigin > .zero {
                let shiftedEnd = rawEvent.end - shiftOrigin
                guard shiftedEnd > .zero else { continue }
                start = max(.zero, rawEvent.start - shiftOrigin)
                end = shiftedEnd
            } else {
                start = max(.zero, rawEvent.start)
                end = rawEvent.end
            }
            let startMs = Int64(start.milliseconds.rounded())
            let endMs = Int64(end.milliseconds.rounded())
            guard endMs > startMs else { continue }

            let cleanedFields = trimTrailingNewlines(rawEvent.fields)
            let key = DedupeKey(startMs: startMs, endMs: endMs, fields: cleanedFields)
            guard seen.insert(key).inserted else { continue }

            let order = index < readOrders.count ? readOrders[index] : nil
            deduped.append(EmbeddedTextEvent(start: start, end: end, fields: cleanedFields, readOrder: order))
        }

        var usedOrders: Set<Int> = []
        var hasDistinctValidOrders = !deduped.isEmpty
        var maxOrder = 0
        for event in deduped {
            guard let order = event.readOrder, order >= 0, usedOrders.insert(order).inserted else {
                hasDistinctValidOrders = false
                break
            }
            if order > maxOrder { maxOrder = order }
        }
        if hasDistinctValidOrders {
            return deduped
        }
        return deduped.enumerated().map { idx, event in
            EmbeddedTextEvent(start: event.start, end: event.end, fields: event.fields, readOrder: idx + 1)
        }
    }

    private static func parseMatroskaASSReadOrder(from data: Data) -> Int? {
        guard let commaIndex = data.firstIndex(of: UInt8(ascii: ",")),
              commaIndex > data.startIndex else { return nil }
        let prefix = data[data.startIndex..<commaIndex]
        guard let text = String(bytes: prefix, encoding: .utf8)?
            .trimmingCharacters(in: .whitespaces),
              let value = Int(text), value >= 0 else { return nil }
        return value
    }

    private static func trimTrailingNewlines(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var end = scalars.endIndex
        while end > scalars.startIndex {
            let prev = scalars.index(before: end)
            let scalar = scalars[prev]
            if scalar == "\r" || scalar == "\n" {
                end = prev
            } else {
                break
            }
        }
        return end == scalars.endIndex ? text : String(scalars[..<end])
    }

    private static func metadataValue(_ dict: OpaquePointer?, key: String) -> String? {
        guard let entry = av_dict_get(dict, key, nil, 0), let value = entry.pointee.value else { return nil }
        return String(cString: value)
    }
}
