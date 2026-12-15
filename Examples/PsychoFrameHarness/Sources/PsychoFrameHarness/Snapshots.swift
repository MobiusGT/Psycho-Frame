import PsychoFrame
import SwiftUI

@MainActor
enum Snapshots {
    static func write(to directory: URL) async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scene in SnapshotScene.all {
            let session = Session(mock: true, inspecting: scene.inspecting, empty: scene.empty)
            session.showInspector = scene.tab != nil
            session.tab = scene.tab ?? .picture
            session.guides = !scene.inspecting
            session.boxes = !scene.inspecting
            let disc = scene.bluRay ? try await SyntheticBDMVFixture() : nil
            defer { withExtendedLifetime(disc) {} }
            if let disc { session.previewDisc(try await DVDFolderResolver.resolve([disc.discRootURL])) }
            let size = scene.size
            let view = Workspace(session: session).environment(\.colorScheme, .dark).environment(\.snapshotRendering, true)
                .environment(\.pinnedHoverTip, scene.tip)
                .environment(\.locale, Locale(identifier: "en_US")).frame(width: size.width, height: size.height)
            let host = NSHostingView(rootView: view)
            host.appearance = NSApp.appearance
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            if scene.tip != nil {
                // The pinned tip appears once the first layout has reported its anchor.
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
            }
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw HarnessError("Unable to allocate snapshot")
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw HarnessError("PNG encoding failed")
            }
            let file = directory.appending(path: "harness-\(scene.name)-dark.png")
            try png.write(to: file, options: .atomic)
            print("\(file.lastPathComponent)  \(bitmap.pixelsWide) × \(bitmap.pixelsHigh)")
        }
    }
}

private struct SnapshotScene {
    var name: String
    var inspecting = false
    var empty = false
    var tab: InspectorTab?
    var tip: String?
    var bluRay = false
    var size = CGSize(width: 1280, height: 800)

    /// The tip scenes pin one hover tip each: inspector tips open left of the panel, top bar tips
    /// below the bar, transport tips above the bar and its time preview. 960 x 600 is the minimum.
    static let all: [SnapshotScene] = [
        .init(name: "main", tab: .picture), .init(name: "tracks", tab: .tracks),
        .init(name: "inspect", inspecting: true, tab: .telemetry), .init(name: "disc", tab: .disc, bluRay: true),
        .init(name: "disc-empty", tab: .disc), .init(name: "empty", empty: true),
        .init(name: "tip-option", tab: .picture, tip: HoverTip.decoderRaw.title),
        .init(name: "tip-inspector", inspecting: true, tab: .picture, tip: HoverTip.panX.title),
        .init(name: "tip-inspector-narrow", inspecting: true, tab: .picture, tip: HoverTip.zoom.title,
              size: CGSize(width: 960, height: 600)),
        .init(name: "tip-disc", tab: .disc, tip: HoverTip.bdmvPlaylist.title, bluRay: true),
        .init(name: "tip-bar", inspecting: true, tab: .picture, tip: HoverTip.inspector.title),
        .init(name: "tip-transport", tab: .tracks, tip: HoverTip.scrubber.title),
        .init(name: "narrow", inspecting: true, tab: .picture, size: CGSize(width: 960, height: 600)),
    ]
}

struct SampleFrame: View {
    let session: Session
    @Environment(\.displayScale) private var scale

    var body: some View {
        GeometryReader { proxy in
            let zoom = session.player.viewportTransform.zoom
            let aspect = zoom == 1 ? 16.0 / 9 : 720.0 / 480
            let width = min(proxy.size.width, proxy.size.height * aspect) * zoom
            let height = width / aspect
            let rect = CGRect(x: (proxy.size.width - width) / 2, y: (proxy.size.height - height) / 2,
                              width: width, height: height)
            ZStack {
                Landscape().frame(width: width, height: height).position(x: rect.midX, y: rect.midY)
                if zoom == 1 {
                    Text("The last light on the water.")
                        .font(.title2.bold()).foregroundStyle(.white).shadow(radius: 2)
                        .position(x: rect.midX, y: rect.minY + height * 0.885)
                }
                Guides(rect: rect, boxes: zoom == 1 ? [.init(x: 0.34, y: 0.85, width: 0.32, height: 0.07)] : [],
                       safe: session.guides, scale: scale)
            }
        }
    }
}

private struct Landscape: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let horizon = 0.62 * h
            let peach = Color(red: 1, green: 0.63, blue: 0.39)
            let night = Color(red: 0.035, green: 0.08, blue: 0.16)
            func gradient(_ colors: [Color], _ top: CGFloat, _ bottom: CGFloat) -> GraphicsContext.Shading {
                .linearGradient(.init(colors: colors), startPoint: .init(x: 0, y: top), endPoint: .init(x: 0, y: bottom))
            }
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: gradient([night, .indigo, .pink, peach], 0, horizon))
            let sun = CGPoint(x: 0.6 * w, y: 0.46 * h)
            ctx.fill(Path(ellipseIn: CGRect(x: sun.x - h * 0.11, y: sun.y - h * 0.11, width: h * 0.22, height: h * 0.22)),
                     with: gradient([.white, .yellow, peach], sun.y - h * 0.11, sun.y + h * 0.11))
            for ridge in 0..<4 {
                let r = Double(ridge)
                var path = Path()
                path.move(to: .init(x: 0, y: horizon))
                for i in 0...640 {
                    let x = Double(i) / 640
                    let roughness = sin(x * 29 + r) * 0.03 + sin(x * 85 - r) * 0.012 + cos(x * 291 + r) * 0.004
                    let y = 0.49 + r * 0.04 - abs(x - 0.6) * 0.42 + 0.075 * sin(x * 12 + r) + roughness
                    path.addLine(to: .init(x: x * w, y: min(horizon, y * h)))
                }
                path.addLine(to: .init(x: w, y: horizon))
                path.closeSubpath()
                ctx.fill(path, with: .color(night.opacity(0.32 + r * 0.21)))
            }
            ctx.fill(Path(CGRect(x: 0, y: horizon, width: w, height: h - horizon)),
                     with: gradient([.purple, .indigo, night], horizon, h))
            for i in 0..<360 {
                let t = Double(i) / 360
                let x = sun.x + w * (0.06 + t * 0.15) * sin(Double(i) * 37.9)
                let line = CGRect(x: x, y: horizon + 0.38 * h * t, width: w * 0.04 * cos(Double(i)), height: 1)
                ctx.fill(Path(line), with: .color(peach.opacity(0.65 * (1 - t))))
            }
        }
    }
}
