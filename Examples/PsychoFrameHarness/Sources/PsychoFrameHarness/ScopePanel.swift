import PsychoFrame
import SwiftUI

@MainActor @Observable
final class ProbeCursor {
    var point = CGPoint(x: 0.5, y: 0.5)
    var locked = false

    func move(_ value: CGPoint, in rect: CGRect) {
        guard rect.contains(value) else { return }
        point = CGPoint(x: (value.x - rect.minX) / rect.width, y: (value.y - rect.minY) / rect.height)
    }
}

struct ProbeOverlay: View {
    let cursor: ProbeCursor
    let rect: CGRect

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .onContinuousHover { phase in
                if !cursor.locked, case .active(let position) = phase { cursor.move(position, in: rect) }
            }
            .onTapGesture { position in
                cursor.move(position, in: rect)
                cursor.locked.toggle()
            }
            .overlay {
                Image(systemName: "scope").foregroundStyle(cursor.locked ? .yellow : .white)
                    .shadow(radius: 1).allowsHitTesting(false)
                    .position(x: rect.minX + cursor.point.x * rect.width, y: rect.minY + cursor.point.y * rect.height)
            }
    }
}

struct ScopePanel: View {
    let session: Session
    @State private var selected = VideoScopeKind.waveform
    @State private var result: VideoScopes?
    @State private var message = ""

    var body: some View {
        Section {
            Toggle("Live video scopes", isOn: session.option(\.scopes)).hoverHelp(.scopes)
            if session.options.scopes {
                Picker("Plot", selection: $selected) {
                    Text("Luma waveform").tag(VideoScopeKind.waveform)
                    Text("RGB parade").tag(VideoScopeKind.parade)
                    Text("Vectorscope").tag(VideoScopeKind.vectorscope)
                    Text("Histogram").tag(VideoScopeKind.histogram)
                    Text("PQ false color").tag(VideoScopeKind.falseColor)
                    Text("Probe only").tag(VideoScopeKind.pixelProbe)
                }
                if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                if let result { ScopePlot(scopes: result) }
            }
        }
        .task(id: TaskKey(player: ObjectIdentifier(session.player), enabled: session.options.scopes, hasVideo: session.hasVideo)) {
            result = nil
            message = ""
            guard session.options.scopes, session.hasVideo else { return }
            let player = session.player
            let engine = VideoScopeEngine(configuration: player.configuration)
            var last: SampleStamp?
            for await _ in player.clock.times(every: .milliseconds(100)) {
                guard !Task.isCancelled else { return }
                let request = VideoScopeRequest(kinds: [.pixelProbe, selected], point: session.cursor.point,
                                                columns: 96, rows: 96, size: 128, colorOverride: player.colorOverride)
                let raw = player.clock.rawTime
                let fallback = raw.isNumeric && raw.timescale > 0
                    ? RationalTime(rawPTS: raw.value, timebase: Rational(1, raw.timescale)) : nil
                let stamp = SampleStamp(
                    request: request,
                    pts: player.latestFrameMetadata?.pts ?? fallback,
                    cropMode: player.viewportDisplayPolicy.cropMode
                )
                if stamp == last, stamp.pts != nil { continue }
                do {
                    let sample = try await player.currentVideoScopes(request: request, using: engine)
                    try Task.checkCancellation()
                    result = sample
                    message = ""
                    last = stamp
                } catch {
                    if Task.isCancelled { return }
                    message = String(describing: error)
                }
            }
        }
        if session.options.scopes, let probe = result?.pixelProbe {
            Section(session.cursor.locked ? "Pixel probe · locked" : "Pixel probe · hover or click") {
                let point = probe.sourcePixelCoordinate
                LabeledContent("Source", value: "\(Int(point.x)), \(Int(point.y))")
                if let raw = probe.rawYCbCr { row("Y Cb Cr", raw) }
                row("RGB", probe.normalizedRGB)
                row("Linear", probe.linearRGB)
                if let nits = probe.luminanceNits { Text(String(format: "%.3f nits", nits)).monospacedDigit() }
                if session.comparison.follower != nil { Text("Detach B to probe the primary stage.") }
            }
        }
    }

    private struct TaskKey: Hashable {
        let player: ObjectIdentifier
        let enabled: Bool
        let hasVideo: Bool
    }

    private struct SampleStamp: Hashable {
        let request: VideoScopeRequest
        let pts: RationalTime?
        let cropMode: CropMode
    }

    private func row(_ title: String, _ v: SIMD3<Double>) -> some View {
        LabeledContent(title, value: String(format: "%.3f  %.3f  %.3f", v.x, v.y, v.z))
            .font(.caption.monospacedDigit())
    }
}

private struct ScopePlot: View {
    let scopes: VideoScopes

    var body: some View {
        if let heat = scopes.falseColor {
            if let provider = CGDataProvider(data: heat.rgba8 as CFData),
               let image = CGImage(width: heat.width, height: heat.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: heat.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: .init(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                                   decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            }
            LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], alignment: .leading) {
                ForEach(heat.legend, id: \.label) { zone in
                    let c = zone.rgba
                    HStack {
                        Color(red: Double(c.x) / 255, green: Double(c.y) / 255, blue: Double(c.z) / 255).frame(width: 10, height: 10)
                        Text(zone.label)
                    }.font(.caption)
                }
            }
            Text("Reference luminance · nits").font(.caption)
        } else if scopes.waveform != nil || scopes.parade != nil || scopes.vectorscope != nil || scopes.histogram != nil {
            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                if let wave = scopes.waveform {
                    density(&context, rect, wave.counts, wave.columns, .mint)
                }
                if let parade = scopes.parade {
                    for (i, wave) in [parade.red, parade.green, parade.blue].enumerated() {
                        let width = size.width / 3
                        let box = CGRect(x: width * Double(i), y: 0, width: width, height: size.height)
                        density(&context, box, wave.counts, wave.columns, [Color.red, .green, .blue][i])
                    }
                }
                if let grid = scopes.vectorscope {
                    density(&context, rect, grid.counts, grid.size, .white)
                    context.stroke(Path(ellipseIn: rect.insetBy(dx: 1, dy: 1)), with: .color(.gray))
                    for target in grid.targets {
                        let pos = CGPoint(x: target.point.x * size.width, y: (1 - target.point.y) * size.height)
                        context.draw(Text(target.label).font(.caption2).foregroundStyle(.yellow), at: pos)
                    }
                }
                if let histogram = scopes.histogram { histogramPlot(&context, rect, histogram) }
            }.aspectRatio(scopes.vectorscope == nil ? 1.55 : 1, contentMode: .fit).background(.black)
            if scopes.vectorscope != nil {
                Text("Cb × Cr · \(scopes.colorProvenance.effective.yCbCrMatrix ?? "automatic") · 75% bars")
            } else if let channel = scopes.histogram?.luma {
                Text(String(format: "Y min %.3f · mean %.3f · max %.3f · %d clipped", channel.minimum, channel.mean,
                            channel.maximum, channel.clippedPixels)).font(.caption.monospacedDigit())
            } else {
                Text("0 to 1 · normalized signal").font(.caption)
            }
        }
    }

    private func density(_ context: inout GraphicsContext, _ rect: CGRect, _ counts: [UInt32], _ width: Int, _ tint: Color) {
        let dx = rect.width / CGFloat(width)
        let dy = rect.height / CGFloat(counts.count / width)
        let scale = log1p(Double(counts.max() ?? 1))
        for (i, n) in counts.enumerated() where n > 0 {
            let box = CGRect(x: rect.minX + CGFloat(i % width) * dx, y: rect.maxY - CGFloat(i / width + 1) * dy,
                             width: dx, height: dy)
            context.fill(Path(box), with: .color(tint.opacity(0.15 + 0.85 * log1p(Double(n)) / scale)))
        }
    }

    private func histogramPlot(_ context: inout GraphicsContext, _ rect: CGRect, _ histogram: VideoScopeHistogram) {
        let channels = [histogram.red, histogram.green, histogram.blue, histogram.luma]
        let peak = Double(channels.compactMap { $0.counts.max() }.max() ?? 1)
        for (index, channel) in channels.enumerated() {
            var path = Path()
            path.move(to: .init(x: 0, y: rect.maxY))
            for (i, value) in channel.counts.enumerated() {
                path.addLine(to: .init(x: rect.width * CGFloat(i) / CGFloat(channel.counts.count - 1),
                                       y: rect.height * (1 - sqrt(Double(value) / peak))))
            }
            context.stroke(path, with: .color([Color.red, .green, .blue, .white][index]))
        }
    }
}
