import PsychoFrame
import SwiftUI

/// Floating Liquid Glass transport. Clock-driven pieces (`Playhead`, `ClockReadout`) are leaves
/// that own their polling, so 60 Hz ticks never invalidate this bar, the stage or the viewport.
struct TransportBar: View {
    let session: Session

    var body: some View {
        let player = session.player
        VStack(spacing: 10) {
            Scrubber(session: session)
            HStack(spacing: 14) {
                TransportButtons(session: session)
                ClockReadout(player: player, mock: session.mock)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                SpeedMenu(session: session)
                VolumeControl(session: session, player: player)
            }
            .controlSize(.regular)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .harnessGlass(in: .rect(cornerRadius: 22))
        .hoverHelpRegion(.transportBar)
    }
}

private struct TransportButtons: View {
    let session: Session

    var body: some View {
        let playing = session.player.playbackState == .playing
        HStack(spacing: 2) {
            symbolButton("Previous keyframe", "backward.end.fill", tip: .previousKeyframe) {
                session.jumpKeyframe(.backward)
            }
            symbolButton("Back one frame", "backward.frame.fill", tip: .stepBackward) { session.stepFrames(-1) }
            Button {
                session.togglePlayPause()
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.title2)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 36, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playing ? "Pause" : "Play")
            .hoverHelp(.playPause, edge: .top)
            symbolButton("Forward one frame", "forward.frame.fill", tip: .stepForward) { session.stepFrames(1) }
            symbolButton("Next keyframe", "forward.end.fill", tip: .nextKeyframe) {
                session.jumpKeyframe(.forward)
            }
        }
    }

    private func symbolButton(_ label: String, _ symbol: String, tip: HoverTip, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
        .hoverHelp(tip, edge: .top)
    }
}

/// Timecode and frame index. Polls at 60 Hz only while playing, 10 Hz when paused.
private struct ClockReadout: View {
    let player: PsychoFrameController
    let mock: Bool
    @State private var seconds = 0.0
    @State private var frame: Int?

    var body: some View {
        let playing = player.playbackState == .playing
        let rate = player.mediaInfo?.videoStream?.video?.frameRate.map(\.doubleValue) ?? 0
        let exact = mock || player.packetIndex != nil
        let duration = mock ? 3 : (player.durationSeconds ?? 0)
        let fps = mock || rate > 0 ? "\((mock ? 25 : rate).formatted(.number.precision(.fractionLength(0...3)))) fps" : nil
        // A narrow stage drops the frame rate, then the duration, so the transport never overflows.
        ViewThatFits(in: .horizontal) {
            readout(duration: duration, fps: fps, exact: exact)
            readout(duration: duration, fps: nil, exact: exact)
            readout(duration: nil, fps: nil, exact: exact)
        }
        .task(id: TickKey(clock: ObjectIdentifier(player.clock), playing: playing)) {
            guard !mock else { return }
            for await time in player.clock.times(every: playing ? .milliseconds(16) : .milliseconds(100)) {
                guard time.seconds.isFinite else { continue }
                let value = max(0, time.seconds)
                if value != seconds { seconds = value }
                let index = player.currentFrameIndex ?? (rate > 0 ? Int((value * rate + 0.001).rounded(.down)) : nil)
                if index != frame { frame = index }
            }
        }
    }

    private func readout(duration: Double?, fps: String?, exact: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Text(ClockLabel.format(mock ? 1.48 : seconds))
                    .font(.body.monospacedDigit().weight(.medium))
                if let duration {
                    Text("/ \(ClockLabel.format(duration))")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .hoverHelp(.timecode, edge: .top)
            Text(frameLabel(mock ? 37 : frame, exact: exact))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .hoverHelp(exact ? .frameIndexExact : .frameIndexEstimated, edge: .top)
            if let fps {
                Text(fps)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .hoverHelp(.frameRate, edge: .top)
            }
        }
        .fixedSize()
    }

    private func frameLabel(_ index: Int?, exact: Bool) -> String {
        guard let index else { return "F -" }
        return exact ? "F \(index)" : "F ≈\(index)"
    }
}

private struct TickKey: Hashable {
    let clock: ObjectIdentifier
    let playing: Bool
}

enum ClockLabel {
    static func format(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        let ms = Int((clamped * 1_000.0).rounded())
        return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1_000 % 60, ms % 1_000)
    }
}

private struct SpeedMenu: View {
    let session: Session

    var body: some View {
        let rate = session.player.rate
        Menu {
            Picker("Speed", selection: Binding(get: { rate }, set: { session.setPlaybackRate($0) })) {
                ForEach(Session.speeds, id: \.self) { Text("\($0.formatted())×").tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Normal Speed") { session.setPlaybackRate(1) }
        } label: {
            Text("\(rate.formatted())×")
                .font(.callout.monospacedDigit().weight(.medium))
                .frame(minWidth: 40)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .hoverHelp(.speed, edge: .top)
    }
}

private struct VolumeControl: View {
    let session: Session
    @Bindable var player: PsychoFrameController

    var body: some View {
        let muted = player.isMuted || player.volume <= 0.001
        let symbol = muted ? "speaker.slash.fill"
            : player.volume < 0.34 ? "speaker.wave.1.fill"
            : player.volume < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        HStack(spacing: 6) {
            Button {
                session.toggleMute()
            } label: {
                Image(systemName: symbol)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(player.isMuted ? "Unmute" : "Mute")
            .hoverHelp(.mute, edge: .top)
            Slider(value: Binding(get: { Double(player.volume) }, set: { value in
                player.volume = Float(value)
                if value > 0, player.isMuted { player.isMuted = false }
            }), in: 0...1)
            .controlSize(.small)
            .frame(minWidth: 44, maxWidth: 84)
            .accessibilityLabel("Volume")
            .hoverHelp(.volume, edge: .top)
        }
    }
}

// MARK: Scrubber

/// Timeline with an exact-PTS waveform (when enabled), chapter ticks and a hover preview of the
/// time and chapter under the pointer.
private struct Scrubber: View {
    let session: Session
    @State private var dragSeconds: Double?
    @State private var hoverX: CGFloat?

    var body: some View {
        let player = session.player
        let duration = session.mock ? 3.0 : max(0, player.durationSeconds ?? 0)
        let chapters = session.mock ? [ChapterMark(id: 1, title: "Opening", seconds: 0),
                                       ChapterMark(id: 2, title: "Harbor", seconds: 1.2),
                                       ChapterMark(id: 3, title: "Dusk", seconds: 2.1)] : session.chapters
        let peaks = session.mock ? MockPeaks.levels : (player.audioPeaks?.buckets.map { max(abs($0.min), abs($0.max)) } ?? [])
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            ZStack(alignment: .leading) {
                TrackBackground(levels: peaks, chapterFractions: duration > 0 ? chapters.map { $0.seconds / duration } : [])
                    .equatable()
                Playhead(clock: player.clock, playing: player.playbackState == .playing, duration: duration,
                         override: session.mock ? 1.48 : dragSeconds, width: width, height: geo.size.height)
                if let hoverX, duration > 0 {
                    HoverPreview(seconds: Double(hoverX / width) * duration,
                                 chapter: chapters.last { $0.seconds <= Double(hoverX / width) * duration }?.title)
                        .fixedSize()
                        .position(x: min(max(hoverX, 60), width - 60), y: -22)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hoverX = min(max(0, point.x), width)
                case .ended: hoverX = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !session.mock, duration > 0 else { return }
                        let target = Double(min(1, max(0, value.location.x / width))) * duration
                        dragSeconds = target
                        session.scrub(toSeconds: target)
                    }
                    .onEnded { value in
                        defer { dragSeconds = nil }
                        guard !session.mock, duration > 0 else { return }
                        session.commitSeek(toSeconds: Double(min(1, max(0, value.location.x / width))) * duration)
                    }
            )
        }
        .frame(height: 28)
        // Opens above the time preview that floats over the bar while the pointer is on the track.
        .hoverHelp(.scrubber, edge: .top, gap: 40)
        .accessibilityElement()
        .accessibilityLabel("Timeline")
        .accessibilityValue(ClockLabel.format(duration))
    }
}

private struct TrackBackground: View, Equatable {
    let levels: [Float]
    let chapterFractions: [Double]

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            if !levels.isEmpty {
                let step = size.width / CGFloat(levels.count)
                var path = Path()
                for (index, level) in levels.enumerated() {
                    let half = max(0.75, CGFloat(min(1, level)) * (size.height / 2 - 2))
                    path.addRect(CGRect(x: CGFloat(index) * step, y: mid - half, width: max(1, step * 0.7), height: half * 2))
                }
                context.fill(path, with: .color(.white.opacity(0.22)))
            }
            context.fill(Path(roundedRect: CGRect(x: 0, y: mid - 2, width: size.width, height: 4), cornerRadius: 2),
                         with: .color(.white.opacity(levels.isEmpty ? 0.2 : 0.12)))
            for fraction in chapterFractions where fraction > 0.001 && fraction < 0.999 {
                let x = (CGFloat(fraction) * size.width).rounded()
                context.fill(Path(CGRect(x: x - 1, y: mid - 7, width: 2, height: 14)), with: .color(.white.opacity(0.55)))
            }
        }
        .allowsHitTesting(false)
    }
}

private struct Playhead: View {
    let clock: PlaybackClock
    let playing: Bool
    let duration: Double
    let override: Double?
    let width: CGFloat
    let height: CGFloat
    @State private var seconds = 0.0

    var body: some View {
        let shown = override ?? seconds
        let progress = duration > 0 ? CGFloat(min(1, max(0, shown / duration))) : 0
        let fill = progress * width
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.accentColor)
                .frame(width: max(4, fill), height: 4)
                .position(x: max(4, fill) / 2, y: height / 2)
            Circle()
                .fill(.white)
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .frame(width: 12, height: 12)
                .position(x: min(max(6, fill), width - 6), y: height / 2)
        }
        .allowsHitTesting(false)
        .task(id: TickKey(clock: ObjectIdentifier(clock), playing: playing)) {
            for await time in clock.times(every: playing ? .milliseconds(33) : .milliseconds(100)) {
                guard time.seconds.isFinite else { continue }
                let value = max(0, time.seconds)
                if abs(value - seconds) > 0.0005 { seconds = value }
            }
        }
    }
}

private struct HoverPreview: View {
    let seconds: Double
    let chapter: String?

    var body: some View {
        VStack(spacing: 1) {
            Text(ClockLabel.format(seconds)).font(.caption.monospacedDigit().weight(.medium))
            if let chapter { Text(chapter).font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.72), in: .rect(cornerRadius: 7))
        .allowsHitTesting(false)
    }
}

private enum MockPeaks {
    static let levels: [Float] = (0..<180).map { index in
        let t = Float(index) / 180
        return 0.25 + 0.45 * abs(sin(t * 23)) * (0.6 + 0.4 * sin(t * 5.1))
    }
}
