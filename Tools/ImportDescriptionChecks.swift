import AppKit
import SwiftUI

@MainActor
enum ImportDescriptionChecks {
    private struct CheckTimeout: Error {}

    private static func eventually(timeout: Duration = .seconds(10), _ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + timeout
        while !(await condition()) {
            guard ContinuousClock.now < end else { throw CheckTimeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func run() async throws {
        let scene = StoryScene(title: "INT. ROOM - DAY")
        let frames = (1...5).map { number in
            var frame = StoryboardFrame(title: "Shot \(number)", description: "Action \(number).", sceneID: scene.id)
            frame.sourceText = frame.description
            return frame
        }
        let draft = ScreenplayDraft(title: "Screenplay", entities: [], scenes: [scene], frames: frames, warnings: [])
        var document = draft.applying(to: StoryboardDocument())
        let binding = Binding(get: { document }, set: { document = $0 })
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let probe = Probe(heldCalls: [1, 2, 3])
        let service = RenderService { _ in try await probe.load() }
        let description = ImportDescription()
        description.enqueue(draft, document: binding, undoManager: undo, service: service)
        precondition(document.frames.map(\.description) == frames.map(\.description), "Import must commit before inference")
        try await eventually { await probe.callCount == 1 }

        document.frames[1].description = "Edited before inference."
        description.documentChanged(document)
        await service.beginRenderBatch()
        let render = Task {
            try await service.withForegroundModel {
                await probe.render()
            }
        }
        await probe.releaseShot()
        try await eventually { await probe.isRendering }
        try await eventually { description.progress?.paused == true }
        let pausedCount = await probe.callCount
        precondition(pausedCount == 1)
        try await eventually { document.frames[0].description == "Described 1." }
        undo.endUndoGrouping()
        undo.undo()
        precondition(document.frames[0].description == "Action 1." && document.frames[1].description == "Edited before inference.")
        undo.redo()
        precondition(document.frames[0].description == "Described 1.")

        await probe.releaseRender()
        try await render.value
        let interFrameCount = await probe.callCount
        precondition(interFrameCount == 1, "Description stays paused for the whole render batch")
        await service.endRenderBatch()
        try await eventually { await probe.callCount == 2 }
        document.frames[2].description = "Edited during inference."
        description.documentChanged(document)
        await probe.releaseShot()
        try await eventually { await probe.callCount == 3 }
        description.cancel()
        await probe.releaseShot()
        try await eventually { await probe.unloads == 2 }
        let actions = await probe.actions
        precondition(actions == ["Action 1.", "Action 3.", "Action 4."], "Process only eligible shots in story order")
        precondition(document.frames.map(\.description) == [
            "Described 1.", "Edited before inference.", "Edited during inference.", "Action 4.", "Action 5."
        ])
        precondition(description.progress == nil)
        let reopened = try StoryboardDocument(data: document.encodedData())
        precondition(reopened.frames.map(\.description) == document.frames.map(\.description))
        print("PASS: immediate import, render pause and unload, batch resume, skip edits, cancel, undo, and round trip")
    }

    static func capture(scriptURL: URL, output: URL, live: Bool) async throws {
        let draft = try ScreenplayImporter.read(scriptURL) { _ in }
        let (opened, imported) = draft.incorporating(into: StoryboardDocument())
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let defaults = UserDefaults.standard
        defaults.setVolatileDomain(["hasOfferedModelSetup": true], forName: UserDefaults.argumentDomain)
        for (label, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let probe = live ? nil : Probe(heldCalls: [12])
            let service = probe.map { probe in RenderService { _ in try await probe.load() } } ?? .shared
            var document = opened
            let binding = Binding(get: { document }, set: { document = $0 })
            let description = ImportDescription()
            description.enqueue(imported, document: binding, undoManager: nil, service: service)
            if let probe {
                try await eventually { await probe.callCount == 12 }
            } else {
                try await eventually(timeout: .seconds(45)) { (description.progress?.current ?? 0) >= 2 }
            }
            try await captureView(ImportReview(draft: draft) { _, _ in }, size: CGSize(width: 780, height: 650),
                                  appearance: appearance, url: output.appendingPathComponent("import-review-\(label).png"))
            try await captureView(BoardEditor(document: binding, importDescription: description),
                                  size: CGSize(width: 1240, height: 800), appearance: appearance,
                                  url: output.appendingPathComponent("board-describing-\(label).png"))
            description.cancel()
            if let probe {
                await probe.releaseShot()
                try await eventually { await probe.unloads == 1 }
            } else {
                try await eventually(timeout: .seconds(30)) { !RuntimeActivity.shared.isDescribing }
            }
        }
    }

    private static func captureView<V: View>(_ content: V, size: CGSize, appearance: NSAppearance.Name, url: URL) async throws {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let nativeAppearance = NSAppearance(named: appearance)
        NSApplication.shared.appearance = nativeAppearance
        window.appearance = nativeAppearance
        let colorScheme: ColorScheme = appearance == .darkAqua ? .dark : .light
        let view = NSHostingView(rootView: content
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, colorScheme))
        view.appearance = nativeAppearance
        window.backgroundColor = .windowBackgroundColor
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.coderInvalidValue) }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: bitmap)
        }
        guard let image = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.coderInvalidValue) }
        try image.write(to: url)
        window.contentView = nil
    }

    private actor Probe {
        let heldCalls: Set<Int>
        var actions: [String] = []
        var callCount: Int { actions.count }
        var unloads = 0
        var isLoaded = false
        var isRendering = false
        private var shotGate: CheckedContinuation<Void, Never>?
        private var renderGate: CheckedContinuation<Void, Never>?

        init(heldCalls: Set<Int>) { self.heldCalls = heldCalls }

        func load() throws -> Session {
            precondition(!isLoaded && !isRendering)
            isLoaded = true
            return Session(probe: self)
        }

        func shot(_ context: String) async -> DescribedShot {
            precondition(isLoaded && !isRendering)
            let action = context.components(separatedBy: "Current action: ").last ?? ""
            actions.append(action.trimmingCharacters(in: .whitespacesAndNewlines))
            let call = callCount
            if heldCalls.contains(call) { await withCheckedContinuation { shotGate = $0 } }
            let text = "Described \(call)."
            return DescribedShot(linkedDescription: text, plainDescription: text, inFrameTokens: [], usedFallback: false)
        }

        func unload() {
            precondition(isLoaded && shotGate == nil)
            isLoaded = false
            unloads += 1
        }

        func render() async {
            precondition(!isLoaded)
            isRendering = true
            await withCheckedContinuation { renderGate = $0 }
            isRendering = false
        }

        func releaseRender() {
            let gate = renderGate
            renderGate = nil
            gate?.resume()
        }

        func releaseShot() {
            let gate = shotGate
            shotGate = nil
            gate?.resume()
        }
    }

    private struct Session: ShotEnrichmentSession {
        let probe: Probe
        let choice = EnrichmentModelChoice.qwen3_4B(URL(fileURLWithPath: "/"))
        func enrichShot(contextPack: String, entities: [StoryEntity]) async throws -> DescribedShot {
            await probe.shot(contextPack)
        }
        func unload() async { await probe.unload() }
    }
}
