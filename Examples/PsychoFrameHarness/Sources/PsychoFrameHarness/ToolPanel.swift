import AppKit
import PsychoFrame
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class ToolJobs {
    private var task: Task<Void, Never>?
    var running: Bool { task != nil }
    var status = ""
    var still: DecodedStillImage?

    func cancel() { task?.cancel() }

    func run(_ title: String, action: @escaping @MainActor () async throws -> String) {
        guard !running else { return }
        status = title
        task = Task {
            defer { task = nil }
            do {
                let message = try await action()
                try Task.checkCancellation()
                status = message
            } catch {
                status = Task.isCancelled ? "Cancelled" : String(describing: error)
            }
        }
    }
}

struct JobStatus: View {
    let jobs: ToolJobs

    var body: some View {
        if jobs.running {
            HStack {
                ProgressView().controlSize(.small)
                Text(jobs.status)
                Spacer()
                Button("Cancel") { jobs.cancel() }
            }
        } else if !jobs.status.isEmpty {
            Text(jobs.status).font(.callout).textSelection(.enabled)
        }
    }
}

struct ToolPanel: View {
    let session: Session
    let jobs: ToolJobs

    var body: some View {
        Section("Media") {
            if let source = session.selectedSource {
                Button("Audio QC") { audio(source) }
                Button("Scan Media Integrity") {
                    jobs.run("Scanning packets and decoding") {
                        let report = try await PsychoFrameTools.scanMediaIntegrity(.init(source: source, mode: .demuxAndDecode))
                        let count = report.issueCountBySeverity.values.reduce(0, +)
                        return "\(report.streamSummaries.count) streams · \(count) issues"
                    }
                }
                Button("Find First Difference") { difference(source) }.disabled(session.comparison.url == nil)
                Button("Export Contact Sheet…") { contactSheet(source) }.disabled(!session.hasVideo)
            } else { Text("Open media to scan or export a contact sheet.") }
        }.disabled(jobs.running).hoverHelp(.tools)
        Section("Still image") {
            Button("Open Still…") { openStill() }
            if let still = jobs.still {
                Text("\(still.input.size.width) × \(still.input.size.height) · \(still.input.color.transferFunction ?? "Unspecified")")
                Button("Export HDR PNG…") { export(still) }
            }
        }.disabled(jobs.running)
        Section { JobStatus(jobs: jobs) }
    }

    private func audio(_ source: MediaSource) {
        let request = PCMExtractionRequest(source: source, audioTrackIndex: session.player.tracks?.selectedAudio)
        jobs.run("Inspecting audio") {
            let report = try await PsychoFrameTools.inspectAudio(request)
            let peak = report.channels.map(\.truePeakDBTP).max() ?? -.infinity
            let spans = report.channels.reduce(0) { $0 + $1.silenceSpans.count }
            let clips = report.channels.reduce(0) { $0 + $1.clippingCount }
            return String(format: "EBU R128 %.2f LUFS · LRA %.2f LU · 4× peak %.2f dBTP · %d channel silence spans · %d clipped",
                          report.loudness.integratedLUFS, report.loudness.loudnessRangeLU, peak, spans, clips)
        }
    }

    private func difference(_ source: MediaSource) {
        guard let url = session.comparison.url else { return }
        let request = FrameDifferenceScanRequest(leader: source, follower: .file(url), comparisonOffset: session.comparison.offset,
                                                 leaderColorOverride: session.player.colorOverride, regionOfInterest: session.comparison.region)
        jobs.run("Comparing frames") {
            guard let first = try await PsychoFrameTools.findFirstDifference(request) else { return "No differences" }
            let time = first.leader.map { ClockLabel.format($0.normalizedTimelinePTS.milliseconds / 1000) } ?? "unmatched"
            return "\(first.kind) · \(time)"
        }
    }

    private func destination(_ name: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = name
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func contactSheet(_ source: MediaSource) {
        guard let url = destination("Contact Sheet.png") else { return }
        let request = ContactSheetRequest(source: source, selection: .evenlySpaced(count: 12), colorOverride: session.player.colorOverride)
        jobs.run("Rendering contact sheet") {
            let sheet = try await PsychoFrameTools.exportContactSheet(request, to: url)
            return "\(sheet.tiles.count) frames · \(url.lastPathComponent)"
        }
    }

    private func openStill() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        jobs.run("Decoding still") {
            let still = try await PsychoFrameTools.decodeStillImage(from: url)
            try Task.checkCancellation()
            jobs.still = still
            return "Decoded \(url.lastPathComponent)"
        }
    }

    private func export(_ still: DecodedStillImage) {
        guard let url = destination("HDR Still.png") else { return }
        let options = HDRStillExportOptions(configuration: .init(enabledCapabilities: [.hdrStillExport]))
        jobs.run("Encoding PQ PNG") {
            let image = try await PsychoFrameTools.exportStillPNG(still.input, to: url, options: options)
            return "\(image.bitDepth)-bit PQ · \(url.lastPathComponent)"
        }
    }
}
