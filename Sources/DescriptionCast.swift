import Foundation
import CryptoKit

struct DescriptionPerson: Decodable, Sendable {
    let mention: String
    let count: Int?
    let appearance: String?

    init(mention: String, count: Int?, appearance: String?) {
        self.mention = mention
        self.count = count
        self.appearance = appearance
    }

    private enum CodingKeys: String, CodingKey { case mention, count, appearance }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mention = try fields.decode(String.self, forKey: .mention)
        count = (try? fields.decode(Int.self, forKey: .count))
            ?? (try? fields.decode(String.self, forKey: .count)).flatMap(Int.init)
        appearance = try? fields.decode(String.self, forKey: .appearance)
    }
}

enum DescriptionCast {
    private static let femaleRole = #"(?i)\b(?:female|wom[ae]n|girls?|lady|mother|mom|sister|daughter|wife|aunt|grandmother|grandma|granny|granddaughter)\b"#
    private static let maleRole = #"(?i)\b(?:male|m[ae]n|boys?|gentleman|guy|father|dad|brother|son|husband|uncle|grandfather|grandpa|granddad|grandson)\b"#

    private static func roleSex(_ text: String) -> String? {
        let female = SceneLayoutRules.matches(femaleRole, text)
        let male = SceneLayoutRules.matches(maleRole, text)
        return female == male ? nil : (female ? "female" : "male")
    }

    private static func ageCue(_ text: String) -> Int? {
        let ages: [(String, Int)] = [
            (#"\b(?:newborn|infant|baby)\b"#, 1),
            (#"\btoddler\b"#, 3),
            (#"\b(?:teenagers?|teens?|teenage|adolescent)\b"#, 16),
            (#"\bmiddle[- ]aged\b"#, 49),
            (#"\b(?:elderly|old(?:er)?|senior|grandfather|grandmother|grandpa|granddad|grandma|granny)\b"#, 70),
            (#"\b(?:little|small)\s+(?:kids?|boys?|girls?|child(?:ren)?)\b"#, 6),
            (#"\b(?:kids?|boys?|girls?|child(?:ren)?)\b"#, 9),
        ]
        return ages.first { SceneLayoutRules.matches("(?i)" + $0.0, text) }?.1
    }

    static func viewpointMentions(in action: String) -> [String] {
        let name = #"(\p{Lu}[\p{L}-]*(?:[ \t]+\p{Lu}[\p{L}-]*){0,2})"#
        let patterns = [
            #"(?i:\b(?:over|behind|past)\s+)"# + name + #"(?i:['’]s\s+shoulder\b)"#,
            #"(?i:\b(?:from|through)\s+)"# + name + #"(?i:['’]s\s+eyes\b)"#,
            #"(?i)\b(?:over|behind|past|from|through)\s+(?:the|a|an)\s+([\p{L}-]+(?:\s+[\p{L}-]+){0,2})['’]s\s+(?:shoulder|eyes)\b"#,
            name + #"(?i:['’]s\s+(?:pov|point of view)\b)"#,
            #"(?i:\bthrough\s+(?:the\s+eyes\s+of\s+)?|\b(?:pov|point of view)\s*(?:of|from|:)\s*)"# + name
                + #"(?i:(?:['’]s\s+eyes\b|(?=[,:—.-]|$)))"#,
        ]
        var seen = Set<String>()
        return patterns.flatMap { pattern in
            (try? NSRegularExpression(pattern: pattern))?.matches(in: action, range: NSRange(action.startIndex..., in: action))
                .compactMap { Range($0.range(at: 1), in: action).map { String(action[$0]) } } ?? []
        }.filter { seen.insert($0.normalizedName).inserted }
    }

    private static let numberedGroup = try! NSRegularExpression(
        pattern: #"(?i)\b(two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|[2-9]|1[0-2])\s+(?:(?:young|little|older|old|elderly|small|tall)\s+){0,2}(?:kids|children|boys|girls|teens|teenagers|adults|women|men|people|guests|workers|guards|soldiers|passengers|students|friends|diners|siblings|sisters|brothers|cousins|coworkers)\b|\b(?:a|the) couple(?=\s+(?:at|on|sit|stand|walk|in|by|of (?:diners|friends|guests|people)))"#
    )

    static func groupMentions(in action: String) -> [String] {
        numberedGroup.matches(in: action, range: NSRange(action.startIndex..., in: action)).compactMap { match in
            guard let range = Range(match.range, in: action) else { return nil }
            let suffix = action[range.upperBound...]
            guard suffix.first != "'", suffix.first != "’" else { return nil }
            let prefix = String(action[..<range.lowerBound].suffix(40))
            guard !SceneLayoutRules.matches(#"(?i)\b(?:without|no|(?:photo|picture|story|drawing) of|(?:talks?|hears?) about)\s*$"#, prefix) else {
                return nil
            }
            return String(action[range])
        }
    }

    static func sentenceSubjects(in action: String) -> [String] {
        let pattern = #"(?:^|[.!?;]\s+)(\p{Lu}[\p{L}’'-]*(?:[ \t]+\p{Lu}[\p{L}’'-]*){0,2})(?=[ \t]+\p{Ll})"#
        let regex = try! NSRegularExpression(pattern: pattern)
        var seen = Set<String>()
        return regex.matches(in: action, range: NSRange(action.startIndex..., in: action))
            .compactMap { Range($0.range(at: 1), in: action).map { String(action[$0]) } }
            .filter { seen.insert($0.normalizedName).inserted }
    }

    static func companionMentions(in action: String) -> [String] {
        let pattern = #"(?i)\b(?:while|as|watching|and)\s+((?:a|an|the|their|her|his)\s+(?:[\p{L}-]+\s+){0,2}?[\p{L}-]+)(?=\s+(?:who\s+)?(?:stands?|sits?|speaks?|shows?|waves?|talks?|waits?|brings?|watches|walks?|listens?)\b)"#
        let matches = try! NSRegularExpression(pattern: pattern).matches(in: action, range: NSRange(action.startIndex..., in: action))
        return matches.compactMap { Range($0.range(at: 1), in: action).map { String(action[$0]) } }
    }

    static func characters(
        in action: String, detected: [DescriptionPerson], known: [StoryEntity], group: UUID
    ) -> [StoryEntity] {
        var characters = known
        var seen = Set(known.map { $0.name.normalizedName })
        let trimmed = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let viewpoints = viewpointMentions(in: action).map { DescriptionPerson(mention: $0, count: 1, appearance: nil) }
        for person in detected + viewpoints {
            guard characters.count < 12 else { break }
            let mention = person.mention.trimmingCharacters(in: trimmed)
            let name = mention.replacingOccurrences(of: #"(?i)^(?:a|an|the|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|[1-9][0-9]?)\s+"#,
                                                     with: "", options: .regularExpression)
            let key = name.normalizedName
            guard !key.isEmpty, mention.count <= 100,
                  let mentionRange = presentMention(of: mention, in: action),
                  !known.contains(where: { isAlias(key, for: $0.name.normalizedName) }),
                  seen.insert(key).inserted else { continue }

            let afterMention = action[mentionRange.upperBound...]
            let parenthetical = afterMention.range(of: #"^\s*\([^)]{1,100}\)"#, options: .regularExpression)
                .map { String(afterMention[$0]) } ?? ""
            let explicitLook = mention + " " + parenthetical
            let inferredLook = String((person.appearance ?? "").prefix(200))
            var appearance = explicitLook + " " + inferredLook
            if SceneLayoutRules.matches(#"(?i)\bfull\s+(?:gray|white|brown|black|red|silver)\s+beard\b"#, explicitLook) {
                appearance += ", full beard"
            }
            if SceneLayoutRules.matches(#"(?i)\bshort\s+(?:[\p{L}-]+\s+){0,2}hair\b"#, explicitLook) {
                appearance += ", cropped hair"
            }
            let statedNumber = parenthetical.range(of: #"(?<=\()\s*[0-9]{1,2}(?=[, )])"#, options: .regularExpression)
                .flatMap { Int(parenthetical[$0].trimmingCharacters(in: .whitespaces)) }
            let age = AgeRemap.detectedAge(in: explicitLook) ?? statedNumber ?? ageCue(explicitLook)
                ?? AgeRemap.detectedAge(in: inferredLook) ?? ageCue(inferredLook)
            let clause = String(afterMention.prefix { !".!?;".contains($0) })
            let earlier = String(action[..<mentionRange.lowerBound].suffix(30))
            let isSubject = !SceneLayoutRules.matches(#"(?i)\b(?:to|at|beside|behind|with|past|sees?|watches)\s+(?:the\s+)?$"#, earlier)
            let pronoun = isSubject ? clause.range(
                of: #"(?i)^[^,.!?;]{0,85}\b(his|her)\s+(?!own\b)[\p{L}-]+"#, options: .regularExpression
            ).map { String(clause[$0]).lowercased() } : nil
            let ownerSex = pronoun.map { SceneLayoutRules.matches(#"\bhis\b"#, $0) ? "male" : "female" }
            let continuation = String(afterMention.prefix(180))
            let subsequentSex: String? = if detected.count == 1,
                SceneLayoutRules.matches(#"(?i)[.!?;]\s*he\b"#, continuation) { "male" }
            else if detected.count == 1, SceneLayoutRules.matches(#"(?i)[.!?;]\s*she\b"#, continuation) { "female" }
            else { nil }
            let sex = roleSex(explicitLook) ?? ownerSex ?? subsequentSex ?? roleSex(inferredLook)
            appearance = appearance.replacingOccurrences(of: #"(?i)\b(?:male|female)\b"#, with: "", options: .regularExpression)
            for index in 0..<min(12 - characters.count, max(1, person.count ?? 1)) {
                let digest = Array(SHA256.hash(data: Data("\(group.uuidString)/\(key)/\(index)".utf8)).prefix(16))
                let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                                     digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
                let label = index == 0 ? name : "\(name) #\(index + 1)"
                let fallback = Int(SHA256.hash(data: Data(key.utf8)).withUnsafeBytes { $0[0] } % 2)
                let body = sex ?? ((fallback + index).isMultiple(of: 2) ? "female" : "male")
                let traits = (age.map { "\($0) years old, " } ?? "") + body + ", "
                characters.append(StoryEntity(id: id, kind: .character, name: label, description: traits + appearance))
            }
        }
        return characters
    }

    static func presentMention(of name: String, in action: String) -> Range<String.Index>? {
        let pattern = SceneLayoutRules.namePattern(name, among: [])
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let matches = regex.matches(in: action, range: NSRange(action.startIndex..., in: action))
        return matches.lazy.compactMap { Range($0.range, in: action) }.first { range in
            let following = String(action[range.upperBound...].prefix(40))
            // A possessive can identify an actor's body or viewpoint, but a neighbor's yard does not show the neighbor.
            return !SceneLayoutRules.matches(#"(?i)^['’]s\b"#, following)
                || SceneLayoutRules.matches(#"(?i)^['’]s\s+(?:eyes?|face|head|hands?|arms?|shoulders?|backs?|feet|legs?|body|silhouette|point of view|pov)\b"#, following)
        }
    }

    private static func isAlias(_ mention: String, for name: String) -> Bool {
        let parts = name.split(separator: " ")
        return mention == name || (parts.count > 1 && (parts.first.map(String.init) == mention || parts.last.map(String.init) == mention))
    }
}
