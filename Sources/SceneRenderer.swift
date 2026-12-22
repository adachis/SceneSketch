import AppKit
import CoreGraphics
import Foundation
import ImageIO
import WebKit

enum CatalogPaths {
    private static let directoryLock = NSRecursiveLock()
    private static let requiredFiles = [
        "index.json",
        "cast/manifest.json",
        "sets/manifest.json",
        "props/manifest.json",
        "poses/manifest.json",
    ]

    static func withStableDirectory<Value>(_ work: () throws -> Value) rethrows -> Value {
        try directoryLock.withLock(work)
    }

    static func root() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["SCENESKETCH_CATALOG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent("SceneSketch/Catalog/v1", isDirectory: true)
    }

    static func isInstalled(at root: URL? = nil) -> Bool {
        guard let dir = root ?? (try? self.root()) else { return false }
        let fm = FileManager.default
        return withStableDirectory {
            requiredFiles.allSatisfy { rel in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: dir.appendingPathComponent(rel).path, isDirectory: &isDir) && !isDir.boolValue
            }
        }
    }

    static func version(at root: URL? = nil) -> String? {
        struct Index: Decodable { let version: String }
        guard let dir = root ?? (try? self.root()) else { return nil }
        return withStableDirectory {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")) else { return nil }
            return (try? JSONDecoder().decode(Index.self, from: data))?.version
        }
    }

    static func existingRoot() -> URL? {
        guard let dir = try? root(), isInstalled(at: dir) else { return nil }
        return dir
    }
}

enum SceneRendererHostMode: String, CaseIterable, Sendable {
    case offscreenWindow = "offscreen"
    case oneByOneMainWindow = "1x1"
    case noWindow = "none"
}

enum SceneRendererError: LocalizedError {
    case rendererResourcesMissing
    case invalidSceneJSON
    case pageLoadFailed(String)
    case invalidRenderPayload
    case imageDecodeFailed

    var errorDescription: String? {
        switch self {
        case .rendererResourcesMissing:
            return "Bundled 3D renderer resources could not be located."
        case .invalidSceneJSON:
            return "Scene JSON data is not valid UTF-8."
        case .pageLoadFailed(let detail):
            return "Renderer WebView failed to load: \(detail)"
        case .invalidRenderPayload:
            return "Renderer did not return a valid PNG payload."
        case .imageDecodeFailed:
            return "Could not decode PNG returned by renderer."
        }
    }
}

struct Rendered3DResult: Sendable {
    let pngData: Data
    let renderMS: Double
    let diagnosticsJSON: String?
}

@MainActor
final class SceneRenderer: NSObject {
    nonisolated static let rendererScheme = "scenesketch-asset"
    nonisolated static let catalogScheme = "sscatalog"
    nonisolated static let catalogHost = "v1"
    nonisolated static let defaultHostMode: SceneRendererHostMode = .noWindow

    let hostMode: SceneRendererHostMode
    let rendererRoot: URL
    let catalogRoot: URL?

    private let rendererSchemeHandler: SafeFolderSchemeHandler
    private let catalogSchemeHandler: SafeFolderSchemeHandler?
    private let webView: WKWebView
    private var hostWindow: NSWindow?
    private var loadTask: Task<Void, Error>?
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var readyError: Error?
    private var isReady = false
    private var loadedCatalogPath: String?
    private var isTornDown = false

    init(
        hostMode: SceneRendererHostMode = SceneRenderer.defaultHostMode,
        rendererRoot: URL? = nil,
        catalogRoot: URL? = nil
    ) throws {
        guard let resolvedRoot = rendererRoot ?? Self.resolveRendererRoot() else {
            throw SceneRendererError.rendererResourcesMissing
        }
        let resolvedCatalog = catalogRoot ?? CatalogPaths.existingRoot()
        self.hostMode = hostMode
        self.rendererRoot = resolvedRoot
        self.catalogRoot = resolvedCatalog
        self.rendererSchemeHandler = SafeFolderSchemeHandler(scheme: Self.rendererScheme, host: "renderer", rootURL: resolvedRoot)
        self.catalogSchemeHandler = resolvedCatalog.map {
            SafeFolderSchemeHandler(scheme: Self.catalogScheme, host: Self.catalogHost, rootURL: $0)
        }

        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(rendererSchemeHandler, forURLScheme: Self.rendererScheme)
        if let catalogSchemeHandler {
            config.setURLSchemeHandler(catalogSchemeHandler, forURLScheme: Self.catalogScheme)
        }

        let initialSize = hostMode == .oneByOneMainWindow
            ? CGSize(width: 1, height: 1)
            : CGSize(width: 1024, height: 576)
        self.webView = WKWebView(frame: CGRect(origin: .zero, size: initialSize), configuration: config)

        super.init()

        let readyBridge = ReadyScriptHandler { [weak self] outcome in
            self?.handleReadyMessage(outcome)
        }
        config.userContentController.add(readyBridge, name: "ss2Ready")
        webView.navigationDelegate = self
        attachWebViewIfNeeded(initialSize: initialSize)
    }

    func render(_ sceneJSON: Data, size: CGSize, background: String = "paper") async throws -> Rendered3DResult {
        guard !isTornDown else {
            throw SceneRendererError.pageLoadFailed("Renderer has been unloaded")
        }
        guard let sceneString = String(data: sceneJSON, encoding: .utf8) else {
            throw SceneRendererError.invalidSceneJSON
        }
        try await ensureLoaded()
        guard !isTornDown else {
            throw SceneRendererError.pageLoadFailed("Renderer has been unloaded")
        }

        if let catalogRoot, loadedCatalogPath != catalogRoot.path {
            _ = try await webView.callAsyncJavaScript(
                "return await window.SceneSketchRenderer.loadCatalog(baseURL);",
                arguments: ["baseURL": "\(Self.catalogScheme)://\(Self.catalogHost)"],
                in: nil,
                contentWorld: .page
            )
            guard !isTornDown else {
                throw SceneRendererError.pageLoadFailed("Renderer has been unloaded")
            }
            loadedCatalogPath = catalogRoot.path
        }

        updateViewportSize(size)

        let rawResult = try await webView.callAsyncJavaScript(
            """
            const scene = JSON.parse(sceneJsonText);
            const res = await window.SceneSketchRenderer.render(scene, {
                width,
                height,
                background,
                diagnostics: true
            });
            return {
                png: res.png,
                ms: res.ms,
                diagnosticsJSON: res.diagnostics ? JSON.stringify(res.diagnostics) : null
            };
            """,
            arguments: [
                "sceneJsonText": sceneString,
                "width": Int(size.width.rounded()),
                "height": Int(size.height.rounded()),
                "background": background,
            ],
            in: nil,
            contentWorld: .page
        )

        guard let payload = rawResult as? [String: Any],
              let pngText = payload["png"] as? String else {
            throw SceneRendererError.invalidRenderPayload
        }
        let pngData = try Self.decodePNGBase64(pngText)
        let renderMS = (payload["ms"] as? Double) ?? (payload["ms"] as? NSNumber)?.doubleValue ?? 0
        let diagnosticsJSON = payload["diagnosticsJSON"] as? String
        return Rendered3DResult(pngData: pngData, renderMS: renderMS, diagnosticsJSON: diagnosticsJSON)
    }

    func unloadAndTeardown() async {
        guard !isTornDown else { return }
        isTornDown = true
        loadTask?.cancel()
        loadTask = nil
        if let continuation = readyContinuation {
            readyContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
        if isReady {
            _ = try? await webView.callAsyncJavaScript(
                "if (window.SceneSketchRenderer && typeof window.SceneSketchRenderer.unload === 'function') { await window.SceneSketchRenderer.unload(); }",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
        }
        isReady = false
        loadedCatalogPath = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ss2Ready")
        webView.removeFromSuperview()
        hostWindow?.contentView = nil
        hostWindow?.close()
        hostWindow = nil
    }

    static func resolveRendererRoot() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let envDir = ProcessInfo.processInfo.environment["SCENESKETCH_RENDERER_DIR"] {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true))
        }
        if let resourceDir = ProcessInfo.processInfo.environment["SCENESKETCH_RESOURCE_DIR"] {
            candidates.append(URL(fileURLWithPath: resourceDir, isDirectory: true).appendingPathComponent("Renderer", isDirectory: true))
        }
        if let bundled = Bundle.main.url(forResource: "Renderer", withExtension: nil) {
            candidates.append(bundled)
        }
        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("Renderer", isDirectory: true))
        }
        candidates.append(
            Bundle.main.bundleURL
                .appendingPathComponent("SceneSketch.app/Contents/Resources/Renderer", isDirectory: true)
        )
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Renderer", isDirectory: true))
        candidates.append(
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/Renderer", isDirectory: true)
        )
        candidates.append(
            URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("Resources/Renderer", isDirectory: true)
        )
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("renderer.html").path) }
    }

    static func decodePNGBase64(_ encoded: String) throws -> Data {
        let prefix = "data:image/png;base64,"
        let base64 = encoded.hasPrefix(prefix) ? String(encoded.dropFirst(prefix.count)) : encoded
        guard let pngData = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
            throw SceneRendererError.imageDecodeFailed
        }
        return pngData
    }

    private func updateViewportSize(_ size: CGSize) {
        let clamped = CGSize(width: max(1, size.width), height: max(1, size.height))
        if hostMode == .offscreenWindow, let hostWindow {
            if hostWindow.contentLayoutRect.size != clamped {
                hostWindow.setContentSize(clamped)
                webView.frame = CGRect(origin: .zero, size: clamped)
            }
        } else if hostMode == .noWindow {
            if webView.frame.size != clamped {
                webView.frame = CGRect(origin: .zero, size: clamped)
            }
        }
    }

    private func attachWebViewIfNeeded(initialSize: CGSize) {
        switch hostMode {
        case .offscreenWindow:
            let window = NSWindow(
                contentRect: NSRect(x: -16000, y: -16000, width: initialSize.width, height: initialSize.height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.contentView = webView
            window.orderBack(nil)
            hostWindow = window

        case .oneByOneMainWindow:
            let existing = NSApp?.mainWindow ?? NSApp?.windows.first(where: { $0.isVisible })
            if let existing, let contentView = existing.contentView {
                webView.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
                contentView.addSubview(webView)
            } else {
                let window = NSWindow(
                    contentRect: NSRect(x: 80, y: 80, width: 240, height: 160),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.title = "SceneSketch"
                window.isReleasedWhenClosed = false
                let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 160))
                webView.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
                container.addSubview(webView)
                window.contentView = container
                window.orderFront(nil)
                hostWindow = window
            }

        case .noWindow:
            break
        }
    }

    private func ensureLoaded() async throws {
        if isReady {
            return
        }
        if let loadTask {
            try await loadTask.value
            return
        }
        let task = Task { @MainActor in
            if self.isReady { return }
            if let readyError = self.readyError { throw readyError }
            guard let url = URL(string: "\(Self.rendererScheme)://renderer/renderer.html") else {
                throw SceneRendererError.pageLoadFailed("Invalid renderer URL")
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled || self.isTornDown {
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
        loadTask = task
        do {
            try await task.value
        } catch {
            loadTask = nil
            throw error
        }
    }

    private func handleReadyMessage(_ outcome: Result<Void, Error>) {
        switch outcome {
        case .success:
            isReady = true
            readyContinuation?.resume(returning: ())
            readyContinuation = nil
        case .failure(let error):
            readyError = error
            readyContinuation?.resume(throwing: error)
            readyContinuation = nil
        }
    }
}

extension SceneRenderer: WKNavigationDelegate {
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
        isReady = false
        loadTask = nil
        loadedCatalogPath = nil
        let err = SceneRendererError.pageLoadFailed("WebContent process terminated")
        readyContinuation?.resume(throwing: err)
        readyContinuation = nil
    }
}

@MainActor
private final class ReadyScriptHandler: NSObject, WKScriptMessageHandler {
    private let onResult: (Result<Void, Error>) -> Void

    init(onResult: @escaping (Result<Void, Error>) -> Void) {
        self.onResult = onResult
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else {
            onResult(.failure(SceneRendererError.pageLoadFailed("Unexpected ready payload")))
            return
        }
        if let ok = body["ok"] as? Bool, ok {
            onResult(.success(()))
        } else {
            let detail = (body["error"] as? String) ?? "Unknown module error"
            onResult(.failure(SceneRendererError.pageLoadFailed(detail)))
        }
    }
}

enum SchemeFileError: Error, Equatable {
    case badRequest
    case forbidden
    case notFound
}

@MainActor
final class SafeFolderSchemeHandler: NSObject, WKURLSchemeHandler {
    private let expectedScheme: String
    private let expectedHost: String?
    private let rootURL: URL
    private let rootPathPrefix: String
    private var stoppedTasks = Set<ObjectIdentifier>()

    init(scheme: String, host: String? = nil, rootURL: URL) {
        let canonical = rootURL.resolvingSymlinksInPath().standardizedFileURL
        self.expectedScheme = scheme.lowercased()
        self.expectedHost = host?.lowercased()
        self.rootURL = canonical
        self.rootPathPrefix = canonical.path.hasSuffix("/") ? canonical.path : canonical.path + "/"
    }

    func resolveSafeFileURL(for requestURL: URL) -> Result<URL, SchemeFileError> {
        guard requestURL.scheme?.lowercased() == expectedScheme else {
            return .failure(.badRequest)
        }
        if let expectedHost, requestURL.host?.lowercased() != expectedHost {
            return .failure(.badRequest)
        }

        if let encodedPath = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.percentEncodedPath.lowercased() {
            let blockedTokens = ["%2e", "%2f", "%5c", "%00"]
            if blockedTokens.contains(where: { encodedPath.contains($0) }) {
                return .failure(.forbidden)
            }
        }

        var rawPath = requestURL.path
        if rawPath.hasPrefix("/") {
            rawPath.removeFirst()
        }
        guard !rawPath.isEmpty else {
            return .failure(.notFound)
        }

        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." || segment.contains("\\") || segment.contains("\0") {
                return .failure(.forbidden)
            }
        }

        let fm = FileManager.default
        var current = rootURL
        for segment in segments {
            current = current.appendingPathComponent(String(segment), isDirectory: false)
            if let linkTarget = try? fm.destinationOfSymbolicLink(atPath: current.path) {
                let targetURL = URL(fileURLWithPath: linkTarget, relativeTo: current.deletingLastPathComponent())
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                if targetURL.path != rootURL.path && !targetURL.path.hasPrefix(rootPathPrefix) {
                    return .failure(.forbidden)
                }
            }
        }

        let candidate = current.resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(rootPathPrefix) else {
            return .failure(.forbidden)
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            return .failure(.notFound)
        }
        return .success(candidate)
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        stoppedTasks.remove(taskID)

        guard let requestURL = urlSchemeTask.request.url else {
            sendStatus(400, for: urlSchemeTask, body: Data("Bad request".utf8), mimeType: "text/plain")
            return
        }

        let candidate: URL
        switch resolveSafeFileURL(for: requestURL) {
        case .success(let url):
            candidate = url
        case .failure(.badRequest):
            sendStatus(400, for: urlSchemeTask, body: Data("Bad request".utf8), mimeType: "text/plain")
            return
        case .failure(.forbidden):
            sendStatus(403, for: urlSchemeTask, body: Data("Forbidden".utf8), mimeType: "text/plain")
            return
        case .failure(.notFound):
            sendStatus(404, for: urlSchemeTask, body: Data("Not found".utf8), mimeType: "text/plain")
            return
        }

        let mimeType = Self.mimeType(for: candidate.pathExtension)
        Task { @MainActor [weak self] in
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: candidate)
            }.value
            guard let self else { return }
            guard !self.stoppedTasks.contains(taskID) else {
                self.stoppedTasks.remove(taskID)
                return
            }
            guard let data else {
                self.sendStatus(404, for: urlSchemeTask, body: Data("Not found".utf8), mimeType: "text/plain")
                return
            }
            self.sendStatus(200, for: urlSchemeTask, body: data, mimeType: mimeType)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        stoppedTasks.insert(ObjectIdentifier(urlSchemeTask))
    }

    private func sendStatus(_ statusCode: Int, for task: any WKURLSchemeTask, body: Data, mimeType: String) {
        guard let url = task.request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: statusCode,
                  httpVersion: "HTTP/1.1",
                  headerFields: [
                      "Content-Type": mimeType,
                      "Content-Length": "\(body.count)",
                      "Access-Control-Allow-Origin": "*",
                      "Cache-Control": "no-cache",
                  ]
              ) else {
            task.didFailWithError(CocoaError(.fileReadUnknown))
            return
        }
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    static func mimeType(for pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "glb": return "model/gltf-binary"
        case "gltf": return "model/gltf+json"
        case "bin": return "application/octet-stream"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "css": return "text/css; charset=utf-8"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }
}
