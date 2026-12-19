import AppKit
import SwiftUI

@MainActor
enum DescriptionLayoutChecks {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static let text = "Mildred watches the neighbor's yard through binoculars from her bedroom window at night."

    static func run(mode: String, output: URL) async throws {
        let app = NSApplication.shared
        if app.activationPolicy() == .prohibited { app.setActivationPolicy(.accessory) }
        UserDefaults.standard.setVolatileDomain(
            ["hasOfferedModelSetup": true, SceneDrawOver.preferenceKey: false],
            forName: UserDefaults.argumentDomain
        )
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let service = RenderService()
        for scheme in [ColorScheme.light, .dark] {
            if (mode == "fallback" || mode == "no-catalog" || mode == "legacy") && scheme == .dark { break }
            try await run(mode: mode, scheme: scheme, output: output, service: service)
        }
        await service.teardownSceneRenderer()
    }

    private static func run(mode: String, scheme: ColorScheme, output: URL, service: RenderService) async throws {
        let theme = scheme == .light ? "light" : "dark"
        let model = ModelManager.shared.layoutModelLabel
        print("Description layout mode: \(mode), model: \(model ?? "none"), catalog: \(CatalogPaths.isInstalled())")
        var initial = StoryboardDocument()
        initial.frames[0].title = "Shot 1"
        initial.frames[0].seed = 5700
        let id = initial.frames[0].id
        let board = Scene3DChecks.OpenBoard(initial)
        let scheduler = Scene3DPreviewScheduler(renderService: service)
        let host = NSHostingView(rootView: BoardEditor(document: board.binding, renderService: service, previewScheduler: scheduler)
            .environment(\.initialFrameViewMode, .scene3D).environment(\.colorScheme, scheme)
            .environment(\.appearsActive, true).background(.background))
        let window = NSWindow(contentRect: NSRect(x: -16000, y: -16000, width: 1360, height: 950),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.orderBack(nil)
        window.makeKey()
        host.frame = NSRect(x: 0, y: 0, width: 1360, height: 950)
        defer { window.contentView = nil; window.close() }

        if mode == "legacy" {
            try await legacy(output: output, theme: theme)
            return
        }
        do {
            try await waitFor("description editor", timeout: 12) {
                host.layoutSubtreeIfNeeded()
                return descriptionEditor(in: host) != nil
            }
        } catch {
            try? screenshot(host, to: output.appendingPathComponent("\(mode)-editor-failure-\(theme).png"))
            throw error
        }
        func type(_ text: String) throws {
            guard let editor = descriptionEditor(in: host) else { throw Failure("No native description editor.") }
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
        func capture(_ state: String, includeScene: Bool = false) async throws {
            try await Task.sleep(for: .milliseconds(150))
            var canvas: (NSImage, NSRect)?
            if includeScene {
                try await waitFor("the screenshot canvas", timeout: 12) {
                    guard let editor = SceneEditorHost.activeHost(for: id) else { return false }
                    return (try? await editor.evaluateJS("return Boolean(window.__ss2Editor);")) as? Bool == true
                }
                if let editor = SceneEditorHost.activeHost(for: id), let image = NSImage(data: try await editor.snapshotPNG()) {
                    canvas = (image, editor.webView.convert(editor.webView.bounds, to: host))
                }
            }
            try screenshot(host, to: output.appendingPathComponent("\(mode)-\(state)-\(theme).png"), canvas: canvas)
        }
        try type(text)
        try await waitFor("typed description") { board.document.frames.first?.description == text }

        if mode == "no-model" {
            guard model == nil, CatalogPaths.isInstalled() else { throw Failure("Expected the catalog and no layout model.") }
            try await Task.sleep(for: .seconds(2))
            guard board.document.frames[0].scene3D == nil else { throw Failure("Unexpected scene without a layout model.") }
            try await capture("inspector")
            return
        }
        if mode == "no-catalog" {
            guard !CatalogPaths.isInstalled() else { throw Failure("Expected a missing catalog.") }
            try await waitFor("text-to-image fallback", timeout: 240) { board.document.frames[0].image != nil }
            guard board.document.frames[0].scene3D == nil, board.document.frames[0].renderedKind == nil else {
                throw Failure("The fallback did not produce a text-to-image panel.")
            }
            try await capture("panel")
            return
        }
        if mode == "fallback" && model != "Qwen3-4B-MLX-4bit" { throw Failure("Expected the Drawing layout model.") }
        if mode == "preferred" && model != "Qwen3.5-9B-4bit" { throw Failure("Expected the primary layout model.") }
        try await waitFor("layout progress") { RuntimeActivity.shared.isModelJobActive }
        try await capture("progress")
        try await waitFor("bedroom layout") { board.document.frames[0].scene3D != nil }
        let bedroom = board.document.frames[0].scene3D!
        let cast = bedroom["cast"]?.arrayValue ?? []
        try bedroom.encodedData(sortedKeys: true, prettyPrinted: true)
            .write(to: output.appendingPathComponent("\(mode)-bedroom-\(theme).json"), options: .atomic)
        guard bedroom["set"]?["id"] == .string("set.bedroom_small"),
              cast.count == 1, cast[0]["name"] == .string("Mildred"),
              cast[0]["at"]?["spot"]?.stringValue?.contains("window") == true,
              cast[0]["hold"]?.objectValue?.values.contains(.string("prop.binoculars")) == true,
              cast[0]["facing"]?["through"] == .bool(true),
              bedroom["camera"]?["from"]?["behind"] != nil else {
            throw Failure("The bedroom scene did not match the description.")
        }
        try await waitFor("pencil panel") {
            guard let frame = board.document.frames.first, let scene = board.document.resolvedScene3D(for: frame),
                  let key = Scene3DPreviewKey(frameID: id, scene: scene) else { return false }
            return scheduler.image(for: key) != nil
        }
        if let frame = board.document.frames.first,
           let scene = board.document.resolvedScene3D(for: frame),
           let key = Scene3DPreviewKey(frameID: id, scene: scene),
           let panel = scheduler.image(for: key) {
            try panel.write(to: output.appendingPathComponent("\(mode)-pencil-\(theme).png"), options: .atomic)
        }
        try await capture("bedroom", includeScene: true)
        guard mode == "preferred" else { return }
        guard let approvedPanel = board.document.frames[0].image,
              board.document.frames[0].renderedKind == .pencil else { throw Failure("The pencil panel cannot be approved.") }
        board.binding.wrappedValue.frames[0].approved = true

        let kitchen = text.replacingOccurrences(of: "bedroom", with: "kitchen")
        try type(kitchen)
        try await waitFor("kitchen re-layout") { board.document.frames[0].scene3D?["set"]?["id"] == .string("set.kitchen") }
        let edited = board.document.frames[0]
        guard edited.image == approvedPanel, board.document.isImageStale(for: edited) else {
            throw Failure("Re-layout replaced the approved panel or did not mark it out of date.")
        }
        try await waitFor("live editor") {
            guard let editor = SceneEditorHost.activeHost(for: id) else { return false }
            return (try? await editor.evaluateJS("return Boolean(window.__ss2Editor?.getDebugState().castPoints);")) as? Bool == true
        }
        guard let editor = SceneEditorHost.activeHost(for: id) else { throw Failure("No live 3D editor.") }
        _ = try await editor.evaluateJS("""
            const ed = window.__ss2Editor;
            const points = Object.values(ed.getDebugState().castPoints);
            const canvas = document.querySelector("canvas");
            const r = canvas.getBoundingClientRect();
            const { x, y } = points[0].center;
            const send = (event, dx) => canvas.dispatchEvent(new PointerEvent(event, {
              bubbles: true, button: 0, clientX: r.left + x + dx, clientY: r.top + y, pointerId: 41
            }));
            send("pointerdown", 0);
            send("pointermove", 70);
            send("pointerup", 70);
            """)
        try await waitFor("drag pin") { board.document.frames[0].scene3D?["cast"]?.arrayValue?.first?["pinned"] == .bool(true) }
        let pinned = board.document.frames[0].scene3D?["cast"]?.arrayValue?.first
        guard pinned?["at"]?["position"] != nil else { throw Failure("The drag did not set explicit placement.") }
        try await capture("pinned", includeScene: true)
        try type(kitchen.replacingOccurrences(of: "at night", with: "at dawn"))
        try await waitFor("pinned layout start") { RuntimeActivity.shared.isModelJobActive }
        try await waitFor("pinned layout finish") { !RuntimeActivity.shared.isModelJobActive }
        guard board.document.frames[0].scene3D?["cast"]?.arrayValue?.first == pinned else {
            throw Failure("Re-layout moved or changed the pinned person.")
        }
        print("PASS: description, pencil, set change, drag pin, and re-layout.")
    }

    private static func legacy(output: URL, theme: String) async throws {
        guard let fixture = ProcessInfo.processInfo.environment["SCENESKETCH_LEGACY_FIXTURE"] else { throw Failure("No legacy fixture.") }
        let file = URL(fileURLWithPath: fixture)
        let original = try Data(contentsOf: file)
        let loaded = try StoryboardDocument(data: original)
        let images = loaded.frames.map(\.image)
        let older = Scene3DChecks.OpenBoard(loaded)
        let olderHost = NSHostingView(rootView: BoardEditor(document: older.binding))
        let window = NSWindow(contentRect: NSRect(x: -16000, y: -16000, width: 1360, height: 950),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = olderHost
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await waitFor("background layout of older board") {
            older.document.openingLayouts.applying(to: older.document).frames.contains { $0.scene3D != nil }
        }
        let migrated = older.document.openingLayouts.applying(to: older.document)
        guard older.writes == 0, migrated.frames.map(\.image) == images,
              try Data(contentsOf: file) == original else { throw Failure("Opening the board changed its file or images.") }
        try screenshot(olderHost, to: output.appendingPathComponent("legacy-\(theme).png"))
        print("PASS: older board opened and laid out without changing its file or images.")
    }

    private static func descriptionEditor(in view: NSView) -> NSTextView? {
        if let editor = view as? NSTextView, editor.accessibilityLabel() == L("Shot description") ||
            String(describing: type(of: editor)) == "PillTextView" { return editor }
        return view.subviews.lazy.compactMap { descriptionEditor(in: $0) }.first
    }

    private static func screenshot(_ host: NSView, to url: URL, canvas: (NSImage, NSRect)? = nil) throws {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("No screenshot bitmap.") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let (image, bounds) = canvas, let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure("Could not encode screenshot.") }
        try data.write(to: url, options: .atomic)
    }

    private static func waitFor(_ state: String, timeout: Int64 = 60, until: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while try await !until() {
            guard ContinuousClock.now < deadline else { throw Failure("Timed out waiting for \(state).") }
            try await Task.sleep(for: .milliseconds(80))
        }
    }
}
