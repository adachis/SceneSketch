import Foundation
import MLX
import MLXLLM
import MLXLMCommon

enum EnrichmentModelChoice: Sendable {
    case qwen35_9B(URL)
    case qwen3_4B(URL)

    var directory: URL {
        switch self {
        case .qwen35_9B(let url), .qwen3_4B(let url):
            return url
        }
    }

    var label: String {
        switch self {
        case .qwen35_9B: "Qwen3.5-9B-4bit"
        case .qwen3_4B: "Qwen3-4B-MLX-4bit"
        }
    }
}

struct EnrichmentSummary: Sendable {
    var modelLabel: String
    var totalShots: Int
    var enrichedShots: Int
    var fallbackShots: Int
    var peakMemoryBytes: Int
}

enum ShotEnricher {
    static let modelIdentifier9B = "mlx-community/Qwen3.5-9B-4bit"

    nonisolated static var isModelAvailable: Bool {
        guard let root = try? ModelPaths.root() else { return false }
        return resolveModel(at: root) != nil
    }

    nonisolated static func resolveModel(at root: URL, forceFallback: Bool = false) -> EnrichmentModelChoice? {
        if !forceFallback, let catalog = try? ModelCatalog.bundled(), catalog.isReady(.enrichment, at: root) {
            return .qwen35_9B(root.appendingPathComponent(modelIdentifier9B, isDirectory: true))
        }
        let text = root.appendingPathComponent("text", isDirectory: true)
        let required = ["config.json", "tokenizer.json", "tokenizer_config.json", "model.safetensors"]
        guard required.allSatisfy({ FileManager.default.fileExists(atPath: text.appendingPathComponent($0).path) }) else {
            return nil
        }
        return .qwen3_4B(text)
    }

    final class Session {
        let choice: EnrichmentModelChoice
        private var container: ModelContainer?

        private init(choice: EnrichmentModelChoice, container: ModelContainer) {
            self.choice = choice
            self.container = container
        }

        static func load(modelRoot: URL, forceFallback: Bool = false) async throws -> Session {
            guard let choice = resolveModel(at: modelRoot, forceFallback: forceFallback) else {
                throw ModelError.notInstalled(.drawing)
            }
            // The text factory reads the language weights from the multimodal checkpoint.
            let loaded = try await LLMModelFactory.shared.loadContainer(
                from: choice.directory.resolvingSymlinksInPath(), using: LocalTokenizerLoader()
            )
            return Session(choice: choice, container: loaded)
        }

        func unload() {
            container = nil
            Stream.gpu.synchronize()
            MLX.Memory.clearCache()
        }

        func enrichShot(
            contextPack: String,
            entities: [StoryEntity]
        ) async throws -> (linkedDescription: String, plainDescription: String, inFrameTokens: [String], usedFallback: Bool) {
            guard let container else { throw CancellationError() }
            for attempt in 0..<2 {
                try Task.checkCancellation()
                let prompt = attempt == 0 ? contextPack : contextPack + "\nReturn only the requested JSON object."
                // Finish the current generation before releasing the render lock on cancellation.
                let raw = try await Task {
                    let chat = ChatSession(
                        container,
                        instructions: ShotEnrichmentPolicy.systemPrompt,
                        generateParameters: .init(maxTokens: 320, temperature: 0),
                        additionalContext: ["enable_thinking": false]
                    )
                    do {
                        let response = try await chat.respond(to: prompt)
                        await chat.clear()
                        return response
                    } catch {
                        await chat.clear()
                        throw error
                    }
                }.value
                try Task.checkCancellation()
                guard let object = ShotEnrichmentPolicy.parseJSONObject(from: raw) else { continue }
                let scrubbed = ShotEnrichmentPolicy.scrubTraitLeaks(object.visualDescription)
                let bounded = ShotEnrichmentPolicy.enforceWordLimit(scrubbed)
                guard bounded.contains(where: \.isLetter) else { continue }
                let linked = ShotEnrichmentPolicy.relinkEntities(in: bounded, inFrame: object.inFrame, entities: entities)
                let plain = (try? EntityTokens.resolve(linked.text, entities: entities)) ?? bounded
                return (linked.text, plain, linked.inFrameTokens, false)
            }
            return ("", "", [], true)
        }
    }

    static func enrich(
        draft: ScreenplayDraft,
        modelRoot: URL,
        forceFallback: Bool = false,
        skipFrameIDs: Set<UUID> = [],
        progress: @MainActor @Sendable (Int, Int) -> Void,
        onShot: @MainActor @Sendable (UUID, String) -> Void
    ) async throws -> EnrichmentSummary {
        MLX.Memory.peakMemory = 0
        defer { MLX.Memory.clearCache() }
        try Task.checkCancellation()
        let session = try await Session.load(modelRoot: modelRoot, forceFallback: forceFallback)
        defer { session.unload() }

        let entitiesByID = Dictionary(uniqueKeysWithValues: draft.entities.map { ($0.id, $0) })
        let framesByScene = Dictionary(grouping: draft.frames, by: \.sceneID)
        let totalToProcess = draft.frames.count - draft.frames.filter { skipFrameIDs.contains($0.id) }.count
        var processed = 0
        var enrichedCount = 0
        var fallbackCount = 0

        for scene in draft.scenes {
            let locationDescription = scene.locationID.flatMap { entitiesByID[$0]?.description } ?? ""
            let sceneFrames = framesByScene[scene.id, default: []]
            var charactersSoFar: [String] = []
            var seenNorm = Set<String>()
            var previousShots: [String] = []
            var previousSpeakers: [String] = []

            func appendCharacter(_ name: String) {
                let norm = name.normalizedName
                guard !norm.isEmpty, seenNorm.insert(norm).inserted else { return }
                charactersSoFar.append(name)
            }

            for frame in sceneFrames {
                try Task.checkCancellation()
                let rawAction = ShotEnrichmentPolicy.actionText(for: frame, entities: draft.entities)
                for speaker in previousSpeakers { appendCharacter(speaker) }
                for entity in EntityTokens.mentioned(frame.description, entities: draft.entities) where entity.kind == .character {
                    for part in ShotEnrichmentPolicy.splitSpeakers(entity.name) { appendCharacter(part) }
                }
                for name in ShotEnrichmentPolicy.charactersInText(rawAction, entities: draft.entities) {
                    appendCharacter(name)
                }
                let precedingSpeaker = draft.precedingSpeakers[frame.id] ?? ""
                for name in ShotEnrichmentPolicy.splitSpeakers(precedingSpeaker) { appendCharacter(name) }

                if skipFrameIDs.contains(frame.id) {
                    previousShots.append((try? EntityTokens.resolve(frame.description, entities: draft.entities)) ?? rawAction)
                    previousSpeakers = ShotEnrichmentPolicy.extractDialogueSpeakers(from: frame.sourceText)
                    continue
                }

                processed += 1
                await progress(processed, totalToProcess)

                let pack = ShotEnrichmentPolicy.formatContextPack(
                    sceneHeading: scene.title,
                    locationDescription: locationDescription,
                    charactersSoFar: charactersSoFar,
                    previousShots: previousShots,
                    precedingSpeaker: precedingSpeaker,
                    currentAction: rawAction
                )
                let outcome = try await session.enrichShot(contextPack: pack, entities: draft.entities)
                if !outcome.usedFallback, !outcome.linkedDescription.isEmpty {
                    await onShot(frame.id, outcome.linkedDescription)
                    enrichedCount += 1
                    previousShots.append(outcome.plainDescription)
                    for tokenOrName in outcome.inFrameTokens {
                        if let resolved = try? EntityTokens.resolve(tokenOrName, entities: draft.entities) {
                            appendCharacter(resolved)
                        } else {
                            appendCharacter(tokenOrName)
                        }
                    }
                } else {
                    fallbackCount += 1
                    previousShots.append(rawAction)
                }
                previousSpeakers = ShotEnrichmentPolicy.extractDialogueSpeakers(from: frame.sourceText)
            }
        }

        return EnrichmentSummary(
            modelLabel: session.choice.label,
            totalShots: totalToProcess,
            enrichedShots: enrichedCount,
            fallbackShots: fallbackCount,
            peakMemoryBytes: MLX.Memory.peakMemory
        )
    }
}
