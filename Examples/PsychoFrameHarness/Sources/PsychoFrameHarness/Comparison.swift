import AppKit
import CoreImage
import PsychoFrame
import SwiftUI

enum ComparisonMode: String, CaseIterable {
    case wipe = "Wipe"
    case side = "Side by side"
    case difference = "Difference"
}

@MainActor @Observable
final class ComparisonState {
    private(set) var follower: PsychoFrameController?
    private(set) var url: URL?
    var mode = ComparisonMode.wipe
    var fraction = 0.5
    var roi = false
    var offset = ComparisonOffset.none
    var metric = ""
    var alignment = ""

    var region: RegionOfInterest? {
        roi ? .normalized(.init(x: 0.25, y: 0.25, width: 0.5, height: 0.5)) : nil
    }

    static func divider(_ x: CGFloat, width: CGFloat) -> CGFloat {
        min(1, max(0, x / max(1, width)))
    }

    func detach(from leader: PsychoFrameController) {
        if let follower {
            leader.detachFollower(follower)
            Task { await follower.teardown() }
        }
        follower = nil
        url = nil
        metric = ""
        alignment = ""
        offset = .none
    }

    func relink(from previous: PsychoFrameController, to next: PsychoFrameController) {
        guard let follower else { return }
        previous.detachFollower(follower)
        next.attachFollower(follower, offset: offset)
    }

    func choose(_ session: Session) {
        let panel = NSOpenPanel()
        panel.prompt = "Compare"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        session.perform {
            let leader = session.player
            let other = self.follower ?? PsychoFrameController(configuration: .harness(decoder: session.options.decoder,
                                                                                        options: session.options))
            if self.follower != nil { leader.detachFollower(other) }
            do {
                if self.follower == nil { try await other.load(.file(file)) }
                else { try await other.swapSource(to: .file(file), preservingTime: false) }
                guard other.mediaInfo?.videoStream != nil, session.player === leader, session.loaded else {
                    throw HarnessError("No comparison video")
                }
                self.url = file
                self.follower = other
                other.hdrOutputEnabled = leader.hdrOutputEnabled
                self.offset = .none
                self.alignment = ""
                leader.attachFollower(other)
            } catch {
                let detached = self.follower === other
                self.detach(from: leader)
                if !detached { await other.teardown() }
                throw error
            }
        }
    }
}

struct ComparisonControls: View {
    let session: Session
    @Bindable var state: ComparisonState
    @State private var amount = 0
    @State private var frames = true

    var body: some View {
        Section("Reference B") {
            if !session.options.indexed {
                Toggle("Enable indexed comparison", isOn: session.option(\.indexed))
            }
            Button(state.url?.lastPathComponent ?? "Load comparison…") { state.choose(session) }
                .disabled(!session.hasVideo || !session.options.indexed)
                .hoverHelp(.compare)
            if state.follower != nil {
                Picker("View", selection: $state.mode) {
                    ForEach(ComparisonMode.allCases, id: \.self) { Text($0.rawValue) }
                }
                if state.mode == .wipe { Slider(value: $state.fraction) { Text("Divider") } }
                Toggle("Center ROI (50% × 50%)", isOn: $state.roi)
                Text(state.metric).font(.caption.monospacedDigit()).textSelection(.enabled)
                Button("Detach B") { state.detach(from: session.player) }
            }
        }
        if let url = state.url, let source = session.selectedSource {
            Section("B offset") {
                Picker("Units", selection: $frames) {
                    Text("Frames").tag(true)
                    Text("ms").tag(false)
                }.pickerStyle(.segmented)
                HStack {
                    TextField("Offset", value: $amount, format: .number)
                    Stepper("Offset", value: $amount, in: -1_000_000...1_000_000).labelsHidden()
                    Button("Apply") {
                        let value = min(1_000_000, max(-1_000_000, amount))
                        state.offset = frames ? .frames(value) : .ptsDelta(.init(milliseconds: Double(value)))
                        state.alignment = "\(value) \(frames ? "frames" : "ms")"
                        session.background { await session.player.updateComparisonOffset(state.offset) }
                    }
                }
                Button("Auto-Align") {
                    session.jobs.run("Aligning") {
                        let result = try await PsychoFrameTools.solveAlignment(leader: source, follower: .file(url),
                            options: .init(configuration: session.player.configuration))
                        try Task.checkCancellation()
                        guard state.url == url else { throw CancellationError() }
                        state.offset = .piecewise(result)
                        await session.player.updateComparisonOffset(state.offset)
                        state.alignment = Self.summarizeAlignment(result)
                        return state.alignment
                    }
                }.disabled(session.jobs.running).hoverHelp(.align)
                if !state.alignment.isEmpty { Text(state.alignment) }
                JobStatus(jobs: session.jobs)
            }
        }
    }

    private static func summarizeAlignment(_ result: TimelineAlignment) -> String {
        if let first = result.segments.first(where: { $0.kind != .unmatchedGap }),
           let mapped = result.mapLeaderToFollower(pts: first.leaderStartPTS) {
            let deltaMs = mapped.pts.milliseconds - first.leaderStartPTS.milliseconds
            if abs(result.detectedDriftRatio - 1) > 1e-4 {
                return String(format: "%+.0f ms · %.4fx · confidence %.2f", deltaMs, result.detectedDriftRatio, result.confidence)
            }
            return String(format: "%+.0f ms · %d seg · confidence %.2f", deltaMs, result.segments.count, result.confidence)
        }
        return String(format: "%d frames · confidence %.2f", result.globalFrameOffset, result.confidence)
    }
}

struct ComparisonStage: View {
    let session: Session
    let follower: PsychoFrameController
    @State private var delta: CGImage?
    private var state: ComparisonState { session.comparison }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let side = state.mode == .side
            let x = size.width * state.fraction
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    PsychoFrameViewport(controller: session.player)
                    if side { PsychoFrameViewport(controller: follower) }
                }
                if !side {
                    PsychoFrameViewport(controller: follower)
                        .mask(alignment: .trailing) { Rectangle().frame(width: size.width - x) }
                }
                if state.mode == .wipe {
                    Rectangle().fill(.white).frame(width: 2)
                        .overlay { Image(systemName: "arrow.left.and.right").padding(6).background(.black, in: .capsule).fixedSize() }
                        .frame(width: 28).contentShape(Rectangle()).offset(x: x - 14)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("comparison")).onChanged {
                            state.fraction = ComparisonState.divider($0.location.x, width: size.width)
                        })
                }
                if state.mode == .difference {
                    Color.black
                    if let delta { Image(decorative: delta, scale: 1).resizable().scaledToFit() }
                }
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(name: "comparison")
        }
        .onAppear {
            follower.hdrOutputEnabled = session.player.hdrOutputEnabled
        }
        .onChange(of: session.player.hdrOutputEnabled) { _, enabled in
            follower.hdrOutputEnabled = enabled
        }
        .task(id: SampleKey(leader: ObjectIdentifier(session.player), url: state.url, roi: state.roi, mode: state.mode,
                            offset: state.offset, correction: session.player.colorOverride,
                            hdrOutput: session.player.hdrOutputEnabled)) {
            await measure()
        }
    }

    private struct SampleKey: Hashable {
        let leader: ObjectIdentifier
        let url: URL?
        let roi: Bool
        let mode: ComparisonMode
        let offset: ComparisonOffset
        let correction: ColorOverride?
        let hdrOutput: Bool
    }

    private func measure() async {
        guard let source = session.selectedSource, let url = state.url else { return }
        let leader = session.player
        let a = FrameExtractor(configuration: .init(source: source, av1FilmGrainPolicy: leader.configuration.av1FilmGrainPolicy,
                                                    packetIndex: leader.packetIndex))
        let b = FrameExtractor(configuration: .init(source: .file(url), av1FilmGrainPolicy: follower.configuration.av1FilmGrainPolicy,
                                                    packetIndex: follower.packetIndex))
        var last: [RationalTime] = []
        delta = nil
        state.metric = "Waiting for both frames"
        let context = CIContext()
        for await _ in leader.clock.times(every: .milliseconds(250)) {
            guard !Task.isCancelled else { return }
            guard let left = await leader.currentFrameSnapshot(), let right = await follower.currentFrameSnapshot(),
                  last != [left.pts, right.pts] else { continue }
            do {
                if state.mode == .difference {
                    let image = try await Self.difference(left, right, context)
                    try Task.checkCancellation()
                    delta = image
                }
                async let first = a.extractBatch([.init(target: .pts(left.pts), colorOverride: leader.colorOverride)])
                async let second = b.extractBatch([.init(target: .pts(right.pts), colorOverride: follower.colorOverride)])
                guard let one = try await first.first, let two = try await second.first else { throw ComparisonFailure.missingFrame }
                let value = try await Self.metrics(one.frame, two.frame, state.region)
                try Task.checkCancellation()
                last = [left.pts, right.pts]
                state.metric = String(format: "%@ · PSNR %.2f dB · SSIM %.5f", value.domain.rawValue, value.psnr, value.ssim)
            } catch {
                guard !Task.isCancelled else { return }
                state.metric = "Comparison unavailable · \(error)"
            }
        }
    }

    @concurrent private static func metrics(_ a: SoftwareVideoFrame, _ b: SoftwareVideoFrame,
                                             _ region: RegionOfInterest?) async throws -> FrameMetricResult {
        try PsychoFrameTools.compareFrames(a, b, domain: .rawYCbCr, regionOfInterest: region)
    }

    @concurrent private static func difference(_ a: TappedVideoFrame, _ b: TappedVideoFrame, _ context: CIContext) async throws -> CGImage {
        let left = CIImage(cgImage: try a.makeCGImage())
        let right = CIImage(cgImage: try b.makeCGImage())
        guard left.extent == right.extent else { throw FrameMetricError.dimensions }
        let delta = left.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: right])
        guard let image = context.createCGImage(delta, from: left.extent) else { throw ComparisonFailure.decodeFailure }
        return image
    }
}
