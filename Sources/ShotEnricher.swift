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

struct DescribedShot: Sendable {
    var linkedDescription: String
    var plainDescription: String
    var inFrameTokens: [String]
    var usedFallback: Bool
}

protocol ShotEnrichmentSession: Sendable {
    var choice: EnrichmentModelChoice { get }
    func enrichShot(contextPack: String, entities: [StoryEntity]) async throws -> DescribedShot
    func judgeLocation(name: String, description: String) async throws -> Bool
    func unload() async
}

extension ShotEnrichmentSession {
    func judgeLocation(name: String, description: String) async throws -> Bool { false }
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

    actor Session: ShotEnrichmentSession, SceneLayoutChoosing {
        let choice: EnrichmentModelChoice
        private var container: ModelContainer?
        private var previousCacheLimit: Int?

        private init(choice: EnrichmentModelChoice, container: ModelContainer, previousCacheLimit: Int?) {
            self.choice = choice
            self.container = container
            self.previousCacheLimit = previousCacheLimit
        }

        static func load(modelRoot: URL, forceFallback: Bool = false, cacheLimit: Int? = 256 * 1_024 * 1_024) async throws -> Session {
            guard let choice = resolveModel(at: modelRoot, forceFallback: forceFallback) else {
                throw ModelError.notInstalled(.drawing)
            }
            let previousCacheLimit = cacheLimit.map { _ in MLX.Memory.cacheLimit }
            if let cacheLimit { MLX.Memory.cacheLimit = cacheLimit }
            do {
                // The text factory reads the language weights from the multimodal checkpoint.
                let loaded = try await LLMModelFactory.shared.loadContainer(
                    from: choice.directory.resolvingSymlinksInPath(), using: LocalTokenizerLoader()
                )
                return Session(choice: choice, container: loaded, previousCacheLimit: previousCacheLimit)
            } catch {
                Stream.gpu.synchronize()
                MLX.Memory.clearCache()
                if let previousCacheLimit { MLX.Memory.cacheLimit = previousCacheLimit }
                throw error
            }
        }

        func unload() {
            container = nil
            Stream.gpu.synchronize()
            MLX.Memory.clearCache()
            if let previousCacheLimit {
                MLX.Memory.cacheLimit = previousCacheLimit
                self.previousCacheLimit = nil
            }
        }

        func choose(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String] {
            guard let container else { throw CancellationError() }
            return try await SceneLayoutModel.choose(with: container, context: context, slots: slots, scratchpad: scratchpad)
        }

        func chooseForCast(scene: String, groups: [LayoutQuestionGroup]) async throws -> [[String]] {
            guard let container else { throw CancellationError() }
            return try await SceneLayoutModel.chooseForCast(with: container, scene: scene, groups: groups)
        }

        func people(in description: String) async throws -> [DescriptionPerson] {
            guard let container else { throw CancellationError() }
            let shot = String(description.prefix(2400))
            let groupMentions = DescriptionCast.groupMentions(in: shot)
            let instructions = """
            List each person physically present in the described shot. Return a JSON array only, with one entry per distinct person or group.
            Use {"mention":"exact words from the shot","count":1,"appearance":"age, sex, and other physical traits supported by the text"}.
            Include the performer of the main action even when only an occupation or a descriptive role identifies them. If camera wording starts the sentence, still list the people appearing in the frame.
            Use just the name for a named person. For unnamed people, copy their role or noun phrase. Resolve repeated mentions and pronouns to the same person. A lone acting pronoun can identify an unnamed person.
            Include the observer in an over-the-shoulder shot and the person whose eyes define a POV, even when the observer has no other action. Exclude people only named as owners, offscreen voices, and people only discussed. Objects, animals, and places are not people.
            Resolve sex separately for each person. A possessive pronoun describes the owner, not the person or thing owned. Use male or female when supported by the person's pronouns, kinship role, or a clearly gendered name. Don't guess from occupations. Parentheticals and age adjectives describe the person they modify. A teenage person is 13–19. Retain relevant age wording and visible traits, and leave unknown traits blank.
            """
            let chat = ChatSession(
                container, instructions: instructions,
                generateParameters: .init(maxTokens: 384, temperature: 0),
                additionalContext: ["enable_thinking": false]
            )
            let groupHint = groupMentions.isEmpty ? "" :
                "\nPossible group mentions: " + groupMentions.joined(separator: ", ") +
                ". For a visible group with a stated number, copy the entire group phrase and use that number for count. A couple of people has count 2."
            let observers = DescriptionCast.viewpointMentions(in: shot)
            let viewpointHint = observers.isEmpty ? "" : "\nCamera viewpoint cast: " + observers.joined(separator: ", ")
            let companions = groupMentions.isEmpty ? [] : DescriptionCast.companionMentions(in: shot)
            let companionHint = companions.isEmpty ? "" :
                "\nPossible additional performers outside the named group: " + companions.joined(separator: ", ")
            let request = shot + groupHint + viewpointHint + companionHint
            var firstValid: [DescriptionPerson]?
            for attempt in 0..<2 {
                let format = attempt == 0 ? "" : "\nReread who performs the visible action, even after a camera direction. List each person once. A pronoun that points back to a named person or role is the same person. Locations and furniture are never performers. Return a single JSON array with mention, count, and appearance."
                let response = try await chat.respond(to: request + format + "\n/no_think")
                try Task.checkCancellation()
                if let start = response.firstIndex(of: "["), let end = response.lastIndex(of: "]"), start <= end,
                   let people = try? JSONDecoder().decode([DescriptionPerson].self, from: Data(response[start...end].utf8)) {
                    let ambiguousReference = people.count > 1 && people.contains { person in
                        SceneLayoutRules.matches(#"(?i)^\s*(?:her|him|them)\s*$"#, person.mention)
                    }
                    if attempt > 0 {
                        if !people.isEmpty { return people }
                        if let firstValid, !firstValid.isEmpty { return firstValid }
                        return try await verifySentenceSubjects(in: shot, with: container)
                    }
                    if !people.isEmpty && !ambiguousReference { return people }
                    firstValid = people
                }
                await chat.clear()
            }
            if let firstValid { return firstValid }
            throw SceneLayoutError.invalidChoices
        }

        private func verifySentenceSubjects(in shot: String, with container: ModelContainer) async throws -> [DescriptionPerson] {
            let subjects = Array(DescriptionCast.sentenceSubjects(in: shot).prefix(12))
            guard !subjects.isEmpty else { return [] }
            let slots = subjects.map { LayoutSlot("Is \($0) a person visible in the shot?", ["absent", "present"]) }
            let context = """
            Decide which possible subjects are people physically present in the shot.  A name or pronoun that performs an action in the shot can be present.  Ignore words that name locations, objects, or people elsewhere.
            Shot: \(shot)
            """
            let choices = try await SceneLayoutModel.choose(with: container, context: context, slots: slots, scratchpad: false)
            return zip(subjects, choices).compactMap { subject, choice in
                choice == "present" ? DescriptionPerson(mention: subject, count: 1, appearance: nil) : nil
            }
        }

        func enrichShot(
            contextPack: String,
            entities: [StoryEntity]
        ) async throws -> DescribedShot {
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
                let scrubbed = ShotEnrichmentPolicy.scrubShotDescription(object.visualDescription)
                let bounded = ShotEnrichmentPolicy.enforceWordLimit(scrubbed)
                guard bounded.contains(where: \.isLetter) else { continue }
                let linked = ShotEnrichmentPolicy.relinkEntities(in: bounded, inFrame: object.inFrame, entities: entities)
                let plain = (try? EntityTokens.resolve(linked.text, entities: entities)) ?? bounded
                return DescribedShot(linkedDescription: linked.text, plainDescription: plain, inFrameTokens: linked.inFrameTokens, usedFallback: false)
            }
            return DescribedShot(linkedDescription: "", plainDescription: "", inFrameTokens: [], usedFallback: true)
        }

        /// Judges whether a candidate line describes physical features of the named location itself.
        func judgeLocation(name: String, description: String) async throws -> Bool {
            guard let container else { throw CancellationError() }
            let prompt = """
            Location: \(name)
            Line: \(description)
            Does this line describe physical features of "\(name)" itself (terrain, architecture, or structure), rather than mainly action, vehicles, a camera direction, or a different place?
            Answer NO if it describes a different place or only objects/vehicles instead of "\(name)" itself.
            If unsure, answer NO.  Reply with only YES or NO. /no_think
            """
            let raw = try await Task {
                let chat = ChatSession(
                    container,
                    instructions: "Answer only YES or NO.",
                    generateParameters: .init(maxTokens: 8, temperature: 0),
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
            return ScreenplayBible.isAffirmativeLocationJudgment(raw)
        }
    }

    static func enrich(
        draft: ScreenplayDraft,
        isolation: isolated (any Actor)? = #isolation,
        describe: (StoryboardFrame, String, Int, Int) async throws -> DescribedShot?,
        onShot: @MainActor @Sendable (UUID, String) -> Bool
    ) async throws -> (enriched: Int, fallback: Int) {
        let entitiesByID = Dictionary(uniqueKeysWithValues: draft.entities.map { ($0.id, $0) })
        let framesByScene = Dictionary(grouping: draft.frames, by: \.sceneID)
        let totalToProcess = draft.frames.count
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

                processed += 1
                let pack = ShotEnrichmentPolicy.formatContextPack(
                    sceneHeading: scene.title,
                    locationDescription: locationDescription,
                    charactersSoFar: charactersSoFar,
                    previousShots: previousShots,
                    precedingSpeaker: precedingSpeaker,
                    currentAction: rawAction
                )
                let outcome = try await describe(frame, pack, processed, totalToProcess)
                try Task.checkCancellation()
                if let outcome, !outcome.usedFallback, !outcome.linkedDescription.isEmpty,
                   await onShot(frame.id, outcome.linkedDescription) {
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
                    if outcome?.usedFallback == true { fallbackCount += 1 }
                    previousShots.append(rawAction)
                }
                previousShots = Array(previousShots.suffix(2))
                previousSpeakers = ShotEnrichmentPolicy.extractDialogueSpeakers(from: frame.sourceText)
            }
        }

        return (enrichedCount, fallbackCount)
    }
}
