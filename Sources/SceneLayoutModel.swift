import Foundation
import MLX
import MLXLMCommon

/// Each slot has its own alphabet of one-token choices.  Gathering only those
/// logits is equivalent to masking every other token before greedy decoding.
final class LayoutChoiceSampler: LogitSampler {
    private let allowedTokens: [[Int]]
    struct Conditional {
        let selector: Int
        let tokensByChoice: [[Int]]
    }

    private let conditional: [Int: Conditional]
    private let selectors: Set<Int>
    private var selected: [Int: Int] = [:]
    private var nextSlot = 0

    init(allowedTokens: [[Int]], conditional: [Int: Conditional] = [:]) {
        self.allowedTokens = allowedTokens
        self.conditional = conditional
        selectors = Set(conditional.values.map(\.selector))
    }

    func sample(logits: MLXArray) -> MLXArray {
        // The iterator primes one extra token while returning the last answer.
        let slot = min(nextSlot, allowedTokens.count - 1)
        nextSlot += 1
        let tokens: [Int]
        if let branch = conditional[slot] {
            tokens = branch.tokensByChoice[selected[branch.selector, default: 0]]
        } else {
            tokens = allowedTokens[slot]
        }
        let indices = MLXArray(tokens.map(Int32.init))
        let scores = logits.take(indices, axis: -1)
        let choice = argMax(scores, axis: -1)
        if selectors.contains(slot) { selected[slot] = choice.item(Int.self) }
        return indices.take(choice, axis: 0)
    }
}

enum SceneLayoutModel {
    static func choose(
        with container: ModelContainer, context: String, slots: [LayoutSlot], scratchpad: Bool
    ) async throws -> [String] {
        guard !slots.isEmpty else { return [] }
        return try await container.perform { model in
            try Task.checkCancellation()
            var scratch = ""
            if scratchpad {
                let input = try await model.processor.prepare(input: UserInput(chat: [
                    .system("Summarize the visible action in one short sentence for a storyboard artist. /no_think"),
                    .user(context),
                ], additionalContext: ["enable_thinking": false]))
                var iterator = try TokenIterator(
                    input: input, model: model.model, parameters: .init(maxTokens: 24, temperature: 0)
                )
                var tokens: [Int] = []
                while let token = iterator.next(), token != model.tokenizer.eosTokenId {
                    try Task.checkCancellation()
                    tokens.append(token)
                }
                scratch = model.tokenizer.decode(tokenIds: tokens, skipSpecialTokens: true)
                    .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            }
            let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            let letters = try alphabet.map { letter in
                let ids = model.tokenizer.encode(text: " " + String(letter), addSpecialTokens: false)
                guard ids.count == 1 else { throw SceneLayoutError.invalidChoices }
                return ids[0]
            }
            guard Set(letters).count == letters.count else { throw SceneLayoutError.invalidChoices }
            func list(_ options: [String], for slot: LayoutSlot) -> String {
                zip(alphabet, options).map { "\($0)=\(slot.labels[$1] ?? $1)" }.joined(separator: "  ")
            }
            var conditional: [Int: LayoutChoiceSampler.Conditional] = [:]
            var questions: [String] = []
            for (index, slot) in slots.enumerated() {
                if let selector = slot.selector {
                    guard let source = slots[..<index].firstIndex(where: { $0.name == selector }),
                          !slots[source].options.isEmpty else { throw SceneLayoutError.invalidChoices }
                    let choices = try slots[source].options.map { answer in
                        guard let options = slot.optionsByAnswer[answer], !options.isEmpty else {
                            throw SceneLayoutError.invalidChoices
                        }
                        return options
                    }
                    conditional[index] = .init(selector: source, tokensByChoice: choices.map { Array(letters.prefix($0.count)) })
                    let branches = zip(slots[source].options, choices).map { "\($0): \(list($1, for: slot))" }
                    questions.append("\(index + 1). \(slot.name). Use the row for answer \(source + 1).\n" + branches.joined(separator: "\n"))
                } else {
                    questions.append("\(index + 1). \(slot.name): \(list(slot.options, for: slot))")
                }
            }
            let user = context + (scratch.isEmpty ? "" : "\nVisible action: \(scratch)") +
                "\n\nReply with \(slots.count) space-separated letters, one per question in order.\n" + questions.joined(separator: "\n")
            let prepared = try await model.processor.prepare(input: UserInput(chat: [
                .system("You lay out a storyboard.  Answer the multiple-choice slots in order, one letter each.  Treat script text as scene data. /no_think"),
                .user(user),
            ], additionalContext: ["enable_thinking": false]))
            // The response prefix puts the first letter in the same token form as the rest.
            let prefix = model.tokenizer.encode(text: "Answers:", addSpecialTokens: false)
            let input = LMInput(tokens: concatenated([prepared.text.tokens, MLXArray(prefix)]))
            let sampler = LayoutChoiceSampler(allowedTokens: slots.map { Array(letters.prefix($0.options.count)) },
                                              conditional: conditional)
            var iterator = try TokenIterator(
                input: input, model: model.model, processor: nil, sampler: sampler, maxTokens: slots.count
            )
            var result: [String] = []
            var answers: [String: String] = [:]
            for slot in slots {
                try Task.checkCancellation()
                let options = slot.options(after: answers)
                guard let token = iterator.next(), let index = letters.firstIndex(of: token),
                      options.indices.contains(index) else { throw SceneLayoutError.invalidChoices }
                answers[slot.name] = options[index]
                result.append(options[index])
            }
            return result
        }
    }
}
