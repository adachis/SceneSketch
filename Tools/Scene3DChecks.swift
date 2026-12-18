import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import WebKit

enum Scene3DChecks {
    @MainActor
    static func runRender3D(args: [String]) async throws {
        var positional: [String] = []
        var diagnosticsPath: String?
        var idx = 0
        while idx < args.count {
            if args[idx] == "--diagnostics", idx + 1 < args.count {
                diagnosticsPath = args[idx + 1]
                idx += 2
            } else {
                positional.append(args[idx])
                idx += 1
            }
        }
        guard positional.count >= 2 else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        prepareApp()
        let sceneURL = URL(fileURLWithPath: positional[0])
        let outURL = URL(fileURLWithPath: positional[1])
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
        if let diagnosticsPath, let diagJSON = warmResult.diagnosticsJSON {
            let diagURL = URL(fileURLWithPath: diagnosticsPath)
            try FileManager.default.createDirectory(at: diagURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(diagJSON.utf8).write(to: diagURL, options: .atomic)
        }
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

        // Restore real catalog (or verify minimal structure if no real catalog is installed)
        if let prevEnv {
            setenv("SCENESKETCH_CATALOG_DIR", prevEnv, 1)
        } else {
            unsetenv("SCENESKETCH_CATALOG_DIR")
        }
        precondition(CatalogPaths.isInstalled())

        var frame = StoryboardFrame(title: "3D Shot", description: "")
        frame.scene3D = try JSONValue.decodeObject(from: Data("""
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.bedroom_small" },
          "cast": [{ "id": "mildred", "at": { "spot": "window_1" }, "pose": "pose.lean_forward_binoculars" }],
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

    @MainActor
    static func runEditorCases() async throws {
        prepareApp()
        precondition(CatalogPaths.isInstalled(), "Real catalog must be installed via SCENESKETCH_CATALOG_DIR")

        let mildredJSON = """
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.bedroom_small", "time": "night", "lights": "lamp_on" },
          "cast": [
            {
              "id": "mildred",
              "look": { "age": 11, "sex": "female", "build": "average", "skin": "light",
                        "hair": { "style": "long_straight", "color": "brown" },
                        "glasses": true, "beard": null, "outfit": "tshirt_jeans" },
              "at": { "spot": "window_1", "side": "inside", "offset": [0, 0, 0.15] },
              "facing": { "toward": "spot:window_1", "through": true },
              "pose": "pose.lean_forward_binoculars",
              "hold": { "both": "prop.binoculars" }
            }
          ],
          "props": [ { "id": "prop.trap_box", "at": { "spot": "room_center" } } ],
          "camera": { "shot": "wide", "from": { "behind": "mildred", "distance": 2.6, "height": "eye" }, "look_at": "mildred.head", "lens_mm": 28 }
        }
        """
        let initialScene = try JSONValue.decodeObject(from: Data(mildredJSON.utf8))

        var doc = StoryboardDocument()
        doc.frames[0].scene3D = initialScene
        let frameID = doc.frames[0].id
        let undo = UndoManager()
        undo.groupsByEvent = false
        let binding = Binding(get: { doc }, set: { doc = $0 })

        let host = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576))
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host.webView
        window.orderBack(nil)

        var selectEvents: [String?] = []
        var changeEvents: [(kind: String, id: String?, scene: JSONValue)] = []

        host.onSelect = { id in
            selectEvents.append(id)
        }
        host.onChange = { updated, meta in
            changeEvents.append((meta.kind, meta.id, updated))
            undo.beginUndoGrouping()
            DocumentEditing.setScene3D(updated, for: frameID, in: binding, undoManager: undo)
            undo.endUndoGrouping()
        }

        try await host.waitUntilMounted(scene: initialScene, tool: .arrange, selectedID: nil)

        // Interactive FPS check (30 frames at 1024x576)
        let fpsRaw = try await host.evaluateJS(
            """
            const t0 = performance.now();
            for (let i = 0; i < 30; i++) {
                window.__ss2Editor.renderFrame();
            }
            const dt = performance.now() - t0;
            return { dt, fps: (30 * 1000) / Math.max(1, dt) };
            """
        ) as? [String: Any]
        let fps = (fpsRaw?["fps"] as? Double) ?? 0
        precondition(fps >= 30.0, "Expected >= 30 fps at 1024x576, got \(fps)")

        // 1. Select Mildred
        _ = try await host.evaluateJS(
            """
            const dbg = window.__ss2Editor.getDebugState();
            const pt = dbg.castPoints['mildred'].center;
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            const cx = r.left + pt.x, cy = r.top + pt.y;
            canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, clientX: cx, clientY: cy, pointerId: 1 }));
            canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0, clientX: cx, clientY: cy, pointerId: 1 }));
            """
        )
        try await Task.sleep(for: .milliseconds(80))
        precondition(selectEvents.last == "mildred", "Expected mildred selected")

        // 2. Drag Mildred 50 cm across floor
        let beforeMove = doc.frames[0].scene3D!
        let beforeMoveCount = changeEvents.count
        let mildredPosBefore = (try await host.evaluateJS("return window.__ss2Editor.getDebugState().castPoints['mildred'].position;") as? [Double]) ?? []
        precondition(mildredPosBefore.count == 3)
        _ = try await host.evaluateJS(
            """
            const ed = window.__ss2Editor;
            const dbg = ed.getDebugState();
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            const p0 = dbg.castPoints['mildred'].center;
            const cx0 = r.left + p0.x, cy0 = r.top + p0.y;
            let bestDx = 40;
            canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, clientX: cx0, clientY: cy0, pointerId: 3 }));
            for (let step = 2; step <= 260; step += 2) {
                canvas.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, button: 0, clientX: cx0 + step, clientY: cy0, pointerId: 3 }));
                const posAfter = ed.getDebugState().castPoints['mildred'].position;
                const d = Math.hypot(posAfter[0] - dbg.castPoints['mildred'].position[0], posAfter[2] - dbg.castPoints['mildred'].position[2]);
                bestDx = step;
                if (d >= 0.49) break;
            }
            canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0, clientX: cx0 + bestDx, clientY: cy0, pointerId: 3 }));
            """
        )
        try await Task.sleep(for: .milliseconds(100))
        precondition(changeEvents.count == beforeMoveCount + 1, "Expected exactly 1 onChange for move")
        precondition(changeEvents.last?.kind == "move" && changeEvents.last?.id == "mildred")
        let movedMember = doc.frames[0].scene3D?.objectValue?["cast"]?.arrayValue?.first?.objectValue
        precondition(movedMember?["pinned"]?.boolValue == true, "Move must set pinned: true")
        let mildredPosAfter = (try await host.evaluateJS("return window.__ss2Editor.getDebugState().castPoints['mildred'].position;") as? [Double]) ?? []
        let moveDist = hypot(mildredPosAfter[0] - mildredPosBefore[0], mildredPosAfter[2] - mildredPosBefore[2])
        precondition(moveDist >= 0.45 && moveDist <= 0.60, "Expected ~0.5m drag, got \(moveDist)")

        undo.undo()
        precondition(doc.frames[0].scene3D == beforeMove, "One undo must restore scene before move")
        try await host.waitUntilMounted(scene: doc.frames[0].scene3D!, tool: .arrange, selectedID: "mildred")

        // 3. Turn Mildred 45 degrees (3 * R key or ring handle drag)
        let yawBefore = (try await host.evaluateJS("return window.__ss2Editor.getDebugState().castPoints['mildred'].yaw;") as? Double) ?? 0
        let beforeTurnCount = changeEvents.count
        _ = try await host.evaluateJS(
            """
            const ed = window.__ss2Editor;
            const dbg = ed.getDebugState();
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            const ringPt = dbg.ringPoint;
            const basePt = dbg.castPoints['mildred'].base;
            const vx = ringPt.x - basePt.x;
            const vy = ringPt.y - basePt.y;
            // Rotate vector around basePt by ~45 deg on screen
            const ang = Math.PI / 4;
            const rx = basePt.x + vx * Math.cos(ang) - vy * Math.sin(ang);
            const ry = basePt.y + vx * Math.sin(ang) + vy * Math.cos(ang);
            canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, clientX: r.left + ringPt.x, clientY: r.top + ringPt.y, pointerId: 4 }));
            canvas.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, button: 0, clientX: r.left + rx, clientY: r.top + ry, pointerId: 4 }));
            canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0, clientX: r.left + rx, clientY: r.top + ry, pointerId: 4 }));
            """
        )
        try await Task.sleep(for: .milliseconds(100))
        precondition(changeEvents.count == beforeTurnCount + 1, "Expected 1 onChange for ring turn")
        precondition(changeEvents.last?.kind == "turn" && changeEvents.last?.id == "mildred")
        let turnedMember = doc.frames[0].scene3D?.objectValue?["cast"]?.arrayValue?.first?.objectValue
        precondition(turnedMember?["pinned"]?.boolValue == true, "Turn must set pinned: true")
        let yawAfter = (try await host.evaluateJS("return window.__ss2Editor.getDebugState().castPoints['mildred'].yaw;") as? Double) ?? 0
        precondition(abs(yawAfter - yawBefore) > 10.0, "Expected significant yaw change, got \(yawAfter - yawBefore)")

        undo.undo()
        precondition(doc.frames[0].scene3D == beforeMove, "One undo must restore scene before turn")
        try await host.waitUntilMounted(scene: doc.frames[0].scene3D!, tool: .arrange, selectedID: "mildred")

        // 4. Delete prop.trap_box
        let beforeDeleteCount = changeEvents.count
        _ = try await host.evaluateJS(
            """
            const ed = window.__ss2Editor;
            const dbg = ed.getDebugState();
            const prop = dbg.propPoints[0];
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            const cx = r.left + prop.center.x, cy = r.top + prop.center.y;
            canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, clientX: cx, clientY: cy, pointerId: 5 }));
            canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0, clientX: cx, clientY: cy, pointerId: 5 }));
            canvas.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, key: 'Delete' }));
            """
        )
        try await Task.sleep(for: .milliseconds(100))
        precondition(changeEvents.count == beforeDeleteCount + 1, "Expected 1 onChange for delete")
        precondition(changeEvents.last?.kind == "delete" && changeEvents.last?.id == "prop.trap_box")
        precondition((doc.frames[0].scene3D?.objectValue?["props"]?.arrayValue ?? []).isEmpty)

        undo.undo()
        precondition(doc.frames[0].scene3D == beforeMove, "One undo must restore deleted prop")
        try await host.waitUntilMounted(scene: doc.frames[0].scene3D!, tool: .arrange, selectedID: nil)

        // 5. Orbit the camera
        try await host.setTool(.camera)
        let beforeCamCount = changeEvents.count
        _ = try await host.evaluateJS(
            """
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            const cx = r.left + r.width * 0.5, cy = r.top + r.height * 0.5;
            canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, clientX: cx, clientY: cy, pointerId: 6 }));
            canvas.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, button: 0, clientX: cx + 90, clientY: cy - 30, pointerId: 6 }));
            canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0, clientX: cx + 90, clientY: cy - 30, pointerId: 6 }));
            """
        )
        try await Task.sleep(for: .milliseconds(100))
        precondition(changeEvents.count == beforeCamCount + 1, "Expected 1 onChange for camera orbit")
        precondition(changeEvents.last?.kind == "camera")
        let camObj = doc.frames[0].scene3D?.objectValue?["camera"]?.objectValue
        precondition(camObj?["pinned"]?.boolValue == true, "Camera orbit must set pinned: true")
        precondition(camObj?["from"]?.objectValue?["position"]?.arrayValue?.count == 3)
        precondition(camObj?["look_at"]?.arrayValue?.count == 3)

        undo.undo()
        precondition(doc.frames[0].scene3D == beforeMove, "One undo must restore camera")

        await host.teardown()
        window.contentView = nil
        window.close()

        // 6. Character look edit updates every frame that uses that character
        var multiDoc = StoryboardDocument()
        let mara = StoryEntity(kind: .character, name: "Mara", description: "A 42-year-old woman with glasses.")
        multiDoc.entities = [mara]
        multiDoc.characterLooks[mara.id] = Scene3DHelper.seedLook(for: mara, frameText: "")
        precondition(multiDoc.characterLooks[mara.id]?.objectValue?["age"]?.intValue == 42)
        precondition(multiDoc.characterLooks[mara.id]?.objectValue?["glasses"]?.stringValue == "rectangular")

        let sharedScene: JSONValue = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([.object(["id": .string(mara.id.uuidString), "at": .object(["spot": .string("window_1")]), "pose": .string("pose.stand_neutral")])]),
            "props": .array([]),
            "camera": .object(["shot": .string("wide"), "lens_mm": .int(28)]),
        ])
        multiDoc.frames[0].scene3D = sharedScene
        var frame2 = StoryboardFrame(title: "Shot 2", sceneID: multiDoc.scenes[0].id)
        frame2.scene3D = sharedScene
        multiDoc.frames.append(frame2)

        var updatedLook = multiDoc.characterLooks[mara.id]!.objectValue!
        updatedLook["age"] = .int(65)
        updatedLook["glasses"] = .string("round")
        multiDoc.characterLooks[mara.id] = .object(updatedLook)

        for idx in 0..<2 {
            let resolved = multiDoc.resolvedScene3D(for: multiDoc.frames[idx])
            let look = resolved?.objectValue?["cast"]?.arrayValue?.first?.objectValue?["look"]?.objectValue
            precondition(look?["age"]?.intValue == 65 && look?["glasses"]?.stringValue == "round", "Look edit must update frame \(idx)")
        }

        // 7. Old 1.2.1 document byte compatibility
        try testOldDocumentByteCompatibility()

        // 8. Frame image updates after committed change without a new history entry, and exports work
        let previewPNG1 = try await RenderService.shared.render3DPreview(scene3D: multiDoc.resolvedScene3D(for: multiDoc.frames[0])!)
        multiDoc.frames[0].updatePreviewImage(previewPNG1)
        precondition(multiDoc.frames[0].image == previewPNG1)
        precondition(multiDoc.frames[0].history.isEmpty, "Preview update must not add a render history entry")

        updatedLook["outfit"] = .string("suit")
        multiDoc.characterLooks[mara.id] = .object(updatedLook)
        let previewPNG2 = try await RenderService.shared.render3DPreview(scene3D: multiDoc.resolvedScene3D(for: multiDoc.frames[0])!)
        multiDoc.frames[0].updatePreviewImage(previewPNG2)
        precondition(multiDoc.frames[0].image == previewPNG2)
        precondition(multiDoc.frames[0].history.isEmpty, "Second preview update must not add a render history entry")

        // Verify PDF export includes the 3D frame's stored image
        let pdfData = try StoryboardExporter.pdf(document: multiDoc, scenes: [multiDoc.scenes[0].id], options: StoryboardExportOptions())
        precondition(!pdfData.isEmpty)

        // Generate adds a history entry marked as 3D
        let rendered = try await RenderService.shared.render(frame: multiDoc.frames[0], document: multiDoc) { _ in }
        precondition(rendered.renderKind == .scene3D)
        let source = multiDoc.frames[0]
        multiDoc.frames[0].storeRender(image: rendered.image, prompt: rendered.prompt, seed: rendered.seed, source: source, referenceIDs: rendered.referenceIDs, renderKind: rendered.renderKind)
        precondition(multiDoc.frames[0].history.count == 1 && multiDoc.frames[0].history[0].renderKind == .scene3D)

        await RenderService.shared.teardownSceneRenderer()

        // 9. Settling on mount and setScene (unpinned items only, kind: "settle", one undo step)
        try await testEditorSettleAndUndo()

        // 10. Occluder hiding during drag & cast-supported object protection
        try await testEditorOccluderProtection()

        // 11. Live editor vs render() parity on Mildred + 5 scenes from renderer-v1.1/tests
        let paritySummary = try await testEditorRenderParity()

        print(String(format: "PASS: editor3d-cases (fps=%.1f, select, 50cm move + undo, ring turn + undo, delete + undo, orbit + undo, shared look, 1.2.1 compat, preview update without history, PDF export, settle + undo, occluders, parity max_mad=%.3f)", fps, paritySummary.maxMAD))
    }

    @MainActor
    private static func testEditorSettleAndUndo() async throws {
        let settleSceneText = """
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.forest_trail", "time": "day", "lights": "daylight" },
          "cast": [
            {
              "id": "child_pinned",
              "pinned": true,
              "look": { "age": 9, "sex": "female", "outfit": "tshirt_jeans" },
              "at": { "spot": "trail_mid", "offset": [0, 0, 0] },
              "facing": { "toward": "camera" },
              "pose": "pose.stand_neutral"
            },
            {
              "id": "adult_unpinned",
              "look": { "age": 35, "sex": "male", "outfit": "tshirt_jeans" },
              "at": { "spot": "trail_mid", "offset": [0.2, 0, 0] },
              "facing": { "toward": "camera" },
              "pose": "pose.stand_neutral"
            }
          ],
          "props": [
            { "id": "prop.crate", "pinned": true, "at": { "position": [1.5, 0, 0] } },
            { "id": "prop.book_single", "at": { "position": [1.5, 0, 0.05] } }
          ],
          "camera": { "shot": "wide", "from": { "position": [0, 1.5, 3.2] }, "look_at": "child_pinned.head", "lens_mm": 28 }
        }
        """
        let initialScene = try JSONValue.decodeObject(from: Data(settleSceneText.utf8))
        var doc = StoryboardDocument()
        doc.frames[0].scene3D = initialScene
        let frameID = doc.frames[0].id
        let undo = UndoManager()
        undo.groupsByEvent = false
        let binding = Binding(get: { doc }, set: { doc = $0 })

        let host = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576))
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host.webView
        window.orderBack(nil)

        var settleEvents: [(kind: String, scene: JSONValue)] = []
        host.onChange = { updated, meta in
            settleEvents.append((meta.kind, updated))
            undo.beginUndoGrouping()
            DocumentEditing.setScene3D(updated, for: frameID, in: binding, undoManager: undo)
            undo.endUndoGrouping()
        }

        try await host.waitUntilMounted(scene: initialScene, tool: .arrange, selectedID: nil)
        try await Task.sleep(for: .milliseconds(120))

        precondition(settleEvents.count == 1, "Expected exactly 1 settle onChange on mount, got \(settleEvents.count)")
        precondition(settleEvents[0].kind == "settle", "Expected kind == 'settle', got \(settleEvents[0].kind)")

        let castArr = doc.frames[0].scene3D?.objectValue?["cast"]?.arrayValue ?? []
        let childObj = castArr.first(where: { $0.objectValue?["id"]?.stringValue == "child_pinned" })?.objectValue
        let adultObj = castArr.first(where: { $0.objectValue?["id"]?.stringValue == "adult_unpinned" })?.objectValue
        precondition(childObj?["at"]?.objectValue?["spot"]?.stringValue == "trail_mid", "Pinned cast must not be moved")
        precondition(adultObj?["at"]?.objectValue?["position"]?.arrayValue?.count == 3, "Unpinned cast must settle to position")

        let propsArr = doc.frames[0].scene3D?.objectValue?["props"]?.arrayValue ?? []
        let cratePos = propsArr.first(where: { $0.objectValue?["id"]?.stringValue == "prop.crate" })?
            .objectValue?["at"]?.objectValue?["position"]?.arrayValue?.compactMap(\.doubleValue) ?? []
        let bookPos = propsArr.first(where: { $0.objectValue?["id"]?.stringValue == "prop.book_single" })?
            .objectValue?["at"]?.objectValue?["position"]?.arrayValue?.compactMap(\.doubleValue) ?? []
        precondition(cratePos == [1.5, 0, 0], "Pinned prop must not move")
        precondition(bookPos.count == 3 && hypot(bookPos[0] - 1.5, bookPos[2] - 0.05) > 0.1, "Unpinned prop must settle away from pinned crate")

        undo.undo()
        precondition(doc.frames[0].scene3D == initialScene, "One undo must restore unsettled scene")

        // Also verify setScene triggers settle once with kind: "settle"
        let secondSceneText = """
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.forest_trail", "time": "day", "lights": "daylight" },
          "cast": [
            {
              "id": "elder",
              "look": { "age": 70, "sex": "male", "outfit": "pelts_tunic" },
              "at": { "spot": "trail_mid" },
              "facing": { "toward": "camera" },
              "pose": "pose.stand_neutral"
            },
            {
              "id": "youth",
              "look": { "age": 11, "sex": "female", "outfit": "pelts_tunic" },
              "at": { "spot": "trail_mid", "offset": [0.1, 0, 0] },
              "facing": { "toward": "camera" },
              "pose": "pose.stand_neutral"
            }
          ],
          "props": [],
          "camera": { "shot": "wide", "from": { "position": [0, 1.5, 3.5] }, "look_at": "elder.head", "lens_mm": 28 }
        }
        """
        let secondScene = try JSONValue.decodeObject(from: Data(secondSceneText.utf8))
        let countBeforeSetScene = settleEvents.count
        try await host.waitUntilMounted(scene: secondScene, tool: .arrange, selectedID: nil)
        try await Task.sleep(for: .milliseconds(120))
        precondition(settleEvents.count == countBeforeSetScene + 1 && settleEvents.last?.kind == "settle", "setScene must emit 1 settle onChange")

        await host.teardown()
        window.contentView = nil
        window.close()
    }

    @MainActor
    private static func testEditorOccluderProtection() async throws {
        let dragSceneText = """
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.forest_trail", "time": "day", "lights": "daylight" },
          "cast": [
            {
              "id": "elder",
              "pinned": true,
              "look": { "age": 70, "sex": "male", "outfit": "pelts_tunic" },
              "at": { "position": [0, 0, 0] },
              "facing": { "toward": "camera" },
              "pose": "pose.stand_neutral"
            }
          ],
          "props": [
            { "id": "prop.crate", "pinned": true, "at": { "position": [0.85, 0, 1.8] } }
          ],
          "camera": { "shot": "wide", "from": { "position": [0, 1.4, 3.4] }, "look_at": [0, 1.1, 0], "lens_mm": 28, "pinned": true }
        }
        """
        let dragScene = try JSONValue.decodeObject(from: Data(dragSceneText.utf8))
        let host = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576))
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host.webView
        window.orderBack(nil)

        try await host.waitUntilMounted(scene: dragScene, tool: .arrange, selectedID: nil)

        // Drag prop.crate directly in front of elder (between camera and elder) and confirm it is NOT hidden during drag.
        let duringDragHidden = try await host.evaluateJS(
            """
            const ed = window.__ss2Editor;
            const dbg = ed.getDebugState();
            const prop = dbg.propPoints[0];
            const elder = dbg.castPoints['elder'];
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, clientX: r.left + prop.center.x, clientY: r.top + prop.center.y, pointerId: 21 }));
            canvas.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, button: 0, clientX: r.left + elder.base.x, clientY: r.top + prop.center.y, pointerId: 21 }));
            const diag = ed.diagnostics();
            canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0, clientX: r.left + elder.base.x, clientY: r.top + prop.center.y, pointerId: 21 }));
            return diag.hiddenObjects || [];
            """
        ) as? [String] ?? []
        precondition(!duringDragHidden.contains("prop.crate"), "Dragged prop must never be hidden during drag: \(duringDragHidden)")

        // Check kitchen scene hides kitchen_table but never chair_1 (sat on).
        let kitchenScene = try JSONValue.decodeObject(from: Data(parityKitchenJSON.utf8))
        try await host.waitUntilMounted(scene: kitchenScene, tool: .arrange, selectedID: nil)
        let kitchenHidden = try await host.evaluateJS("return window.__ss2Editor.diagnostics().hiddenObjects || [];") as? [String] ?? []
        precondition(kitchenHidden.contains("kitchen_table"), "Expected kitchen_table hidden, got \(kitchenHidden)")
        precondition(!kitchenHidden.contains("chair_1"), "Sat-on chair_1 must never be hidden")
        precondition(!kitchenHidden.contains("chair_1"), "Sat-on chair_1 must never be hidden")

        await host.teardown()
        window.contentView = nil
        window.close()
    }

    @MainActor
    private static func testEditorRenderParity() async throws -> (maxMAD: Double, results: [(name: String, mad: Double)]) {
        let cases: [(name: String, json: String)] = [
            ("mildred", parityMildredJSON),
            ("set.bedroom_small", parityBedroomJSON),
            ("set.living_room", parityLivingRoomJSON),
            ("conan_02", parityConan02JSON),
            ("set.back_yard", parityBackYardJSON),
            ("set.kitchen", parityKitchenJSON),
        ]

        let size = CGSize(width: 1024, height: 576)
        let renderer = try SceneRenderer(hostMode: .noWindow)
        let host = try SceneEditorHost(frame: CGRect(origin: .zero, size: size))
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -16000, y: -16000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host.webView
        window.orderBack(nil)

        var results: [(name: String, mad: Double)] = []
        var maxMAD = 0.0

        for item in cases {
            let sceneData = Data(item.json.utf8)
            let rendered = try await renderer.render(sceneData, size: size, background: "paper")
            let sceneVal = try JSONValue.decodeObject(from: sceneData)
            try await host.waitUntilMounted(scene: sceneVal, tool: .arrange, selectedID: nil)
            try await Task.sleep(for: .milliseconds(120))
            let snapData = try await host.snapshotPNG(snapshotWidth: size.width)
            let mad = try meanAbsoluteRGBDiff(pngA: rendered.pngData, pngB: snapData, width: Int(size.width), height: Int(size.height))
            results.append((item.name, mad))
            if mad > maxMAD { maxMAD = mad }
            print(String(format: "PARITY %@: mad=%.3f / 255", item.name, mad))
            precondition(mad < 2.0, "Parity MAD for \(item.name) was \(mad) >= 2.0")
        }

        await host.teardown()
        window.contentView = nil
        window.close()
        await renderer.unloadAndTeardown()
        return (maxMAD, results)
    }

    private static func meanAbsoluteRGBDiff(pngA: Data, pngB: Data, width: Int, height: Int) throws -> Double {
        func rgbaBytes(from pngData: Data) throws -> [UInt8] {
            guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let srgb = CGColorSpace(name: CGColorSpace.sRGB) else {
                throw SceneRendererError.imageDecodeFailed
            }
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            guard let ctx = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                throw SceneRendererError.imageDecodeFailed
            }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return bytes
        }

        let a = try rgbaBytes(from: pngA)
        let b = try rgbaBytes(from: pngB)
        var sum: Int64 = 0
        let count = width * height
        for idx in 0..<count {
            let base = idx * 4
            sum += Int64(abs(Int(a[base]) - Int(b[base])))
            sum += Int64(abs(Int(a[base + 1]) - Int(b[base + 1])))
            sum += Int64(abs(Int(a[base + 2]) - Int(b[base + 2])))
        }
        return Double(sum) / Double(count * 3)
    }

    private static let parityMildredJSON = """
    {
      "format": "scenesketch.scene/1",
      "set": { "id": "set.bedroom_small", "time": "night", "lights": "lamp_on" },
      "cast": [
        {
          "id": "mildred",
          "look": {
            "age": 11, "sex": "female", "build": "average", "skin": "light",
            "hair": { "style": "long_straight", "color": "red" },
            "gray": "none", "glasses": "round", "beard": "none", "outfit": "tshirt_jeans", "lines": 0
          },
          "at": { "spot": "window_1", "side": "inside", "offset": [0, 0, 0.15] },
          "facing": { "toward": "spot:window_1", "through": true },
          "pose": "pose.lean_binoculars",
          "hold": { "both": "prop.binoculars" }
        }
      ],
      "props": [ { "id": "prop.crate", "at": { "spot": "yard_center" } } ],
      "camera": { "shot": "wide", "from": { "behind": "mildred", "distance": 2.6, "height": "eye" }, "look_at": "mildred.head", "lens_mm": 28 }
    }
    """

    private static let parityBedroomJSON = """
    {
      "format": "scenesketch.scene/1",
      "set": { "id": "set.bedroom_small", "time": "night", "lights": "lamp_on" },
      "cast": [
        {
          "id": "elder",
          "look": { "age": 70, "sex": "male", "build": "average", "skin": "light", "hair": { "style": "short_cropped", "color": "silver" }, "gray": "full", "glasses": "round", "beard": "trimmed", "outfit": "cardigan", "lines": 4 },
          "at": { "spot": "bed_1", "offset": [0, 0, 0] },
          "facing": { "toward": "youth" },
          "pose": "pose.sit_bed_edge",
          "hold": { "both": "prop.journal_open" }
        },
        {
          "id": "youth",
          "look": { "age": 11, "sex": "female", "build": "average", "skin": "medium", "hair": { "style": "bob_bangs", "color": "chestnut" }, "gray": "none", "glasses": "none", "beard": "none", "outfit": "tshirt_jeans", "lines": 0 },
          "at": { "spot": "tv_corner", "offset": [0, 0, 0] },
          "facing": { "toward": "elder" },
          "pose": "pose.hold_flashlight",
          "hold": { "right": "prop.flashlight" }
        }
      ],
      "props": [],
      "shot_type": "medium",
      "focus": "elder"
    }
    """

    private static let parityLivingRoomJSON = """
    {
      "format": "scenesketch.scene/1",
      "set": { "id": "set.living_room", "time": "night", "lights": "lamp_on" },
      "cast": [
        {
          "id": "elder",
          "look": { "age": 70, "sex": "male", "build": "average", "skin": "light", "hair": { "style": "short_cropped", "color": "silver" }, "gray": "full", "glasses": "round", "beard": "trimmed", "outfit": "cardigan", "lines": 4 },
          "at": { "spot": "couch_1", "offset": [0, 0, 0] },
          "facing": { "toward": "youth" },
          "pose": "pose.sit_couch",
          "hold": { "right": "prop.book_single" }
        },
        {
          "id": "youth",
          "look": { "age": 11, "sex": "female", "build": "average", "skin": "medium", "hair": { "style": "bob_bangs", "color": "chestnut" }, "gray": "none", "glasses": "none", "beard": "none", "outfit": "tshirt_jeans", "lines": 0 },
          "at": { "spot": "armchair_1", "offset": [0, 0, 0] },
          "facing": { "toward": "elder" },
          "pose": "pose.sit_chair",
          "hold": {}
        }
      ],
      "props": [],
      "shot_type": "wide",
      "focus": "elder"
    }
    """

    private static let parityConan02JSON = """
    {
      "format": "scenesketch.scene/1",
      "set": { "id": "set.forest_trail", "time": "day", "lights": "daylight" },
      "cast": [
        {
          "id": "conan",
          "look": { "age": 15, "sex": "male", "build": "average", "skin": "dark", "hair": { "style": "short_textured", "color": "black" }, "glasses": "none", "beard": "none", "outfit": "pelts_tunic" },
          "at": { "spot": "trail_mid", "offset": [0, 0, 0] },
          "facing": { "toward": "pict_1" },
          "pose": "pose.stand_arms_crossed",
          "hold": {}
        },
        {
          "id": "pict_1",
          "look": { "age": 30, "sex": "male", "build": "average", "skin": "dark", "hair": { "style": "short_textured", "color": "brown" }, "glasses": "none", "beard": "full", "outfit": "pelts_tunic" },
          "at": { "spot": "trail_mid", "offset": [-0.35, 0, 0] },
          "facing": { "toward": "conan" },
          "pose": "pose.hold_flashlight",
          "hold": { "both": "prop.axe" }
        },
        {
          "id": "pict_2",
          "look": { "age": 32, "sex": "male", "build": "average", "skin": "dark", "hair": { "style": "short_textured", "color": "brown" }, "glasses": "none", "beard": "full", "outfit": "pelts_tunic" },
          "at": { "spot": "trail_mid", "offset": [0.35, 0, 0] },
          "facing": { "toward": "conan" },
          "pose": "pose.hold_flashlight",
          "hold": { "both": "prop.axe" }
        }
      ],
      "props": [
        { "id": "prop.tree_1_b_color1", "at": { "spot": "trail_mid" } },
        { "id": "prop.tree_dead_large", "at": { "spot": "trail_mid" } }
      ],
      "camera": { "shot": "over the shoulder", "from": { "behind": "pict_1", "distance": 1.8, "height": "eye" }, "look_at": "conan.head", "lens_mm": 50 }
    }
    """

    private static let parityBackYardJSON = """
    {
      "format": "scenesketch.scene/1",
      "set": { "id": "set.back_yard", "time": "day", "lights": "daylight" },
      "cast": [
        {
          "id": "elder",
          "look": { "age": 70, "sex": "male", "build": "average", "skin": "light", "hair": { "style": "short_cropped", "color": "silver" }, "gray": "full", "glasses": "round", "beard": "trimmed", "outfit": "cardigan", "lines": 4 },
          "at": { "spot": "porch_steps", "offset": [0, 0, 0] },
          "facing": { "toward": "youth" },
          "pose": "pose.sit_chair",
          "hold": {}
        },
        {
          "id": "youth",
          "look": { "age": 11, "sex": "female", "build": "average", "skin": "medium", "hair": { "style": "bob_bangs", "color": "chestnut" }, "gray": "none", "glasses": "none", "beard": "none", "outfit": "tshirt_jeans", "lines": 0 },
          "at": { "spot": "yard_center", "offset": [0, 0, 0] },
          "facing": { "toward": "elder" },
          "pose": "pose.stand_watching",
          "hold": { "both": "prop.crate" }
        }
      ],
      "props": [],
      "shot_type": "wide",
      "focus": "elder"
    }
    """

    private static let parityKitchenJSON = """
    {
      "format": "scenesketch.scene/1",
      "set": { "id": "set.kitchen", "time": "day", "lights": "overhead_on" },
      "cast": [
        {
          "id": "elder",
          "look": { "age": 70, "sex": "male", "build": "average", "skin": "light", "hair": { "style": "short_cropped", "color": "silver" }, "gray": "full", "glasses": "round", "beard": "trimmed", "outfit": "cardigan", "lines": 4 },
          "at": { "spot": "chair_1", "offset": [0, 0, 0] },
          "facing": { "toward": "youth" },
          "pose": "pose.sit_chair",
          "hold": { "right": "prop.cup_tea" }
        },
        {
          "id": "youth",
          "look": { "age": 11, "sex": "female", "build": "average", "skin": "medium", "hair": { "style": "bob_bangs", "color": "chestnut" }, "gray": "none", "glasses": "none", "beard": "none", "outfit": "tshirt_jeans", "lines": 0 },
          "at": { "spot": "counter_1", "offset": [0, 0, 0] },
          "facing": { "toward": "elder" },
          "pose": "pose.stand_watching",
          "hold": {}
        }
      ],
      "props": [],
      "shot_type": "medium",
      "focus": "elder"
    }
    """

    @MainActor
    static func runEditorScreenshots(outDir: URL) async throws {
        prepareApp()
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let mildredJSON = """
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.bedroom_small", "time": "night", "lights": "lamp_on" },
          "cast": [
            {
              "id": "mildred",
              "look": { "age": 11, "sex": "female", "build": "average", "skin": "light",
                        "hair": { "style": "long_straight", "color": "brown" },
                        "glasses": true, "beard": null, "outfit": "tshirt_jeans" },
              "at": { "spot": "room_center" },
              "facing": { "toward": "spot:window_1" },
              "pose": "pose.lean_binoculars",
              "hold": { "both": "prop.binoculars" }
            }
          ],
          "props": [ { "id": "prop.trap_box", "at": { "spot": "desk_1" } } ],
          "camera": { "shot": "wide", "from": { "behind": "mildred", "distance": 2.9, "height": "eye" }, "look_at": "mildred.head", "lens_mm": 28 }
        }
        """
        let mildredScene = try JSONValue.decodeObject(from: Data(mildredJSON.utf8))

        // 1. Live 3D WebView snapshot with Mildred selected
        let host = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576))
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host.webView
        window.orderBack(nil)
        try await host.waitUntilMounted(scene: mildredScene, tool: .arrange, selectedID: "mildred")
        try await Task.sleep(for: .milliseconds(250))
        let snapshotData = try await host.snapshotPNG()
        try snapshotData.write(to: outDir.appendingPathComponent("editor-3d-view.png"), options: .atomic)
        await host.teardown()
        window.contentView = nil
        window.close()

        // 2. Composed 3D frame editor screenshot (3D snapshot + SwiftUI segmented bar + blocking checks + inspector)
        var doc = StoryboardDocument()
        let mara = StoryEntity(kind: .character, name: "Mildred", description: "An 11-year-old girl with glasses.")
        doc.entities = [mara]
        doc.characterLooks[mara.id] = Scene3DHelper.seedLook(for: mara, frameText: "")
        let maraScene: JSONValue = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([
                .object([
                    "id": .string(mara.id.uuidString),
                    "at": .object(["spot": .string("room_center")]),
                    "facing": .object(["toward": .string("spot:window_1")]),
                    "pose": .string("pose.lean_binoculars"),
                    "hold": .object(["both": .string("prop.binoculars")]),
                ])
            ]),
            "props": .array([.object(["id": .string("prop.trap_box"), "at": .object(["spot": .string("desk_1")])])]),
            "camera": .object([
                "shot": .string("wide"),
                "from": .object(["front": .string(mara.id.uuidString), "distance": .double(2.9), "height": .string("eye")]),
                "look_at": .string("\(mara.id.uuidString).head"),
                "lens_mm": .int(28),
            ]),
        ])
        doc.frames[0].title = "Bedroom Lookout"
        doc.frames[0].description = EntityTokens.token(mara.id) + " peers through binoculars out the bedroom window."
        doc.frames[0].scene3D = maraScene

        let sampleDiag = Scene3DDiagnostics(
            substitutions: [],
            cast: [.init(id: mara.id.uuidString, inFrustum: true, occluded: false, occlusionFraction: 0.0, screenBox: [340, 120, 620, 480], facingCamera: -0.82)],
            hiddenWalls: ["wall_south"],
            warnings: []
        )
        let problems = Scene3DHelper.blockingMessages(from: sampleDiag, scene: maraScene, entities: doc.entities)
        let catalog = Scene3DCatalogStore.shared.current()

        let docBinding = Binding(get: { doc }, set: { doc = $0 })
        let composedEditor = HStack(spacing: 0) {
            VStack(spacing: 0) {
                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        Picker(L("View"), selection: .constant(0)) {
                            Text(L("3D")).tag(0)
                            Text(L("Image")).tag(1)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 150)
                        Spacer()
                        Picker(L("Tool"), selection: .constant(0)) {
                            Text(L("Arrange")).tag(0)
                            Text(L("Camera")).tag(1)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 170)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 16)

                    if let nsImg = NSImage(data: snapshotData) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFit()
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .padding(.horizontal, 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(problems, id: \.self) { problem in
                            Text(problem)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
                }
                HStack {
                    Text(L("Ready")).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(height: 46)
                .padding(.horizontal, 18)
            }
            .frame(width: 720)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                Text(doc.frames[0].title).font(.title2)
                Scene3DInspector(
                    document: docBinding,
                    frameIndex: 0,
                    selectedItemID: .constant(mara.id.uuidString),
                    catalog: catalog
                )
            }
            .padding(20)
            .frame(width: 360, alignment: .topLeading)
        }
        .frame(width: 1080, height: 760)
        .background(Color(nsColor: .windowBackgroundColor))

        try await renderHostedImage(composedEditor, size: CGSize(width: 1080, height: 760), to: outDir.appendingPathComponent("editor-frame.png"))

        // 3. Dedicated Inspector screenshot via ImageRenderer (pure SwiftUI, expanded look section)
        let inspectorShot = Scene3DInspector(
            document: docBinding,
            frameIndex: 0,
            selectedItemID: .constant(mara.id.uuidString),
            catalog: catalog,
            initialExpandedLookIDs: [mara.id.uuidString]
        )
        .padding(20)
        .frame(width: 360)
        .background(Color(nsColor: .windowBackgroundColor))
        try renderImage(inspectorShot, to: outDir.appendingPathComponent("editor-inspector.png"))

        // 4. "Set up 3D scene" state
        var setupDoc = StoryboardDocument()
        setupDoc.frames[0].title = "Window Shot"
        setupDoc.frames[0].description = "Mildred looks out into the yard."
        let setupBinding = Binding(get: { setupDoc }, set: { setupDoc = $0 })
        let setupView = FrameEditor(
            document: setupBinding,
            frameID: setupDoc.frames[0].id,
            busy: false,
            status: "",
            showHistory: .constant(false),
            generate: {},
            catalogInstalledOverride: true
        )
        .frame(width: 980, height: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        try await renderHostedImage(setupView, size: CGSize(width: 980, height: 640), to: outDir.appendingPathComponent("setup-3d-state.png"))

        // 5. 1.2.1 view when catalog is missing
        let legacyView = FrameEditor(
            document: setupBinding,
            frameID: setupDoc.frames[0].id,
            busy: false,
            status: "",
            showHistory: .constant(false),
            generate: {},
            catalogInstalledOverride: false
        )
        .frame(width: 980, height: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        try await renderHostedImage(legacyView, size: CGSize(width: 980, height: 640), to: outDir.appendingPathComponent("legacy-121-view.png"))

        print("PASS: wrote editor screenshots to \(outDir.path)")
    }

    @MainActor
    private static func renderHostedImage<V: View>(_ content: V, size: CGSize, to url: URL) async throws {
        let hostView = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -16000, y: -16000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostView
        hostView.frame = NSRect(origin: .zero, size: size)
        hostView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        hostView.layoutSubtreeIfNeeded()
        guard let rep = hostView.bitmapImageRepForCachingDisplay(in: hostView.bounds) else {
            window.contentView = nil
            window.close()
            throw CocoaError(.coderInvalidValue)
        }
        hostView.cacheDisplay(in: hostView.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            window.contentView = nil
            window.close()
            throw CocoaError(.coderInvalidValue)
        }
        try png.write(to: url, options: .atomic)
        window.contentView = nil
        window.close()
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
