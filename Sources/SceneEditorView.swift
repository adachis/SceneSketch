import AppKit
import SwiftUI
import WebKit

enum SceneEditorTool: String, CaseIterable, Identifiable, Sendable {
    case arrange
    case camera

    var id: String { rawValue }
    var label: String {
        switch self {
        case .arrange: return L("Arrange")
        case .camera: return L("Camera")
        }
    }
}

struct SceneEditorChangeMeta: Sendable {
    let kind: String
    let id: String?
}

@MainActor
final class SceneEditorHost: NSObject {
    let webView: WKWebView
    private let rendererRoot: URL
    private let catalogRoot: URL
    private let rendererSchemeHandler: SafeFolderSchemeHandler
    private let catalogSchemeHandler: SafeFolderSchemeHandler

    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var readyError: Error?
    private var isPageLoaded = false
    private var isCatalogLoaded = false
    private var isMounted = false
    private var isTornDown = false
    private var isSuspended = false

    private var pendingScene: JSONValue?
    private var lastSyncedSceneJSON: String?
    private var currentTool: SceneEditorTool = .arrange
    private var currentSelectedID: String?
    private var currentAccentHex: String = SceneEditorHost.accentHexString()
    private var syncTask: Task<Void, Never>?
    private var changeEventSequence = 0

    var onChange: ((JSONValue, SceneEditorChangeMeta) -> Void)?
    var onSelect: ((String?) -> Void)?
    var onDiagnostics: ((Scene3DDiagnostics) -> Void)?

    init(
        frame: CGRect = CGRect(x: 0, y: 0, width: 1024, height: 576),
        rendererRoot: URL? = nil,
        catalogRoot: URL? = nil
    ) throws {
        guard let resolvedRenderer = rendererRoot ?? SceneRenderer.resolveRendererRoot() else {
            throw SceneRendererError.rendererResourcesMissing
        }
        guard let resolvedCatalog = catalogRoot ?? CatalogPaths.existingRoot() else {
            throw SceneRendererError.pageLoadFailed("3D catalog is not installed.")
        }
        self.rendererRoot = resolvedRenderer
        self.catalogRoot = resolvedCatalog
        self.rendererSchemeHandler = SafeFolderSchemeHandler(
            scheme: SceneRenderer.rendererScheme,
            host: "renderer",
            rootURL: resolvedRenderer
        )
        self.catalogSchemeHandler = SafeFolderSchemeHandler(
            scheme: SceneRenderer.catalogScheme,
            host: SceneRenderer.catalogHost,
            rootURL: resolvedCatalog
        )

        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(rendererSchemeHandler, forURLScheme: SceneRenderer.rendererScheme)
        config.setURLSchemeHandler(catalogSchemeHandler, forURLScheme: SceneRenderer.catalogScheme)

        self.webView = WKWebView(frame: frame, configuration: config)
        super.init()

        let readyBridge = EditorScriptHandler { [weak self] body in
            self?.handleReadyPayload(body)
        }
        let eventBridge = EditorScriptHandler { [weak self] body in
            self?.handleEditorEvent(body)
        }
        config.userContentController.add(readyBridge, name: "ss2Ready")
        config.userContentController.add(eventBridge, name: "ss2EditorEvent")
        webView.navigationDelegate = self
    }

    func update(
        scene: JSONValue,
        tool: SceneEditorTool,
        selectedID: String?,
        suspended: Bool
    ) {
        guard !isTornDown else { return }
        currentAccentHex = Self.accentHexString()

        if suspended != isSuspended {
            isSuspended = suspended
            if suspended {
                pendingScene = scene
                currentTool = tool
                currentSelectedID = selectedID
                syncTask?.cancel()
                syncTask = Task { [weak self] in
                    await self?.releaseWebGLResources()
                }
                return
            }
        }
        guard !isSuspended else {
            pendingScene = scene
            currentTool = tool
            currentSelectedID = selectedID
            return
        }

        let sceneText = (try? String(decoding: scene.encodedData(sortedKeys: true), as: UTF8.self)) ?? ""
        let sceneChanged = sceneText != lastSyncedSceneJSON
        let toolChanged = tool != currentTool
        let selectionChanged = selectedID != currentSelectedID

        pendingScene = scene
        currentTool = tool
        currentSelectedID = selectedID

        guard !isMounted || sceneChanged || toolChanged || selectionChanged else { return }

        syncTask?.cancel()
        syncTask = Task { [weak self] in
            await self?.performSync(
                scene: scene,
                sceneText: sceneText,
                sceneChanged: sceneChanged,
                tool: tool,
                selectedID: selectedID
            )
        }
    }

    func waitUntilMounted(scene: JSONValue, tool: SceneEditorTool = .arrange, selectedID: String? = nil) async throws {
        guard !isTornDown else { return }
        pendingScene = scene
        currentTool = tool
        currentSelectedID = selectedID
        let sceneText = (try? String(decoding: scene.encodedData(sortedKeys: true), as: UTF8.self)) ?? ""
        try await syncNow(
            scene: scene,
            sceneText: sceneText,
            sceneChanged: true,
            tool: tool,
            selectedID: selectedID
        )
    }

    func setTool(_ tool: SceneEditorTool) async throws {
        currentTool = tool
        guard isMounted else { return }
        _ = try await webView.callAsyncJavaScript(
            "if (window.__ss2Editor) { window.__ss2Editor.setTool(tool); }",
            arguments: ["tool": tool.rawValue],
            in: nil,
            contentWorld: .page
        )
    }

    func select(_ id: String?) async throws {
        currentSelectedID = id
        guard isMounted else { return }
        _ = try await webView.callAsyncJavaScript(
            "if (window.__ss2Editor) { window.__ss2Editor.select(id); }",
            arguments: ["id": id as Any],
            in: nil,
            contentWorld: .page
        )
    }

    func diagnostics() async throws -> Scene3DDiagnostics? {
        guard isMounted else { return nil }
        let raw = try await webView.callAsyncJavaScript(
            "if (!window.__ss2Editor) return null; return JSON.stringify(window.__ss2Editor.diagnostics());",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        guard let text = raw as? String, let data = text.data(using: .utf8) else { return nil }
        return try JSONDecoder().decode(Scene3DDiagnostics.self, from: data)
    }

    func snapshotPNG(snapshotWidth: CGFloat? = nil) async throws -> Data {
        let config = WKSnapshotConfiguration()
        if let snapshotWidth {
            config.snapshotWidth = NSNumber(value: Double(snapshotWidth))
        }
        let image = try await webView.takeSnapshot(configuration: config)
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw SceneRendererError.imageDecodeFailed
        }
        return png
    }

    func evaluateJS(_ script: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
    }

    func teardown() async {
        guard !isTornDown else { return }
        syncTask?.cancel()
        syncTask = nil
        await releaseWebGLResources()
        isTornDown = true
        isPageLoaded = false
        if let continuation = readyContinuation {
            readyContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ss2Ready")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ss2EditorEvent")
    }

    private func releaseWebGLResources() async {
        if isPageLoaded {
            _ = try? await webView.callAsyncJavaScript(
                """
                if (window.__ss2Editor) {
                    window.__ss2Editor.dispose();
                    window.__ss2Editor = null;
                }
                if (window.SceneSketchRenderer && typeof window.SceneSketchRenderer.unload === 'function') {
                    window.SceneSketchRenderer.unload();
                }
                """,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
        }
        isMounted = false
        isCatalogLoaded = false
        lastSyncedSceneJSON = nil
    }

    private func performSync(
        scene: JSONValue,
        sceneText: String,
        sceneChanged: Bool,
        tool: SceneEditorTool,
        selectedID: String?
    ) async {
        do {
            try await syncNow(
                scene: scene,
                sceneText: sceneText,
                sceneChanged: sceneChanged,
                tool: tool,
                selectedID: selectedID
            )
        } catch is CancellationError {
        } catch {
            // Leave diagnostics empty if page failed to mount.
        }
    }

    private func syncNow(
        scene: JSONValue,
        sceneText: String,
        sceneChanged: Bool,
        tool: SceneEditorTool,
        selectedID: String?
    ) async throws {
        guard !isTornDown, !isSuspended else { return }
        try await ensurePageLoaded()
        try Task.checkCancellation()

        if !isCatalogLoaded {
            _ = try await webView.callAsyncJavaScript(
                "return await window.SceneSketchRenderer.loadCatalog(baseURL);",
                arguments: ["baseURL": "\(SceneRenderer.catalogScheme)://\(SceneRenderer.catalogHost)"],
                in: nil,
                contentWorld: .page
            )
            isCatalogLoaded = true
        }
        try Task.checkCancellation()

        guard let rawSceneString = String(data: try scene.encodedData(), encoding: .utf8) else {
            throw SceneRendererError.invalidSceneJSON
        }

        if !isMounted {
            let seqBefore = changeEventSequence
            let script = """
            let container = document.getElementById('ss2-editor-container');
            if (!container) {
                container = document.createElement('div');
                container.id = 'ss2-editor-container';
                container.style.position = 'fixed';
                container.style.inset = '0';
                container.style.width = '100%';
                container.style.height = '100%';
                document.body.appendChild(container);
            }
            const scene = JSON.parse(sceneJsonText);
            const editor = await window.SceneSketchRenderer.mountEditor(container, scene, {
                accentColor,
                onChange(updatedScene, meta) {
                    window.webkit?.messageHandlers?.ss2EditorEvent?.postMessage({
                        type: 'change',
                        scene: JSON.stringify(updatedScene),
                        kind: meta?.kind || '',
                        id: meta?.id ?? null
                    });
                },
                onSelect(id) {
                    window.webkit?.messageHandlers?.ss2EditorEvent?.postMessage({
                        type: 'select',
                        id: id ?? null
                    });
                }
            });
            window.__ss2Editor = editor;
            editor.setTool(tool);
            if (selectedID) editor.select(selectedID);
            return JSON.stringify(editor.diagnostics());
            """
            let diagRaw = try await webView.callAsyncJavaScript(
                script,
                arguments: [
                    "sceneJsonText": rawSceneString,
                    "accentColor": currentAccentHex,
                    "tool": tool.rawValue,
                    "selectedID": selectedID as Any,
                ],
                in: nil,
                contentWorld: .page
            )
            isMounted = true
            if changeEventSequence == seqBefore {
                lastSyncedSceneJSON = sceneText
            }
            if let diagStr = diagRaw as? String,
               let diagData = diagStr.data(using: .utf8),
               let diag = try? JSONDecoder().decode(Scene3DDiagnostics.self, from: diagData) {
                onDiagnostics?(diag)
            }
            return
        }

        if sceneChanged {
            let seqBefore = changeEventSequence
            let diagRaw = try await webView.callAsyncJavaScript(
                """
                const editor = window.__ss2Editor;
                if (!editor) return null;
                editor.setAccentColor(accentColor);
                await editor.setScene(JSON.parse(sceneJsonText));
                editor.setTool(tool);
                editor.select(selectedID);
                return JSON.stringify(editor.diagnostics());
                """,
                arguments: [
                    "sceneJsonText": rawSceneString,
                    "accentColor": currentAccentHex,
                    "tool": tool.rawValue,
                    "selectedID": selectedID as Any,
                ],
                in: nil,
                contentWorld: .page
            )
            if changeEventSequence == seqBefore {
                lastSyncedSceneJSON = sceneText
            }
            if let diagStr = diagRaw as? String,
               let diagData = diagStr.data(using: .utf8),
               let diag = try? JSONDecoder().decode(Scene3DDiagnostics.self, from: diagData) {
                onDiagnostics?(diag)
            }
        } else {
            _ = try await webView.callAsyncJavaScript(
                """
                const editor = window.__ss2Editor;
                if (!editor) return;
                editor.setAccentColor(accentColor);
                editor.setTool(tool);
                editor.select(selectedID);
                """,
                arguments: [
                    "accentColor": currentAccentHex,
                    "tool": tool.rawValue,
                    "selectedID": selectedID as Any,
                ],
                in: nil,
                contentWorld: .page
            )
        }
    }

    private func ensurePageLoaded() async throws {
        if isPageLoaded { return }
        if let readyError { throw readyError }
        guard let url = URL(string: "\(SceneRenderer.rendererScheme)://renderer/renderer.html") else {
            throw SceneRendererError.pageLoadFailed("Invalid renderer URL")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.readyContinuation = continuation
            self.webView.load(URLRequest(url: url))
        }
    }

    private func handleReadyPayload(_ body: Any) {
        guard let dict = body as? [String: Any] else {
            let err = SceneRendererError.pageLoadFailed("Unexpected ready payload")
            readyError = err
            readyContinuation?.resume(throwing: err)
            readyContinuation = nil
            return
        }
        if let ok = dict["ok"] as? Bool, ok {
            isPageLoaded = true
            readyContinuation?.resume(returning: ())
            readyContinuation = nil
        } else {
            let detail = (dict["error"] as? String) ?? "Unknown module error"
            let err = SceneRendererError.pageLoadFailed(detail)
            readyError = err
            readyContinuation?.resume(throwing: err)
            readyContinuation = nil
        }
    }

    private func handleEditorEvent(_ body: Any) {
        guard let dict = body as? [String: Any],
              let type = dict["type"] as? String else { return }
        if type == "select" {
            let id = dict["id"] as? String
            currentSelectedID = id
            onSelect?(id)
        } else if type == "change",
                  let sceneStr = dict["scene"] as? String,
                  let sceneData = sceneStr.data(using: .utf8),
                  let sceneVal = try? JSONValue.decodeObject(from: sceneData) {
            changeEventSequence += 1
            let kind = (dict["kind"] as? String) ?? ""
            let id = dict["id"] as? String
            lastSyncedSceneJSON = try? String(decoding: sceneVal.encodedData(sortedKeys: true), as: UTF8.self)
            pendingScene = sceneVal
            onChange?(sceneVal, SceneEditorChangeMeta(kind: kind, id: id))
            Task { [weak self] in
                if let diag = try? await self?.diagnostics() {
                    self?.onDiagnostics?(diag)
                }
            }
        }
    }

    private static func accentHexString() -> String {
        guard let srgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) else {
            return "#007AFF"
        }
        let r = Int((srgb.redComponent * 255).rounded().clamped(to: 0...255))
        let g = Int((srgb.greenComponent * 255).rounded().clamped(to: 0...255))
        let b = Int((srgb.blueComponent * 255).rounded().clamped(to: 0...255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

extension SceneEditorHost: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let err = SceneRendererError.pageLoadFailed(error.localizedDescription)
        readyError = err
        readyContinuation?.resume(throwing: err)
        readyContinuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let err = SceneRendererError.pageLoadFailed(error.localizedDescription)
        readyError = err
        readyContinuation?.resume(throwing: err)
        readyContinuation = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isPageLoaded = false
        isCatalogLoaded = false
        isMounted = false
        lastSyncedSceneJSON = nil
    }
}

@MainActor
private final class EditorScriptHandler: NSObject, WKScriptMessageHandler {
    private let onMessage: (Any) -> Void

    init(onMessage: @escaping (Any) -> Void) {
        self.onMessage = onMessage
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        onMessage(message.body)
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

struct SceneEditorWebView: NSViewRepresentable {
    let scene: JSONValue
    let tool: SceneEditorTool
    let selectedID: String?
    let suspended: Bool
    let onChange: (JSONValue, SceneEditorChangeMeta) -> Void
    let onSelect: (String?) -> Void
    let onDiagnostics: (Scene3DDiagnostics) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        do {
            let host = try SceneEditorHost()
            context.coordinator.host = host
            host.onChange = onChange
            host.onSelect = onSelect
            host.onDiagnostics = onDiagnostics
            host.update(scene: scene, tool: tool, selectedID: selectedID, suspended: suspended)
            return host.webView
        } catch {
            return NSView(frame: .zero)
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let host = context.coordinator.host else { return }
        host.onChange = onChange
        host.onSelect = onSelect
        host.onDiagnostics = onDiagnostics
        host.update(scene: scene, tool: tool, selectedID: selectedID, suspended: suspended)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        let host = coordinator.host
        coordinator.host = nil
        Task { @MainActor in
            await host?.teardown()
        }
    }

    @MainActor
    final class Coordinator {
        var host: SceneEditorHost?
    }
}
