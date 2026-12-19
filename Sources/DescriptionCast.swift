import Foundation
import CryptoKit

struct DescriptionPerson: Decodable, Sendable {
    let mention: String
    let count: Int?
    let appearance: String?
}

enum DescriptionCast {
    static func characters(
        in action: String, detected: [DescriptionPerson], known: [StoryEntity], group: UUID
    ) -> [StoryEntity] {
        var characters = known
        var seen = Set(known.map { $0.name.normalizedName })
        let trimmed = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        for person in detected {
            guard characters.count < 12 else { break }
            let mention = person.mention.trimmingCharacters(in: trimmed)
            let name = mention.replacingOccurrences(of: #"(?i)^(?:a|an|the|one|two|three|four|five|six|[1-9][0-9]?)\s+"#,
                                                     with: "", options: .regularExpression)
            let key = name.normalizedName
            guard !key.isEmpty, mention.count <= 100,
                  let mentionRange = action.range(of: SceneLayoutRules.namePattern(mention, among: []),
                                                  options: [.regularExpression, .caseInsensitive]),
                  !known.contains(where: { isAlias(key, for: $0.name.normalizedName) }),
                  seen.insert(key).inserted else { continue }

            let afterMention = action[mentionRange.upperBound...]
            let parenthetical = afterMention.range(of: #"^\s*\([^)]{1,100}\)"#, options: .regularExpression)
                .map { String(afterMention[$0]) } ?? ""
            var appearance = mention + " " + parenthetical + " " + String((person.appearance ?? "").prefix(200))
            if let age = AgeRemap.detectedAge(in: appearance) {
                appearance += ", \(age) years old"
            } else if let digits = parenthetical.range(of: #"(?<=\()\s*[0-9]{1,2}(?=[, )])"#, options: .regularExpression),
                      let age = Int(parenthetical[digits].trimmingCharacters(in: .whitespaces)), age > 0 {
                appearance += ", \(age) years old"
            } else {
                if SceneLayoutRules.matches(#"(?i)\b(?:kids?|child(?:ren)?|boys?|girls?)\b"#, mention) {
                    appearance += ", 9 years old"
                } else if SceneLayoutRules.matches(#"(?i)\b(?:teenagers?|teens?)\b"#, mention) {
                    appearance += ", 16 years old"
                } else if SceneLayoutRules.matches(#"(?i)\b(?:elderly|old|aged)\b"#, mention) {
                    appearance += ", 70 years old"
                }
            }
            for index in 0..<min(12 - characters.count, max(1, person.count ?? 1)) {
                let digest = Array(SHA256.hash(data: Data("\(group.uuidString)/\(key)/\(index)".utf8)).prefix(16))
                let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                                     digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
                let label = index == 0 ? name : "\(name) #\(index + 1)"
                characters.append(StoryEntity(id: id, kind: .character, name: label, description: appearance))
            }
        }
        return characters
    }

    private static func isAlias(_ mention: String, for name: String) -> Bool {
        let parts = name.split(separator: " ")
        return mention == name || (parts.count > 1 && (parts.first.map(String.init) == mention || parts.last.map(String.init) == mention))
    }
}
