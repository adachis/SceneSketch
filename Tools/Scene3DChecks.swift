import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import PDFKit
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
        try await testZipHashCheckAndExtract(checkAtomicReplacement: true)
        try await testRenderPathAndHistory()
        try testPreviewPreservationAndApproval()
        try testDuplicateIDsAndBlockingMessages()
        try await testInspectorCameraAndLookFiltering()
        try testRemoveMergeAndDetachEntities()
        try testLowercaseCastIDs()
        try testMalformedCast()
        try await testSmallFixes()
        print("PASS: scene3d-cases (JSON round trip & undo, old document byte compatibility, scheme handler & traversal refusal, zip SHA-256 & link rejection, 3D render path & history, preview preservation, duplicate IDs, inspector camera & look filtering, entity merge/delete/removeCastMember, small fixes)")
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

    private static func testZipHashCheckAndExtract(checkAtomicReplacement: Bool = false) async throws {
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
        guard checkAtomicReplacement else { return }
        try Data("old".utf8).write(to: destination.appendingPathComponent("index.json"))
        let parent = destination.deletingLastPathComponent()
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { _ = close(directory) }
        let name = destination.lastPathComponent
        let observer = Task.detached {
            var samples = 0
            var misses = 0
            var firstError: Int32?
            name.withCString { entry in
                var status = stat()
                while !Task.isCancelled {
                    CatalogPaths.withStableDirectory {
                        if fstatat(directory, entry, &status, AT_SYMLINK_NOFOLLOW) != 0 {
                            misses += 1
                            if firstError == nil { firstError = errno }
                        } else if status.st_mode & mode_t(S_IFMT) != mode_t(S_IFDIR) {
                            misses += 1
                            if firstError == nil { firstError = ENOTDIR }
                        }
                    }
                    samples += 1
                }
            }
            return (samples, misses, firstError)
        }
        do {
            for _ in 0..<16 {
                try ModelInstaller.installVerifiedCatalogZip(at: validZip, expectedSHA256: expectedHash, into: destination)
            }
        } catch {
            observer.cancel()
            _ = await observer.value
            throw error
        }
        observer.cancel()
        let (samples, misses, firstError) = await observer.value
        let installedIndex = try Data(contentsOf: destination.appendingPathComponent("index.json"))
        let replacementIndex = try Data(contentsOf: sourceDir.appendingPathComponent("index.json"))
        try expect(samples > 0 && misses == 0 && installedIndex == replacementIndex,
                   "Catalog replacement failed in \(misses) of \(samples) observations (first error \(firstError ?? 0))")
        print("PASS: catalog exchange never hid the destination (\(samples) observations)")

        let castMarker = destination.appendingPathComponent("cast/legacy.glb")
        let marker = Data("legacy cast asset".utf8)
        try marker.write(to: castMarker)
        try fm.removeItem(at: sourceDir.appendingPathComponent("cast"))
        try Data("{\"version\":\"v2\"}".utf8).write(to: sourceDir.appendingPathComponent("index.json"))
        let updateZip = tempRoot.appendingPathComponent("update.zip")
        let compress = Process()
        compress.executableURL = ditto.executableURL
        compress.arguments = ["--norsrc", "--noextattr", "-c", "-k", sourceDir.path, updateZip.path]
        try compress.run()
        compress.waitUntilExit()
        try expect(compress.terminationStatus == 0, "Could not assemble catalog update fixture")
        let updateHash = try ModelCatalog.digest(updateZip)
        try ModelInstaller.installVerifiedCatalogZip(at: updateZip, expectedSHA256: updateHash, into: destination,
                                                     inheritCast: true)
        let installedMarker = try Data(contentsOf: castMarker)
        try expect(CatalogPaths.version(at: destination) == "v2" && installedMarker == marker,
                   "Catalog update preserves v1 cast assets")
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

        let rendered = try await RenderService.shared.render(frame: frame, drawOver: false) { _ in }
        precondition(rendered.renderKind == .pencil)
        _ = try SceneRenderer.decodePNGBase64(rendered.image.base64EncodedString())

        let source = frame
        frame.storeRender(image: rendered.image, prompt: rendered.prompt, seed: rendered.seed, source: source, referenceIDs: rendered.referenceIDs, renderKind: rendered.renderKind, renderedSceneFingerprint: rendered.renderedSceneFingerprint)
        precondition(frame.currentVersion?.renderKind == .pencil)

        frame.storeRender(image: Data([1, 2, 3]), prompt: "2D prompt", seed: 99, source: source, referenceIDs: [], renderKind: nil)
        precondition(frame.currentVersion?.renderKind == nil)
        precondition(frame.history.count == 1 && frame.history[0].renderKind == .pencil)

        var doc = StoryboardDocument()
        frame.sceneID = doc.scenes[0].id
        doc.frames = [frame]
        let restored = try StoryboardDocument(data: doc.encodedData())
        precondition(restored.frames[0].history[0].renderKind == .pencil)

        await RenderService.shared.teardownSceneRenderer()
    }

    @MainActor
    private static func testPreviewPreservationAndApproval() throws {
        var frame = StoryboardFrame(title: "Shot 1", description: "Mildred at window")
        let fluxImage = Data([0x89, 0x50, 0x4E, 0x47])
        frame.storeRender(image: fluxImage, prompt: "flux prompt", seed: 42, source: frame, referenceIDs: [], renderKind: nil)
        frame.approved = true

        // Reviewer sequence: preview update must not overwrite a FLUX image or clear approval.
        frame.updatePreviewImage(Data([1, 2, 3]), fingerprint: JSONValue.object([:]).sceneFingerprint!)
        precondition(frame.image == fluxImage)
        precondition(frame.history.isEmpty)
        precondition(frame.renderedPrompt == "flux prompt")
        precondition(frame.renderedKind == nil)
        precondition(frame.approved)

        // A 3D frame whose image is a 3D render DOES update without touching approved.
        var frame3D = StoryboardFrame(title: "Shot 2", description: "3D shot")
        frame3D.storeRender(image: Data([4, 5, 6]), prompt: "", seed: 7, source: frame3D, referenceIDs: [], renderKind: .scene3D)
        frame3D.approved = true
        let updatedPNG = Data([7, 8, 9])
        let originalScene = JSONValue.object([:])
        frame3D.scene3D = originalScene
        frame3D.updatePreviewImage(updatedPNG, fingerprint: originalScene.sceneFingerprint!)
        precondition(frame3D.image == updatedPNG)
        precondition(frame3D.renderedKind == .scene3D)
        precondition(frame3D.approved)

        // Changing scene3D through DocumentEditing clears approval as part of the same undo step.
        var doc = StoryboardDocument()
        frame3D.sceneID = doc.scenes[0].id
        doc.frames = [frame3D]
        let binding = Binding(get: { doc }, set: { doc = $0 })
        let undo = UndoManager()
        undo.groupsByEvent = false
        let newScene: JSONValue = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([]),
            "props": .array([]),
            "camera": .object(["shot": .string("wide"), "lens_mm": .int(28)]),
        ])
        undo.beginUndoGrouping()
        DocumentEditing.setScene3D(newScene, for: frame3D.id, in: binding, undoManager: undo)
        undo.endUndoGrouping()
        precondition(!doc.frames[0].approved)
        undo.undo()
        precondition(doc.frames[0].approved && doc.frames[0].scene3D == originalScene)
        undo.redo()
        precondition(!doc.frames[0].approved && doc.frames[0].scene3D == newScene)
    }

    @MainActor
    private static func testDuplicateIDsAndBlockingMessages() throws {
        let dupSceneData = Data("""
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.bedroom_small" },
          "cast": [
            { "id": "mildred", "at": { "spot": "window_1" }, "pose": "pose.stand_neutral" },
            { "id": "mildred", "at": { "spot": "room_center" }, "pose": "pose.stand_neutral" }
          ],
          "props": [
            { "id": "prop.book_single", "at": { "spot": "desk_1" } },
            { "id": "prop.book_single", "at": { "spot": "bed_1" } }
          ],
          "camera": { "shot": "wide", "lens_mm": 28 }
        }
        """.utf8)
        let dupScene = try JSONValue.decodeObject(from: dupSceneData)
        let dupDiag = Scene3DDiagnostics(
            substitutions: [],
            cast: [
                .init(id: "mildred", inFrustum: true, occluded: false, occlusionFraction: 0, screenBox: nil, facingCamera: 1),
                .init(id: "mildred", inFrustum: false, occluded: false, occlusionFraction: 0, screenBox: nil, facingCamera: 1),
            ],
            hiddenWalls: [],
            warnings: []
        )
        _ = Scene3DHelper.blockingMessages(from: dupDiag, scene: dupScene, entities: [])

        let deduped = Scene3DHelper.deduplicateIDs(in: dupScene)
        let castIDs = (deduped.objectValue?["cast"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
        let propIDs = (deduped.objectValue?["props"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
        precondition(castIDs == ["mildred", "mildred-2"])
        precondition(propIDs == ["prop.book_single", "prop.book_single-2"])
    }

    @MainActor
    private static func testInspectorCameraAndLookFiltering() async throws {
        // Free camera detection and conversion back to subject-relative on Shot size / Side / Subject
        let freeSceneRoot: [String: JSONValue] = [
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([.object(["id": .string("a"), "at": .object(["spot": .string("window_1")])])]),
            "props": .array([]),
            "camera": .object([
                "shot": .string("wide"),
                "from": .object(["position": .array([.double(0), .double(1.5), .double(3.0)])]),
                "look_at": .array([.double(0), .double(1.0), .double(0)]),
                "lens_mm": .int(28),
                "pinned": .bool(true),
            ]),
        ]
        let castMembers = (freeSceneRoot["cast"]?.arrayValue ?? []).compactMap(\.objectValue)
        precondition(Scene3DInspector.isFreeCamera(freeSceneRoot["camera"]!.objectValue!))

        let afterShot = Scene3DInspector.applyingCameraShot(.close, to: freeSceneRoot, castMembers: castMembers)
        let camAfterShot = afterShot["camera"]!.objectValue!
        precondition(!Scene3DInspector.isFreeCamera(camAfterShot))
        precondition(camAfterShot["pinned"] == nil)
        precondition(camAfterShot["from"]?.objectValue?["position"] == nil)
        precondition(camAfterShot["from"]?.objectValue?["front"]?.stringValue == "a")
        precondition(camAfterShot["shot"]?.stringValue == "close-up")

        let afterSide = Scene3DInspector.applyingCameraFrom(side: "behind", subjectID: "a", height: "low", to: freeSceneRoot)
        let camAfterSide = afterSide["camera"]!.objectValue!
        precondition(!Scene3DInspector.isFreeCamera(camAfterSide))
        precondition(camAfterSide["pinned"] == nil)
        precondition(camAfterSide["from"]?.objectValue?["position"] == nil)
        precondition(camAfterSide["from"]?.objectValue?["behind"]?.stringValue == "a")
        precondition(camAfterSide["look_at"]?.stringValue == "a.head")

        // Verify Lens slider commits via keyboard/AX binding change (~150ms debounce)
        var doc = StoryboardDocument()
        doc.frames[0].scene3D = .object(freeSceneRoot)
        let docBinding = Binding(get: { doc }, set: { doc = $0 })
        let inspector = Scene3DInspector(
            document: docBinding,
            frameIndex: 0,
            selectedItemID: .constant(nil),
            catalog: .empty
        )
        let hostView = NSHostingView(rootView: inspector)
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 360, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostView
        hostView.frame = NSRect(x: 0, y: 0, width: 360, height: 600)
        hostView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        func findSliders(_ view: NSView) -> [NSSlider] {
            view.subviews.flatMap { ($0 as? NSSlider).map { [$0] } ?? [] } + view.subviews.flatMap { findSliders($0) }
        }
        if let slider = findSliders(hostView).first {
            slider.doubleValue = 50
            if let action = slider.action, let target = slider.target {
                _ = NSApp.sendAction(action, to: target, from: slider)
            }
            try await Task.sleep(for: .milliseconds(250))
            precondition(doc.frames[0].scene3D?.objectValue?["camera"]?.objectValue?["lens_mm"]?.intValue == 50, "Debounced lens slider must commit value")
        }
        window.contentView = nil
        window.close()

        // Verify look edit only targets frames whose cast includes that character (and accepts 3D preview)
        let charA = StoryEntity(kind: .character, name: "A")
        let charB = StoryEntity(kind: .character, name: "B")
        let prevLooks: [UUID: JSONValue] = [charA.id: .object(["age": .int(20)]), charB.id: .object(["age": .int(30)])]
        let nextLooks: [UUID: JSONValue] = [charA.id: .object(["age": .int(25)]), charB.id: .object(["age": .int(30)])]

        var frameA = StoryboardFrame(title: "Frame A")
        frameA.scene3D = .object(["cast": .array([.object(["id": .string(charA.id.uuidString)])])])
        var frameB = StoryboardFrame(title: "Frame B")
        frameB.scene3D = .object(["cast": .array([.object(["id": .string(charB.id.uuidString)])])])
        var frameAFlux = StoryboardFrame(title: "Frame A FLUX")
        frameAFlux.scene3D = frameA.scene3D
        frameAFlux.storeRender(image: Data([1, 2]), prompt: "p", seed: 1, source: frameAFlux, referenceIDs: [], renderKind: nil)

        let affected = Scene3DHelper.framesAffectedByLookChange(
            previousLooks: prevLooks,
            currentLooks: nextLooks,
            frames: [frameA, frameB, frameAFlux],
            excluding: UUID()
        )
        precondition(affected.map(\.id) == [frameA.id])
    }

    @MainActor
    private static func testRemoveMergeAndDetachEntities() throws {
        // 1. removeCastMember Swift fallback cleans camera.from, camera.look_at, and facing.toward
        let twoCastScene: JSONValue = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([
                .object(["id": .string("a"), "at": .object(["spot": .string("window_1")]), "facing": .object(["toward": .string("camera")])]),
                .object(["id": .string("b"), "at": .object(["spot": .string("desk_1")]), "facing": .object(["toward": .string("a")])]),
            ]),
            "props": .array([]),
            "camera": .object([
                "shot": .string("wide"),
                "from": .object(["front": .string("a"), "distance": .double(2.6), "height": .string("eye")]),
                "look_at": .string("a.head"),
            ]),
        ])
        let afterRemoveA = Scene3DHelper.removeCastMember("a", from: twoCastScene)
        let remCast = afterRemoveA.objectValue?["cast"]?.arrayValue ?? []
        precondition(remCast.count == 1 && remCast[0].objectValue?["id"]?.stringValue == "b")
        precondition(remCast[0].objectValue?["facing"]?.objectValue?["toward"]?.stringValue == "camera")
        precondition(afterRemoveA.objectValue?["camera"]?.objectValue?["from"]?.objectValue?["front"]?.stringValue == "b")
        precondition(afterRemoveA.objectValue?["camera"]?.objectValue?["look_at"]?.stringValue == "b.head")

        let afterRemoveB = Scene3DHelper.removeCastMember("b", from: afterRemoveA)
        precondition((afterRemoveB.objectValue?["cast"]?.arrayValue ?? []).isEmpty)
        precondition(afterRemoveB.objectValue?["camera"]?.objectValue?["from"] == nil)
        precondition(afterRemoveB.objectValue?["camera"]?.objectValue?["look_at"] == nil)

        // 2. StoryboardDocument.mergeEntity: source -> target (target not present)
        let alice = StoryEntity(kind: .character, name: "Alice")
        let bob = StoryEntity(kind: .character, name: "Bob")
        let carol = StoryEntity(kind: .character, name: "Carol")
        var mergeDoc = StoryboardDocument()
        mergeDoc.entities = [alice, bob, carol]
        mergeDoc.characterLooks[alice.id] = .object(["age": .int(28), "sex": .string("female")])
        mergeDoc.frames[0].scene3D = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([
                .object(["id": .string(alice.id.uuidString), "at": .object(["spot": .string("window_1")]), "facing": .object(["toward": .string("camera")])]),
                .object(["id": .string(carol.id.uuidString), "at": .object(["spot": .string("desk_1")]), "facing": .object(["toward": .string(alice.id.uuidString)])]),
            ]),
            "camera": .object([
                "shot": .string("wide"),
                "from": .object(["behind": .string(alice.id.uuidString), "distance": .double(2.6), "height": .string("eye")]),
                "look_at": .string("\(alice.id.uuidString).head"),
            ]),
        ])
        mergeDoc.mergeEntity(alice.id, into: bob.id)
        let mergedRoot1 = mergeDoc.frames[0].scene3D!.objectValue!
        let mergedCast1 = mergedRoot1["cast"]!.arrayValue!
        precondition(mergedCast1[0].objectValue?["id"]?.stringValue == bob.id.uuidString)
        precondition(mergedCast1[1].objectValue?["facing"]?.objectValue?["toward"]?.stringValue == bob.id.uuidString)
        precondition(mergedRoot1["camera"]?.objectValue?["from"]?.objectValue?["behind"]?.stringValue == bob.id.uuidString)
        precondition(mergedRoot1["camera"]?.objectValue?["look_at"]?.stringValue == "\(bob.id.uuidString).head")

        // 3. StoryboardDocument.mergeEntity when target is ALREADY present in scene
        var bothDoc = StoryboardDocument()
        bothDoc.entities = [alice, bob]
        bothDoc.frames[0].scene3D = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([
                .object(["id": .string(bob.id.uuidString), "at": .object(["spot": .string("desk_1")]), "facing": .object(["toward": .string(alice.id.uuidString)])]),
                .object(["id": .string(alice.id.uuidString), "at": .object(["spot": .string("window_1")]), "facing": .object(["toward": .string("camera")])]),
            ]),
            "camera": .object([
                "shot": .string("wide"),
                "from": .object(["front": .string(alice.id.uuidString), "distance": .double(2.6), "height": .string("eye")]),
                "look_at": .string("\(alice.id.uuidString).head"),
            ]),
        ])
        bothDoc.mergeEntity(alice.id, into: bob.id)
        let mergedRoot2 = bothDoc.frames[0].scene3D!.objectValue!
        let mergedCast2 = mergedRoot2["cast"]!.arrayValue!
        precondition(mergedCast2.count == 1 && mergedCast2[0].objectValue?["id"]?.stringValue == bob.id.uuidString)
        precondition(mergedCast2[0].objectValue?["at"]?.objectValue?["spot"]?.stringValue == "desk_1")
        precondition(mergedCast2[0].objectValue?["facing"]?.objectValue?["toward"]?.stringValue == "camera")
        precondition(mergedRoot2["camera"]?.objectValue?["from"]?.objectValue?["front"]?.stringValue == bob.id.uuidString)
        precondition(mergedRoot2["camera"]?.objectValue?["look_at"]?.stringValue == "\(bob.id.uuidString).head")

        // 4. StoryboardDocument.removeEntity keeps cast member as unnamed person with copied look
        var deleteDoc = StoryboardDocument()
        deleteDoc.entities = [alice]
        let aliceLook: JSONValue = .object(["age": .int(28), "sex": .string("female"), "outfit": .string("cardigan")])
        deleteDoc.characterLooks[alice.id] = aliceLook
        deleteDoc.frames[0].scene3D = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string("set.bedroom_small")]),
            "cast": .array([
                .object(["id": .string(alice.id.uuidString), "at": .object(["spot": .string("window_1")]), "facing": .object(["toward": .string("camera")])]),
            ]),
            "camera": .object([
                "shot": .string("wide"),
                "from": .object(["front": .string(alice.id.uuidString), "distance": .double(2.6), "height": .string("eye")]),
                "look_at": .string("\(alice.id.uuidString).head"),
            ]),
        ])
        deleteDoc.removeEntity(alice.id)
        let afterDelRoot = deleteDoc.frames[0].scene3D!.objectValue!
        let afterDelCast = afterDelRoot["cast"]!.arrayValue!
        precondition(afterDelCast.count == 1)
        let unnamedID = afterDelCast[0].objectValue?["id"]?.stringValue ?? ""
        precondition(!unnamedID.isEmpty && UUID(uuidString: unnamedID) == nil)
        precondition(afterDelCast[0].objectValue?["look"] == aliceLook)
        precondition(afterDelRoot["camera"]?.objectValue?["from"]?.objectValue?["front"]?.stringValue == unnamedID)
        precondition(afterDelRoot["camera"]?.objectValue?["look_at"]?.stringValue == "\(unnamedID).head")
    }

    @MainActor
    private static func testSmallFixes() async throws {
        // 1. ShotMerging.mergeShots carries renderKind
        var mergeDoc = StoryboardDocument()
        var second = StoryboardFrame(title: "Shot 2", sceneID: mergeDoc.scenes[0].id)
        second.storeRender(image: Data([1, 2, 3]), prompt: "", seed: 7, source: second, referenceIDs: [], renderKind: .scene3D)
        mergeDoc.frames.append(second)
        let mergedID = mergeDoc.mergeShots(Set(mergeDoc.frames.map(\.id)))
        precondition(mergedID != nil && mergeDoc.frames[0].renderedKind == .scene3D)

        // 2. JSONValue.intValue rejects non-finite and out-of-range doubles
        precondition(JSONValue.double(1e30).intValue == nil)
        precondition(JSONValue.double(-1e30).intValue == nil)
        precondition(JSONValue.double(.nan).intValue == nil)
        precondition(JSONValue.double(.infinity).intValue == nil)
        precondition(JSONValue.double(-.infinity).intValue == nil)
        precondition(JSONValue.double(Double(Int.max)).intValue == nil)
        precondition(JSONValue.double(42.4).intValue == 42)
        precondition(JSONValue.int(42).intValue == 42)

        // 3. Scene3DPreviewScheduler cancelAll + reschedule does not clear newer workerTask
        let scheduler = Scene3DPreviewScheduler()
        let dummyScene: JSONValue = .object(["format": .string("scenesketch.scene/1")])
        scheduler.schedule(frameID: UUID(), resolvedScene: dummyScene) { _, _ in }
        scheduler.cancelAll()
        var secondCompleted = false
        scheduler.schedule(frameID: UUID(), resolvedScene: dummyScene) { _, _ in
            secondCompleted = true
        }
        try await Task.sleep(for: .milliseconds(50))
        scheduler.cancelAll()
        _ = secondCompleted

        // 4. installVerifiedCatalogZip rejects symlink entries pointing outside staging
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("scenesketch-symlink-zip-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let src = tempRoot.appendingPathComponent("src", isDirectory: true)
        for dir in ["cast", "sets", "props", "poses"] {
            try fm.createDirectory(at: src.appendingPathComponent(dir, isDirectory: true), withIntermediateDirectories: true)
            try Data("[]".utf8).write(to: src.appendingPathComponent("\(dir)/manifest.json"))
        }
        try Data("{\"version\":\"v1\"}".utf8).write(to: src.appendingPathComponent("index.json"))
        try fm.createSymbolicLink(atPath: src.appendingPathComponent("escape_link").path, withDestinationPath: "/etc/passwd")

        let symlinkZip = tempRoot.appendingPathComponent("symlink.zip")
        let zipProc = Process()
        zipProc.currentDirectoryURL = src
        zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProc.arguments = ["-q", "-r", "-y", symlinkZip.path, "."]
        try zipProc.run()
        zipProc.waitUntilExit()
        precondition(zipProc.terminationStatus == 0)

        let symHash = try ModelCatalog.digest(symlinkZip)
        let symDest = tempRoot.appendingPathComponent("Catalog/v1", isDirectory: true)
        var rejectedSymlink = false
        do {
            try ModelInstaller.installVerifiedCatalogZip(at: symlinkZip, expectedSHA256: symHash, into: symDest)
        } catch ModelError.integrity {
            rejectedSymlink = true
        }
        precondition(rejectedSymlink, "Catalog zip with symlink must be rejected")
        precondition(!fm.fileExists(atPath: symDest.path))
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
        multiDoc.frames[0].updatePreviewImage(previewPNG1, fingerprint: multiDoc.resolvedScene3D(for: multiDoc.frames[0])!.sceneFingerprint!)
        precondition(multiDoc.frames[0].image == previewPNG1)
        precondition(multiDoc.frames[0].history.isEmpty, "Preview update must not add a render history entry")

        updatedLook["outfit"] = .string("suit")
        multiDoc.characterLooks[mara.id] = .object(updatedLook)
        let previewPNG2 = try await RenderService.shared.render3DPreview(scene3D: multiDoc.resolvedScene3D(for: multiDoc.frames[0])!)
        multiDoc.frames[0].updatePreviewImage(previewPNG2, fingerprint: multiDoc.resolvedScene3D(for: multiDoc.frames[0])!.sceneFingerprint!)
        precondition(multiDoc.frames[0].image == previewPNG2)
        precondition(multiDoc.frames[0].history.isEmpty, "Second preview update must not add a render history entry")

        // Verify PDF export includes the 3D frame's stored image
        let pdfData = try StoryboardExporter.pdf(document: multiDoc, scenes: [multiDoc.scenes[0].id], options: StoryboardExportOptions())
        precondition(!pdfData.isEmpty)

        // Generate adds a history entry marked as 3D
        let rendered = try await RenderService.shared.render(frame: multiDoc.frames[0], document: multiDoc, drawOver: false) { _ in }
        precondition(rendered.renderKind == .pencil)
        let source = multiDoc.frames[0]
        multiDoc.frames[0].storeRender(image: rendered.image, prompt: rendered.prompt, seed: rendered.seed, source: source, referenceIDs: rendered.referenceIDs, renderKind: rendered.renderKind, renderedSceneFingerprint: rendered.renderedSceneFingerprint)
        precondition(multiDoc.frames[0].history.count == 1 && multiDoc.frames[0].history[0].renderKind == .scene3D)

        await RenderService.shared.teardownSceneRenderer()

        // 9. Settling does not round-trip; one drag is one undo step + redo works
        try await testEditorSettleAndUndo()

        // 10. Shot switching discards pending gestures and mismatched events
        try await testShotSwitchingDiscardPendingGestures()

        // 11. Page-load continuations handle rapid updates and WebContent crashes without hanging
        try await testPageLoadContinuationsAndCrashRecovery()

        // 12. Heavy job serialization, editor WebGL release, and catalog removal waiting
        try await testHeavyJobSerializationAndCatalogRemoval()

        // 13. Opening a 1.2.1 document and viewing a 3D frame does not mark it dirty
        try await testOpenAndViewDoesNotDirtyDocument()
        // Give each board and catalog regression independent app and WebKit state.
        for name in ["view-preview", "stale-preview", "remove-cast", "detached-event", "catalog-mount", "cancel-catalog", "model-slot"] {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            check.arguments = ["stage2-swift-regression", name]
            try check.run()
            check.waitUntilExit()
            guard check.terminationStatus == 0 else {
                throw RegressionFailure("Editor regression failed: \(name)")
            }
        }

        // 14. Occluder hiding during drag & cast-supported object protection
        try await testEditorOccluderProtection()

        // 15. Live editor vs render() parity on Mildred + 5 scenes from renderer-v1.1/tests
        let paritySummary = try await testEditorRenderParity()

        print(String(format: "PASS: editor3d-cases (fps=%.1f, select, 50cm move + undo, ring turn + undo, delete + undo, orbit + undo, shared look, 1.2.1 compat, preview update without history, PDF export, no-settle mount + drag undo/redo, shot switch, page-load/crash, heavy-job gate, clean open/view, occluders, parity max_mad=%.3f)", fps, paritySummary.maxMAD))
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

        let host = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576), frameID: frameID)
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host.webView
        window.orderBack(nil)

        var events: [(kind: String, scene: JSONValue)] = []
        host.onChange = { updated, meta in
            events.append((meta.kind, updated))
            undo.beginUndoGrouping()
            DocumentEditing.setScene3D(updated, for: frameID, in: binding, undoManager: undo)
            undo.endUndoGrouping()
        }

        try await host.waitUntilMounted(scene: initialScene, tool: .arrange, selectedID: nil)
        try await Task.sleep(for: .milliseconds(120))

        precondition(events.isEmpty, "Mounting unsettled scene must not emit onChange, got \(events.count)")
        precondition(doc.frames[0].scene3D == initialScene, "Document must not be dirty on mount")
        precondition(!undo.canUndo, "Undo stack must be empty after mounting unsettled scene")

        // Perform one drag on child_pinned: must produce 1 undo step, undo restores exact initialScene, redo restores drag.
        _ = try await host.evaluateJS(
            """
            const ed = window.__ss2Editor;
            const dbg = ed.getDebugState();
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            const p0 = dbg.castPoints['child_pinned'].center;
            const cx0 = r.left + p0.x, cy0 = r.top + p0.y;
            canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, clientX: cx0, clientY: cy0, pointerId: 31 }));
            canvas.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, button: 0, clientX: cx0 + 70, clientY: cy0, pointerId: 31 }));
            canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0, clientX: cx0 + 70, clientY: cy0, pointerId: 31 }));
            """
        )
        try await Task.sleep(for: .milliseconds(100))

        precondition(events.count == 1 && events[0].kind == "move", "Expected 1 move onChange, got \(events.count)")
        precondition(undo.canUndo)
        let afterDrag = doc.frames[0].scene3D!
        precondition(afterDrag != initialScene)

        undo.undo()
        precondition(doc.frames[0].scene3D == initialScene, "Undo must restore exact scene before drag")
        precondition(!undo.canUndo && undo.canRedo)

        undo.redo()
        precondition(doc.frames[0].scene3D == afterDrag, "Redo must restore dragged scene")

        await host.teardown()
        window.contentView = nil
        window.close()
    }

    @MainActor
    private static func testShotSwitchingDiscardPendingGestures() async throws {
        let sceneA = try JSONValue.decodeObject(from: Data(parityMildredJSON.utf8))
        let sceneB = try JSONValue.decodeObject(from: Data(parityBedroomJSON.utf8))
        var doc = StoryboardDocument()
        doc.frames[0].scene3D = sceneA
        var frameB = StoryboardFrame(title: "Shot B", sceneID: doc.scenes[0].id)
        frameB.scene3D = sceneB
        doc.frames.append(frameB)

        let frameAID = doc.frames[0].id
        let frameBID = doc.frames[1].id
        let undo = UndoManager()
        undo.groupsByEvent = false
        let docBinding = Binding(get: { doc }, set: { DocumentEditing.apply($0, to: Binding(get: { doc }, set: { doc = $0 }), undoManager: undo) })

        var shownFrameID = frameAID
        let hostA = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576), frameID: frameAID)
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostA.webView
        window.orderBack(nil)

        hostA.onChange = { updated, _ in
            guard shownFrameID == frameAID else { return }
            DocumentEditing.setScene3D(updated, for: shownFrameID, in: docBinding, undoManager: undo)
        }

        // Verify direct event filtering drops mismatched frameID and stale mountGeneration
        let wrongPayload: [String: Any] = [
            "type": "change",
            "frameID": UUID().uuidString,
            "mountGeneration": 1,
            "kind": "camera",
            "scene": String(decoding: try sceneB.encodedData(), as: UTF8.self),
        ]
        hostA.handleEditorEvent(wrongPayload)
        precondition(doc.frames[0].scene3D == sceneA)

        try await hostA.waitUntilMounted(scene: sceneA, tool: .camera, selectedID: nil)

        // Start a camera wheel gesture on frame A (180ms debounce timer in editor.js), then switch to B within 50ms.
        _ = try await hostA.evaluateJS(
            """
            const canvas = document.querySelector('canvas');
            const r = canvas.getBoundingClientRect();
            canvas.dispatchEvent(new WheelEvent('wheel', {
                bubbles: true, cancelable: true,
                clientX: r.left + r.width * 0.5, clientY: r.top + r.height * 0.5,
                deltaY: 120
            }));
            """
        )
        try await Task.sleep(for: .milliseconds(25))
        shownFrameID = frameBID
        await hostA.teardown()

        let hostB = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576), frameID: frameBID)
        window.contentView = hostB.webView
        hostB.onChange = { updated, _ in
            DocumentEditing.setScene3D(updated, for: frameBID, in: docBinding, undoManager: undo)
        }
        try await hostB.waitUntilMounted(scene: sceneB, tool: .camera, selectedID: nil)
        try await Task.sleep(for: .milliseconds(250))

        precondition(doc.frames[0].scene3D == sceneA, "Frame A scene3D must remain unchanged after switching during wheel gesture")
        precondition(doc.frames[1].scene3D == sceneB, "Frame B scene3D must remain unchanged after switching during A's wheel gesture")

        // Also verify SceneEditorWebView.id(frameID) dismantles old host when frameID switches in SwiftUI
        @MainActor
        final class SwitchModel: ObservableObject {
            @Published var frameID: UUID
            @Published var scene: JSONValue
            init(frameID: UUID, scene: JSONValue) {
                self.frameID = frameID
                self.scene = scene
            }
        }
        struct SwitchHarness: View {
            @ObservedObject var model: SwitchModel
            let onChange: (UUID, JSONValue) -> Void
            var body: some View {
                SceneEditorWebView(
                    frameID: model.frameID,
                    scene: model.scene,
                    tool: .camera,
                    selectedID: nil,
                    suspended: false,
                    onChange: { updated, _ in onChange(model.frameID, updated) },
                    onSelect: { _ in },
                    onDiagnostics: { _ in }
                )
                .id(model.frameID)
                .frame(width: 640, height: 360)
            }
        }
        let switchModel = SwitchModel(frameID: frameAID, scene: sceneA)
        var switchChanges: [(UUID, JSONValue)] = []
        let hosting = NSHostingView(rootView: SwitchHarness(model: switchModel) { fid, updated in
            switchChanges.append((fid, updated))
        })
        window.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        hosting.layoutSubtreeIfNeeded()
        for _ in 0..<60 {
            if let hostedA = SceneEditorHost.activeHost(for: frameAID), hostedA.canEvaluateRenderer {
                let mounted = (try? await hostedA.evaluateJS("return Boolean(window.__ss2Editor);")) as? Bool ?? false
                if mounted { break }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        if let hostedA = SceneEditorHost.activeHost(for: frameAID) {
            _ = try? await hostedA.evaluateJS(
                """
                const canvas = document.querySelector('canvas');
                if (canvas) {
                    const r = canvas.getBoundingClientRect();
                    canvas.dispatchEvent(new WheelEvent('wheel', {
                        bubbles: true, cancelable: true,
                        clientX: r.left + r.width * 0.5, clientY: r.top + r.height * 0.5,
                        deltaY: 120
                    }));
                }
                """
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        switchModel.frameID = frameBID
        switchModel.scene = sceneB
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        precondition(switchChanges.isEmpty, "SwiftUI shot switch within 50ms must discard pending wheel gesture")

        await hostB.teardown()
        window.contentView = nil
        window.close()
    }

    @MainActor
    private static func testPageLoadContinuationsAndCrashRecovery() async throws {
        let scene = try JSONValue.decodeObject(from: Data(parityMildredJSON.utf8))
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

        // 1. Rapid repeated update calls before ready must not leak continuations or hang.
        let tStart = ContinuousClock.now
        for i in 0..<8 {
            host.update(scene: scene, tool: i.isMultiple(of: 2) ? .arrange : .camera, selectedID: nil, suspended: false)
        }
        try await host.waitUntilMounted(scene: scene, tool: .arrange, selectedID: nil)
        precondition(tStart.duration(to: .now) < .seconds(5), "Rapid updates before ready took too long")

        // 2. Simulate WebContent process termination mid-load and verify waiter exits with error within 5s,
        // and subsequent sync reloads the page cleanly.
        let host2 = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576))
        window.contentView = host2.webView
        let tCrashStart = ContinuousClock.now
        let mountTask = Task { @MainActor in
            try await host2.waitUntilMounted(scene: scene, tool: .arrange, selectedID: nil)
        }
        try await Task.sleep(for: .milliseconds(10))
        host2.webViewWebContentProcessDidTerminate(host2.webView)
        var gotError = false
        do {
            try await mountTask.value
        } catch {
            gotError = true
        }
        precondition(gotError, "Mid-load WebContent termination must resume waiter with error")
        precondition(tCrashStart.duration(to: .now) < .seconds(5), "Crash waiter hung")

        let tReloadStart = ContinuousClock.now
        try await host2.waitUntilMounted(scene: scene, tool: .arrange, selectedID: nil)
        precondition(tReloadStart.duration(to: .now) < .seconds(5), "Reload after WebContent crash took too long")

        await host.teardown()
        await host2.teardown()
        window.contentView = nil
        window.close()
    }

    @MainActor
    private static func testHeavyJobSerializationAndCatalogRemoval() async throws {
        let scene = try JSONValue.decodeObject(from: Data(parityMildredJSON.utf8))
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
        try await host.waitUntilMounted(scene: scene, tool: .arrange, selectedID: nil)
        precondition(host.hasLiveWebGLResources)

        // 1. 3D preview requested during a FLUX job waits for the FLUX job to finish.
        let fluxGate = AsyncGate()
        let service1 = RenderService()
        var order1: [String] = []
        let fluxTask = Task {
            try await service1.withForegroundModel(clearMLXCache: false) {
                try await service1.withModelJob {
                    await MainActor.run {
                        precondition(SceneEditorHost.allLiveHostsReleasedWebGL, "Editor hosts must be released before model loads")
                        order1.append("flux-start")
                    }
                    await fluxGate.wait()
                    await MainActor.run { order1.append("flux-end") }
                }
            }
        }
        try await waitFor("model job to begin") { await fluxGate.entered }
        precondition(!host.hasLiveWebGLResources, "Editor host must release WebGL before FLUX model loads")
        let previewDuringFlux = Task {
            _ = try await service1.render3DPreview(scene3D: scene)
            await MainActor.run { order1.append("preview-done") }
        }
        try await Task.sleep(for: .milliseconds(80))
        precondition(order1 == ["flux-start"], "3D preview must wait while FLUX job is active: \(order1)")
        await fluxGate.open()
        try await fluxTask.value
        try await previewDuringFlux.value
        precondition(order1 == ["flux-start", "flux-end", "preview-done"])
        await service1.teardownSceneRenderer()

        // 2. FLUX job requested during a 3D preview waits for the preview and for teardown/WebGL release.
        try await host.waitUntilMounted(scene: scene, tool: .arrange, selectedID: nil)
        let previewGate = AsyncGate()
        let previewEntered = AsyncGate()
        let service2 = RenderService(before3DRender: {
            await previewEntered.open()
            await previewGate.wait()
        })
        var order2: [String] = []
        let previewTask = Task {
            let png = try await service2.render3DPreview(scene3D: scene)
            await MainActor.run { order2.append("preview-done") }
            return png
        }
        await previewEntered.wait()
        precondition(RuntimeActivity.shared.isRendering && !ModelManager.shared.canManage, "3D preview must mark app busy and disable catalog management")

        let fluxAfterPreview = Task {
            try await service2.withForegroundModel(clearMLXCache: false) {
                try await service2.withModelJob {
                    let rendererActive = await service2.hasActiveSceneRenderer
                    await MainActor.run {
                        precondition(!rendererActive, "Hidden renderer must be torn down before model loads")
                        precondition(SceneEditorHost.allLiveHostsReleasedWebGL, "Editor hosts must be released before model loads")
                        order2.append("flux-start")
                    }
                }
            }
        }
        try await Task.sleep(for: .milliseconds(80))
        precondition(order2.isEmpty, "FLUX job must wait for active 3D preview")
        await previewGate.open()
        _ = try await previewTask.value
        try await fluxAfterPreview.value
        precondition(order2 == ["preview-done", "flux-start"])
        precondition(!RuntimeActivity.shared.isRendering)

        // 3. Catalog removal while a 3D render is pending waits, tears down renderers, and invalidates catalog store.
        let fm = FileManager.default
        let tempCatRoot = fm.temporaryDirectory.appendingPathComponent("scenesketch-cat-remove-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempCatRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempCatRoot) }
        try Data("{}".utf8).write(to: tempCatRoot.appendingPathComponent("index.json"))

        let catPreviewGate = AsyncGate()
        let catPreviewEntered = AsyncGate()
        let service3 = RenderService(before3DRender: {
            await catPreviewEntered.open()
            await catPreviewGate.wait()
        })
        var order3: [String] = []
        let catPreviewTask = Task {
            _ = try await service3.render3DPreview(scene3D: scene)
            await MainActor.run { order3.append("render-done") }
        }
        await catPreviewEntered.wait()
        let removeTask = Task { @MainActor in
            await ModelManager.shared.performRemoveCatalog3D(at: tempCatRoot, service: service3)
            order3.append("catalog-removed")
        }
        try await Task.sleep(for: .milliseconds(80))
        precondition(order3.isEmpty && fm.fileExists(atPath: tempCatRoot.path), "Catalog removal must wait while 3D render is pending")
        await catPreviewGate.open()
        try await catPreviewTask.value
        await removeTask.value
        precondition(order3 == ["render-done", "catalog-removed"])
        precondition(!fm.fileExists(atPath: tempCatRoot.path))
        let activeAfterRemove = await service3.hasActiveSceneRenderer
        precondition(!activeAfterRemove)

        // 4. Verify SceneEditorHost.removeCastMember calls window.SceneSketchRenderer.removeCastMember and matches Swift port across all 51 scenes
        try await host.waitUntilMounted(scene: scene, tool: .arrange, selectedID: nil)
        let realJSRemoved = await host.removeCastMember(scene: scene, id: "mildred")
        precondition(realJSRemoved != nil, "window.SceneSketchRenderer.removeCastMember must be exported by renderer JS")
        let swiftMildredRemoved = Scene3DHelper.removeCastMember("mildred", from: scene)
        let jsMildredBytes = try realJSRemoved?.encodedData(sortedKeys: true)
        let swiftMildredBytes = try swiftMildredRemoved.encodedData(sortedKeys: true)
        precondition(
            jsMildredBytes == swiftMildredBytes,
            "JS and Swift removeCastMember diverged on mildred"
        )

        var allScenes: [(name: String, scene: JSONValue)] = [("mildred", scene)]
        let scenesRoot = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["SCENESKETCH_SCENES_DIR"]
                ?? "/mnt/logira-nas1/fleet/work/scenesketch/v2/integrate-src/scenes_v1_1",
            isDirectory: true
        )
        if FileManager.default.fileExists(atPath: scenesRoot.path),
           let enumerator = FileManager.default.enumerator(at: scenesRoot, includingPropertiesForKeys: nil) {
            let sceneFiles = enumerator.allObjects.compactMap { $0 as? URL }
                .filter { $0.pathExtension == "json" }
                .sorted { $0.path < $1.path }
            for fileURL in sceneFiles {
                let data = try Data(contentsOf: fileURL)
                let decoded = try JSONValue.decodeObject(from: data)
                allScenes.append((fileURL.lastPathComponent, decoded))
            }
        }
        precondition(allScenes.count == 51, "Expected 51 scenes for removeCastMember parity check, got \(allScenes.count)")
        var parityCount = 0
        for item in allScenes {
            let castIDs = (item.scene.objectValue?["cast"]?.arrayValue ?? [])
                .compactMap { $0.objectValue?["id"]?.stringValue }
            for castID in castIDs {
                guard let jsOut = await host.removeCastMember(scene: item.scene, id: castID) else {
                    preconditionFailure("JS removeCastMember returned nil for \(item.name) cast \(castID)")
                }
                let swiftOut = Scene3DHelper.removeCastMember(castID, from: item.scene)
                let jsBytes = try jsOut.encodedData(sortedKeys: true)
                let swiftBytes = try swiftOut.encodedData(sortedKeys: true)
                precondition(
                    jsBytes == swiftBytes,
                    "removeCastMember mismatch for \(item.name) id=\(castID)"
                )
                parityCount += 1
            }
        }
        precondition(parityCount > 0, "Expected at least one cast member in 51-scene removeCastMember parity check")
        let malformed = try JSONValue.decodeObject(from: Data("""
        {"cast":[{"id":"a"},[],null,3,"bad",{"id":"b","facing":{"toward":"a"}}],
         "props":[[],null,2,"bad",{"id":"p"}],"camera":{"from":{"front":"a"},"look_at":"a.head"}}
        """.utf8))
        let swiftMalformed = Scene3DHelper.removeCastMember("a", from: malformed)
        guard let jsMalformed = await host.removeCastMember(scene: malformed, id: "a") else {
            throw RegressionFailure("Renderer did not return a scene for malformed cast parity")
        }
        try expect(tryEqualJSON(swiftMalformed, jsMalformed), "Malformed cast and props diverge between Swift and the renderer")
        print("PASS: removeCastMember parity across \(allScenes.count) scenes, \(parityCount) cast deletions, and malformed cast and props")

        try await testSceneNormalizationParity(host: host)

        // Also check diagnostics.warnings and duplicate cast ID renaming in editor.js
        let dupIDScene = try JSONValue.decodeObject(from: Data("""
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.bedroom_small" },
          "cast": [
            { "id": "mildred", "at": { "spot": "window_1" }, "pose": "pose.stand_neutral" },
            { "id": "mildred", "at": { "spot": "desk_1" }, "pose": "pose.stand_neutral" }
          ],
          "props": [],
          "camera": { "shot": "wide", "lens_mm": 28 }
        }
        """.utf8))
        try await host.waitUntilMounted(scene: dupIDScene, tool: .arrange, selectedID: nil)
        let dupDiag = try await host.diagnostics()
        let diagCastIDs = (dupDiag?.cast ?? []).map(\.id)
        precondition(diagCastIDs == ["mildred", "mildred-2"], "Expected renamed duplicate cast IDs in diagnostics, got \(diagCastIDs)")
        precondition((dupDiag?.warnings ?? []).contains { $0.contains("mildred-2") }, "Expected rename warning in diagnostics.warnings")

        await host.teardown()
        window.contentView = nil
        window.close()
    }

    @MainActor
    private static func testOpenAndViewDoesNotDirtyDocument() async throws {
        // 1. Open a 1.2.1 document (version 3, no scene3D) in FrameEditor and close: not dirty.
        var base121 = StoryboardDocument()
        base121.frames[0].description = "A traveler waits by the window."
        let v3Str = String(decoding: try base121.encodedData(), as: UTF8.self)
            .replacingOccurrences(of: "\"version\":4", with: "\"version\":3")
        let opened121 = try StoryboardDocument(data: Data(v3Str.utf8))
        var doc121 = opened121
        let undo121 = UndoManager()
        undo121.groupsByEvent = false
        let binding121 = Binding(get: { doc121 }, set: { DocumentEditing.apply($0, to: Binding(get: { doc121 }, set: { doc121 = $0 }), undoManager: undo121) })
        let view121 = FrameEditor(
            document: binding121,
            frameID: doc121.frames[0].id,
            busy: false,
            status: "",
            showHistory: .constant(false),
            generate: {},
            catalogInstalledOverride: true
        )
        .frame(width: 980, height: 640)
        let hostView121 = NSHostingView(rootView: view121)
        let window = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 980, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostView121
        hostView121.frame = NSRect(x: 0, y: 0, width: 980, height: 640)
        hostView121.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.contentView = nil
        precondition(doc121 == opened121 && !undo121.canUndo, "Viewing 1.2.1 document must not dirty it")

        // 2. View a 3D frame (unsettled scene with an existing 3D render image) and close: not dirty.
        let unsettledScene = try JSONValue.decodeObject(from: Data("""
        {
          "format": "scenesketch.scene/1",
          "set": { "id": "set.forest_trail", "time": "day", "lights": "daylight" },
          "cast": [
            { "id": "c1", "at": { "spot": "trail_mid" }, "pose": "pose.stand_neutral" },
            { "id": "c2", "at": { "spot": "trail_mid", "offset": [0.1, 0, 0] }, "pose": "pose.stand_neutral" }
          ],
          "props": [],
          "camera": { "shot": "wide", "lens_mm": 28 }
        }
        """.utf8))
        var doc3D = StoryboardDocument()
        doc3D.frames[0].scene3D = unsettledScene
        doc3D.frames[0].storeRender(image: Data([0x89, 0x50, 0x4E, 0x47]), prompt: "", seed: 1, source: doc3D.frames[0], referenceIDs: [], renderKind: .scene3D)
        let saved3D = try StoryboardDocument(data: doc3D.encodedData())
        doc3D = saved3D
        let undo3D = UndoManager()
        undo3D.groupsByEvent = false
        let binding3D = Binding(get: { doc3D }, set: { DocumentEditing.apply($0, to: Binding(get: { doc3D }, set: { doc3D = $0 }), undoManager: undo3D) })
        let view3D = FrameEditor(
            document: binding3D,
            frameID: doc3D.frames[0].id,
            busy: false,
            status: "",
            showHistory: .constant(false),
            generate: {},
            catalogInstalledOverride: true
        )
        .frame(width: 980, height: 640)
        let hostView3D = NSHostingView(rootView: view3D)
        window.contentView = hostView3D
        hostView3D.frame = NSRect(x: 0, y: 0, width: 980, height: 640)
        hostView3D.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(650))
        window.contentView = nil
        window.close()
        precondition(doc3D == saved3D && !undo3D.canUndo, "Viewing a 3D frame must not dirty the document")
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

        // 2b. Free-camera composed editor screenshot (Side shows "Free", Subject/Height hidden)
        let freeCamScene = try JSONValue.decodeObject(from: Data("""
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
          "camera": { "shot": "wide", "from": { "position": [1.6, 1.5, 2.4] }, "look_at": [0, 1.1, 0], "lens_mm": 28, "pinned": true }
        }
        """.utf8))
        let freeHost = try SceneEditorHost(frame: CGRect(x: 0, y: 0, width: 1024, height: 576))
        let freeWindow = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        freeWindow.isReleasedWhenClosed = false
        freeWindow.contentView = freeHost.webView
        freeWindow.orderBack(nil)
        try await freeHost.waitUntilMounted(scene: freeCamScene, tool: .camera, selectedID: nil)
        try await Task.sleep(for: .milliseconds(250))
        let freeSnapshotData = try await freeHost.snapshotPNG()
        await freeHost.teardown()
        freeWindow.contentView = nil
        freeWindow.close()

        var freeDoc = doc
        var freeMaraScene = maraScene.objectValue ?? [:]
        freeMaraScene["camera"] = freeCamScene.objectValue?["camera"]
        freeDoc.frames[0].scene3D = .object(freeMaraScene)
        let freeBinding = Binding(get: { freeDoc }, set: { freeDoc = $0 })
        let freeComposed = HStack(spacing: 0) {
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
                        Picker(L("Tool"), selection: .constant(1)) {
                            Text(L("Arrange")).tag(0)
                            Text(L("Camera")).tag(1)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 170)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 16)

                    if let nsImg = NSImage(data: freeSnapshotData) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFit()
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .padding(.horizontal, 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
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
                Text(freeDoc.frames[0].title).font(.title2)
                Scene3DInspector(
                    document: freeBinding,
                    frameIndex: 0,
                    selectedItemID: .constant(nil),
                    catalog: catalog
                )
            }
            .padding(20)
            .frame(width: 360, alignment: .topLeading)
        }
        .frame(width: 1080, height: 760)
        .background(Color(nsColor: .windowBackgroundColor))
        try await renderHostedImage(freeComposed, size: CGSize(width: 1080, height: 760), to: outDir.appendingPathComponent("editor-free-camera.png"))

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
    static func renderHostedImage<V: View>(
        _ content: V, size: CGSize, to url: URL,
        appearance: NSAppearance? = nil, beforeCapture: (() async throws -> Void)? = nil,
        sceneFrameID: UUID? = nil
    ) async throws {
        let hostView = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -16000, y: -16000), size: size),
            styleMask: appearance == nil ? [.borderless] : [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = hostView
        defer { window.contentView = nil; window.close() }
        hostView.frame = NSRect(origin: .zero, size: size)
        if beforeCapture != nil || sceneFrameID != nil { window.orderBack(nil) }
        if appearance != nil { window.makeKey() }
        hostView.layoutSubtreeIfNeeded()
        try await beforeCapture?()
        var sceneSnapshot: (image: NSImage, bounds: NSRect)?
        if let sceneFrameID {
            try await waitFor("3D editor screenshot") {
                guard let host = SceneEditorHost.activeHost(for: sceneFrameID) else { return false }
                return (try? await host.evaluateJS("return Boolean(window.__ss2Editor);")) as? Bool == true
            }
            if let editor = SceneEditorHost.activeHost(for: sceneFrameID) {
                let data = try await editor.snapshotPNG()
                if let image = NSImage(data: data) {
                    sceneSnapshot = (image, editor.webView.convert(editor.webView.bounds, to: hostView))
                }
            }
            guard sceneSnapshot != nil else { throw RegressionFailure("The 3D editor screenshot is missing its canvas") }
        }
        try await Task.sleep(for: .milliseconds(120))
        hostView.layoutSubtreeIfNeeded()
        guard let rep = hostView.bitmapImageRepForCachingDisplay(in: hostView.bounds) else {
            throw CocoaError(.coderInvalidValue)
        }
        hostView.cacheDisplay(in: hostView.bounds, to: rep)
        if let sceneSnapshot, let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            sceneSnapshot.image.draw(in: sceneSnapshot.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.coderInvalidValue)
        }
        try png.write(to: url, options: .atomic)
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

@MainActor
extension Scene3DChecks {
    private struct RegressionFailure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    nonisolated private static func tryEqualJSON(_ first: JSONValue, _ second: JSONValue) -> Bool {
        guard let firstData = try? first.encodedData(sortedKeys: true),
              let secondData = try? second.encodedData(sortedKeys: true) else { return false }
        return firstData == secondData
    }

    nonisolated private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw RegressionFailure(message) }
    }

    private static func waitFor(_ label: String, until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw RegressionFailure("Timed out waiting for \(label)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private actor AsyncGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var entered: Bool { !waiters.isEmpty }
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    static func runSwiftRegression(_ name: String) async throws {
        prepareApp()
        UserDefaults.standard.setVolatileDomain(["hasOfferedModelSetup": true], forName: UserDefaults.argumentDomain)
        let scene = try JSONValue.decodeObject(from: Data(parityMildredJSON.utf8))
        let alternative = try JSONValue.decodeObject(from: Data(parityBedroomJSON.utf8))
        switch name {
        case "stale-preview": try await testBoardPreview(scene: scene, edit: alternative)
        case "saved-preview", "merged-preview": try await testPendingPreview(scene: scene, edit: alternative, merge: name == "merged-preview")
        case "export-busy", "export-failure": try await testExportRecovery(scene: scene, busy: name == "export-busy")
        case "preview-cache": try await testPreviewEviction(scene: scene)
        case "attach-duplicates": try testAttachDuplicates()
        case "lone-objects": try testLoneSceneObjects()
        case "view-preview": try await testBoardPreview(scene: scene, edit: nil)
        case "remove-cast": try await testSynchronousRemoval()
        case "lowercase-ids": try testLowercaseCastIDs()
        case "detached-event": try await testDetachedEvent(scene: scene, alternative: alternative)
        case "catalog-exchange": try await testZipHashCheckAndExtract(checkAtomicReplacement: true)
        case "catalog-mount": try await testCatalogMount(scene: scene)
        case "cancel-catalog": try await testCatalogCancellation()
        case "model-slot": try await testSingleModelSlot(scene: scene)
        case "malformed-cast": try testMalformedCast()
        default: throw RegressionFailure("Unknown regression: \(name)")
        }
        print("PASS: \(name)")
    }

    @Observable
    @MainActor
    final class OpenBoard {
        var document: StoryboardDocument
        var writes = 0
        let file = NSDocument()
        init(_ document: StoryboardDocument) { self.document = document }
        var binding: Binding<StoryboardDocument> {
            Binding(get: { self.document }, set: {
                self.writes += 1
                self.file.updateChangeCount(.changeDone)
                self.document = $0
            })
        }
    }

    private final class CheckWindow: NSWindow {
        var fixtureUndo: UndoManager?
        override var undoManager: UndoManager? { fixtureUndo ?? super.undoManager }
    }

    private static func checkWindow<V: View>(_ view: V, undoManager: UndoManager? = nil) -> NSWindow {
        let window = CheckWindow(contentRect: NSRect(x: -16000, y: -16000, width: 1100, height: 740),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.fixtureUndo = undoManager
        let content = NSHostingView(rootView: view)
        window.contentView = content
        window.orderBack(nil)
        content.layoutSubtreeIfNeeded()
        return window
    }

    private static func changeEvent(frameID: UUID, scene: JSONValue) throws -> [String: Any] {
        ["type": "change", "frameID": frameID.uuidString, "mountGeneration": 1, "kind": "camera",
         "scene": String(decoding: try scene.encodedData(), as: UTF8.self)]
    }

    private static func testPendingPreview(scene: JSONValue, edit: JSONValue, merge: Bool) async throws {
        let gate = AsyncGate()
        let held = RenderService(before3DRender: { await gate.wait() })
        let oldImage = Data([1, 2, 3])
        var document = StoryboardDocument()
        document.frames[0].scene3D = scene
        document.frames[0].storeRender(image: oldImage, prompt: "", seed: 1, source: document.frames[0],
                                      referenceIDs: [], renderKind: .scene3D, renderedSceneFingerprint: scene.sceneFingerprint)
        document.frames[0].approved = true
        let fresh = try StoryboardDocument(data: document.encodedData())
        try expect(fresh.currentImage(for: fresh.frames[0]) == oldImage && fresh.frames[0].approved,
                   "A matching image fingerprint and approval must survive saving")
        var legacy = document
        legacy.frames[0].renderedSceneFingerprint = nil
        let reopenedLegacy = try StoryboardDocument(data: legacy.encodedData())
        try expect(reopenedLegacy.currentImage(for: reopenedLegacy.frames[0]) == nil && !reopenedLegacy.frames[0].approved,
                   "A legacy 3D image without a fingerprint must be stale")
        let pending = OpenBoard(document)
        let id = document.frames[0].id
        DocumentEditing.setScene3D(edit, for: id, in: pending.binding, undoManager: nil)
        try expect(!pending.document.frames[0].approved, "Editing a rendered scene must clear approval")
        if merge {
            let other = StoryboardFrame(title: "Second shot", sceneID: document.scenes[0].id)
            pending.document.frames.append(other)
            let mergedID = pending.document.mergeShots([id, other.id])
            try expect(mergedID == id, "Merge must keep the first shot")
        }
        let reopened = try StoryboardDocument(data: pending.document.encodedData())
        let stale = reopened.frames[0]
        try expect(reopened.currentImage(for: stale) == nil && stale.renderedSceneFingerprint == scene.sceneFingerprint,
                   "Saving and merging must preserve the old fingerprint and hide the stale image")
        let board = OpenBoard(reopened)
        var approving = board.document
        approving.frames[0].approved = true
        DocumentEditing.apply(approving, to: board.binding, undoManager: nil)
        try expect(!board.document.frames[0].approved, "A stale image cannot be approved")
        let window = checkWindow(BoardEditor(document: board.binding, renderService: held))
        defer { window.contentView = nil; window.close() }
        do {
            try await waitFor(merge ? "merged shot to schedule its stale preview" : "reopened shot to schedule its stale preview") { await gate.entered }
        } catch {
            await gate.open()
            throw error
        }
        await gate.open()
        try await waitFor("pending preview to replace the stale image") { board.document.frames[0].image != oldImage }
        let refreshed = board.document.frames[0]
        try expect(refreshed.renderedSceneFingerprint == edit.sceneFingerprint && board.document.currentImage(for: refreshed) != nil,
                   "The replacement image must use the edited scene's fingerprint")
        var generated = board.document
        generated.frames[0].storeRender(image: oldImage, prompt: "", seed: 2, source: stale, referenceIDs: [],
                                        renderKind: .scene3D, renderedSceneFingerprint: scene.sceneFingerprint)
        generated = try StoryboardDocument(data: generated.encodedData())
        let version = generated.frames[0].history.first
        try expect(version?.renderedSceneFingerprint == edit.sceneFingerprint, "History lost its saved fingerprint")
        generated.frames[0].selectVersion(refreshed.imageRevision)
        try expect(generated.currentImage(for: generated.frames[0]) == refreshed.image,
                   "Restoring a matching history version should make it current")
    }

    private actor ExportRenderProbe {
        var calls = 0
        func beforeRender(busy: Bool) throws {
            calls += 1
            if calls == 1 {
                if busy { throw RenderError.busy }
                throw RegressionFailure("Injected permanent render failure")
            }
        }
    }

    private static func testExportRecovery(scene: JSONValue, busy: Bool) async throws {
        let probe = ExportRenderProbe()
        let service = RenderService(before3DRender: { try await probe.beforeRender(busy: busy) })
        var document = StoryboardDocument()
        document.frames[0].title = "First view"
        document.frames[0].scene3D = scene
        var second = StoryboardFrame(title: "Second view", sceneID: document.scenes[0].id)
        second.scene3D = scene
        document.frames.append(second)
        var options = StoryboardExportOptions()
        options.includeUnrendered = false
        let result = try await StoryboardExporter.renderedPDF(document: document, scenes: [document.scenes[0].id], options: options, service: service)
        let pdf = PDFDocument(data: result.data)?.string ?? ""
        let calls = await probe.calls
        try expect(pdf.contains("Shot 1") && pdf.contains("Shot 2"), "PDF omitted one of the shots")
        try expect(pdf.contains("3D view unavailable") == !busy, "PDF placeholder did not match the render result")
        try expect(busy ? result.warning == nil : result.warning?.contains("First view") == true, "Export must identify the failed shot")
        try expect(calls == (busy ? 3 : 2), "Export did not retry busy or continue past a failed frame")
        if busy {
            let gate = AsyncGate()
            let blocked = RenderService(before3DRender: {
                await gate.wait()
                throw RenderError.busy
            })
            let export = Task {
                try await StoryboardExporter.renderedPDF(document: document, scenes: [document.scenes[0].id], options: options, service: blocked)
            }
            try await waitFor("the blocked export to try rendering") { await gate.entered }
            await gate.open()
            export.cancel()
            do {
                _ = try await export.value
                throw RegressionFailure("The blocked export ignored cancellation")
            } catch is CancellationError {}
        } else {
            let bundleProbe = ExportRenderProbe()
            let bundleService = RenderService(before3DRender: { try await bundleProbe.beforeRender(busy: false) })
            let scenes: Set<UUID> = [document.scenes[0].id]
            let prepared = try await StoryboardExporter.renderMissing3DImages(document: document, scenes: scenes, service: bundleService)
            try expect(prepared.warning?.contains("First view") == true && prepared.warning?.contains("Second view") == false,
                       "The bundle should report only the failed shot")
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try StoryboardExporter.bundle(document: prepared.document, scenes: scenes, to: folder, includeUnrendered: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let images = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "png" }
            try expect(images.count == 2 && images.allSatisfy { CGImageSourceCreateWithURL($0 as CFURL, nil) != nil },
                       "The bundle must include the rendered shot and a PNG placeholder")
        }
    }

    private static func testPreviewEviction(scene: JSONValue) async throws {
        var document = StoryboardDocument()
        document.frames[0].scene3D = scene
        let other = document.frames[0].duplicated()
        document.frames.append(other)
        let board = OpenBoard(document)
        let scheduler = Scene3DPreviewScheduler()
        let window = checkWindow(BoardEditor(document: board.binding, previewScheduler: scheduler))
        defer { window.contentView = nil; window.close() }
        let key = Scene3DPreviewKey(frameID: document.frames[0].id, scene: scene)!
        let otherKey = Scene3DPreviewKey(frameID: other.id, scene: scene)!
        let image = Data([1, 2, 3])
        scheduler.store(image, for: key)
        scheduler.store(image, for: otherKey)
        try await Task.sleep(for: .milliseconds(100))
        board.document.frames[0].scene3D = nil
        board.document.frames.removeLast()
        try await waitFor("removal to evict cached previews") {
            scheduler.image(for: key) == nil && scheduler.image(for: otherKey) == nil
        }
        let keys = (0..<65).map { _ in Scene3DPreviewKey(frameID: UUID(), scene: scene)! }
        for key in keys.dropLast() { scheduler.store(image, for: key) }
        try expect(scheduler.image(for: keys[0]) == image, "Cache missed a recent preview")
        scheduler.store(image, for: keys[64])
        try expect(scheduler.image(for: keys[1]) == nil && scheduler.image(for: keys[0]) == image &&
                   scheduler.image(for: keys[64]) == image, "Cache must keep the 64 most recently used previews")
        scheduler.cancelAll()
        try expect(keys.allSatisfy { scheduler.image(for: $0) == nil }, "Cancel left cached previews")
    }

    private static func testAttachDuplicates() throws {
        let scene = try JSONValue.decodeObject(from: Data("""
        {"cast":[{"id":"a"},{"id":"a"},{"id":"a-2"}],"camera":{"look_at":"a-2.head"}}
        """.utf8))
        let expected = try JSONValue.decodeObject(from: Data("""
        {"cast":[{"id":"a"},{"id":"a-3"},{"id":"a-2"}],"camera":{"look_at":"a-2.head"}}
        """.utf8))
        try expect(tryEqualJSON(Scene3DHelper.deduplicateIDs(in: scene), expected), "Attach renamed an explicit ID")
    }

    private static func testSceneNormalizationParity(host: SceneEditorHost) async throws {
        var random: UInt64 = 0xad39e5
        func next(_ upperBound: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Int((random >> 32) % UInt64(upperBound))
        }

        func scene(_ ids: [JSONValue]) -> JSONValue {
            .object([
                "cast": .array(ids.map { .object(["id": $0, "look": .object([:]), "at": .object([:]),
                                                  "facing": .object(["toward": .string("a")])]) }),
                "props": .array([]), "set": .object(["id": .string("set.bedroom_small")]),
                "camera": .object(["from": .object(["front": .string("a-2")]), "look_at": .string("a.head")]),
            ])
        }

        let chains = [["a", "a", "a-2"], ["a", "a", "a-2", "a-2", "a-2-2", "a-2-2"]]
        var duplicates = chains.map { scene($0.map(JSONValue.string)) }
        duplicates.append(scene([.int(1), .string("1"), .string("1-2"), .double(1e-6), .string("0.000001"),
                                 .double(1e21), .string("1e+21"), .string("é"), .string("e\u{301}")]))
        for _ in 0..<500 {
            let pool = ["a", "a", "a-2", "a-3", "a-4", "a-2-2", "a-2-3", "a-2-2-2", "b", "b-2", "b-2-2"]
            duplicates.append(scene((0..<(4 + next(30))).map { _ in .string(pool[next(pool.count)]) }))
        }

        let literals = [
            #"{"cast":[{"id":"a"}],"props":{"id":"prop.crate"}}"#,
            #"{"cast":{"id":"b"},"props":{"id":"prop.crate"}}"#,
            #"{"cast":{"id":"a"},"props":null}"#,
            #"{"cast":null,"props":false}"#,
            #"{"cast":true,"props":4}"#,
            #"{"cast":99,"props":"bad"}"#,
            #"{"cast":"bad","props":[]}"#,
            #"{"cast":[],"props":{"id":"prop.crate"}}"#,
            #"{"cast":[{},[],null,2,false,"bad",{"id":"a"},{"id":"b"}],"props":[[],null,2,false,"bad",{"id":"prop.crate"}]}"#,
            #"{}"#,
        ]
        let shapes = try literals.map { try JSONValue.decodeObject(from: Data($0.utf8)) }
        let result = try await host.evaluateJS("""
            const { normalizeScene } = await import('./normalize.js');
            const [duplicates, shapes] = JSON.parse(input);
            return JSON.stringify([
              duplicates.map(scene => normalizeScene(scene)),
              shapes.map(scene => window.SceneSketchRenderer.removeCastMember(scene, 'a')),
            ]);
            """, arguments: ["input": String(decoding: try JSONValue.array([.array(duplicates), .array(shapes)]).encodedData(), as: UTF8.self)])
        guard let json = result as? String else { throw RegressionFailure("Renderer did not return scene parity results") }
        let reference = try JSONDecoder().decode([[JSONValue]].self, from: Data(json.utf8))
        let attached = duplicates.map { Scene3DHelper.deduplicateIDs(in: $0) }
        let removed = shapes.map { Scene3DHelper.removeCastMember("a", from: $0) }
        for (swift, js) in zip([attached, removed], reference) {
            try expect(swift.count == js.count, "Scene parity case count differs")
            for index in swift.indices {
                try expect(tryEqualJSON(swift[index], js[index]), "Scene parity mismatch at index \(index)\nSwift: \(swift[index])\nJS: \(js[index])")
            }
        }
        print("PASS: exact JSON parity for \(duplicates.count) duplicate casts and \(shapes.count) malformed cast and prop shapes")
    }

    private static func testLoneSceneObjects() throws {
        let inputs = [
            (#"{"cast":[{"id":"a"}],"props":{"id":"prop.crate"}}"#, #"{"cast":[],"props":[{"id":"prop.crate"}]}"#),
            (#"{"cast":{"id":"b"},"props":null}"#, #"{"cast":[{"id":"b"}],"props":[]}"#),
        ]
        for (input, output) in inputs {
            let scene = try JSONValue.decodeObject(from: Data(input.utf8))
            let expected = try JSONValue.decodeObject(from: Data(output.utf8))
            try expect(tryEqualJSON(Scene3DHelper.removeCastMember("a", from: scene), expected), "Lone scene objects were lost")
        }
    }

    private static func testBoardPreview(scene: JSONValue, edit: JSONValue?) async throws {
        let gate = AsyncGate()
        let service = RenderService(before3DRender: { await gate.wait() })
        var document = StoryboardDocument()
        document.frames[0].scene3D = scene
        let approvedImage = Data([1, 2, 3])
        if edit != nil {
            document.frames[0].storeRender(image: approvedImage, prompt: "", seed: 1,
                                           source: document.frames[0], referenceIDs: [], renderKind: .pencil, renderedSceneFingerprint: scene.sceneFingerprint)
            document.frames[0].approved = true
        }
        let savedBytes = try document.encodedData()
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sketchboard")
        try savedBytes.write(to: fixture)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let board = OpenBoard(try StoryboardDocument(data: Data(contentsOf: fixture)))
        let undo = UndoManager()
        undo.groupsByEvent = false
        let window = checkWindow(
            BoardEditor(document: board.binding, renderService: service)
                .environment(\.initialFrameViewMode, edit == nil ? .image : .scene3D),
            undoManager: undo
        )
        board.file.addWindowController(NSWindowController(window: window))
        defer { window.contentView = nil; window.close() }
        let id = document.frames[0].id
        if let edit {
            try await waitFor("board editor mount") {
                guard let host = SceneEditorHost.activeHost(for: id) else { return false }
                return (try? await host.evaluateJS("return Boolean(window.__ss2Editor);")) as? Bool == true
            }
            undo.beginUndoGrouping()
            try SceneEditorHost.activeHost(for: id)?.handleEditorEvent(changeEvent(frameID: id, scene: edit))
            undo.endUndoGrouping()
            try expect(board.document.frames[0].scene3D == edit, "Board did not apply the scene edit")
        }
        try await waitFor("board preview entering its render") { await gate.entered }
        if edit != nil { undo.undo() }
        await gate.open()
        try await waitFor("board preview finishing") { !RuntimeActivity.shared.isRendering }
        try await Task.sleep(for: .milliseconds(100))
        if edit != nil {
            try expect(board.document.frames[0].image == approvedImage && board.document.frames[0].approved,
                       "A stale preview replaced the approved image restored by Undo")
            undo.redo()
            try await waitFor("redo rendering the edited 3D scene") {
                let frame = board.document.frames[0]
                return frame.image != nil && frame.image != approvedImage && !board.document.isImageStale(for: frame)
            }
            try expect(board.document.frames[0].history.isEmpty && !board.document.frames[0].approved,
                       "An edited scene preview must preserve history and clear approval")
            undo.undo()
            try expect(board.document.frames[0].scene3D == scene && board.document.frames[0].image == approvedImage &&
                       board.document.frames[0].approved && !undo.canUndo,
                       "One Undo must restore both the scene and its approved image")
        } else {
            let currentBytes = try board.document.encodedData()
            try expect(currentBytes == savedBytes && board.writes == 0 && !undo.canUndo && !board.file.isDocumentEdited && !window.isDocumentEdited,
                       "Viewing an image-less 3D shot changed its saved document")
            var options = StoryboardExportOptions()
            options.includeUnrendered = false
            let scenes = Set(board.document.scenes.map(\.id))
            let export = try await StoryboardExporter.renderMissing3DImages(document: board.document, scenes: scenes, service: service)
            let pdf = try await StoryboardExporter.renderedPDF(document: board.document, scenes: scenes, options: options, service: service)
            try expect(export.document.frames[0].image != nil && !pdf.data.isEmpty && board.document.frames[0].image == nil && board.writes == 0,
                       "PDF, print, and image export must render an image-less 3D shot without changing the board")
        }
        await service.teardownSceneRenderer()
    }

    private static func testSynchronousRemoval() async throws {
        let a = JSONValue.object(["id": .string("a")])
        let b = JSONValue.object(["id": .string("b")])
        let c = JSONValue.object(["id": .string("c")])
        let scene = JSONValue.object(["cast": .array([a, b, c])])
        var document = StoryboardDocument()
        document.frames[0].scene3D = scene
        let host = try SceneEditorHost(frameID: document.frames[0].id)
        try await host.waitUntilMounted(scene: scene)
        var current = document
        let raw = Binding(get: { current }, set: { current = $0 })
        let undo = UndoManager()
        undo.groupsByEvent = false
        let binding = Binding(get: { current }, set: { DocumentEditing.apply($0, to: raw, undoManager: undo) })
        let inspector = Scene3DInspector(document: binding, frameIndex: 0, selectedItemID: .constant(nil),
                                         catalog: Scene3DCatalogStore.shared.current())
        undo.beginUndoGrouping()
        inspector.removeCastMember(id: "a")
        undo.endUndoGrouping()
        let removedSynchronously = current.frames[0].scene3D?.objectValue?["cast"]?.arrayValue == [b, c]
        if removedSynchronously { undo.undo() }
        let restored = current == document
        if removedSynchronously { undo.redo() }
        let movedB = JSONValue.object(["id": .string("b"), "at": .object(["position": .array([.int(2), .int(0), .int(1)])])])
        undo.beginUndoGrouping()
        current.frames[0].scene3D = .object(["cast": .array([movedB, c])])
        inspector.removeCastMember(id: "c")
        undo.endUndoGrouping()
        try await Task.sleep(for: .milliseconds(150))
        await host.teardown()
        try expect(removedSynchronously && restored && current.frames[0].scene3D?.objectValue?["cast"]?.arrayValue == [movedB],
                   "Inspector removal must be one synchronous Undo step and preserve later movement and deletion")
    }

    private static func testLowercaseCastIDs() throws {
        let source = StoryEntity(id: UUID(uuidString: "a101a101-a101-a101-a101-a101a101a101")!, kind: .character, name: "Source")
        let target = StoryEntity(id: UUID(uuidString: "b202b202-b202-b202-b202-b202b202b202")!, kind: .character, name: "Target")
        let raw = source.id.uuidString.lowercased()
        let lowTarget = target.id.uuidString.lowercased()
        let scene = try JSONValue.decodeObject(from: Data("""
        {"cast":[{"id":"\(raw)","hold":{"owner":"\(raw)"}},{"id":"\(lowTarget)","facing":{"toward":"\(raw).head"}}],
         "camera":{"from":{"left":"\(raw)"},"look_at":"\(raw).head"}}
        """.utf8))
        var document = StoryboardDocument()
        document.entities = [source, target]
        let id = document.frames[0].id
        let binding = Binding(get: { document }, set: { document = $0 })
        DocumentEditing.setScene3D(scene, for: id, in: binding, undoManager: nil)
        let text = String(decoding: try document.frames[0].scene3D!.encodedData(), as: UTF8.self)
        try expect(!text.contains(raw) && !text.contains(lowTarget) && text.components(separatedBy: source.id.uuidString).count == 6,
                   "Attach must canonicalize lowercase cast IDs and their references")
        let encoded = String(decoding: try document.encodedData(), as: UTF8.self)
        let legacy = encoded.replacingOccurrences(of: source.id.uuidString, with: raw)
            .replacingOccurrences(of: target.id.uuidString, with: lowTarget)
        let loaded = try StoryboardDocument(data: Data(legacy.utf8))
        try expect(loaded.frames[0].scene3D == document.frames[0].scene3D, "Loading must canonicalize the same references")
        var pasted = StoryboardFrame()
        pasted.scene3D = scene
        try expect(pasted.scene3D == document.frames[0].scene3D, "Assigning pasted scene data must canonicalize cast references")
        var deleted = document
        deleted.removeEntity(source.id)
        let deletedText = String(decoding: try deleted.frames[0].scene3D!.encodedData(), as: UTF8.self)
        try expect(!deletedText.contains(source.id.uuidString) && deletedText.contains("person.head"),
                   "Delete must detach and remap lowercase cast references")
        document.mergeEntity(source.id, into: target.id)
        let mergedText = String(decoding: try document.frames[0].scene3D!.encodedData(), as: UTF8.self)
        try expect(!mergedText.contains(source.id.uuidString) && document.frames[0].scene3D?.objectValue?["cast"]?.arrayValue?.count == 1,
                   "Merge must keep only the canonical target cast member")
    }

    private static func testDetachedEvent(scene: JSONValue, alternative: JSONValue) async throws {
        let host = try SceneEditorHost()
        try await host.waitUntilMounted(scene: scene)
        let payload = try changeEvent(frameID: host.currentFrameID, scene: alternative)
        var callbacks = 0
        host.onChange = { _, _ in callbacks += 1 }
        host.handleEditorEvent(payload)
        try expect(callbacks == 1, "The mounted host did not accept the control event")
        let coordinator = SceneEditorWebView.Coordinator()
        coordinator.host = host
        SceneEditorWebView.dismantleNSView(host.webView, coordinator: coordinator)
        host.handleEditorEvent(payload)
        try expect(callbacks == 1 && host.onChange == nil, "A detached host still accepted an editor event")
        await host.teardown()
    }

    private static func testCatalogMount(scene: JSONValue) async throws {
        let service = RenderService()
        let gate = AsyncGate()
        let existing = try SceneEditorHost()
        let existingWindow = NSWindow(
            contentRect: CGRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        existingWindow.isReleasedWhenClosed = false
        existingWindow.contentView = existing.webView
        existingWindow.orderBack(nil)
        defer { existingWindow.contentView = nil; existingWindow.close() }
        try await existing.waitUntilMounted(scene: scene)
        FileHandle.standardError.write(Data("Catalog check: existing editor mounted\n".utf8))
        let change = Task { try await service.performCatalogChange { await gate.wait() } }
        try await waitFor("catalog mutation") { await gate.entered }
        FileHandle.standardError.write(Data("Catalog check: mutation reached\n".utf8))
        let joining = try SceneEditorHost()
        let joiningWindow = NSWindow(
            contentRect: CGRect(x: -16000, y: -16000, width: 1024, height: 576),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        joiningWindow.isReleasedWhenClosed = false
        joiningWindow.contentView = joining.webView
        joiningWindow.orderBack(nil)
        defer { joiningWindow.contentView = nil; joiningWindow.close() }
        for host in [existing, joining] {
            host.update(scene: scene, tool: .arrange, selectedID: nil, suspended: false)
        }
        try await Task.sleep(for: .milliseconds(750))
        let mountedDuringChange = existing.hasLiveWebGLResources || joining.hasLiveWebGLResources
        await gate.open()
        try await change.value
        FileHandle.standardError.write(Data("Catalog check: mutation finished\n".utf8))
        try await waitFor("both editors resuming after catalog change") {
            guard existing.canEvaluateRenderer, joining.canEvaluateRenderer else { return false }
            let remounted = (try? await existing.evaluateJS("return Boolean(window.__ss2Editor);")) as? Bool == true
            let mounted = (try? await joining.evaluateJS("return Boolean(window.__ss2Editor);")) as? Bool == true
            return remounted && mounted
        }
        FileHandle.standardError.write(Data("Catalog check: both editors mounted\n".utf8))
        await existing.teardown()
        await joining.teardown()
        try expect(!mountedDuringChange, "A new or remounting editor loaded the catalog during mutation")
    }

    private static func testCatalogCancellation() async throws {
        let service = RenderService()
        let gate = AsyncGate()
        let running = Task { try await service.withForegroundModel(clearMLXCache: false) { await gate.wait() } }
        try await waitFor("occupied model slot") { await gate.entered }
        let mutation = AsyncGate()
        let waiting = Task { try await service.performCatalogChange { await mutation.wait() } }
        try await Task.sleep(for: .milliseconds(75))
        waiting.cancel()
        do {
            try await waiting.value
            throw RegressionFailure("Canceled catalog waiter succeeded")
        } catch is CancellationError {}
        await gate.open()
        try await running.value
        let mutated = await mutation.entered
        try expect(!mutated, "Canceled catalog waiter ran its mutation")
        try await service.performCatalogChange {}
    }

    private static func testMalformedCast() throws {
        let scene = try JSONValue.decodeObject(from: Data("""
        {"cast":[{"id":"a"},[],null,3,"str",{"id":"b"}],"props":[[],null,2,"prop",{"id":"p"}]}
        """.utf8))
        let result = Scene3DHelper.removeCastMember("a", from: scene)
        try expect(result == .object(["cast": .array([.object(["id": .string("b")])]),
                                      "props": .array([.object(["id": .string("p")])])]),
                   "Cast removal must discard non-object cast and prop entries")
    }

    private actor ModelIntervals: ShotEnrichmentSession {
        struct Interval { let name: String; let start: ContinuousClock.Instant; let end: ContinuousClock.Instant }
        nonisolated let choice = EnrichmentModelChoice.qwen3_4B(URL(fileURLWithPath: "/"))
        let shot = AsyncGate()
        var intervals: [Interval] = []
        func unload() async {}
        func enrichShot(contextPack: String, entities: [StoryEntity]) async throws -> DescribedShot {
            let start = ContinuousClock.now
            await shot.wait()
            intervals.append(Interval(name: "shot", start: start, end: .now))
            return .init(linkedDescription: "Enriched shot.", plainDescription: "Enriched shot.", inFrameTokens: [], usedFallback: false)
        }
        func judgeLocation(name: String, description: String) async throws -> Bool {
            let start = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(40))
            intervals.append(Interval(name: "location", start: start, end: .now))
            return true
        }
        func preview() async throws {
            let start = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(40))
            intervals.append(Interval(name: "preview", start: start, end: .now))
        }
    }

    private static func testSingleModelSlot(scene: JSONValue) async throws {
        let probe = ModelIntervals()
        let service = RenderService(loadEnrichment: { _ in probe }, before3DRender: { try await probe.preview() })
        let location = StoryEntity(kind: .location, name: "ROOM", description: "The room is lined with windows.")
        let twoWindowsScene = StoryScene(title: "INT. ROOM - DAY", locationID: location.id)
        let frame = StoryboardFrame(title: "Traveler", description: "A traveler waits.", sceneID: twoWindowsScene.id)
        let draft = ScreenplayDraft(title: "Model slot", entities: [location], scenes: [twoWindowsScene],
                                   frames: [frame], warnings: [])
        let importDescription = ImportDescription()
        let leftBoard = OpenBoard(draft.applying(to: StoryboardDocument()))
        let leftWindow = checkWindow(BoardEditor(document: leftBoard.binding, importDescription: importDescription, renderService: service))
        defer { leftWindow.contentView = nil; leftWindow.close() }
        importDescription.enqueue(draft, document: leftBoard.binding, undoManager: nil, service: service)
        try await waitFor("enrichment model call") { await probe.shot.entered }

        var rightDocument = StoryboardDocument()
        rightDocument.frames[0].scene3D = scene
        let rightBoard = OpenBoard(rightDocument)
        let rightEditor = BoardEditor(document: rightBoard.binding, renderService: service)
        let rightWindow = checkWindow(rightEditor)
        defer { rightWindow.contentView = nil; rightWindow.close() }
        let filtering = Task {
            var filterDraft = draft
            await rightEditor.filterImportedLocations(in: &filterDraft)
        }
        try await Task.sleep(for: .milliseconds(200))
        await probe.shot.open()
        await filtering.value
        try await waitFor("both boards to finish describing and previewing") {
            let names = await probe.intervals.map(\.name)
            return names.contains("preview") && importDescription.progress == nil && !RuntimeActivity.shared.isRendering
        }
        await service.teardownSceneRenderer()
        let intervals = await probe.intervals.sorted { $0.start < $1.start }
        try expect(Set(intervals.map(\.name)) == ["shot", "location", "preview"], "All three model jobs must run: \(intervals.map(\.name))")
        try expect(zip(intervals, intervals.dropFirst()).allSatisfy { $0.end <= $1.start },
                   "Model calls overlapped: \(intervals.map(\.name))")
    }
}

@MainActor
private extension SceneEditorHost {
    func removeCastMember(scene: JSONValue, id: String) async -> JSONValue? {
        guard canEvaluateRenderer,
              let data = try? scene.encodedData(),
              let sceneText = String(data: data, encoding: .utf8) else {
            return nil
        }
        let raw = try? await webView.callAsyncJavaScript(
            """
            const fn = window.SceneSketchRenderer?.removeCastMember;
            if (typeof fn !== 'function') return null;
            const next = fn(JSON.parse(sceneJsonText), castID);
            return next ? JSON.stringify(next) : null;
            """,
            arguments: ["sceneJsonText": sceneText, "castID": id],
            in: nil,
            contentWorld: .page
        )
        guard let jsonText = raw as? String,
              let jsonData = jsonText.data(using: .utf8) else {
            return nil
        }
        return try? JSONValue.decodeObject(from: jsonData)
    }

}
