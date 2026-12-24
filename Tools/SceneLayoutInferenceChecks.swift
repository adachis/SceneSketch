import Cmlx
import Foundation
import MLX
import MLXLMCommon
import MLXNN

enum SceneLayoutInferenceChecks {
    private struct TextInput: UserInputProcessor, Tokenizer {
        var bosToken: String? { nil }
        var eosToken: String? { "end" }
        var unknownToken: String? { nil }

        func encode(text: String, addSpecialTokens: Bool) -> [Int] {
            let bytes = Array(text.utf8)
            if bytes.count == 2, bytes[0] == 32, (65...90).contains(bytes[1]) { return [Int(bytes[1] - 65)] }
            return bytes.map { Int($0) + 32 }
        }

        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
        func convertTokenToId(_ token: String) -> Int? { token == "end" ? 26 : nil }
        func convertIdToToken(_ id: Int) -> String? { id == 26 ? "end" : nil }
        func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                               additionalContext: [String: any Sendable]?) throws -> [Int] {
            encode(text: messages.compactMap { $0["content"] as? String }.joined(separator: "\n"), addSpecialTokens: false)
        }
        func prepare(input: UserInput) throws -> LMInput {
            let text = input.prompt.description.precomposedStringWithCanonicalMapping
            return .init(tokens: MLXArray(encode(text: text, addSpecialTokens: false)))
        }
    }

    private final class Embeddings: Module {
        @ModuleInfo(key: "embed_tokens") var tokens: Embedding

        init(weight: MLXArray) { _tokens.wrappedValue = Embedding(weight: weight) }
    }

    private final class Model: Module, LanguageModel {
        @ModuleInfo(key: "lm_head") var head: Linear?
        @ModuleInfo(key: "model") var body: Embeddings?
        private let id: Int
        private static let owner = LMOutput.Key<Int>("owner")
        private static let carry = LMOutput.Key<MLXArray>("carry")
        private(set) var prefixOwners: [Int] = []
        private(set) var widths: [Int] = []
        private(set) var carryReadiness: [Bool] = []

        init(id: Int, tied: Bool, quantized: Bool) {
            self.id = id
            let rowScores = (0..<32).map { Float($0 == 26 ? 4 : $0 == 1 ? 2 : 0) }
            let weight = repeated(MLXArray(rowScores).reshaped([32, 1]), count: 32, axis: 1)
            if tied {
                _body.wrappedValue = Embeddings(weight: weight)
            } else {
                let linear = Linear(weight: weight)
                _head.wrappedValue = quantized
                    ? linear.toQuantized(groupSize: 32, bits: 4, mode: .affine) as? Linear : linear
            }
        }

        func newCache(parameters: GenerateParameters?) -> [any KVCache] { [] }

        func prepare(_ input: LMInput, cache: [any KVCache], windowSize: Int?) throws -> PrepareResult {
            .logits(self(input.text, cache: cache, state: nil))
        }

        func callAsFunction(_ input: LMInput.Text, cache: [any KVCache]?, state: LMOutput.State?) -> LMOutput {
            if let owner = state?[Self.owner] { prefixOwners.append(owner) }
            let carried = state?[Self.carry] ?? MLXArray(Float(1))
            if state != nil {
                var available = false
                carryReadiness.append(_mlx_array_is_available(&available, carried.ctx) == 0 && available)
            }
            let hidden = MLXArray.ones([1, input.tokens.size, 32]) * carried
            let logits = head?(hidden) ?? body!.tokens.asLinear(hidden)
            widths.append(logits.dim(-1))
            var next = LMOutput.State()
            next[Self.owner] = id
            next[Self.carry] = carried + MLXArray(Float(1))
            return .init(logits: logits, state: next)
        }
    }

    private static func container(id: Int = 1, tied: Bool = false, quantized: Bool = false) -> ModelContainer {
        let text = TextInput()
        return ModelContainer(context: .init(configuration: .init(id: "test"), model: Model(id: id, tied: tied, quantized: quantized),
                                             processor: text, tokenizer: text))
    }

    private static let setContext = "Choose a physical stand-in for the screenplay location.\nPeriod: modern\nHeading: INT. WORKPLACE"
    private static let blockingContext = "Block the visible action.\nPeriod: modern\nSet: Office\nCast:\nAlice\nAction: Alice enters."
    private static let menu = [LayoutSlot("Where?", ["office", "kitchen"])]

    private static func choose(_ model: ModelContainer, _ context: String = setContext,
                               _ slots: [LayoutSlot] = menu, scratchpad: Bool = false) async throws -> LayoutInferenceMetrics {
        let counter = LayoutInferenceMetrics.Counter()
        let answers = try await LayoutInferenceMetrics.$current.withValue(counter) {
            try await SceneLayoutModel.choose(with: model, context: context, slots: slots, scratchpad: scratchpad)
        }
        try expect(answers == [slots[0].options.last!], "The decoder chose an unexpected option")
        return counter.snapshot
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "SceneLayoutInference", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    @MainActor
    static func run() async throws {
        let checks: [(String, () async throws -> Void)] = [
            ("02 Model identity and exact prefix", {
                let first = container(id: 1)
                let second = container(id: 2)
                try await SceneLayoutModel.$promptCache.withValue(SceneLayoutModel.PromptCache()) {
                    _ = try await choose(first)
                    _ = try await choose(second)
                    let owners = await second.perform { ($0.model as! Model).prefixOwners }
                    try expect(owners == [2], "A model consumed state from a different model with identical tokens")

                    _ = try await choose(second, setContext.replacingOccurrences(of: "modern", with: "Café"))
                    let changed = try await choose(second, setContext.replacingOccurrences(of: "modern", with: "Cafe\u{301}"))
                    let same = try await choose(second, setContext.replacingOccurrences(of: "modern", with: "Cafe\u{301}"))
                    try expect(changed.cachedTokens == 0 && same.cachedTokens > 0, "The shared prefix must match the exact text")
                }
            }),
            ("03 Catalog invalidation clears warm prefixes", {
                let model = container()
                try await SceneLayoutModel.$promptCache.withValue(SceneLayoutModel.PromptCache()) {
                    _ = try await choose(model)
                    let warm = try await choose(model)
                    try expect(warm.cachedTokens > 0, "The second request should reuse its prefix")
                    Scene3DCatalogStore.shared.invalidate()
                    let cold = try await choose(model)
                    try expect(cold.cachedTokens == 0, "A catalog change left a warm prefix behind")
                }
            }),
            ("04 Prefill metrics when no decoding is needed", {
                let model = container()
                try await SceneLayoutModel.$promptCache.withValue(SceneLayoutModel.PromptCache()) {
                    let fixed = try await choose(model, setContext, [LayoutSlot("Where?", ["office"])])
                    try expect(fixed.prefilledTokens > 0, "The fixture must actually prefill a prefix")
                    try expect(fixed.cachedTokens == 0 && fixed.promptTokens == fixed.prefilledTokens,
                               "A deterministic answer must count the tokens actually processed without negative cache credits")
                }
            }),
            ("04 Prefix state is ready before decoding", {
                let model = container()
                try await SceneLayoutModel.$promptCache.withValue(SceneLayoutModel.PromptCache()) {
                    _ = try await choose(model)
                    _ = try await choose(model)
                }
                let readiness = await model.perform { ($0.model as! Model).carryReadiness }
                try expect(readiness == [true, true], "Both fresh and reused prefix state must contain evaluated tensors")
            }),
            ("05 Screenplay text cannot evict the blocking prefix", {
                let model = container()
                try await SceneLayoutModel.$promptCache.withValue(SceneLayoutModel.PromptCache()) {
                    _ = try await choose(model, blockingContext)
                    _ = try await choose(model, setContext + "\nFirst shot: Alice reads a poster:\nCast:\nAlice, Bob.")
                    let blocking = try await choose(model, blockingContext)
                    try expect(blocking.cachedTokens > 0, "A Cast: line in screenplay text evicted the blocking prefix")
                }
            }),
            ("06 Restrict output for scratchpad and plain heads", {
                let quantized = container(quantized: true)
                _ = try await choose(quantized, scratchpad: true)
                let scratch = await quantized.perform { ($0.model as! Model).widths }
                try expect(scratch.first == 32 && scratch.last == 26, "Scratchpad needs full logits, and answer decoding needs only 26 rows")
                for tied in [false, true] {
                    let model = container(tied: tied)
                    _ = try await choose(model)
                    let widths = await model.perform { ($0.model as! Model).widths }
                    try expect(widths == [26], "A plain output layer did not restrict answer projection")
                }
            }),
        ]
        var failures = 0
        for (name, check) in checks {
            do { try await check(); print("PASS: \(name)") }
            catch { failures += 1; print("FAIL: \(name): \(error.localizedDescription)") }
        }
        try expect(failures == 0, "\(failures) inference regression checks failed")
    }
}
