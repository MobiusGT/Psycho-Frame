import PsychoFrame
import SwiftUI

enum Workbench: String, CaseIterable {
    case inspect = "Inspect"
    case timeline = "Timeline"
    case compare = "Compare"
    case scopes = "Scopes"
    case tools = "Tools"

    var icon: String {
        switch self {
        case .inspect: "slider.horizontal.3"
        case .timeline: "chart.bar.xaxis"
        case .compare: "rectangle.split.2x1"
        case .scopes: "scope"
        case .tools: "wrench.and.screwdriver"
        }
    }
}

struct WorkbenchPane: View {
    let session: Session

    var body: some View {
        Form {
            Section {
                Label(session.workbench.rawValue, systemImage: session.workbench.icon).font(.headline)
            }
            switch session.workbench {
            case .timeline:
                Section("Navigation") {
                    Toggle("Index video packets", isOn: session.option(\.indexed))
                        .disabled(session.comparison.follower != nil)
                    Button("Go to Frame or Timecode…") { session.jump() }
                        .disabled(!session.hasVideo).hoverHelp(.jump)
                }
                if session.options.indexed, session.hasVideo {
                    if let index = session.player.packetIndex, !index.isEmpty {
                        PacketStrip(session: session, index: index)
                    } else {
                        Text("Waiting for video packets…")
                    }
                }
                if session.chapters.isEmpty { Text("No chapters").foregroundStyle(.secondary) }
                else { ChapterSection(session: session) }
            case .compare: ComparisonControls(session: session, state: session.comparison)
            case .scopes: ScopePanel(session: session)
            case .tools: ToolPanel(session: session, jobs: session.jobs)
            case .inspect: EmptyView()
            }
        }
    }
}

struct JumpSheet: View {
    let session: Session
    @State private var entry = ""
    @Environment(\.dismiss) private var dismiss

    static func ordinal(_ value: String, rate: RationalFrameRate?) -> Int? {
        if let n = Int(value) { return n >= 0 ? n : nil }
        guard let rate, let code = Timecode(value, rate: rate), code.frameNumber >= 0 else { return nil }
        return Int(exactly: code.frameNumber)
    }

    private var rate: RationalFrameRate? {
        guard let fps = session.player.mediaInfo?.videoStream?.video?.frameRate, fps.num > 0, fps.den > 0 else { return nil }
        return .init(fps.num, fps.den)
    }

    var body: some View {
        let index = session.player.packetIndex
        let number = Self.ordinal(entry, rate: rate)
        let target = number.flatMap { index?.entry(atFrameIndex: $0) }
        VStack(alignment: .leading, spacing: 14) {
            Text("Go to Frame or Timecode").font(.headline)
            TextField("0 or 00:00:00:00", text: $entry)
            if let index {
                Text("Frames 0 to \(max(0, index.count - 1)) · SMPTE from zero, use ; for drop frame")
                    .foregroundStyle(.secondary)
            } else {
                Text(session.error ?? "Waiting for packet index…")
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Go") {
                    if let index, let target {
                        session.seek(toSeconds: index.rationalTime(for: target).cmTime.seconds)
                        dismiss()
                    }
                }.keyboardShortcut(.defaultAction).disabled(target == nil || session.loading)
            }
        }.padding(22).frame(width: 390)
    }
}

private struct PacketStrip: View {
    let session: Session
    let index: VideoPacketIndex

    var body: some View {
        Section("Bitrate / GOP") {
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                let current = session.player.currentFrameIndex ?? 0
                let start = max(0, min(index.count - 96, current - 48))
                let entries = index.entries[start..<min(start + 96, index.count)]
                let peak = max(1, entries.map(\.byteSize).max() ?? 0)
                let bytes = entries.reduce(0.0) { $0 + Double($1.byteSize) }
                let ticks = entries.reduce(0.0) { $0 + Double($1.duration) }
                let duration = ticks * index.timebase.doubleValue
                VStack(alignment: .leading) {
                    Text(duration > 0 ? String(format: "%.2f Mb/s · peak %d B", bytes * 8e-6 / duration, peak) : "Peak \(peak) B")
                    GeometryReader { proxy in
                        Canvas { context, size in
                            let width = size.width / Double(entries.count)
                            for (i, packet) in entries.enumerated() {
                                let x = Double(i) * width
                                let h = max(1, size.height * Double(packet.byteSize) / Double(peak))
                                let bar = CGRect(x: x, y: size.height - h, width: max(1, width - 0.5), height: h)
                                context.fill(Path(bar), with: .color(color(packet)))
                                if packet.frameIndex == current {
                                    context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(.white))
                                }
                            }
                        }.contentShape(Rectangle()).onTapGesture { point in
                            let i = min(entries.count - 1, max(0, Int(point.x / max(1, proxy.size.width) * Double(entries.count))))
                            session.seek(toSeconds: index.rationalTime(for: entries[start + i]).cmTime.seconds)
                        }
                    }.frame(height: 84).hoverHelp(.packets)
                    HStack {
                        Text("I").foregroundStyle(.orange)
                        Text("P").foregroundStyle(.mint)
                        Text("B").foregroundStyle(.blue)
                        Text("?").foregroundStyle(.gray)
                        Spacer()
                        Text("F \(start) to \(start + entries.count - 1)")
                    }
                }.font(.caption.monospacedDigit())
            }
        }
    }

    private func color(_ entry: VideoPacketEntry) -> Color {
        switch entry.pictType {
        case .i: .orange
        case .p: .mint
        case .b: .blue
        case .unknown: entry.isKeyframe ? .orange : .gray
        }
    }
}

struct HDRDetails: View {
    let session: Session
    @State private var evidence: ColorMetadataProvenance?
    @State private var hdr = "Waiting for frame"
    @State private var rpu = false

    var body: some View {
        Section("Source color and HDR") {
            if let evidence {
                let color = evidence.effective
                Text(summary(color)).font(.callout.monospaced())
                DisclosureGroup("Color provenance") {
                    layer("Container", evidence.container)
                    layer("Bitstream", evidence.bitstream)
                    layer("Frame", evidence.perFrame)
                    Text(evidence.override == nil ? "No override" : "Session overrides applied")
                }
                LabeledContent("HDR10+", value: hdr)
                if let dv = color.dolbyVision ?? evidence.container?.dolbyVision {
                    LabeledContent("Dolby Vision", value: "P\(dv.profile) · RPU \(dv.rpu || rpu ? "yes" : "no") · EL \(dv.el ? "yes" : "no")")
                } else {
                    LabeledContent("Dolby Vision", value: rpu ? "RPU present · EL unknown" : "No signaling")
                }
                if let display = color.masteringDisplay {
                    Text("Mastering · \(display.minLuminance.formatted()) to \(display.maxLuminance.formatted()) nits")
                }
                if let light = color.contentLightLevel {
                    Text("MaxCLL \(light.maxCLL) · MaxFALL \(light.maxFALL) nits")
                }
            } else { Text(hdr) }
        }
        .task(id: ObjectIdentifier(session.player)) {
            guard let source = session.selectedSource else { return }
            let player = session.player
            evidence = nil
            let extractor = FrameExtractor(configuration: .init(source: source, av1FilmGrainPolicy: player.configuration.av1FilmGrainPolicy,
                                                                  packetIndex: player.packetIndex))
            var last: RationalTime?
            var frame: SoftwareVideoFrame?
            for await _ in player.clock.times(every: .milliseconds(600)) {
                guard let current = await player.currentFrameSnapshot() else { continue }
                if current.pts != last {
                    last = current.pts
                    frame = try? await extractor.extractBatch([.init(target: .pts(current.pts))]).first?.frame
                }
                guard !Task.isCancelled else { return }
                let tags = frame?.colorProvenance
                evidence = .init(container: tags?.container, bitstream: tags?.bitstream, perFrame: tags?.perFrame ?? current.metadata.color,
                                 override: player.colorOverride)
                hdr = frame == nil ? "Unavailable" : frame?.hdr10Plus == nil ? "Absent" : "Present"
                rpu = frame?.dolbyVision != nil
            }
        }
    }

    private func layer(_ title: String, _ value: ColorMetadata?) -> some View {
        Text("\(title) · \(value.map(summary) ?? "Unspecified")").font(.caption)
    }

    private func summary(_ color: ColorMetadata) -> String {
        [color.primaries ?? "?", color.transferFunction ?? "?", color.yCbCrMatrix ?? "?", color.range.rawValue,
         color.chromaSiting.rawValue, color.fieldOrder.rawValue].joined(separator: " · ")
    }
}
