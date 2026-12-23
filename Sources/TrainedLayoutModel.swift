import CoreGraphics
import CoreImage
import Foundation
import Metal
import MLX
import MLXLMCommon
import MLXNN
import MLXVLM

actor TrainedLayoutModel {
    // A 16 GB Mac recommends about 12.7 GB for GPU work, so never ask for more than the Mac does.
    static let memoryLimitBytes: Int = {
        let ceiling = 14 * 1_073_741_824
        guard let recommended = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize, recommended > 0 else { return ceiling }
        return min(ceiling, Int(clamping: recommended))
    }()
    static let cacheLimitBytes = 1_073_741_824
    static let modelIdentifier = "mlx-community/Qwen3.5-9B-4bit"

    struct AdapterConfig: Codable, Sendable {
        let fineTuneType: String
        let numLayers: Int
        let loraParameters: LoRAParams
        struct LoRAParams: Codable, Sendable {
            let rank: Int
            let scale: Float
            let dropout: Float?
            let keys: [String]
        }
        enum CodingKeys: String, CodingKey {
            case fineTuneType = "fine_tune_type"
            case numLayers = "num_layers"
            case loraParameters = "lora_parameters"
        }
    }

    struct TokenMismatchDetail: Sendable {
        let step: Int
        let swiftToken: Int
        let pythonToken: Int
        let swiftText: String
        let pythonText: String
        let swiftProbForSwift: Double
        let swiftProbForPython: Double
    }

    private struct SystemPrefix: @unchecked Sendable {
        let text: String
        let tokens: [Int]
        let cache: [any KVCache]
        let state: LMOutput.State?
    }

    private struct ShotPrefix: @unchecked Sendable {
        let promptTokens: [Int]
        let cache: [any KVCache]
        let state: LMOutput.State?
        let lastLogits: MLXArray
    }

    private static let prefillStepSize = 256

    private let container: ModelContainer
    private let eosTokenIds: Set<Int>
    private let yesTokenIds: [Int]
    private let noTokenIds: [Int]
    private let adapterActive: Bool
    private var adapterEnabledState: Bool
    private var cachedSystem: SystemPrefix?
    private var cachedShot: ShotPrefix?

    private init(
        container: ModelContainer,
        eosTokenIds: Set<Int>,
        yesTokenIds: [Int],
        noTokenIds: [Int],
        adapterActive: Bool
    ) {
        self.container = container
        self.eosTokenIds = eosTokenIds
        self.yesTokenIds = yesTokenIds
        self.noTokenIds = noTokenIds
        self.adapterActive = adapterActive
        self.adapterEnabledState = adapterActive
    }

    static func load(modelRoot: URL, adapterDirectory: URL? = nil, requireAdapter: Bool = true) async throws -> TrainedLayoutModel {
        MLX.Memory.memoryLimit = memoryLimitBytes
        MLX.Memory.cacheLimit = cacheLimitBytes

        let directory = modelRoot.appendingPathComponent(modelIdentifier, isDirectory: true)
            .resolvingSymlinksInPath()
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.appendingPathComponent("config.json").path),
              fm.fileExists(atPath: directory.appendingPathComponent("chat_template.jinja").path) else {
            throw ModelError.notInstalled(.enrichment)
        }

        let container = try await VLMModelFactory.shared.loadContainer(
            from: directory,
            using: LocalTokenizerLoader()
        )

        let lora = try loadLoRAContainer(adapterDirectory: adapterDirectory)
        if requireAdapter && lora == nil {
            throw RenderError.missingAdapter
        }
        let (eosIds, yesIds, noIds) = try await container.perform { ctx in
            Self.fixVisionGELU(ctx.model)
            if let lora {
                try Self.attachLoRA(lora, into: ctx.model)
                ctx.model.setLoRAEnabled(true)
            }
            let yes = uniqueFirstTokens(["Yes", "yes", " Yes"], tokenizer: ctx.tokenizer)
            let no = uniqueFirstTokens(["No", "no", " No"], tokenizer: ctx.tokenizer)
            var eos = ctx.configuration.eosTokenIds
            if let tokEos = ctx.tokenizer.eosTokenId {
                eos.insert(tokEos)
            }
            eos.insert(248044)
            return (eos, yes, no)
        }

        return TrainedLayoutModel(
            container: container,
            eosTokenIds: eosIds,
            yesTokenIds: yesIds,
            noTokenIds: noIds,
            adapterActive: lora != nil
        )
    }

    func unload() {
        cachedShot = nil
        cachedSystem = nil
        Stream.gpu.synchronize()
        MLX.Memory.clearCache()
    }

    func setAdapterEnabled(_ enabled: Bool) async {
        guard adapterActive, adapterEnabledState != enabled else { return }
        adapterEnabledState = enabled
        cachedShot = nil
        await container.perform { ctx in
            ctx.model.setLoRAEnabled(enabled)
        }
    }

    func clearShotCache() {
        cachedShot = nil
    }

    func pickSetRaw(sentence: String) async throws -> String {
        let messages = TrainedLayoutPrompt.stepAMessages(sentence: sentence)
            .map { ($0.role, $0.content) }
        let tokens = try await prepareChatTokens(messages: messages)
        return try await generateText(
            promptTokens: tokens,
            prefixCache: nil,
            maxTokens: 24,
            temperature: 0.0,
            topP: 1.0
        )
    }

    func generateStepB(
        setID: String,
        sentence: String,
        catalogRoot: URL,
        temperature: Float = 0.0,
        topP: Float = 1.0,
        reuseShotCache: Bool = false
    ) async throws -> String {
        let sysPrompt = try TrainedLayoutPrompt.systemPrompt(catalogRoot: catalogRoot)
        let userPrompt = try TrainedLayoutPrompt.stepBUser(setID: setID, sentence: sentence, catalogRoot: catalogRoot)
        let sysPrefix = try await ensureSystemPrefix(systemPrompt: sysPrompt)
        let fullTokens = try await prepareChatTokens(messages: [
            ("system", sysPrompt),
            ("user", userPrompt),
        ])

        if reuseShotCache {
            let shot = try await ensureShotPrefix(fullTokens: fullTokens, systemPrefix: sysPrefix)
            return try await generateText(
                promptTokens: fullTokens,
                shotPrefix: shot,
                maxTokens: 1400,
                temperature: temperature,
                topP: topP
            )
        } else {
            let tail = Array(fullTokens.dropFirst(sysPrefix.tokens.count))
            return try await generateText(
                promptTokens: tail,
                prefixCache: sysPrefix,
                maxTokens: 1400,
                temperature: temperature,
                topP: topP
            )
        }
    }

    func tokenizeStepB(setID: String, sentence: String, catalogRoot: URL) async throws -> (sysLength: Int, fullTokens: [Int]) {
        let sysPrompt = try TrainedLayoutPrompt.systemPrompt(catalogRoot: catalogRoot)
        let userPrompt = try TrainedLayoutPrompt.stepBUser(setID: setID, sentence: sentence, catalogRoot: catalogRoot)
        let sysPrefix = try await ensureSystemPrefix(systemPrompt: sysPrompt)
        let fullTokens = try await prepareChatTokens(messages: [
            ("system", sysPrompt),
            ("user", userPrompt),
        ])
        return (sysPrefix.tokens.count, fullTokens)
    }

    func averageAnswerLoss(
        items: [(promptTokens: [Int], answerTokens: [Int])],
        catalogRoot: URL
    ) async throws -> Double {
        let sysPrompt = try TrainedLayoutPrompt.systemPrompt(catalogRoot: catalogRoot)
        let sysPrefix = try await ensureSystemPrefix(systemPrompt: sysPrompt)
        var losses: [Double] = []
        losses.reserveCapacity(items.count)

        for item in items {
            try Task.checkCancellation()
            let matchesSys = item.promptTokens.starts(with: sysPrefix.tokens)
            let tailPrompt = matchesSys ? Array(item.promptTokens.dropFirst(sysPrefix.tokens.count)) : item.promptTokens
            let combined = tailPrompt + item.answerTokens
            guard tailPrompt.count >= 1, combined.count >= 2 else { continue }
            let inputTokens = Array(combined.dropLast())
            let answerTokens = item.answerTokens

            let ce: Double = await container.perform { ctx in
                let cache = matchesSys
                    ? sysPrefix.cache.map { $0.copy() }
                    : ctx.model.newCache(parameters: nil)
                var state = matchesSys ? sysPrefix.state : nil
                var allLogits: [MLXArray] = []
                var offset = 0
                while offset < inputTokens.count {
                    let end = min(offset + Self.prefillStepSize, inputTokens.count)
                    let chunk = MLXArray(Array(inputTokens[offset..<end]))[.newAxis]
                    let out = ctx.model(LMInput.Text(tokens: chunk), cache: cache, state: state)
                    state = out.state
                    allLogits.append(out.logits[0, 0..., 0...])
                    eval(out.logits, cache, Self.extractStateArrays(state))
                    offset = end
                }
                let joined = concatenated(allLogits, axis: 0)
                let ansLogits = joined[(tailPrompt.count - 1)..., 0...].asType(.float32)
                let targets = MLXArray(answerTokens)
                let loss = MLXNN.crossEntropy(logits: ansLogits, targets: targets, reduction: .mean)
                eval(loss)
                return Double(loss.item(Float.self))
            }
            losses.append(ce)
        }
        guard !losses.isEmpty else { return 0 }
        return losses.reduce(0, +) / Double(losses.count)
    }

    func firstDifferenceDetails(
        promptTokens: [Int],
        expectedAnswerTokens: [Int],
        actualText: String,
        catalogRoot: URL
    ) async throws -> TokenMismatchDetail? {
        let sysPrompt = try TrainedLayoutPrompt.systemPrompt(catalogRoot: catalogRoot)
        let sysPrefix = try await ensureSystemPrefix(systemPrompt: sysPrompt)

        return try await container.perform { ctx in
            let actualTokens = ctx.tokenizer.encode(text: actualText, addSpecialTokens: false)
            var mismatchIndex: Int?
            let limit = min(expectedAnswerTokens.count, actualTokens.count)
            for idx in 0..<limit {
                if expectedAnswerTokens[idx] != actualTokens[idx] {
                    mismatchIndex = idx
                    break
                }
            }
            if mismatchIndex == nil, expectedAnswerTokens.count != actualTokens.count {
                mismatchIndex = limit
            }
            guard let step = mismatchIndex else { return nil }

            let pyTok = step < expectedAnswerTokens.count ? expectedAnswerTokens[step] : -1
            let swTok = step < actualTokens.count ? actualTokens[step] : -1

            let matchesSys = promptTokens.starts(with: sysPrefix.tokens)
            let tailPrompt = matchesSys ? Array(promptTokens.dropFirst(sysPrefix.tokens.count)) : promptTokens
            let prefixForStep = tailPrompt + Array(expectedAnswerTokens.prefix(step))
            let cache = matchesSys
                ? sysPrefix.cache.map { $0.copy() }
                : ctx.model.newCache(parameters: nil)
            let initialState = matchesSys ? sysPrefix.state : nil
            let (logits, _) = try Self.prefillTokens(
                model: ctx.model,
                tokens: prefixForStep,
                cache: cache,
                state: initialState
            )
            let probs = softmax(logits.asType(.float32), axis: -1)
            eval(probs)
            let pSw = swTok >= 0 ? Double(probs[swTok].item(Float.self)) : 0.0
            let pPy = pyTok >= 0 ? Double(probs[pyTok].item(Float.self)) : 0.0
            let swText = swTok >= 0 ? ctx.tokenizer.decode(tokenIds: [swTok], skipSpecialTokens: false) : "<EOS>"
            let pyText = pyTok >= 0 ? ctx.tokenizer.decode(tokenIds: [pyTok], skipSpecialTokens: false) : "<EOS>"
            return TokenMismatchDetail(
                step: step,
                swiftToken: swTok,
                pythonToken: pyTok,
                swiftText: swText,
                pythonText: pyText,
                swiftProbForSwift: pSw,
                swiftProbForPython: pPy
            )
        }
    }

    func deriveStatements(sentence: String) async throws -> [String] {
        let prompt = """
        Here is one storyboard shot description:
        \(sentence)

        Write 4 to 6 short statements that must all be visibly true in a correct drawing of this shot. Cover: how many people and who; what each one is doing and their pose; what each one holds; the furniture or place they are at; which way they face or who they look at; the camera view (only if the description gives one); night or day (only if given).  Each statement is one plain sentence about one thing, true when the drawing is right.  Leave out feelings, sounds, and anything that can't be drawn.  One statement per line, no numbering.
        """
        let tokens = try await prepareChatTokens(messages: [("user", prompt)])
        let text = try await generateText(
            promptTokens: tokens,
            prefixCache: nil,
            maxTokens: 220,
            temperature: 0.0,
            topP: 1.0
        )
        let trimSet = CharacterSet(charactersIn: "-*• ")
        return text.components(separatedBy: .newlines).compactMap { line in
            let cleaned = line.trimmingCharacters(in: trimSet).trimmingCharacters(in: .whitespacesAndNewlines)
            let words = cleaned.split(whereSeparator: \.isWhitespace)
            return words.count > 2 ? cleaned : nil
        }.prefix(6).map { $0 }
    }

    func yesProbability(image: CGImage, statement: String) async throws -> Double {
        let probs = try await yesProbabilities(image: image, statements: [statement])
        return probs[0]
    }

    func yesProbabilities(image: CGImage, statements: [String]) async throws -> [Double] {
        guard !statements.isEmpty else { return [] }
        let visionPrepared = Self.prepareVisionPixels(image)
        let resized = visionPrepared?.cgImage ?? Self.resizeWidth640(image)
        let preamble = "This is a rough 3D storyboard frame with simple figures.  Is this true of the frame: "
        let yIds = yesTokenIds
        let nIds = noTokenIds

        let scoreLogits: @Sendable (MLXArray) -> Double = { logits in
            let l = logits.asType(.float32)
            let logProbs = l - logSumExp(l)
            let yArr = MLXArray(yIds)
            let nArr = MLXArray(nIds)
            let yesLogProb = logSumExp(logProbs.take(yArr, axis: 0))
            let noLogProb = logSumExp(logProbs.take(nArr, axis: 0))
            eval(yesLogProb, noLogProb)
            let y = Double(yesLogProb.item(Float.self))
            let n = Double(noLogProb.item(Float.self))
            return 1.0 / (1.0 + exp(n - y))
        }

        let promptText: @Sendable (String) -> String = { statement in
            "\(preamble)\(statement)\nAnswer with one word, Yes or No."
        }

        let withExactPixels: @Sendable (LMInput) -> LMInput = { lm in
            guard let visionPrepared,
                  let img = lm.image,
                  let frames = img.frames,
                  frames.count == 1,
                  frames[0].t == 1,
                  frames[0].h == visionPrepared.gridH,
                  frames[0].w == visionPrepared.gridW else {
                return lm
            }
            return LMInput(
                text: lm.text,
                image: .init(pixels: visionPrepared.pixels, frames: frames),
                video: lm.video
            )
        }

        return try await container.perform { ctx in
            try Task.checkCancellation()
            let ciImage = CIImage(cgImage: resized, options: [.colorSpace: NSNull()])

            if statements.count == 1 {
                let userInput = UserInput(
                    chat: [.user(promptText(statements[0]), images: [.ciImage(ciImage)])],
                    additionalContext: ["enable_thinking": false]
                )
                let lmInput = withExactPixels(try await ctx.processor.prepare(input: userInput))
                let cache = ctx.model.newCache(parameters: nil)
                let logits: MLXArray
                switch try ctx.model.prepare(lmInput, cache: cache, windowSize: nil) {
                case .logits(let out):
                    logits = out.logits[0, -1, 0...]
                case .tokens(let tokens):
                    let (last, _) = try Self.prefillTokens(
                        model: ctx.model,
                        tokens: tokens.tokens.asArray(Int.self),
                        cache: cache,
                        state: nil
                    )
                    logits = last
                }
                return [scoreLogits(logits)]
            }

            // Prepare each statement's text-only suffix cleanly by finding the longest common token prefix after `<|vision_end|>`.
            let firstInput = UserInput(
                chat: [.user(promptText(statements[0]), images: [.ciImage(ciImage)])],
                additionalContext: ["enable_thinking": false]
            )
            let firstLM = withExactPixels(try await ctx.processor.prepare(input: firstInput))
            let firstTokens = firstLM.text.tokens.asArray(Int.self)
            let visionEndId = ctx.tokenizer.convertTokenToId("<|vision_end|>") ?? 248_054
            let userPreambleTokens = try await ctx.processor.prepare(input: UserInput(
                chat: [.user(preamble)],
                additionalContext: ["enable_thinking": false]
            )).text.tokens.asArray(Int.self)

            var statementTokenLists: [[Int]] = []
            for stmt in statements {
                let textLM = try await ctx.processor.prepare(input: UserInput(
                    chat: [.user(promptText(stmt))],
                    additionalContext: ["enable_thinking": false]
                ))
                statementTokenLists.append(textLM.text.tokens.asArray(Int.self))
            }

            // Find the common prefix between `userPreambleTokens` and `statementTokenLists[0]` so we know where `user\n` ends
            // and check that `firstTokens` after `<|vision_end|>` matches that exact suffix.
            var textHeaderLen = 0
            while textHeaderLen < min(userPreambleTokens.count, statementTokenLists[0].count),
                  userPreambleTokens[textHeaderLen] == statementTokenLists[0][textHeaderLen] {
                textHeaderLen += 1
            }
            // Strip any trailing token from header that could merge across the boundary by backing up to end of `user\n`.
            let imStartId = ctx.tokenizer.convertTokenToId("<|im_start|>") ?? 248_049
            let baseIntroCount = statementTokenLists[0].prefix(textHeaderLen).count
            let preambleWordStart: Int = {
                guard let firstImStart = statementTokenLists[0].firstIndex(of: imStartId) else { return 0 }
                // `<|im_start|>`, `user`, `\n` is 3 tokens
                return min(firstImStart + 3, statementTokenLists[0].count)
            }()
            let commonTextPrefix = Array(statementTokenLists[0][preambleWordStart..<baseIntroCount])
            let vEndPos = firstTokens.firstIndex(of: visionEndId)

            var sharedPrefixLen: Int?
            var allSuffixes: [[Int]] = []
            if let vEndPos, !commonTextPrefix.isEmpty {
                let afterVision = vEndPos + 1
                let candidatePrefixLen = afterVision + commonTextPrefix.count
                if candidatePrefixLen <= firstTokens.count,
                   Array(firstTokens[afterVision..<candidatePrefixLen]) == commonTextPrefix {
                    var ok = true
                    for (idx, tokList) in statementTokenLists.enumerated() {
                        let expectedBody = Array(tokList[preambleWordStart...])
                        if idx == 0, Array(firstTokens[afterVision...]) != expectedBody {
                            ok = false
                            break
                        }
                        if expectedBody.count <= commonTextPrefix.count || !expectedBody.starts(with: commonTextPrefix) {
                            ok = false
                            break
                        }
                        allSuffixes.append(Array(expectedBody.dropFirst(commonTextPrefix.count)))
                    }
                    if ok {
                        sharedPrefixLen = candidatePrefixLen
                    }
                }
            }

            if let sharedPrefixLen, let img = firstLM.image {
                let prefixArray = MLXArray(Array(firstTokens[..<sharedPrefixLen]))[.newAxis]
                let prefixMask = MLXArray.ones(like: prefixArray).asType(.int8)
                let prefixLM = LMInput(
                    text: .init(tokens: prefixArray, mask: prefixMask),
                    image: img,
                    video: nil
                )
                let baseCache = ctx.model.newCache(parameters: nil)
                let baseState: LMOutput.State?
                switch try ctx.model.prepare(prefixLM, cache: baseCache, windowSize: nil) {
                case .logits(let out):
                    baseState = out.state
                    let stateArrays = Self.extractStateArrays(baseState)
                    eval(baseCache, stateArrays)
                case .tokens(let tokens):
                    let (_, st) = try Self.prefillTokens(
                        model: ctx.model,
                        tokens: tokens.tokens.asArray(Int.self),
                        cache: baseCache,
                        state: nil
                    )
                    baseState = st
                }

                var results: [Double] = []
                results.reserveCapacity(statements.count)
                for suffix in allSuffixes {
                    try Task.checkCancellation()
                    let cache = baseCache.map { $0.copy() }
                    let (logits, _) = try Self.prefillTokens(
                        model: ctx.model,
                        tokens: suffix,
                        cache: cache,
                        state: baseState
                    )
                    results.append(scoreLogits(logits))
                }
                return results
            }

            // Fallback: evaluate independently if tokenizer merged across `<|vision_end|>` boundary.
            var fallbackResults: [Double] = []
            fallbackResults.reserveCapacity(statements.count)
            for stmt in statements {
                try Task.checkCancellation()
                let userInput = UserInput(
                    chat: [.user(promptText(stmt), images: [.ciImage(ciImage)])],
                    additionalContext: ["enable_thinking": false]
                )
                let lmInput = try await ctx.processor.prepare(input: userInput)
                let cache = ctx.model.newCache(parameters: nil)
                let logits: MLXArray
                switch try ctx.model.prepare(lmInput, cache: cache, windowSize: nil) {
                case .logits(let out):
                    logits = out.logits[0, -1, 0...]
                case .tokens(let tokens):
                    let (last, _) = try Self.prefillTokens(
                        model: ctx.model,
                        tokens: tokens.tokens.asArray(Int.self),
                        cache: cache,
                        state: nil
                    )
                    logits = last
                }
                fallbackResults.append(scoreLogits(logits))
            }
            return fallbackResults
        }
    }

    // MARK: - Helpers

    private func ensureSystemPrefix(systemPrompt: String) async throws -> SystemPrefix {
        if let cachedSystem, cachedSystem.text == systemPrompt {
            return cachedSystem
        }
        let sysTokens = try await prepareSystemPrefixTokens(systemPrompt: systemPrompt)
        let built: SystemPrefix = try await container.perform { ctx in
            let cache = ctx.model.newCache(parameters: nil)
            let (_, state) = try Self.prefillTokens(
                model: ctx.model,
                tokens: sysTokens,
                cache: cache,
                state: nil
            )
            return SystemPrefix(text: systemPrompt, tokens: sysTokens, cache: cache, state: state)
        }
        cachedSystem = built
        return built
    }

    private func ensureShotPrefix(fullTokens: [Int], systemPrefix: SystemPrefix) async throws -> ShotPrefix {
        if let cachedShot, cachedShot.promptTokens == fullTokens {
            return cachedShot
        }
        guard fullTokens.count >= 1 else {
            throw SceneLayoutError.invalidChoices
        }
        let matchesSys = fullTokens.starts(with: systemPrefix.tokens)
        let tail = matchesSys ? Array(fullTokens.dropFirst(systemPrefix.tokens.count)) : fullTokens
        let built: ShotPrefix = try await container.perform { ctx in
            let baseCache = matchesSys
                ? systemPrefix.cache.map { $0.copy() }
                : ctx.model.newCache(parameters: nil)
            let baseState = matchesSys ? systemPrefix.state : nil
            let (lastLogits, nextState) = try Self.prefillTokens(
                model: ctx.model,
                tokens: tail,
                cache: baseCache,
                state: baseState
            )
            return ShotPrefix(promptTokens: fullTokens, cache: baseCache, state: nextState, lastLogits: lastLogits)
        }
        cachedShot = built
        return built
    }

    private func prepareSystemPrefixTokens(systemPrompt: String) async throws -> [Int] {
        try await container.perform { ctx in
            let probe = try await ctx.processor.prepare(input: UserInput(
                chat: [.system(systemPrompt), .user("X")],
                additionalContext: ["enable_thinking": false]
            ))
            let ids = probe.text.tokens.asArray(Int.self)
            guard let imStart = ctx.tokenizer.convertTokenToId("<|im_start|>"),
                  ids.count > 1,
                  let secondStart = ids.dropFirst().firstIndex(of: imStart) else {
                return ctx.tokenizer.encode(
                    text: "<|im_start|>system\n" + systemPrompt + "<|im_end|>\n",
                    addSpecialTokens: false
                )
            }
            return Array(ids[..<secondStart])
        }
    }

    private func prepareChatTokens(messages: [(String, String)]) async throws -> [Int] {
        try await container.perform { ctx in
            let chat = messages.map { role, content -> Chat.Message in
                role == "system" ? .system(content) : .user(content)
            }
            let input = try await ctx.processor.prepare(input: UserInput(
                chat: chat,
                additionalContext: ["enable_thinking": false]
            ))
            return input.text.tokens.asArray(Int.self)
        }
    }

    private func generateText(
        promptTokens: [Int],
        prefixCache: SystemPrefix?,
        maxTokens: Int,
        temperature: Float,
        topP: Float
    ) async throws -> String {
        guard maxTokens > 0 else { return "" }
        let eos = eosTokenIds

        return try await container.perform { ctx in
            try Task.checkCancellation()
            let sampler: LogitSampler = if temperature == 0 {
                ArgMaxSampler()
            } else {
                TopPSampler(temperature: temperature, topP: topP)
            }
            let cache = prefixCache?.cache.map { $0.copy() } ?? ctx.model.newCache(parameters: nil)
            let state = prefixCache?.state
            let (firstLogits, nextState) = try Self.prefillTokens(
                model: ctx.model,
                tokens: promptTokens,
                cache: cache,
                state: state
            )
            return try Self.sampleLoop(
                model: ctx.model,
                tokenizer: ctx.tokenizer,
                cache: cache,
                state: nextState,
                firstLogits: firstLogits,
                sampler: sampler,
                eosTokenIds: eos,
                maxTokens: maxTokens
            )
        }
    }

    private func generateText(
        promptTokens: [Int],
        shotPrefix: ShotPrefix,
        maxTokens: Int,
        temperature: Float,
        topP: Float
    ) async throws -> String {
        guard maxTokens > 0 else { return "" }
        let eos = eosTokenIds

        return try await container.perform { ctx in
            try Task.checkCancellation()
            let sampler: LogitSampler = if temperature == 0 {
                ArgMaxSampler()
            } else {
                TopPSampler(temperature: temperature, topP: topP)
            }
            let cache = shotPrefix.cache.map { $0.copy() }
            return try Self.sampleLoop(
                model: ctx.model,
                tokenizer: ctx.tokenizer,
                cache: cache,
                state: shotPrefix.state,
                firstLogits: shotPrefix.lastLogits,
                sampler: sampler,
                eosTokenIds: eos,
                maxTokens: maxTokens
            )
        }
    }

    private static func sampleLoop(
        model: any LanguageModel,
        tokenizer: any Tokenizer,
        cache: [any KVCache],
        state: LMOutput.State?,
        firstLogits: MLXArray,
        sampler: any LogitSampler,
        eosTokenIds: Set<Int>,
        maxTokens: Int
    ) throws -> String {
        var currentState = state
        var currentToken = sampler.sample(logits: firstLogits)
        asyncEval(currentToken)
        var generated: [Int] = []
        generated.reserveCapacity(min(maxTokens, 512))

        for step in 0..<maxTokens {
            try Task.checkCancellation()
            if step + 1 < maxTokens {
                let out = model(
                    LMInput.Text(tokens: currentToken.reshaped([1, 1])),
                    cache: cache,
                    state: currentState
                )
                currentState = out.state
                let nextToken = sampler.sample(logits: out.logits[0, -1, 0...])
                asyncEval(nextToken)

                let tokenId = currentToken.item(Int.self)
                if eosTokenIds.contains(tokenId) {
                    eval(nextToken)
                    break
                }
                generated.append(tokenId)
                currentToken = nextToken
            } else {
                let tokenId = currentToken.item(Int.self)
                if !eosTokenIds.contains(tokenId) {
                    generated.append(tokenId)
                }
            }
        }

        return tokenizer.decode(tokenIds: generated, skipSpecialTokens: true)
    }

    private static func attachLoRA(_ container: LoRAContainer, into model: any LanguageModel) throws {
        guard let loraModel = model as? LoRAModel else {
            throw ModelAdapterError.incompatibleModelType
        }
        let config = container.configuration
        let layers = loraModel.loraLayers.suffix(config.numLayers)
        let keys = config.loraParameters.keys ?? loraModel.loraDefaultKeys
        let rank = config.loraParameters.rank
        let scale = config.loraParameters.scale
        for layer in layers {
            var updates: [(String, Module)] = []
            for (key, child) in layer.namedModules() where keys.contains(key) {
                if let qLinear = child as? QuantizedLinear {
                    updates.append((key, PrecisionMatchedQLoRALinear(linear: qLinear, rank: rank, scale: scale)))
                } else if let linear = child as? Linear {
                    updates.append((key, PrecisionMatchedLoRALinear(linear: linear, rank: rank, scale: scale)))
                }
            }
            if !updates.isEmpty {
                layer.update(modules: .unflattened(updates))
            }
        }
        try model.update(parameters: container.parameters, verify: .noUnusedKeys)
    }

    private static func prefillTokens(
        model: any LanguageModel,
        tokens: [Int],
        cache: [any KVCache],
        state: LMOutput.State?
    ) throws -> (lastLogits: MLXArray, state: LMOutput.State?) {
        guard !tokens.isEmpty else {
            throw SceneLayoutError.invalidChoices
        }
        var currentState = state
        var index = 0
        while index < tokens.count {
            try Task.checkCancellation()
            let end = min(index + prefillStepSize, tokens.count)
            let chunk = MLXArray(Array(tokens[index..<end]))[.newAxis]
            let out = model(LMInput.Text(tokens: chunk), cache: cache, state: currentState)
            currentState = out.state
            let stateArrays = extractStateArrays(currentState)
            if end == tokens.count {
                let lastLogits = out.logits[0, -1, 0...]
                eval(lastLogits, cache, stateArrays)
                return (lastLogits, currentState)
            }
            eval(cache, stateArrays)
            index = end
        }
        throw SceneLayoutError.invalidChoices
    }

    private static func extractStateArrays(_ state: LMOutput.State?) -> [MLXArray] {
        guard let state,
              let contents = Mirror(reflecting: state).descendant("contents") as? [String: Any] else {
            return []
        }
        return contents.values.compactMap { $0 as? MLXArray }
    }

    private static func uniqueFirstTokens(_ words: [String], tokenizer: any Tokenizer) -> [Int] {
        var ids = Set<Int>()
        for word in words {
            if let first = tokenizer.encode(text: word, addSpecialTokens: false).first {
                ids.insert(first)
            }
        }
        return ids.sorted()
    }

    private static func loadLoRAContainer(adapterDirectory: URL?) throws -> LoRAContainer? {
        if let adapterDirectory {
            return try LoRAContainer.from(directory: adapterDirectory)
        }
        let bundle = Bundle.main
        if let configURL = bundle.url(forResource: "SceneLayoutAdapter", withExtension: "json"),
           let weightsURL = bundle.url(forResource: "SceneLayoutAdapter", withExtension: "safetensors") {
            return try loadLoRAContainer(configURL: configURL, weightsURL: weightsURL)
        }
        let fm = FileManager.default
        let exeDir = Bundle.main.executableURL?.deletingLastPathComponent()
        let repoResources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        let candidates: [URL] = [
            Localization.resourceRoot,
            Bundle.main.resourceURL,
            Bundle.main.bundleURL.appendingPathComponent("SceneSketch.app/Contents/Resources", isDirectory: true),
            exeDir?.appendingPathComponent("SceneSketch.app/Contents/Resources", isDirectory: true),
            repoResources,
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources", isDirectory: true),
            exeDir?.appendingPathComponent("Resources", isDirectory: true),
        ].compactMap { $0 }
        for dir in candidates {
            let cfg = dir.appendingPathComponent("SceneLayoutAdapter.json")
            let wt = dir.appendingPathComponent("SceneLayoutAdapter.safetensors")
            if fm.fileExists(atPath: cfg.path), fm.fileExists(atPath: wt.path) {
                return try loadLoRAContainer(configURL: cfg, weightsURL: wt)
            }
        }
        return nil
    }

    private static func loadLoRAContainer(configURL: URL, weightsURL: URL) throws -> LoRAContainer {
        let cfgData = try Data(contentsOf: configURL)
        let cfg = try JSONDecoder().decode(LoRAConfiguration.self, from: cfgData)
        let weights = try MLX.loadArrays(url: weightsURL)
        let params = ModuleParameters.unflattened(weights)
        return LoRAContainer(configuration: cfg, parameters: params)
    }

    private struct PreparedVisionPixels: @unchecked Sendable {
        let cgImage: CGImage
        let pixels: MLXArray
        let gridH: Int
        let gridW: Int
    }

    private static func bicubicKernel(_ x: Double) -> Double {
        let ax = abs(x)
        if ax < 1.0 { return ((1.5 * ax - 2.5) * ax) * ax + 1.0 }
        if ax < 2.0 { return ((-0.5 * ax + 2.5) * ax - 4.0) * ax + 2.0 }
        return 0.0
    }

    private static func resamplePlan(srcLen: Int, dstLen: Int) -> [(start: Int, weights: [Double])] {
        let scale = Double(srcLen) / Double(dstLen)
        let filterScale = max(1.0, scale)
        let support = 2.0 * filterScale
        return (0..<dstLen).map { i in
            let center = (Double(i) + 0.5) * scale
            let xmin = max(0, Int(floor(center - support + 0.5)))
            let xmax = min(srcLen, Int(ceil(center + support + 0.5)))
            var ws = [Double]()
            ws.reserveCapacity(max(1, xmax - xmin))
            var sum = 0.0
            for j in xmin..<xmax {
                let w = bicubicKernel((Double(j) + 0.5 - center) / filterScale)
                ws.append(w)
                sum += w
            }
            if sum > 0 {
                for k in ws.indices { ws[k] /= sum }
            }
            return (xmin, ws)
        }
    }

    private static func bicubicResampleRGB(_ src: [UInt8], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [UInt8] {
        if srcW == dstW && srcH == dstH { return src }
        let xPlan = resamplePlan(srcLen: srcW, dstLen: dstW)
        let yPlan = resamplePlan(srcLen: srcH, dstLen: dstH)
        var horiz = [Double](repeating: 0.0, count: srcH * dstW * 3)
        for y in 0..<srcH {
            let rowBase = y * srcW * 3
            let dstRow = y * dstW * 3
            for x in 0..<dstW {
                let (xmin, ws) = xPlan[x]
                var r = 0.0, g = 0.0, b = 0.0
                for (k, w) in ws.enumerated() {
                    let off = rowBase + (xmin + k) * 3
                    r += Double(src[off]) * w
                    g += Double(src[off + 1]) * w
                    b += Double(src[off + 2]) * w
                }
                let out = dstRow + x * 3
                horiz[out] = r
                horiz[out + 1] = g
                horiz[out + 2] = b
            }
        }
        var dst = [UInt8](repeating: 0, count: dstH * dstW * 3)
        for y in 0..<dstH {
            let (ymin, ws) = yPlan[y]
            let dstRow = y * dstW * 3
            for x in 0..<dstW {
                var r = 0.0, g = 0.0, b = 0.0
                for (k, w) in ws.enumerated() {
                    let off = ((ymin + k) * dstW + x) * 3
                    r += horiz[off] * w
                    g += horiz[off + 1] * w
                    b += horiz[off + 2] * w
                }
                let out = dstRow + x * 3
                dst[out] = UInt8(min(255, max(0, Int(r.rounded()))))
                dst[out + 1] = UInt8(min(255, max(0, Int(g.rounded()))))
                dst[out + 2] = UInt8(min(255, max(0, Int(b.rounded()))))
            }
        }
        return dst
    }

    private static func smartResizeSize(height: Int, width: Int, factor: Int = 32, minPixels: Int = 65_536, maxPixels: Int = 16_777_216) -> (height: Int, width: Int) {
        var hBar = max(factor, Int((Double(height) / Double(factor)).rounded()) * factor)
        var wBar = max(factor, Int((Double(width) / Double(factor)).rounded()) * factor)
        if hBar * wBar > maxPixels {
            let beta = sqrt(Double(height * width) / Double(maxPixels))
            hBar = max(factor, Int(floor(Double(height) / beta / Double(factor))) * factor)
            wBar = max(factor, Int(floor(Double(width) / beta / Double(factor))) * factor)
        } else if hBar * wBar < minPixels {
            let beta = sqrt(Double(minPixels) / Double(height * width))
            hBar = max(factor, Int(ceil(Double(height) * beta / Double(factor))) * factor)
            wBar = max(factor, Int(ceil(Double(width) * beta / Double(factor))) * factor)
        }
        return (hBar, wBar)
    }

    private static func prepareVisionPixels(_ image: CGImage) -> PreparedVisionPixels? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let srcCtx = CGContext(
                  data: nil,
                  width: srcW,
                  height: srcH,
                  bitsPerComponent: 8,
                  bytesPerRow: srcW * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ),
              let srcData = srcCtx.data else {
            return nil
        }
        srcCtx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        let rgba = srcData.bindMemory(to: UInt8.self, capacity: srcW * srcH * 4)
        var rgb = [UInt8](repeating: 0, count: srcW * srcH * 3)
        for idx in 0..<(srcW * srcH) {
            rgb[idx * 3] = rgba[idx * 4]
            rgb[idx * 3 + 1] = rgba[idx * 4 + 1]
            rgb[idx * 3 + 2] = rgba[idx * 4 + 2]
        }

        let w640 = 640
        let h640 = max(1, Int((640.0 * Double(srcH) / Double(srcW)).rounded()))
        let rgb640 = bicubicResampleRGB(rgb, srcW: srcW, srcH: srcH, dstW: w640, dstH: h640)

        let (tH, tW) = smartResizeSize(height: h640, width: w640)
        let rgbTarget = bicubicResampleRGB(rgb640, srcW: w640, srcH: h640, dstW: tW, dstH: tH)

        var rgba640 = [UInt8](repeating: 255, count: w640 * h640 * 4)
        for idx in 0..<(w640 * h640) {
            rgba640[idx * 4] = rgb640[idx * 3]
            rgba640[idx * 4 + 1] = rgb640[idx * 3 + 1]
            rgba640[idx * 4 + 2] = rgb640[idx * 3 + 2]
        }
        guard let provider = CGDataProvider(data: Data(rgba640) as CFData),
              let cg640 = CGImage(
                  width: w640,
                  height: h640,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: w640 * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        let floats = rgbTarget.map { Float($0) / 127.5 - 1.0 }
        let arr = MLXArray(floats, [1, tH, tW, 3]).transposed(0, 3, 1, 2)
        let temporal = tiled(arr, repetitions: [2, 1, 1, 1])
        let patchSize = 16
        let mergeSize = 2
        let gridH = tH / patchSize
        let gridW = tW / patchSize
        let patches = temporal
            .reshaped(1, 2, 3, gridH / mergeSize, mergeSize, patchSize, gridW / mergeSize, mergeSize, patchSize)
            .transposed(0, 3, 6, 4, 7, 2, 1, 5, 8)
            .reshaped(gridH * gridW, 3 * 2 * patchSize * patchSize)
        return PreparedVisionPixels(cgImage: cg640, pixels: patches, gridH: gridH, gridW: gridW)
    }

    private static func resizeWidth640(_ image: CGImage) -> CGImage {
        prepareVisionPixels(image)?.cgImage ?? image
    }

    private static func fixVisionGELU(_ model: any LanguageModel) {
        let updates = ModuleChildren.unflattened(
            model.leafModules().flattened().compactMap { key, mod -> (String, Module)? in
                guard key.hasPrefix("vision_tower.blocks."),
                      key.hasSuffix(".mlp.act"),
                      let gelu = mod as? GELU,
                      gelu.approximation == .fast else {
                    return nil
                }
                return (key, GELU(approximation: .tanh))
            }
        )
        _ = model.update(modules: updates)
    }
}

private final class PrecisionMatchedLoRALinear: Linear, LoRALayer {
    let scale: Float
    var loraEnabled: Bool = true
    @ParameterInfo(key: "lora_a") var loraA: MLXArray
    @ParameterInfo(key: "lora_b") var loraB: MLXArray

    init(linear: Linear, rank: Int, scale: Float) {
        self.scale = scale
        let (outputDimensions, inputDimensions) = linear.shape
        self._loraA.wrappedValue = MLXArray.zeros([inputDimensions, rank], dtype: .float16)
        self._loraB.wrappedValue = MLXArray.zeros([rank, outputDimensions], dtype: .float16)
        super.init(weight: linear.weight, bias: linear.bias)
        freeze()
    }

    func fused() -> Module {
        let dtype = weight.dtype
        let loraB = (scale * loraB.T).asType(dtype)
        let loraA = loraA.T.asType(dtype)
        return Linear(weight: weight + matmul(loraB, loraA), bias: bias)
    }

    override func callAsFunction(_ x: MLXArray) -> MLXArray {
        let y = super.callAsFunction(x.asType(weight.dtype))
        if !loraEnabled { return y }
        let z = matmul(matmul(x, self.loraA), self.loraB)
        return y + (scale * z).asType(x.dtype)
    }
}

private final class PrecisionMatchedQLoRALinear: QuantizedLinear, LoRALayer {
    let scale: Float
    var loraEnabled: Bool = true
    @ParameterInfo(key: "lora_a") var loraA: MLXArray
    @ParameterInfo(key: "lora_b") var loraB: MLXArray

    init(linear: QuantizedLinear, rank: Int, scale: Float) {
        self.scale = scale
        let (outputDimensions, inputDimensions) = linear.shape
        self._loraA.wrappedValue = MLXArray.zeros([inputDimensions, rank], dtype: .float16)
        self._loraB.wrappedValue = MLXArray.zeros([rank, outputDimensions], dtype: .float16)
        super.init(
            weight: linear.weight,
            bias: linear.bias,
            scales: linear.scales,
            biases: linear.biases,
            groupSize: linear.groupSize,
            bits: linear.bits,
            mode: linear.mode
        )
        freeze()
    }

    func fused() -> Module {
        let weight = MLX.dequantized(
            self.weight,
            scales: scales,
            biases: biases,
            groupSize: groupSize,
            bits: bits,
            mode: mode
        )
        let dtype = weight.dtype
        let loraB = (scale * loraB.T).asType(dtype)
        let loraA = loraA.T.asType(dtype)
        return QuantizedLinear(
            weight: weight + matmul(loraB, loraA),
            bias: bias,
            groupSize: groupSize,
            bits: bits
        )
    }

    override func callAsFunction(_ x: MLXArray) -> MLXArray {
        let y = super.callAsFunction(x.asType(scales.dtype))
        if !loraEnabled { return y }
        let z = matmul(matmul(x, self.loraA), self.loraB)
        return y + (scale * z).asType(x.dtype)
    }
}
