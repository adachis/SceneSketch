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
    private final class WeakHostBox {
        weak var host: SceneEditorHost?
        init(_ host: SceneEditorHost) { self.host = host }
    }

    private static var liveHosts: [ObjectIdentifier: WeakHostBox] = [:]

    static var liveHostCount: Int {
        pruneLiveHosts()
        return liveHosts.count
    }

    static var allLiveHostsReleasedWebGL: Bool {
        pruneLiveHosts()
        return liveHosts.values.compactMap(\.host).allSatisfy { !$0.hasLiveWebGLResources }
    }

    static func activeHost(for frameID: UUID) -> SceneEditorHost? {
        pruneLiveHosts()
        return liveHosts.values.compactMap(\.host).first { $0.currentFrameID == frameID && !$0.isTornDown }
    }

    static func releaseAllWebGLResources() async {
        pruneLiveHosts()
        let hosts = liveHosts.values.compactMap(\.host)
        for host in hosts {
            await host.releaseWebGLResources()
        }
    }

    private static func pruneLiveHosts() {
        liveHosts = liveHosts.filter { $0.value.host != nil }
    }

    let webView: WKWebView
    private let rendererRoot: URL
    private let catalogRoot: URL
    private let rendererSchemeHandler: SafeFolderSchemeHandler
    private let catalogSchemeHandler: SafeFolderSchemeHandler

    private var pageLoadTask: Task<Void, Error>?
    private var pageLoadToken = UUID()
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var pageLoadWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var readyError: Error?
    private var isPageLoaded = false
    private var isCatalogLoaded = false
    private var isMounted = false
    private var isTornDown = false
    private var isSuspended = false

    private(set) var currentFrameID: UUID
    private var mountGeneration = 0
    private var activeMountGeneration: Int?

    private var pendingScene: JSONValue?
    private var lastSyncedSceneJSON: String?
    private var currentTool: SceneEditorTool = .arrange
    private var currentSelectedID: String?
    private var currentAccentHex: String = SceneEditorHost.accentHexString()
    private var syncTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var changeEventSequence = 0

    var hasLiveWebGLResources: Bool { isMounted || isCatalogLoaded }
    var canEvaluateRenderer: Bool { isPageLoaded && !isTornDown && !isSuspended }

    var onChange: ((JSONValue, SceneEditorChangeMeta) -> Void)?
    var onSelect: ((String?) -> Void)?
    var onDiagnostics: ((Scene3DDiagnostics) -> Void)?

    init(
        frame: CGRect = CGRect(x: 0, y: 0, width: 1024, height: 576),
        frameID: UUID = UUID(),
        rendererRoot: URL? = nil,
        catalogRoot: URL? = nil
    ) throws {
        guard let resolvedRenderer = rendererRoot ?? SceneRenderer.resolveRendererRoot() else {
            throw SceneRendererError.rendererResourcesMissing
        }
        guard let resolvedCatalog = catalogRoot ?? CatalogPaths.existingRoot() else {
            throw SceneRendererError.pageLoadFailed("3D catalog is not installed.")
        }
        self.currentFrameID = frameID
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

        Self.liveHosts[ObjectIdentifier(self)] = WeakHostBox(self)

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
        frameID: UUID? = nil,
        scene: JSONValue,
        tool: SceneEditorTool,
        selectedID: String?,
        suspended: Bool
    ) {
        guard !isTornDown else { return }
        currentAccentHex = Self.accentHexString()

        if let frameID, frameID != currentFrameID {
            activeMountGeneration = nil
            currentFrameID = frameID
            isMounted = false
            lastSyncedSceneJSON = nil
        }

        if suspended != isSuspended {
            isSuspended = suspended
            if suspended {
                pendingScene = scene
                currentTool = tool
                currentSelectedID = selectedID
                syncTask?.cancel()
                Task { [weak self] in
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

        let previousSync = syncTask
        previousSync?.cancel()
        syncTask = Task { @MainActor [weak self] in
            await previousSync?.value
            guard !Task.isCancelled else { return }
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
        let previousSync = syncTask
        syncTask = nil
        previousSync?.cancel()
        await previousSync?.value
        try Task.checkCancellation()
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

    func teardown() async {
        guard !isTornDown else { return }
        isTornDown = true
        activeMountGeneration = nil
        syncTask?.cancel()
        syncTask = nil
        pageLoadTask?.cancel()
        completePageLoad(with: .failure(CancellationError()), storeError: false)
        await releaseWebGLResources()
        isPageLoaded = false
        Self.liveHosts.removeValue(forKey: ObjectIdentifier(self))
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ss2Ready")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ss2EditorEvent")
    }

    func releaseWebGLResources() async {
        if let existing = releaseTask {
            await existing.value
            return
        }
        activeMountGeneration = nil
        isMounted = false
        isCatalogLoaded = false
        lastSyncedSceneJSON = nil

        let pendingSync = syncTask
        syncTask = nil
        pendingSync?.cancel()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await pendingSync?.value
            if self.isPageLoaded {
                _ = try? await self.webView.callAsyncJavaScript(
                    """
                    if (window.__ss2Editor) {
                        window.__ss2Editor.dispose();
                        window.__ss2Editor = null;
                    }
                    if (window.SceneSketchRenderer && typeof window.SceneSketchRenderer.unload === 'function') {
                        await window.SceneSketchRenderer.unload();
                    }
                    """,
                    arguments: [:],
                    in: nil,
                    contentWorld: .page
                )
            }
            self.activeMountGeneration = nil
            self.isMounted = false
            self.isCatalogLoaded = false
            self.lastSyncedSceneJSON = nil
        }
        releaseTask = task
        await task.value
        releaseTask = nil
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
        if let releaseTask {
            await releaseTask.value
        }
        guard !isTornDown, !isSuspended, !RuntimeActivity.shared.isModelJobActive else { return }
        try await ensurePageLoaded()
        try Task.checkCancellation()
        guard !isTornDown, !isSuspended, !RuntimeActivity.shared.isModelJobActive else {
            throw CancellationError()
        }

        if !isCatalogLoaded {
            _ = try await webView.callAsyncJavaScript(
                "return await window.SceneSketchRenderer.loadCatalog(baseURL);",
                arguments: ["baseURL": "\(SceneRenderer.catalogScheme)://\(SceneRenderer.catalogHost)"],
                in: nil,
                contentWorld: .page
            )
            try Task.checkCancellation()
            guard !isTornDown, !isSuspended, !RuntimeActivity.shared.isModelJobActive else {
                throw CancellationError()
            }
            isCatalogLoaded = true
        }
        try Task.checkCancellation()

        guard let rawSceneString = String(data: try scene.encodedData(), encoding: .utf8) else {
            throw SceneRendererError.invalidSceneJSON
        }

        if !isMounted {
            let seqBefore = changeEventSequence
            mountGeneration += 1
            let generation = mountGeneration
            let boundFrameID = currentFrameID.uuidString
            activeMountGeneration = generation
            let script = """
            if (window.__ss2Editor) {
                window.__ss2Editor.dispose();
                window.__ss2Editor = null;
            }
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
                        frameID,
                        mountGeneration,
                        scene: JSON.stringify(updatedScene),
                        kind: meta?.kind || '',
                        id: meta?.id ?? null
                    });
                },
                onSelect(id) {
                    window.webkit?.messageHandlers?.ss2EditorEvent?.postMessage({
                        type: 'select',
                        frameID,
                        mountGeneration,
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
                    "frameID": boundFrameID,
                    "mountGeneration": generation,
                ],
                in: nil,
                contentWorld: .page
            )
            try Task.checkCancellation()
            guard !isTornDown, !isSuspended, !RuntimeActivity.shared.isModelJobActive,
                  currentFrameID.uuidString == boundFrameID,
                  activeMountGeneration == generation else {
                throw CancellationError()
            }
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
            let generation = activeMountGeneration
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
            try Task.checkCancellation()
            guard !isTornDown, !isSuspended, !RuntimeActivity.shared.isModelJobActive,
                  activeMountGeneration == generation else {
                throw CancellationError()
            }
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
        if isTornDown { throw CancellationError() }
        if let readyError { throw readyError }

        let task: Task<Void, Error>
        if let existing = pageLoadTask {
            task = existing
        } else {
            guard let url = URL(string: "\(SceneRenderer.rendererScheme)://renderer/renderer.html") else {
                throw SceneRendererError.pageLoadFailed("Invalid renderer URL")
            }
            let token = UUID()
            pageLoadToken = token
            let created = Task { @MainActor [weak self] in
                guard let self else { throw CancellationError() }
                defer {
                    if self.pageLoadToken == token {
                        self.pageLoadTask = nil
                    }
                }
                try await self.awaitPageReady(url: url)
            }
            pageLoadTask = created
            task = created
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || isTornDown {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if isPageLoaded {
                    continuation.resume(returning: ())
                    return
                }
                if let readyError {
                    continuation.resume(throwing: readyError)
                    return
                }
                pageLoadWaiters[waiterID] = continuation
                Task { @MainActor [weak self] in
                    do {
                        try await task.value
                        self?.resumePageLoadWaiter(waiterID, with: .success(()))
                    } catch {
                        self?.resumePageLoadWaiter(waiterID, with: .failure(error))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumePageLoadWaiter(waiterID, with: .failure(CancellationError()))
            }
        }
    }

    private func awaitPageReady(url: URL) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || isTornDown {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.readyContinuation = continuation
                self.webView.load(URLRequest(url: url))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let continuation = self.readyContinuation else { return }
                self.readyContinuation = nil
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func resumePageLoadWaiter(_ id: UUID, with result: Result<Void, Error>) {
        guard let continuation = pageLoadWaiters.removeValue(forKey: id) else { return }
        continuation.resume(with: result)
    }

    private func completePageLoad(with result: Result<Void, Error>, storeError: Bool) {
        switch result {
        case .success:
            isPageLoaded = true
            readyError = nil
        case .failure(let error):
            if storeError {
                readyError = error
            }
        }
        pageLoadTask = nil
        if let continuation = readyContinuation {
            readyContinuation = nil
            continuation.resume(with: result)
        }
        let waiters = pageLoadWaiters
        pageLoadWaiters.removeAll()
        for continuation in waiters.values {
            continuation.resume(with: result)
        }
    }

    private func handleReadyPayload(_ body: Any) {
        guard let dict = body as? [String: Any] else {
            let err = SceneRendererError.pageLoadFailed("Unexpected ready payload")
            completePageLoad(with: .failure(err), storeError: true)
            return
        }
        if let ok = dict["ok"] as? Bool, ok {
            completePageLoad(with: .success(()), storeError: false)
        } else {
            let detail = (dict["error"] as? String) ?? "Unknown module error"
            let err = SceneRendererError.pageLoadFailed(detail)
            completePageLoad(with: .failure(err), storeError: true)
        }
    }

    func handleEditorEvent(_ body: Any) {
        guard !isTornDown,
              let dict = body as? [String: Any],
              let type = dict["type"] as? String,
              let activeGen = activeMountGeneration,
              let msgFrameID = dict["frameID"] as? String,
              msgFrameID == currentFrameID.uuidString,
              let msgGen = (dict["mountGeneration"] as? NSNumber)?.intValue,
              msgGen == activeGen else {
            return
        }
        if type == "select" {
            let id = dict["id"] as? String
            currentSelectedID = id
            onSelect?(id)
        } else if type == "change",
                  let sceneStr = dict["scene"] as? String,
                  let sceneData = sceneStr.data(using: .utf8),
                  let sceneVal = try? JSONValue.decodeObject(from: sceneData) {
            let kind = (dict["kind"] as? String) ?? ""
            guard kind != "settle" else { return }
            changeEventSequence += 1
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
        completePageLoad(with: .failure(err), storeError: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let err = SceneRendererError.pageLoadFailed(error.localizedDescription)
        completePageLoad(with: .failure(err), storeError: true)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isPageLoaded = false
        isCatalogLoaded = false
        isMounted = false
        lastSyncedSceneJSON = nil
        activeMountGeneration = nil
        readyError = nil
        pageLoadTask?.cancel()
        completePageLoad(
            with: .failure(SceneRendererError.pageLoadFailed("WebContent process terminated")),
            storeError: false
        )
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
    let frameID: UUID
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
            let host = try SceneEditorHost(frameID: frameID)
            context.coordinator.host = host
            host.onChange = onChange
            host.onSelect = onSelect
            host.onDiagnostics = onDiagnostics
            host.update(frameID: frameID, scene: scene, tool: tool, selectedID: selectedID, suspended: suspended)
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
        host.update(frameID: frameID, scene: scene, tool: tool, selectedID: selectedID, suspended: suspended)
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
