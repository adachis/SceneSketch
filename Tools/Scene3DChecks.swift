import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import WebKit

enum Scene3DChecks {
    @MainActor
    static func runRender3D(args: [String]) async throws {
        guard args.count >= 2 else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        prepareApp()
        let sceneURL = URL(fileURLWithPath: args[0])
        let outURL = URL(fileURLWithPath: args[1])
        let sceneData = try Data(contentsOf: sceneURL)
        let size = CGSize(width: 1024, height: 576)

        let clock = ContinuousClock()
        let tCold = clock.now
        let renderer = try SceneRenderer(hostMode: .noWindow)
        let coldResult = try await renderer.render(sceneData, size: size, background: "paper")
        let coldTotalMS = milliseconds(tCold.duration(to: clock.now))

        let tWarm = clock.now
        let warmResult = try await renderer.render(sceneData, size: size, background: "paper")
        let warmMS = milliseconds(tWarm.duration(to: clock.now))

        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try warmResult.pngData.write(to: outURL, options: .atomic)
        _ = try SceneRenderer.decodePNGBase64(warmResult.pngData.base64EncodedString())
        await renderer.unloadAndTeardown()

        print(String(
            format: "PASS: render3d cold_total_ms=%.1f warm_ms=%.1f js_cold_ms=%.1f js_warm_ms=%.1f bytes=%d out=%@",
            coldTotalMS,
            warmMS,
            coldResult.renderMS,
            warmResult.renderMS,
            warmResult.pngData.count,
            outURL.path
        ))
    }

    @MainActor
    static func runCases() async throws {
        prepareApp()
        try testSceneJSONRoundTripAndUndo()
        try testOldDocumentByteCompatibility()
        try await testCatalogSchemeHandler()
        try testZipHashCheckAndExtract()
        try await testRenderPathAndHistory()
        print("PASS: scene3d-cases (JSON round trip & undo, old document byte compatibility, scheme handler & traversal refusal, zip SHA-256 rejection, 3D render path & history)")
    }

    @MainActor
    static func runScreenshots(outDir: URL) throws {
        prepareApp()
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let settingsView = ModelManagementView()
            .padding(22)
            .frame(width: 700, height: 590)
            .background(Color(nsColor: .windowBackgroundColor))
        try renderImage(settingsView, to: outDir.appendingPathComponent("settings-models.png"))

        let menuGroups: [[BoardAction]] = [
            [.library, .production, .setup],
            [.addShot, .addScene, .duplicate, .merge, .delete],
            [.previous, .next, .approve, .history],
            [.attachScene3D, .removeScene3D],
            [.render, .renderScene, .renderMissing, .stop],
        ]
        let menuView = VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(menuGroups.enumerated()), id: \.offset) { idx, group in
                if idx > 0 {
                    Divider().padding(.vertical, 4)
                }
                ForEach(group, id: \.rawValue) { action in
                    HStack(spacing: 16) {
                        Text(L(action.rawValue))
                            .foregroundStyle(action == .delete ? Color.red : Color.primary)
                        Spacer(minLength: 24)
                        Text(shortcutLabel(for: action))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                }
            }
        }
        .padding(10)
        .frame(width: 320)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
        .padding(16)
        .background(Color(nsColor: .windowBackgroundColor))

        try renderImage(menuView, to: outDir.appendingPathComponent("menu-items.png"))
        print("PASS: wrote screenshots to \(outDir.path)")
    }

    @MainActor
    private static func renderImage<V: View>(_ view: V, to url: URL) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2.0
        guard let cgImage = renderer.cgImage else {
            throw CocoaError(.coderInvalidValue)
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.coderInvalidValue)
        }
        try png.write(to: url, options: .atomic)
    }

    private static func shortcutLabel(for action: BoardAction) -> String {
        var prefix = ""
        if action.modifiers.contains(.control) { prefix += "⌃" }
        if action.modifiers.contains(.option) { prefix += "⌥" }
        if action.modifiers.contains(.shift) { prefix += "⇧" }
        if action.modifiers.contains(.command) { prefix += "⌘" }
        let key: String
        switch action.shortcut {
        case .return: key = "↩"
        case .delete: key = "⌫"
        default: key = String(action.shortcut.character).uppercased()
        }
        return prefix + key
    }

    @MainActor
    private static func testSceneJSONRoundTripAndUndo() throws {
        let sampleSceneText = """
        {
          "format": "scenesketch.scene/1",
          "unknown_root_flag": true,
          "unknown_root_number": 42.5,
          "unknown_root_nested": { "items": [1, "two", null, false] },
          "set": { "id": "set.bedroom_small", "time": "night", "custom_set_tag": "keep-me" },
          "cast": [
            {
              "id": "mildred",
              "look": { "age": 11, "sex": "female", "hair": { "style": "long_straight", "color": "brown" }, "glasses": true },
              "at": { "spot": "window_1", "side": "inside", "offset": [0, 0, 0.15] },
              "pose": "pose.lean_binoculars",
              "hold": { "both": "prop.binoculars" },
              "pinned": true,
              "custom_cast_note": "preserve"
            }
          ],
          "props": [{ "id": "prop.book_single", "at": { "spot": "desk" } }],
          "camera": { "shot": "wide", "lens_mm": 28, "custom_cam_meta": [3, 4] }
        }
        """
        let sceneValue = try JSONValue.decodeObject(from: Data(sampleSceneText.utf8))

        var doc = StoryboardDocument()
        let frameID = doc.frames[0].id
        let binding = Binding(get: { doc }, set: { doc = $0 })
        let undo = UndoManager()
        undo.groupsByEvent = false

        undo.beginUndoGrouping()
        DocumentEditing.setScene3D(sceneValue, for: frameID, in: binding, undoManager: undo)
        undo.endUndoGrouping()
        precondition(doc.frames[0].scene3D == sceneValue)

        undo.undo()
        precondition(doc.frames[0].scene3D == nil)
        undo.redo()
        precondition(doc.frames[0].scene3D == sceneValue)

        let encoded = try doc.encodedData()
        let decoded = try StoryboardDocument(data: encoded)
        precondition(decoded.frames[0].scene3D == sceneValue)

        let roundTrippedScene = try decoded.frames[0].scene3D!.encodedData(sortedKeys: true)
        let originalNormalized = try sceneValue.encodedData(sortedKeys: true)
        precondition(roundTrippedScene == originalNormalized)
        let text = String(decoding: roundTrippedScene, as: UTF8.self)
        precondition(text.contains("unknown_root_flag") && text.contains("custom_set_tag") && text.contains("custom_cast_note") && text.contains("custom_cam_meta"))

        undo.beginUndoGrouping()
        DocumentEditing.setScene3D(nil, for: frameID, in: binding, undoManager: undo)
        undo.endUndoGrouping()
        precondition(doc.frames[0].scene3D == nil)
        undo.undo()
        precondition(doc.frames[0].scene3D == sceneValue)
    }

    private static func testOldDocumentByteCompatibility() throws {
        var base = StoryboardDocument()
        base.title = "Legacy Storyboard"
        base.frames[0].description = "A traveler waits by the window."
        let v4Data = try base.encodedData()
        let v4String = String(decoding: v4Data, as: UTF8.self)
        precondition(!v4String.contains("\"scene3D\"") && !v4String.contains("\"renderedKind\"") && !v4String.contains("\"renderKind\""))

        // Re-opening and saving a v4 document without scene3D produces identical bytes.
        let reopenedV4 = try StoryboardDocument(data: v4Data)
        let resavedV4 = try reopenedV4.encodedData()
        precondition(resavedV4 == v4Data)

        // Opening an older v3 document and saving produces identical bytes apart from version (3 -> 4).
        let v3String = v4String.replacingOccurrences(of: "\"version\":4", with: "\"version\":3")
        precondition(v3String != v4String)
        let reopenedV3 = try StoryboardDocument(data: Data(v3String.utf8))
        let resavedV3 = try reopenedV3.encodedData()
        precondition(resavedV3 == v4Data)
    }

    @MainActor
    private static func testCatalogSchemeHandler() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("scenesketch-scheme-test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let catalogDir = tempRoot.appendingPathComponent("catalog", isDirectory: true)
        let setsDir = catalogDir.appendingPathComponent("sets", isDirectory: true)
        try fm.createDirectory(at: setsDir, withIntermediateDirectories: true)

        let secretURL = tempRoot.appendingPathComponent("secret.txt")
        try Data("SECRET".utf8).write(to: secretURL)

        let indexPayload = Data("{\"version\":\"v1\"}".utf8)
        let glbPayload = Data([0x67, 0x6C, 0x54, 0x46, 0x02, 0x00])
        let binPayload = Data([0x01, 0x02, 0x03, 0x04])
        let pngPayload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        try indexPayload.write(to: catalogDir.appendingPathComponent("index.json"))
        try glbPayload.write(to: setsDir.appendingPathComponent("room.glb"))
        try binPayload.write(to: setsDir.appendingPathComponent("room.bin"))
        try pngPayload.write(to: setsDir.appendingPathComponent("thumb.png"))
        try fm.createSymbolicLink(at: catalogDir.appendingPathComponent("escape_symlink"), withDestinationURL: secretURL)

        let handler = SafeFolderSchemeHandler(scheme: SceneRenderer.catalogScheme, host: SceneRenderer.catalogHost, rootURL: catalogDir)
        let webView = WKWebView(frame: .zero)

        let validCases: [(String, Data, String)] = [
            ("sscatalog://v1/index.json", indexPayload, "application/json; charset=utf-8"),
            ("sscatalog://v1/sets/room.glb", glbPayload, "model/gltf-binary"),
            ("sscatalog://v1/sets/room.bin", binPayload, "application/octet-stream"),
            ("sscatalog://v1/sets/thumb.png", pngPayload, "image/png"),
        ]
        for (urlString, expectedData, expectedMime) in validCases {
            let outcome = await runSchemeRequest(handler: handler, webView: webView, urlString: urlString)
            precondition(outcome.statusCode == 200)
            precondition(outcome.body == expectedData)
            precondition(outcome.mimeType == expectedMime)
        }

        let traversalCases = [
            "sscatalog://v1/../secret.txt",
            "sscatalog://v1/sets/../../secret.txt",
            "sscatalog://v1/%2e%2e/secret.txt",
            "sscatalog://v1/%2e%2e%2fsecret.txt",
            "sscatalog://v1/sets%2f..%2f..%2fsecret.txt",
            "sscatalog://v1/escape_symlink",
        ]
        for urlString in traversalCases {
            let outcome = await runSchemeRequest(handler: handler, webView: webView, urlString: urlString)
            precondition(outcome.statusCode == 403)
            precondition(outcome.body != Data("SECRET".utf8))
        }

        let wrongHost = await runSchemeRequest(handler: handler, webView: webView, urlString: "sscatalog://v2/index.json")
        precondition(wrongHost.statusCode == 400)

        let missing = await runSchemeRequest(handler: handler, webView: webView, urlString: "sscatalog://v1/missing.json")
        precondition(missing.statusCode == 404)
    }

    private static func testZipHashCheckAndExtract() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("scenesketch-zip-test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let sourceDir = tempRoot.appendingPathComponent("src", isDirectory: true)
        for dir in ["cast", "sets", "props", "poses"] {
            try fm.createDirectory(at: sourceDir.appendingPathComponent(dir, isDirectory: true), withIntermediateDirectories: true)
            try Data("[]".utf8).write(to: sourceDir.appendingPathComponent("\(dir)/manifest.json"))
        }
        try Data("{\"version\":\"v1\"}".utf8).write(to: sourceDir.appendingPathComponent("index.json"))

        let validZip = tempRoot.appendingPathComponent("valid.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["--norsrc", "--noextattr", "-c", "-k", sourceDir.path, validZip.path]
        try ditto.run()
        ditto.waitUntilExit()
        precondition(ditto.terminationStatus == 0)

        let expectedHash = try ModelCatalog.digest(validZip)

        var corruptData = try Data(contentsOf: validZip)
        corruptData[corruptData.count / 2] ^= 0xFF
        let corruptZip = tempRoot.appendingPathComponent("corrupt.zip")
        try corruptData.write(to: corruptZip)

        let destination = tempRoot.appendingPathComponent("Catalog/v1", isDirectory: true)
        var threwIntegrity = false
        do {
            try ModelInstaller.installVerifiedCatalogZip(at: corruptZip, expectedSHA256: expectedHash, into: destination)
        } catch ModelError.integrity {
            threwIntegrity = true
        }
        precondition(threwIntegrity)
        precondition(!fm.fileExists(atPath: destination.path))

        try ModelInstaller.installVerifiedCatalogZip(at: validZip, expectedSHA256: expectedHash, into: destination)
        precondition(CatalogPaths.isInstalled(at: destination))
    }

    @MainActor
    private static func testRenderPathAndHistory() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("scenesketch-render3d-test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let prevEnv = ProcessInfo.processInfo.environment["SCENESKETCH_CATALOG_DIR"]
        defer {
            if let prevEnv {
                setenv("SCENESKETCH_CATALOG_DIR", prevEnv, 1)
            } else {
                unsetenv("SCENESKETCH_CATALOG_DIR")
            }
        }

        // Missing catalog path => not installed (fallback condition)
        let missingCatalog = tempRoot.appendingPathComponent("missing-catalog", isDirectory: true)
        setenv("SCENESKETCH_CATALOG_DIR", missingCatalog.path, 1)
        precondition(!CatalogPaths.isInstalled())

        // Valid catalog path => RenderService uses 3D host and marks render history entry as 3D
        let validCatalog = tempRoot.appendingPathComponent("valid-catalog", isDirectory: true)
        for dir in ["cast", "sets", "props", "poses"] {
            try fm.createDirectory(at: validCatalog.appendingPathComponent(dir, isDirectory: true), withIntermediateDirectories: true)
            try Data("[]".utf8).write(to: validCatalog.appendingPathComponent("\(dir)/manifest.json"))
        }
        try Data("{\"version\":\"v1\"}".utf8).write(to: validCatalog.appendingPathComponent("index.json"))
        setenv("SCENESKETCH_CATALOG_DIR", validCatalog.path, 1)
        precondition(CatalogPaths.isInstalled())

        var frame = StoryboardFrame(title: "3D Shot", description: "")
        frame.scene3D = try JSONValue.decodeObject(from: Data("""
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.bedroom_small" },
          "cast": [{ "id": "mildred", "at": { "spot": "window_1" }, "pose": "pose.lean_binoculars" }],
          "camera": { "shot": "wide", "lens_mm": 28 }
        }
        """.utf8))

        let rendered = try await RenderService.shared.render(frame: frame) { _ in }
        precondition(rendered.renderKind == .scene3D)
        _ = try SceneRenderer.decodePNGBase64(rendered.image.base64EncodedString())

        let source = frame
        frame.storeRender(image: rendered.image, prompt: rendered.prompt, seed: rendered.seed, source: source, referenceIDs: rendered.referenceIDs, renderKind: rendered.renderKind)
        precondition(frame.currentVersion?.renderKind == .scene3D)

        frame.storeRender(image: Data([1, 2, 3]), prompt: "2D prompt", seed: 99, source: source, referenceIDs: [], renderKind: nil)
        precondition(frame.currentVersion?.renderKind == nil)
        precondition(frame.history.count == 1 && frame.history[0].renderKind == .scene3D)

        var doc = StoryboardDocument()
        frame.sceneID = doc.scenes[0].id
        doc.frames = [frame]
        let restored = try StoryboardDocument(data: doc.encodedData())
        precondition(restored.frames[0].history[0].renderKind == .scene3D)

        await RenderService.shared.teardownSceneRenderer()
    }

    @MainActor
    private static func runSchemeRequest(handler: SafeFolderSchemeHandler, webView: WKWebView, urlString: String) async -> (statusCode: Int, body: Data, mimeType: String?) {
        let task = MockURLSchemeTask(url: URL(string: urlString)!)
        await withCheckedContinuation { continuation in
            task.onComplete = { continuation.resume() }
            handler.webView(webView, start: task)
        }
        return (task.httpResponse?.statusCode ?? -1, task.receivedData, task.httpResponse?.value(forHTTPHeaderField: "Content-Type"))
    }

    @MainActor
    private static func prepareApp() {
        let app = NSApplication.shared
        if app.activationPolicy() == .prohibited {
            app.setActivationPolicy(.accessory)
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1000.0 + Double(comps.attoseconds) / 1e15
    }
}

private final class MockURLSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var httpResponse: HTTPURLResponse?
    var receivedData = Data()
    var onComplete: (() -> Void)?

    init(url: URL) {
        self.request = URLRequest(url: url)
    }

    func didReceive(_ response: URLResponse) {
        self.httpResponse = response as? HTTPURLResponse
    }

    func didReceive(_ data: Data) {
        receivedData.append(data)
    }

    func didFinish() {
        onComplete?()
    }

    func didFailWithError(_ error: Error) {
        onComplete?()
    }
}
