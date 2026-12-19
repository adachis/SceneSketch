import AppKit
import Foundation
import SwiftUI

@MainActor
enum ReleaseCandidateChecks {
    private struct CheckFailure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func catalog(zip: URL, output: URL) async throws {
        let fm = FileManager.default
        let root = try CatalogPaths.root()
        guard !fm.fileExists(atPath: root.path), let archive = try ModelCatalog.bundled().catalog3D else {
            throw CheckFailure("Set SCENESKETCH_CATALOG_DIR to a new test directory.")
        }
        let models = ModelManager.shared
        models.installCatalog3D(from: zip)
        try await waitFor("catalog installation") { !models.isWorking }
        guard models.catalog3DInstalled, models.message.isEmpty else { throw CheckFailure(models.message) }
        let index = try Data(contentsOf: root.appendingPathComponent("index.json"))
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        for (scheme, name) in themes {
            try await Scene3DChecks.renderHostedImage(
                ModelManagementView().padding(22).background(.background).environment(\.colorScheme, scheme),
                size: CGSize(width: 700, height: 640), to: output.appendingPathComponent("catalog-\(name).png")
            )
        }

        let corrupt = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".zip")
        var bytes = try Data(contentsOf: zip)
        bytes[0] ^= 1
        try bytes.write(to: corrupt)
        defer { try? fm.removeItem(at: corrupt) }
        do {
            try await ModelInstaller.shared.installCatalog(archive, from: corrupt, into: root) { _, _ in }
            throw CheckFailure("The altered catalog was accepted.")
        } catch ModelError.integrity {}
        guard try Data(contentsOf: root.appendingPathComponent("index.json")) == index else {
            throw CheckFailure("The invalid archive changed the installed catalog.")
        }
        print("PASS: local catalog verification, installation, and checksum rejection with the existing catalog preserved.")
    }

    static func rendererDecisions(input: URL, output: URL) async throws {
        let files = try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".scene.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let renderer = try SceneRenderer(hostMode: .noWindow)
        do {
            for file in files {
                let rendered = try await renderer.render(Data(contentsOf: file), size: CGSize(width: 1024, height: 576))
                guard let diagnostics = rendered.diagnosticsJSON else { throw CheckFailure("No renderer diagnostics.") }
                let name = file.lastPathComponent.replacingOccurrences(of: ".scene.json", with: ".json")
                try diagnostics.write(to: output.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
        } catch {
            await renderer.unloadAndTeardown()
            throw error
        }
        await renderer.unloadAndTeardown()
        print("PASS: WebKit recorded \(files.count) renderer decisions.")
    }

    static func catalogHTTP(server: URL) async throws {
        guard let original = try ModelCatalog.bundled().catalog3D else { throw CheckFailure("No catalog metadata.") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scenesketch-catalog-http-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var missing = original
        missing.url = server.appendingPathComponent("missing.zip")
        do {
            try await ModelInstaller.shared.installCatalog(missing, into: root.appendingPathComponent("catalog")) { _, _ in }
            throw CheckFailure("A missing catalog was accepted.")
        } catch ModelError.catalogUnavailable {}
        print("PASS: HTTP 404 is reported as a catalog that is not available yet.")
    }

    static func board(script: URL, output: URL) async throws {
        let app = NSApplication.shared
        if app.activationPolicy() == .prohibited { app.setActivationPolicy(.accessory) }
        UserDefaults.standard.setVolatileDomain(["hasOfferedModelSetup": true], forName: UserDefaults.argumentDomain)
        guard !SceneDrawOver.automaticEnabled else { throw CheckFailure("Automatic draw-over must default to off.") }
        let draft = try ScreenplayImporter.read(script) { _ in }
        let imported = draft.incorporating(into: StoryboardDocument())
        let ids = Set(imported.imported.frames.map(\.id))
        let service = RenderService()
        let layout = try await service.layoutScenes(in: imported.document, ids: ids)
        let board = Scene3DChecks.OpenBoard(imported.document)
        guard DocumentEditing.applyLayout(layout, from: imported.document, to: board.binding, undoManager: nil),
              ids.count > 1, board.document.frames.allSatisfy({ $0.scene3DOrigin == .automatic && $0.image == nil }),
              !RuntimeActivity.shared.isModelJobActive else {
            throw CheckFailure("The screenplay did not produce image-less automatic 3D layouts.")
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scheduler = Scene3DPreviewScheduler(renderService: service)
        let first = board.document.frames[0]
        for (scheme, name) in themes {
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            try await Scene3DChecks.renderHostedImage(
                BoardEditor(document: board.binding, renderService: service, previewScheduler: scheduler)
                    .background(.background)
                    .environment(\.appearsActive, true)
                    .environment(\.colorScheme, scheme),
                size: CGSize(width: 1350, height: 850), to: output.appendingPathComponent("board-\(name).png"),
                appearance: appearance,
                beforeCapture: {
                    try await waitFor("imported pencil panels") {
                        board.document.frames.allSatisfy { frame in
                            guard let scene = board.document.resolvedScene3D(for: frame),
                                  let key = Scene3DPreviewKey(frameID: frame.id, scene: scene) else { return false }
                            return scheduler.image(for: key) != nil
                        }
                    }
                }
            )
            try await Scene3DChecks.renderHostedImage(
                FrameEditor(document: board.binding, frameID: first.id, busy: false, status: "",
                            showHistory: .constant(false), generate: {}, drawOverAvailable: true)
                    .background(.background)
                    .environment(\.initialFrameViewMode, .scene3D)
                    .environment(\.colorScheme, scheme),
                size: CGSize(width: 1200, height: 850), to: output.appendingPathComponent("editor-\(name).png"),
                appearance: appearance,
                sceneFrameID: first.id
            )
        }
        guard board.document.frames.allSatisfy({ $0.history.isEmpty && $0.image == nil }) else {
            throw CheckFailure("Pencil previews changed the original document.")
        }
        await service.teardownSceneRenderer()
        print("PASS: screenplay import, local 3D layout, and pencil previews with no generated images or render history.")
    }

    private static let themes: [(ColorScheme, String)] = [(.light, "light"), (.dark, "dark")]

    private static func waitFor(_ reason: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CheckFailure("Timed out waiting for \(reason).") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
