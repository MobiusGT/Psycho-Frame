import CoreMedia
import CoreVideo
import CReelDeps
import Foundation
import Metal
import ReelEngine
import Synchronization

/// Immutable sample layout and source evidence independent of texture lifetime.
public struct TappedFrameDescriptor: Sendable, Hashable {
    /// Full decoder, source, timing and request identity.
    public let identity: FrameIdentity
    /// Whether Cb and Cr share one two-component texture.
    public let isBiPlanar: Bool
    /// Bits in a storage component.
    public let bitDepth: Int
    /// Significant bits in each component.
    public let validBitDepth: Int
    /// Position of significant bits within the storage word.
    public let bitAlignment: SampleBitAlignment
    /// Chroma sampling grid.
    public let chromaSubsampling: ChromaSubsampling
    /// Uncropped dimensions in pixels.
    public let codedSize: VideoSize
    /// Container clean aperture, if supplied.
    public let containerCropRect: VideoCropRect?
    /// Unmodified container, stream and frame tags plus active corrections.
    public let colorProvenance: ColorMetadataProvenance
    /// Dynamic HDR10+ evidence when present.
    public let hdr10Plus: HDR10PlusMetadata?
    /// Owned Dolby Vision side data when present.
    public let dolbyVision: DolbyVisionMetadata?
    /// Extraction and processing record, if available.
    public let provenance: ProcessingProvenance?
    /// Picture coding classification.
    public let pictType: VideoPictureType
    /// Compressed packet bytes when indexed.
    public let packetSize: Int?
    /// Source tags before host corrections.
    public var colorMetadata: ColorMetadata {
        colorProvenance.perFrame ?? colorProvenance.bitstream ?? colorProvenance.container ?? .init()
    }
    /// Active six-field host corrections.
    public var colorOverride: ColorOverride? { colorProvenance.override }
    /// Stable source identifier for this open.
    public var sourceID: UUID { identity.sourceID }
    /// Correlation identifier for this presentation.
    public var requestID: UUID? { identity.requestID }
    /// Current decoder session.
    public var decoderInstanceID: UUID? { identity.decoderInstanceID }
    /// Shared generation for a fast frame and its refinement.
    public var syncGenerationID: UInt64? { identity.syncGenerationID }
    /// Presentation ordinal when indexed.
    public var frameIndex: Int? { identity.presentationIndex }
    /// Presentation timestamp relative to the source origin.
    public var pts: RationalTime { identity.normalizedTimelinePTS }
    /// Source duration if known.
    public var frameDuration: RationalTime? { identity.originalDuration }
    /// Producer of these samples.
    public var decodePath: ActiveDecodePath { identity.decodePath }
}

/// A native texture view could not be created.
public enum MetalFrameTapError: Error, Sendable {
    /// No Metal device or compatible texture cache was available.
    case unavailable
    /// Layout cannot be exposed losslessly.
    case unsupportedLayout
    /// Metal or Core Video declined a plane.
    case textureCreationFailed
}

/// Immutable texture owner. Retain through command completion and use the textures read-only.
/// Core Video views retain the original surface. Software uploads preserve every storage bit.
/// Descriptor fields are also available directly through read-only dynamic member lookup.
@dynamicMemberLookup
public final class TappedMetalFrame: @unchecked Sendable {
    /// Source and sample information for this frame.
    public let descriptor: TappedFrameDescriptor
    /// Native luma plane.
    public let lumaTexture: any MTLTexture
    /// Interleaved CbCr plane for bi-planar inputs.
    public let chromaTexture: (any MTLTexture)?
    /// Separate Cb plane for planar inputs.
    public let chromaUTexture: (any MTLTexture)?
    /// Separate Cr plane for planar inputs.
    public let chromaVTexture: (any MTLTexture)?
    /// CPU-readable, unmodified software samples when decoded off clock.
    public let softwareFrame: SoftwareVideoFrame?
    // Set once before publication. Follows the owned frame through GPU completion.
    fileprivate var reservation: MetalReservation?
    private let buffer: CVPixelBuffer?
    private let views: [CVMetalTexture]

    /// Reads a descriptor field without duplicating its storage.
    public subscript<Value>(dynamicMember key: KeyPath<TappedFrameDescriptor, Value>) -> Value {
        descriptor[keyPath: key]
    }

    /// Wraps NV12, P010 or equivalent 4:2:2 and 4:4:4 surfaces without locking or copying pixels.
    public init(pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache, identity: FrameIdentity,
                colorProvenance: ColorMetadataProvenance, crop: VideoCropRect? = nil,
                packet: VideoPacketEntry? = nil, hdr10Plus: HDR10PlusMetadata? = nil,
                dolbyVision: DolbyVisionMetadata? = nil, provenance: ProcessingProvenance? = nil) throws {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let depth: Int
        let sampling: ChromaSubsampling
        switch TappedVideoFrame.avPixelFormat(for: format) {
        case AV_PIX_FMT_NV12: (depth, sampling) = (8, .yuv420)
        case AV_PIX_FMT_P010LE: (depth, sampling) = (10, .yuv420)
        case AV_PIX_FMT_NV16: (depth, sampling) = (8, .yuv422)
        case AV_PIX_FMT_P210LE: (depth, sampling) = (10, .yuv422)
        case AV_PIX_FMT_NV24: (depth, sampling) = (8, .yuv444)
        case AV_PIX_FMT_P410LE: (depth, sampling) = (10, .yuv444)
        default: throw MetalFrameTapError.unsupportedLayout
        }
        func plane(_ index: Int, _ format: MTLPixelFormat) throws -> (CVMetalTexture, any MTLTexture) {
            var view: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, format,
                CVPixelBufferGetWidthOfPlane(pixelBuffer, index), CVPixelBufferGetHeightOfPlane(pixelBuffer, index), index, &view)
            guard status == kCVReturnSuccess, let view, let texture = CVMetalTextureGetTexture(view)
            else { throw MetalFrameTapError.textureCreationFailed }
            return (view, texture)
        }
        let y = try plane(0, depth == 8 ? .r8Unorm : .r16Unorm)
        let uv = try plane(1, depth == 8 ? .rg8Unorm : .rg16Unorm)
        buffer = pixelBuffer
        views = [y.0, uv.0]
        lumaTexture = y.1
        chromaTexture = uv.1
        chromaUTexture = nil
        chromaVTexture = nil
        softwareFrame = nil
        descriptor = .init(identity: identity, isBiPlanar: true, bitDepth: depth == 8 ? 8 : 16,
                           validBitDepth: depth, bitAlignment: .msb, chromaSubsampling: sampling,
                           codedSize: .init(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)),
                           containerCropRect: crop ?? colorProvenance.effective.containerCropRect, colorProvenance: colorProvenance,
                           hdr10Plus: hdr10Plus, dolbyVision: dolbyVision, provenance: provenance,
                           pictType: packet?.pictType ?? .unknown, packetSize: packet?.byteSize)
    }

    /// Uploads native software planes to shared textures without converting or interleaving samples.
    public init(softwareFrame frame: SoftwareVideoFrame, device: any MTLDevice, packet: VideoPacketEntry? = nil,
                provenance: ProcessingProvenance? = nil) throws {
        let first = frame.planes[0]
        guard frame.chromaSubsampling != .rgb, first.bitDepth <= 16, frame.planes.allSatisfy({
            $0.bitDepth == first.bitDepth && $0.validBitDepth == first.validBitDepth && $0.bitAlignment == first.bitAlignment
        }) else { throw MetalFrameTapError.unsupportedLayout }
        let textures = try frame.planes.enumerated().map { index, plane -> any MTLTexture in
            let format: MTLPixelFormat = plane.components == 2
                ? (plane.bitDepth == 8 ? .rg8Unorm : .rg16Unorm) : (plane.bitDepth == 8 ? .r8Unorm : .r16Unorm)
            let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: plane.width,
                                                               height: plane.height, mipmapped: false)
            spec.storageMode = .shared
            spec.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: spec) else { throw MetalFrameTapError.textureCreationFailed }
            if plane.bytesPerRow > 0 {
                frame.withPlaneBytes(index) { base in
                    texture.replace(region: MTLRegionMake2D(0, 0, plane.width, plane.height), mipmapLevel: 0,
                                    withBytes: base, bytesPerRow: plane.bytesPerRow)
                }
                return texture
            }
            for row in 0..<plane.height {
                frame.withRow(plane: index, row: row) { bytes in
                    if let base = bytes.baseAddress {
                        texture.replace(region: MTLRegionMake2D(0, row, plane.width, 1), mipmapLevel: 0,
                                        withBytes: base, bytesPerRow: plane.activeRowBytes)
                    }
                }
            }
            return texture
        }
        buffer = nil
        views = []
        lumaTexture = textures[0]
        chromaTexture = frame.isBiPlanar ? textures[1] : nil
        chromaUTexture = textures.count == 3 ? textures[1] : nil
        chromaVTexture = textures.count == 3 ? textures[2] : nil
        softwareFrame = frame
        descriptor = .init(identity: frame.identity, isBiPlanar: frame.isBiPlanar, bitDepth: first.bitDepth,
                           validBitDepth: first.validBitDepth, bitAlignment: first.bitAlignment,
                           chromaSubsampling: frame.chromaSubsampling, codedSize: frame.codedSize,
                           containerCropRect: frame.containerCropRect, colorProvenance: frame.colorProvenance,
                           hdr10Plus: frame.hdr10Plus, dolbyVision: frame.dolbyVision, provenance: provenance,
                           pictType: packet?.pictType ?? .unknown, packetSize: packet?.byteSize)
    }
}

/// A callback on a controller's serial video queue. Retain the frame until GPU work completes.
public typealias MetalFrameTap = @Sendable (TappedMetalFrame) -> Void

extension ComparisonSyncToken {
    private static let counter = Mutex<UInt64>(0)

    static func next() -> Self {
        counter.withLock { number in
            number += 1
            return Self(syncGenerationID: number)
        }
    }
}

// Core Video cache and Metal device are thread-safe. All mutable session state is mutex-protected.
final class MetalSession: @unchecked Sendable {
    struct Source: Sendable {
        let media: MediaSource
        let stream: Int
        let base: Rational
        let start: Int64
        let color: ColorMetadata
        let crop: VideoCropRect?
        let timeline: PlayItemTimeline?
    }

    struct State {
        var timeline: PlayItemTimeline?
        var source: Source?
        var index: VideoPacketIndex?
        var override: ColorOverride?
        var tap: MetalFrameTap?
        var playing = false
        var hardware = false
        var token = ComparisonSyncToken.next()
        var task: Task<Void, Never>?
        var pending = 0
        var comparison: ComparisonDelivery?
    }

    let decoderID = UUID()
    let sourceID = UUID()
    let revision: UInt64
    let policy: DecoderPolicy
    let grain: AV1FilmGrainPolicy
    let budget: ResourceBudgetCoordinator?
    let state = Mutex(State())
    private let queue = DispatchQueue(label: "PsychoFrame.video.tap", qos: .userInitiated)
    private let device: any MTLDevice
    private let cache: CVMetalTextureCache

    init(configuration: PsychoFrameConfiguration, revision: UInt64, tap: MetalFrameTap?,
         budget: ResourceBudgetCoordinator?) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw MetalFrameTapError.unavailable }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { throw MetalFrameTapError.unavailable }
        self.cache = cache
        self.device = device
        self.revision = revision
        policy = configuration.decoderPolicy
        grain = configuration.av1FilmGrainPolicy
        self.budget = budget ?? configuration.resourceBudget.map(ResourceBudgetCoordinator.init(configuration:))
        state.withLock { $0.tap = tap }
    }

    @discardableResult
    func advance(_ token: ComparisonSyncToken = .next(), playing: Bool = false) -> ComparisonSyncToken {
        let previous = state.withLock { value in
            let old = (value.task, value.comparison)
            value.task = nil
            value.comparison = nil
            value.token = token
            value.playing = playing
            return old
        }
        previous.0?.cancel()
        previous.1?.cancel()
        return token
    }

    func current(_ token: ComparisonSyncToken) -> Bool { state.withLock { $0.token == token } }

    func presented(_ frame: DecodedFrame, metadata: FrameMetadata) {
        let snapshot = state.withLock { value -> State? in
            guard value.playing, value.source != nil, value.tap != nil, value.pending < 3 else { return nil }
            value.pending += 1
            return value
        }
        guard let snapshot, let source = snapshot.source else { return }
        let pts = RationalTime(rawPTS: metadata.pts.rawPTS, startPTS: source.start, timebase: source.base)
        queue.async { [self] in
            defer { state.withLock { $0.pending -= 1 } }
            guard current(snapshot.token) else { return }
            if policy == .forceSoftwareRaw || !snapshot.hardware {
                refine(pts, snapshot: snapshot, slot: .leader, streaming: true)
                return
            }
            let picture = try? frame.pixelBuffer.withUnsafeBuffer { buffer in
                try hardware(buffer, pts: pts, metadata: metadata, snapshot: snapshot, source: source)
            }
            if let picture, current(snapshot.token) { snapshot.tap?(picture) }
        }
    }

    private func hardware(_ buffer: CVPixelBuffer, pts: RationalTime, metadata: FrameMetadata,
                          snapshot: State, source: Source) throws -> TappedMetalFrame {
        let entry = snapshot.index?.match(pts: pts, policy: .exact)
        let stamp = entry?.timestampProvenance ?? .pts
        let ticks = CMTimeConvertScale(pts.cmTime, timescale: 90_000, method: .default).value
        let identity = FrameIdentity(
            sourceID: sourceID, sourceRevision: revision, streamIndex: source.stream,
            bdmvSegmentOccurrence: source.timeline?.segmentIndex(at: ticks),
            originalPTS: stamp == .pts ? RationalTime(rawPTS: pts.rawPTS, timebase: pts.timebase) : nil,
            originalDTS: entry.map { RationalTime(rawPTS: $0.dts, timebase: pts.timebase) },
            originalDuration: metadata.duration ?? entry.map { RationalTime(rawPTS: $0.duration, timebase: pts.timebase) },
            normalizedTimelinePTS: pts, presentationIndex: entry?.frameIndex,
            decoderInstanceID: decoderID, syncGenerationID: snapshot.token.syncGenerationID,
            requestID: snapshot.token.requestID, decodePath: .hardware,
            timestampProvenance: stamp, timingConfidence: stamp == .pts ? .exact : .estimated)
        let color = ColorMetadataProvenance(container: source.color, perFrame: metadata.color, override: snapshot.override)
        return try TappedMetalFrame(pixelBuffer: buffer, cache: cache, identity: identity,
                                    colorProvenance: color, crop: source.crop, packet: entry)
    }

    func stopped(_ frame: TappedVideoFrame, token: ComparisonSyncToken, slot: ComparisonSlot = .leader,
                 comparison: ComparisonDelivery? = nil, refineRaw: Bool = true) {
        let snapshot = state.withLock { value -> State? in
            guard value.token == token, value.tap != nil || comparison != nil else { return nil }
            value.comparison = comparison
            return value
        }
        guard let snapshot, let source = snapshot.source else { return }
        queue.async { [self] in
            guard current(token) else { return }
            let nativeOnly = policy == .forceSoftwareRaw || frame.decoderKind == .software
            if !nativeOnly {
                do {
                    let picture = try frame.pixelBuffer.withUnsafeBuffer {
                        try hardware($0, pts: frame.pts, metadata: frame.metadata, snapshot: snapshot, source: source)
                    }
                    deliver(picture, snapshot: snapshot, slot: slot)
                } catch {
                    comparison?.fail(.decodeFailure)
                    return
                }
            }
            if nativeOnly || (policy == .hardwarePlayRawPause && refineRaw) {
                refine(frame.pts, snapshot: snapshot, slot: slot)
            }
        }
    }

    private func deliver(_ frame: TappedMetalFrame, snapshot: State, slot: ComparisonSlot) {
        guard current(snapshot.token) else { return }
        snapshot.tap?(frame)
        if current(snapshot.token) { snapshot.comparison?.submit(frame, slot: slot) }
    }

    private func refine(_ pts: RationalTime, snapshot: State, slot: ComparisonSlot, streaming: Bool = false) {
        guard let source = snapshot.source else { return }
        let token = snapshot.token
        state.withLock { value in
            guard value.token == token, !streaming || value.task == nil else { return }
            value.task = Task { [weak self] in
                guard let self else { return }
                defer {
                    state.withLock { if $0.token == token { $0.task = nil } }
                }
                do {
                    let index: VideoPacketIndex
                    if let cached = snapshot.index { index = cached } else {
                        index = try await VideoPacketIndexer.index(source.media)
                        state.withLock { if $0.token == token { $0.index = index } }
                    }
                    try Task.checkCancellation()
                    guard let packet = index.match(pts: pts, policy: .exact) else { throw ComparisonFailure.missingFrame }
                    let extractor = FrameExtractor(configuration: .init(source: source.media, av1FilmGrainPolicy: grain,
                                                                         packetIndex: index, resourceBudget: budget))
                    let request = FrameExtractionRequest(requestID: token.requestID, target: .frameIndex(packet.frameIndex),
                                                         colorOverride: snapshot.override)
                    let results = try await extractor.extractBatch([request])
                    try Task.checkCancellation()
                    guard let result = results.first, result.frame.identity.normalizedTimelinePTS.cmTime == pts.cmTime,
                          result.frame.identity.presentationIndex == packet.frameIndex else { throw ComparisonFailure.missingFrame }
                    let picture = try await admittedRaw(result, packet: packet, token: token)
                    try Task.checkCancellation()
                    queue.async { self.deliver(picture, snapshot: snapshot, slot: slot) }
                } catch {
                    if current(token) { snapshot.comparison?.fail(error as? ComparisonFailure ?? .decodeFailure) }
                }
            }
        }
    }

    private func admittedRaw(_ result: ExtractedFrameResult, packet: VideoPacketEntry,
                             token: ComparisonSyncToken) async throws -> TappedMetalFrame {
        let bytes = result.frame.planes.reduce(0) { $0 + $1.activeRowBytes * $1.height }
        guard let budget else { return try raw(result, packet: packet, token: token) }
        guard let cpu = await budget.reserve(.cpuFrameBuffer, units: bytes) else {
            throw FrameExtractionError.budgetExceeded
        }
        guard let gpu = await budget.reserve(.gpuTexture, units: bytes) else {
            await budget.release(cpu)
            throw FrameExtractionError.budgetExceeded
        }
        do {
            try Task.checkCancellation()
            let picture = try raw(result, packet: packet, token: token)
            picture.reservation = MetalReservation(budget: budget, cpu: cpu, gpu: gpu)
            return picture
        } catch {
            await budget.release(cpu)
            await budget.release(gpu)
            throw error
        }
    }

    private func raw(_ result: ExtractedFrameResult, packet: VideoPacketEntry,
                     token: ComparisonSyncToken) throws -> TappedMetalFrame {
        let old = result.frame.identity
        let id = FrameIdentity(sourceID: sourceID, sourceRevision: revision, streamIndex: old.streamIndex,
            bdmvSegmentOccurrence: old.bdmvSegmentOccurrence, originalPTS: old.originalPTS,
            originalDTS: old.originalDTS, originalDuration: old.originalDuration,
            normalizedTimelinePTS: old.normalizedTimelinePTS, transformedInterval: old.transformedInterval,
            presentationIndex: old.presentationIndex, transformedOrdinal: old.transformedOrdinal,
            decoderInstanceID: decoderID, syncGenerationID: token.syncGenerationID, requestID: token.requestID,
            decodePath: .softwareRaw, transformRevision: old.transformRevision,
            contributingSourceFrames: old.contributingSourceFrames, timestampProvenance: old.timestampProvenance,
            timingConfidence: old.timingConfidence)
        let p = result.provenance
        let record = ProcessingProvenance(
            source: .init(streamID: p.source.streamID, fingerprint: p.source.fingerprint, identity: id),
            decode: .init(path: .softwareRaw, pixelFormat: p.decode.pixelFormat, bitDepth: p.decode.bitDepth,
                          av1FilmGrainApplied: p.decode.av1FilmGrainApplied),
            color: p.color, processing: p.processing, precision: p.precision, environment: p.environment, result: p.result)
        return try TappedMetalFrame(softwareFrame: .init(sharing: result.frame, identity: id),
                                    device: device, packet: packet, provenance: record)
    }
}

extension PsychoFrameController {
    /// Installs or clears this controller's video-queue callback. Requires the dual-source Metal capability.
    /// Install before opening to receive the first presentation.
    public func setMetalFrameTap(_ tap: MetalFrameTap?) throws {
        try requireCapability(.dualSourceMetalTap)
        metalTap = tap
        metalSession?.state.withLock { $0.tap = tap }
    }
}

private final class MetalReservation: Sendable {
    let budget: ResourceBudgetCoordinator
    let cpu: UUID
    let gpu: UUID

    init(budget: ResourceBudgetCoordinator, cpu: UUID, gpu: UUID) {
        self.budget = budget
        self.cpu = cpu
        self.gpu = gpu
    }

    deinit {
        Task { [budget, cpu, gpu] in
            await budget.release(cpu)
            await budget.release(gpu)
        }
    }
}
