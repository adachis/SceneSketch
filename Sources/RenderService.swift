import Foundation
import ImageIO
import UniformTypeIdentifiers
import Flux2Core
import FluxTextEncoders
import MLX
import Tokenizers

struct RenderedFrame: Sendable {
    let image: Data
    let prompt: String
    let seed: UInt64
    let referenceIDs: [UUID]
    let renderKind: RenderKind?
}

actor RenderService {
    static let shared = RenderService()
    private var foregroundActive = false
    private var renderBatches = 0
    private var enrichmentActive = false
    private var describingShot = false
    private var enrichmentSession: (any ShotEnrichmentSession)?
    private var sceneRenderer: SceneRenderer?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private let loadEnrichment: @Sendable (Bool) async throws -> any ShotEnrichmentSession
    private let before3DRender: (@Sendable () async throws -> Void)?

    init(
        loadEnrichment: @escaping @Sendable (Bool) async throws -> any ShotEnrichmentSession = { forceFallback in
            try await ShotEnricher.Session.load(modelRoot: modelDirectory(), forceFallback: forceFallback)
        },
        before3DRender: (@Sendable () async throws -> Void)? = nil
    ) {
        self.loadEnrichment = loadEnrichment
        self.before3DRender = before3DRender
    }

    var hasActiveSceneRenderer: Bool { sceneRenderer != nil }

    func beginRenderBatch() { renderBatches += 1 }

    func endRenderBatch() {
        renderBatches -= 1
        wakeWaiters()
    }

    private func waitForModelChange() async throws {
        try Task.checkCancellation()
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() }
                else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { await self.wakeWaiter(id) }
        }
        try Task.checkCancellation()
    }

    private func wakeWaiter(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }

    private func wakeWaiters() {
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting.values { waiter.resume() }
    }

    private func unloadEnrichment() async {
        // Keep the shared slot reserved until the language session releases its weights.
        let session = enrichmentSession
        enrichmentSession = nil
        await session?.unload()
    }

    func withForegroundModel<T: Sendable>(clearMLXCache: Bool = true, _ work: @Sendable () async throws -> T) async throws -> T {
        let initialReady = await MainActor.run { !ModelManager.shared.isWorking }
        guard initialReady else { throw RenderError.busy }
        while foregroundActive || describingShot { try await waitForModelChange() }
        foregroundActive = true
        var didSetRendering = false
        defer {
            foregroundActive = false
            wakeWaiters()
            if didSetRendering {
                Task { @MainActor in RuntimeActivity.shared.isRendering = false }
            }
        }
        let started = await MainActor.run {
            guard !ModelManager.shared.isWorking else { return false }
            RuntimeActivity.shared.isRendering = true
            return true
        }
        guard started else { throw RenderError.busy }
        didSetRendering = true
        let result: Result<T, Error>
        do {
            await unloadEnrichment()
            try Task.checkCancellation()
            result = .success(try await work())
        } catch {
            result = .failure(error)
        }
        // If a pending render was canceled before taking the slot, the current shot still owns it.
        if clearMLXCache && !describingShot {
            Stream.gpu.synchronize()
            MLX.Memory.clearCache()
        }
        await MainActor.run { RuntimeActivity.shared.isRendering = false }
        didSetRendering = false
        return try result.get()
    }

    func teardownSceneRenderer() async {
        guard let renderer = sceneRenderer else { return }
        sceneRenderer = nil
        await renderer.unloadAndTeardown()
    }

    func performCatalogChange(_ work: @Sendable () async throws -> Void) async throws {
        while foregroundActive || describingShot {
            try? await waitForModelChange()
        }
        foregroundActive = true
        defer {
            foregroundActive = false
            wakeWaiters()
        }
        await teardownSceneRenderer()
        await SceneEditorHost.releaseAllWebGLResources()
        try await work()
        await MainActor.run { Scene3DCatalogStore.shared.invalidate() }
    }

    func render3DPreview(scene3D: JSONValue) async throws -> Data {
        try await withForegroundModel(clearMLXCache: false) {
            let sceneData = try scene3D.encodedData()
            if let before3DRender {
                try await before3DRender()
            }
            let renderer = try await ensureSceneRenderer()
            let result = try await renderer.render(sceneData, size: CGSize(width: 1024, height: 576), background: "paper")
            return result.pngData
        }
    }

    func render(frame: StoryboardFrame, document: StoryboardDocument? = nil, adapterURL: URL? = nil, progress: @escaping @Sendable (String) -> Void) async throws -> RenderedFrame {
        try await withForegroundModel {
            if let scene3D = document?.resolvedScene3D(for: frame) ?? frame.scene3D, CatalogPaths.isInstalled() {
                return try await render3D(scene3D: scene3D, frame: frame, progress: progress)
            }
            return try await withModelJob {
                try await generate(frame: frame, document: document, adapterURL: adapterURL, progress: progress)
            }
        }
    }

    func withModelJob<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        await teardownSceneRenderer()
        await MainActor.run { RuntimeActivity.shared.beginModelJob() }
        await SceneEditorHost.releaseAllWebGLResources()
        do {
            let value = try await work()
            await MainActor.run { RuntimeActivity.shared.endModelJob() }
            return value
        } catch {
            await MainActor.run { RuntimeActivity.shared.endModelJob() }
            throw error
        }
    }

    private func ensureSceneRenderer() async throws -> SceneRenderer {
        let catalogRoot = CatalogPaths.existingRoot()
        let currentCatalogPath = catalogRoot?.path
        if let existing = sceneRenderer {
            let existingCatalogPath = await MainActor.run { existing.catalogRoot?.path }
            if existingCatalogPath != currentCatalogPath {
                await teardownSceneRenderer()
            }
        }
        if let current = sceneRenderer {
            return current
        }
        let created = try await MainActor.run {
            try SceneRenderer(hostMode: .noWindow, catalogRoot: catalogRoot)
        }
        sceneRenderer = created
        return created
    }

    private func render3D(scene3D: JSONValue, frame: StoryboardFrame, progress: @escaping @Sendable (String) -> Void) async throws -> RenderedFrame {
        progress(L("Rendering 3D scene…"))
        let sceneData = try scene3D.encodedData()
        let renderer = try await ensureSceneRenderer()
        let result = try await renderer.render(sceneData, size: CGSize(width: 1024, height: 576), background: "paper")
        return RenderedFrame(image: result.pngData, prompt: "", seed: frame.seed, referenceIDs: [], renderKind: .scene3D)
    }

    private func generate(frame: StoryboardFrame, document: StoryboardDocument?, adapterURL: URL?, progress: @escaping @Sendable (String) -> Void) async throws -> RenderedFrame {
        return try await Task.detached(priority: .userInitiated) {
            let context = try StoryContext(frame: frame, document: document ?? StoryboardDocument())
            try ModelPaths.require(.drawing)
            let root = try Self.modelDirectory()
            ModelRegistry.customModelsDirectory = root
            TextEncoderModelDownloader.customModelsDirectory = root
            TextEncoderModelDownloader.reconfigureHubApi()
            try ModelRegistry.setPathOverride(root.appendingPathComponent("flux/transformer"), for: .transformer(.klein4B_bf16))
            try ModelRegistry.setPathOverride(root.appendingPathComponent("vae"), for: .vae(.smallDecoder))
            progress(L("Preparing the frame description…"))
            var cleaned = context.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let needsTranslation = PromptNormalizer.needsEnglish(cleaned)
            do {
                let cleanUp = context.entities.isEmpty && UserDefaults.standard.object(forKey: "promptCleanupEnabled") as? Bool != false
                if needsTranslation || cleanUp {
                    cleaned = try await PromptNormalizer.rewrite(cleaned, shot: frame.shot.rawValue, modelRoot: root, cleanUp: cleanUp)
                }
            } catch {
                if needsTranslation { throw error }
                progress(L("Using your original description…"))
            }
            var englishDescriptions: [UUID: String] = [:]
            for entity in context.entities {
                englishDescriptions[entity.id] = AgeRemap.apply(RenderTextPolicy.prepare(try await PromptNormalizer.translateIfNeeded(entity.description, modelRoot: root)))
            }
            let englishScene = RenderTextPolicy.prepare(try await PromptNormalizer.translateIfNeeded(context.sceneContext, modelRoot: root))
            MLX.Memory.clearCache()
            let sceneDescription = AgeRemap.apply(RenderTextPolicy.prepare(ShotStaging.prepare(cleaned, sourceText: frame.sourceText)))
            let prompt = try context.prompt(sceneDescription: sceneDescription, englishDescriptions: englishDescriptions, englishScene: englishScene)
            progress(L("Preparing the image model…"))
            let textDirectory = root.appendingPathComponent("text")
            let localText = FileManager.default.fileExists(atPath: textDirectory.appendingPathComponent("config.json").path) ? textDirectory : nil
            let pipeline = Flux2Pipeline(
                model: .klein4B,
                quantization: .init(textEncoder: .mlx4bit, transformer: .int4),
                memoryOptimization: .ultraLowMemory,
                vaeVariant: .smallDecoder,
                kleinEncoderPath: localText
            )
            pipeline.memoryProfile = .conservative
            pipeline.keepTextEncoderLoaded = false
            pipeline.clearCacheEveryNSteps = 1
            try await pipeline.loadModels { fraction, _ in
                progress(L("Loading image model: %@%%", String(Int(fraction * 100))))
            }
            let tokenizerDirectory = localText ?? TextEncoderModelDownloader.findQwen3ModelPath(for: .qwen3_4B_4bit)
            if let tokenizerDirectory {
                let tokenizer = try await AutoTokenizer.from(modelFolder: tokenizerDirectory)
                let formatted = "<|im_start|>user\n" + prompt.replacingOccurrences(of: "[IMG]", with: "") + "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
                guard tokenizer.encode(text: formatted, addSpecialTokens: false).count <= 512 else { throw StoryContextError.descriptionTooLong }
            }
            guard let adapter = adapterURL ?? Bundle.main.url(forResource: "StoryboardStyle", withExtension: "safetensors") else {
                throw RenderError.missingAdapter
            }
            _ = try pipeline.loadLoRA(.init(filePath: adapter.path, scale: StyleAdapter.scale))
            try Task.checkCancellation()
            progress(L("Drawing the frame…"))
            let references = try context.references.map { reference in
                let source = try ReferenceImages.cgImage(reference.image.data, maximumEdge: 1024)
                return reference.kind == .character ? ReferenceImages.faceCrop(source) : source
            }
            func draw(seed: UInt64) async throws -> CGImage {
                if references.isEmpty {
                    return try await pipeline.generateTextToImage(
                    prompt: prompt, height: 576, width: 1024, steps: 4, guidance: 1,
                    seed: seed, upsamplePrompt: false
                ) { step, total in progress(L("Drawing %@ of %@…", String(step), String(total))) }
                } else {
                    return try await pipeline.generateImageToImage(
                        prompt: prompt, images: references, height: 576, width: 1024,
                        steps: 4, guidance: 1, seed: seed, upsamplePrompt: false,
                        maxReferencePixels: StoryContext.referenceEdge * StoryContext.referenceEdge
                    ) { step, total in progress(L("Drawing %@ of %@…", String(step), String(total))) }
                }
            }
            var seed = frame.seed
            var image = try await draw(seed: seed)
            let lettering = RenderTextPolicy.letteringScore(image)
            if lettering > 0 {
                try Task.checkCancellation()
                progress(L("Drawing the frame…"))
                let candidateSeed = seed &+ 1
                do {
                    let candidate = try await draw(seed: candidateSeed)
                    if RenderTextPolicy.letteringScore(candidate) < lettering { image = candidate; seed = candidateSeed }
                } catch is CancellationError { throw CancellationError() }
                catch { /* Keep the completed frame if the optional retry fails. */ }
            }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                throw RenderError.encoding
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw RenderError.encoding }
            return RenderedFrame(image: data as Data, prompt: prompt, seed: seed, referenceIDs: context.references.map(\.id), renderKind: nil)
        }.value
    }

    func describe(image: ReferenceImage, kind: EntityKind) async throws -> String {
        try await withForegroundModel {
            await teardownSceneRenderer()
            return try await withModelJob {
                try await Task.detached(priority: .userInitiated) {
                    try ModelPaths.require(.vision)
                    return try await VisualDescriber.describe(image: image, kind: kind, modelRoot: Self.modelDirectory())
                }.value
            }
        }
    }

    func synthesizeDescription(existing: String, observations: [String], kind: EntityKind) async throws -> String {
        try await withForegroundModel {
            await teardownSceneRenderer()
            return try await withModelJob {
                try await Task.detached(priority: .userInitiated) {
                    try await PromptNormalizer.synthesizeDescription(existing: existing, observations: observations, kind: kind, modelRoot: Self.modelDirectory())
                }.value
            }
        }
    }

    func releaseUnusedEnrichment() async {
        guard !enrichmentActive && !describingShot else { return }
        await unloadEnrichment()
    }

    /// Filters candidate location descriptions using the loaded (or resolved) import language model.
    func filterLocationDescriptions(in draft: inout ScreenplayDraft, forceFallback: Bool = false) async {
        guard draft.entities.contains(where: { $0.kind == .location && !$0.description.isEmpty }) else { return }
        guard !foregroundActive && renderBatches == 0 else {
            for i in draft.entities.indices where draft.entities[i].kind == .location {
                draft.entities[i].description = ""
            }
            return
        }
        describingShot = true
        defer {
            describingShot = false
            wakeWaiters()
        }
        do {
            await teardownSceneRenderer()
            await MainActor.run { RuntimeActivity.shared.beginModelJob() }
            await SceneEditorHost.releaseAllWebGLResources()
            defer { Task { @MainActor in RuntimeActivity.shared.endModelJob() } }
            if enrichmentSession == nil {
                enrichmentSession = try await loadEnrichment(forceFallback)
            }
            guard let session = enrichmentSession else { return }
            await ScreenplayBible.filterLocations(entities: &draft.entities, scenes: draft.scenes, frames: draft.frames) { name, line in
                try await session.judgeLocation(name: name, description: line)
            }
        } catch {
            for i in draft.entities.indices where draft.entities[i].kind == .location {
                draft.entities[i].description = ""
            }
        }
    }

    func enrich(
        draft: ScreenplayDraft,
        forceFallback: Bool = false,
        shouldDescribe: @escaping @MainActor @Sendable (StoryboardFrame) -> Bool = { _ in true },
        progress: @escaping @MainActor @Sendable (Int, Int, Bool) -> Void,
        onShot: @escaping @MainActor @Sendable (UUID, String) -> Bool
    ) async throws -> EnrichmentSummary {
        while enrichmentActive { try await waitForModelChange() }
        try Task.checkCancellation()
        enrichmentActive = true
        defer {
            enrichmentActive = false
            wakeWaiters()
        }
        let started = await MainActor.run {
            guard !ModelManager.shared.isWorking else { return false }
            RuntimeActivity.shared.isDescribing = true
            RuntimeActivity.shared.beginModelJob()
            return true
        }
        guard started else { throw RenderError.busy }
        defer { Task { @MainActor in RuntimeActivity.shared.endModelJob() } }

        var modelLabel = ""
        var peak = 0
        let result: Result<(enriched: Int, fallback: Int), Error>
        do {
            result = .success(try await ShotEnricher.enrich(draft: draft, describe: { frame, pack, current, total in
                while true {
                    if foregroundActive || renderBatches > 0 {
                        await progress(current, total, true)
                        while foregroundActive || renderBatches > 0 { try await waitForModelChange() }
                    }
                    guard await shouldDescribe(frame) else {
                        await progress(current, total, false)
                        return nil
                    }
                    try Task.checkCancellation()
                    if !foregroundActive && renderBatches == 0 { break }
                }

                describingShot = true
                defer {
                    describingShot = false
                    wakeWaiters()
                }
                await progress(current, total, false)
                try Task.checkCancellation()
                if enrichmentSession == nil {
                    await teardownSceneRenderer()
                    await SceneEditorHost.releaseAllWebGLResources()
                    MLX.Memory.peakMemory = 0
                    enrichmentSession = try await loadEnrichment(forceFallback)
                }
                guard let session = enrichmentSession else { throw CancellationError() }
                modelLabel = session.choice.label
                let outcome = try await session.enrichShot(contextPack: pack, entities: draft.entities)
                peak = max(peak, MLX.Memory.peakMemory)
                return outcome
            }, onShot: onShot))
        } catch {
            result = .failure(error)
        }
        if enrichmentSession != nil {
            describingShot = true
            await unloadEnrichment()
            describingShot = false
            wakeWaiters()
        }
        await MainActor.run { RuntimeActivity.shared.isDescribing = false }
        let counts = try result.get()
        return EnrichmentSummary(modelLabel: modelLabel, totalShots: draft.frames.count,
                                 enrichedShots: counts.enriched, fallbackShots: counts.fallback, peakMemoryBytes: peak)
    }

    nonisolated static func modelDirectory() throws -> URL {
        let directory = try ModelPaths.root()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    nonisolated static func userMessage(for error: Error) -> String {
        if let error = error as? StoryContextError { return error.localizedDescription }
        if let error = error as? ModelError { return error.localizedDescription }
        switch error {
        case RenderError.busy: return L("Another frame is still generating.  Try again when it finishes.")
        case RenderError.missingAdapter: return L("The sketch model is missing from this copy of SceneSketch.  Reinstall the app.")
        case is URLError: return L("The model download couldn’t finish.  Check your connection and try again.")
        default: return L("The frame couldn’t be generated.  Your description is saved.  Try again, or restart the app.")
        }
    }
}

private enum RenderError: Error {
    case busy, missingAdapter, encoding
}
