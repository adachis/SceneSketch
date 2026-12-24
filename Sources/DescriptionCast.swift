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
        if var values = try? decoder.unkeyedContainer() {
            mention = try values.decode(String.self)
            let number = try? values.decode(Int.self)
            let text = number == nil ? try? values.decode(String.self) : nil
            count = number ?? text.flatMap(Int.init)
            appearance = (try? values.decode(String.self)) ?? (count == nil ? text : nil)
            return
        }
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
            (#"\b(?:young|little|small)\s+(?:daughters?|sons?|granddaughters?|grandsons?)\b"#, 9),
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

    private static let locationLead = #"(?:at|by|from|in|inside|near|on|outside|through|under)"#

    static func sentenceSubjects(in action: String) -> [String] {
        let setting = "(?:(?i:" + locationLead + #"\b)[^,.!?;]{1,90},\s+)?"#
        let transition = #"(?i:(?:(?:but|and|then)(?:,\s*|\s+))?(?:(?:as|while)\s+)?)"#
        let boundary = #"(?:^|[.!?;]\s+)"# + setting + transition
        let capitalized = #"(\p{Lu}[\p{L}’'-]*(?:[ \t]+\p{Lu}[\p{L}’'-]*){0,2})(?=[ \t]+\p{Ll})"#
        let determiner = #"(?i:(?:[\p{L}-]{2,24},\s+)?(?:a|an|the|another)\s+)"#
        let animate = #"(?i:reach(?:es|ed|ing)?|speaks?|spoke|speaking|listens?|listening|looks?|looks? over|walks?|walked|walking|kneels?|kneeling|knelt|sits?|sitting|runs?|running|turns?|turning|grabs?|grabbing|waves?|waving|smiles?|smiling)"#
        let subject = #"([\p{L}’'-]+(?:[ \t]+[\p{L}’'-]+){0,3}?)(?=[ \t]+"# + animate + #"\b)"#
        let span = NSRange(action.startIndex..., in: action)
        var seen = Set<String>()
        let mentions = [boundary + determiner + subject, boundary + capitalized].flatMap { pattern in
            (try! NSRegularExpression(pattern: pattern)).matches(in: action, range: span)
            .compactMap { Range($0.range(at: 1), in: action).map { String(action[$0]) } }
        }
        return (mentions + simultaneousNamedSubjects(in: action)).filter {
            !SceneLayoutRules.matches(#"(?i)^(?:a|an|the|another)$"#, $0) &&
                presentMention(of: $0, in: action) != nil && seen.insert($0.normalizedName).inserted
        }
    }

    private static func simultaneousNamedSubjects(in action: String) -> [String] {
        let name = #"(\p{Lu}[\p{L}’'-]*(?:[ \t]+\p{Lu}[\p{L}’'-]*){0,2})"#
        let movement = #"(?:steps?|goes|went|comes?|came|returns?|walks?)\s+(?:back\s+)?(?:in(?:side)?|out(?:side)?|through|away)"#
        let gesture = #"(?:approaches?|enters?|exits?|leaves?|kneels?|waves?|nods?|reaches?|sits?|stands?)"#
        let pattern = #"\b(?i:as|while)\s+"# + name + #"(?=[ \t]+(?i:"# + movement + "|" + gesture + #")\b)"#
        let span = NSRange(action.startIndex..., in: action)
        return (try! NSRegularExpression(pattern: pattern)).matches(in: action, range: span).compactMap { match in
            guard let name = Range(match.range(at: 1), in: action), isVisible(name, in: action) else { return nil }
            return String(action[name])
        }
    }

    static func companionMentions(in action: String) -> [String] {
        let pattern = #"(?i)\b(?:while|as|watching|and)\s+((?:a|an|the|their|her|his)\s+(?:[\p{L}-]+\s+){0,2}?[\p{L}-]+)(?=\s+(?:who\s+)?(?:stands?|sits?|speaks?|shows?|waves?|talks?|waits?|brings?|watches|walks?|listens?)\b)"#
        let matches = try! NSRegularExpression(pattern: pattern).matches(in: action, range: NSRange(action.startIndex..., in: action))
        return matches.compactMap { Range($0.range(at: 1), in: action).map { String(action[$0]) } }
    }

    private static func annotatedMentions(in action: String) -> [DescriptionPerson] {
        let pattern = #"\b((?:(?i:mr|mrs|ms|dr|prof|capt|lt|sgt)\.[ \t]+)?\p{Lu}[\p{L}’'-]*(?:[ \t]+\p{Lu}[\p{L}’'-]*){0,2}(?:[ \t]+#\d+)?)\.?\s*\(\s*\d{1,2}(?:['’]?s|\s+years? old)?\s*(?=[,)])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: action, range: NSRange(action.startIndex..., in: action)).compactMap { match in
            guard let name = Range(match.range(at: 1), in: action), isVisible(name, in: action) else { return nil }
            return DescriptionPerson(mention: String(action[name]), count: 1, appearance: nil)
        }
    }

    private static func namedInteractionPartners(in action: String) -> [DescriptionPerson] {
        let verbs = #"(?:greet\w*|hug\w*|embrac\w*|confront\w*|escort\w*|block\w*|apologiz\w* to|spea\w* to|whisper\w* to|talk\w* with)"#
        let name = #"(\p{Lu}\p{Ll}[\p{L}’'-]*(?:[ \t]+\p{Lu}\p{Ll}[\p{L}’'-]*){0,2})"#
        let pattern = #"(?i:\b"# + verbs + #"\s+)"# + name + #"(?!['’]s)(?=$|[\s,.!?;:)])"#
        let range = NSRange(action.startIndex..., in: action)
        return (try! NSRegularExpression(pattern: pattern)).matches(in: action, range: range).compactMap { match in
            guard let span = Range(match.range(at: 1), in: action), isVisible(span, in: action) else { return nil }
            let clause = String(action[..<span.lowerBound].suffix(85))
            guard !SceneLayoutRules.matches(
                #"(?i)\b(?:never|(?:do|did|does) not|can(?:not|['’]t)|(?:remember|imagin|pretend|try)\w*)\b[^.!?;]{0,45}$"#,
                clause
            ) else { return nil }
            let label = String(action[span])
            guard !label.hasSuffix("'s"), !label.hasSuffix("’s") else { return nil }
            return DescriptionPerson(mention: label, count: 1, appearance: nil)
        }
    }

    private static let collectiveRoles: Set = ["audience", "crowd", "spectator", "onlooker"]
    private static let personRoles = #"(?:women|woman|men|man|teenagers?|teens?|girls?|boys?|children|child|kids?|bab(?:y|ies)|toddlers?|people|person|friends?|siblings?|parents?|mothers?|moms?|fathers?|dads?|sisters?|brothers?|daughters?|sons?|husbands?|wives|wife|aunts?|uncles?|grandparents?|grandmothers?|grandfathers?|grandsons?|granddaughters?|cousins?|companions?|drivers?|passengers?|nurses?|doctors?|receptionists?|bartenders?|customers?|patrons?|visitors?|coworkers?|managers?|assistants?|cooks?|hikers?|runners?|neighbors?|guards?|clients?|employees?|supervisors?|volunteers?|orderl(?:y|ies)|attendants?|servers?|waiters?|waitress(?:es)?|cyclists?|riders?|vendors?|lawyers?|counselors?|teachers?|students?|workers?|soldiers?|applicants?|directors?|performers?|patients?|audiences?|crowds?|spectators?|onlookers?)"#
    private static let numberWords = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"]
    private static let visibleBody = #"(?:eyes?|face|head|hands?|wrists?|arms?|elbows?|shoulders?|backs?(?!\s+yard\b)|feet|legs?|knees?|body|silhouette|point of view|pov|side(?!\s+of\b))"#
    private static let spatialPreamble = #"(?:(?:above|at|behind|below|beneath|beside|by|from|in|near|of|on|over|past|through|toward|under|with)\s+)*"#

    static func personName(from mention: String) -> String {
        let label = mention.replacingOccurrences(
            of: #"\s*\(\s*[0-9]{1,2}(?:['’]?s)?\b[^).!?;]{0,90}\)?\s*$"#, with: "", options: .regularExpression
        )
        let owner = label.replacingOccurrences(
            of: #"(?i)['’]s\s+"# + visibleBody + #"\s*$"#, with: "", options: .regularExpression
        )
        guard owner != label else { return label }
        return owner.replacingOccurrences(of: "(?i)^" + spatialPreamble, with: "", options: .regularExpression)
    }

    static func missingPossessors(in action: String, placed: [StoryEntity], group: UUID) -> [StoryEntity] {
        guard placed.count < 12, action.contains("'") || action.contains("’") else { return [] }
        let role = #"(?i:(?:a|an|the|his|her|their)\s+(?:[\p{L}-]+\s+){0,2}?"# + personRoles + ")"
        let name = #"\p{Lu}[\p{L}-]*(?:[ \t]+\p{Lu}[\p{L}-]*){0,2}"#
        let pattern = #"\b(?i:"# + spatialPreamble + ")(" + role + "|" + name
            + #")(?i:['’]s\s+"# + visibleBody + #")\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let mentions = regex.matches(in: action, range: NSRange(action.startIndex..., in: action)).compactMap { match -> DescriptionPerson? in
            guard let phrase = Range(match.range, in: action), let owner = Range(match.range(at: 1), in: action),
                  isVisible(phrase, in: action), !vehicleSide(owner, in: action) else { return nil }
            let mention = String(action[owner])
            let role = roleKey(mention)
            guard role.isEmpty || !placed.contains(where: { roleKey($0.name) == role }) else { return nil }
            return DescriptionPerson(mention: mention, count: 1, appearance: nil)
        }
        guard !mentions.isEmpty else { return [] }
        return Array(characters(in: action, detected: mentions, known: placed, group: group).dropFirst(placed.count))
    }

    private static func vehicleSide(_ owner: Range<String.Index>, in action: String) -> Bool {
        let following = String(action[owner.upperBound...].prefix(24))
        guard SceneLayoutRules.matches(#"(?i)^['’]s\s+side\b"#, following) else { return false }
        return ["driver", "passenger"].contains(roleKey(String(action[owner])))
    }

    private static func roleMentions(in action: String) -> [DescriptionPerson] {
        let modifiers = #"(?:young|little|older|old|elderly|small|tall|seated|standing|front|rear|back[- ]seat)"#
        let article = "(?:a|an|the|his|her|their|my|your|another|both|" + numberWords.joined(separator: "|") + "|[2-9]|1[0-2])"
        let pattern = "(?i)\\b(" + article + ")\\s+((?:" + modifiers + "\\s+){0,3}" + personRoles + ")\\b(?!['’]s)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var seen = Set<String>()
        return regex.matches(in: action, range: NSRange(action.startIndex..., in: action)).compactMap { match in
            guard let phrase = Range(match.range, in: action), let determiner = Range(match.range(at: 1), in: action),
                  let role = Range(match.range(at: 2), in: action), isVisible(phrase, in: action) else { return nil }
            let key = roleKey(String(action[role]))
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            let quantifier = action[determiner].lowercased()
            let count = Int(quantifier) ?? numberWords.firstIndex(of: quantifier).map { $0 + 1 }
            let collective = collectiveRoles.contains(key) &&
                (key == "audience" || key == "crowd" || action[role].lowercased().hasSuffix("s"))
            let defaultCount = quantifier == "both" ? 2 : collective ? 3 : 1
            return DescriptionPerson(mention: String(action[phrase]), count: count ?? defaultCount, appearance: nil)
        }
    }

    private static func roleKey(_ text: String) -> String {
        let text = text.lowercased().replacingOccurrences(of: #" #[0-9]+$"#, with: "", options: .regularExpression)
        guard let match = text.range(of: "\\b" + personRoles + "\\b", options: .regularExpression) else { return "" }
        let role = String(text[match])
        return switch role {
        case "women": "woman"
        case "men": "man"
        case "children": "child"
        case "people": "person"
        case "wives": "wife"
        case "babies": "baby"
        case "orderlies": "orderly"
        case "waitresses": "waitress"
        case "waitress": "waitress"
        default: role.hasSuffix("s") ? String(role.dropLast()) : role
        }
    }

    private static func appositiveRole(after name: Range<String.Index>, in action: String) -> Range<String.Index>? {
        let separator = #"^(?:\s*,\s*|\s*\(\s*|\s+(?=(?:his|her|their|my|your|the)\b))"#
        let modifier = #"(?:(?:young|little|older|old|elderly|infant|adult|former)\s+){0,2}"#
        let pattern = "(?i)" + separator + #"(?:a|an|the|his|her|their|my|your)\s+"# + modifier
            + personRoles + #"\b(?=\s*[,;:).!?—]|$)"#
        guard let role = action[name.upperBound...].range(of: pattern, options: .regularExpression) else { return nil }
        let phrase = action[role].trimmingCharacters(in: .whitespaces)
        let rest = String(action[role.upperBound...].prefix(36))
        if phrase.hasPrefix(","), SceneLayoutRules.matches(#"(?i)^\s*,\s*(?:and|or)\b"#, rest) { return nil }
        return role
    }

    private static func isVisible(_ mention: Range<String.Index>, in action: String) -> Bool {
        let prefix = String(action[..<mention.lowerBound].suffix(75)).lowercased()
        let suffix = String(action[mention.upperBound...].prefix(75)).lowercased()
        if SceneLayoutRules.matches(#"^"# + locationLead + "$", action[mention].lowercased()),
           SceneLayoutRules.matches(#"^\s+(?:a|an|the|his|her|their|night|dawn|dusk|sunrise|sunset|noon)\b"#, suffix) {
            return false
        }
        let unseen = #"(?:off[- ]?screen|out of (?:the )?(?:shot|frame|view)|absent|elsewhere)"#
        let followedByObject = SceneLayoutRules.matches(
            #"^\s+(?:side|seat|chair|bench|stool|window|door|mirror|rail)\b"#, suffix
        ) && !roleKey(String(action[mention])).isEmpty
        if followedByObject { return false }
        return !SceneLayoutRules.matches(
            #"\b(?:without|no|(?:hears?|mentions?|remembers?|misses?|describes?)|(?:talks?|asks?|reads?|thinks?) about|(?:photo|picture|portrait|memory|voice) of)\s+(?:(?:the|a|an|his|her|their)\s+)?$"#,
            prefix
        ) && !SceneLayoutRules.matches(#"\b"# + unseen + #"\s*[:,—-]?\s*$"#, prefix)
          && !SceneLayoutRules.matches(#"^\s*(?:\(\s*|,\s*|\s+)(?:(?:is|are|remains?|stays?|speaks?|answers?)\s+)?"# + unseen + #"\b"#, suffix)
    }

    private static func impliedParticipant(in action: String) -> DescriptionPerson? {
        let interaction = #"(?:look\w*|gaz\w*|glanc\w*|star(?:es?|ed|ing)|peer\w*|wav\w*|point\w*)\s+(?:(?:up|down|back|over|straight|directly)\s+){0,2}(?:at|toward|to)\s+|(?:talk\w*|speak\w*|spoke|whisper\w*|chat\w*)\s+(?:to|with)\s+|(?:hug\w*|embrac\w*|greet\w*|help\w*|follow\w*|approach\w*)\s+|(?:beside|alongside|next to|across from)\s+"#
        let dative = #"(?:hand\w*|offer\w*|giv\w*|gave|show\w*)\s+"#
        let direct = #"(?:reach\w* for|lift\w*|pull\w*|push\w*|pin(?:s|ned|ning)?|grab\w*|ignor\w*)\s+"#
        let ending = #"(?=\s*(?:[.!,;?—]|$)|\s+(?:again|and|as|while|then|back|up|down|with|from|in|on|at|through|to|off(?:screen)?|outside)\b)"#
        let singular = #"him\b|her\b"# + ending
        let pattern = #"(?i)\b(?:(?:"# + interaction + ")(" + singular + #"|them\b)|"#
            + direct + "(" + singular + ")|" + dative + #"(him\b|her(?=\s+(?:a|an|the|another|some|his|their)\s))|"#
            + DescriptionBlocking.handContactVerb + #"(his|her|their)"# + DescriptionBlocking.handContactObject + ")"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for match in regex.matches(in: action, range: NSRange(action.startIndex..., in: action)) {
            guard let span = (1...4).lazy.compactMap({ Range(match.range(at: $0), in: action) }).first,
                  isVisible(span, in: action) else { continue }
            let clause = String(action[..<span.lowerBound].suffix(85))
            guard !SceneLayoutRules.matches(#"(?i)\b(?:no one|nobody|(?:does|do|did) not|never|can(?:not|['’]t))\b[^.?!;]{0,45}$"#, clause) else { continue }
            let suffix = String(action[span.upperBound...].prefix(70))
            guard !SceneLayoutRules.matches(
                #"(?i)^\s+(?:in (?:the |a )?(?:picture|photo(?:graph)?|portrait|mirror|video)|on (?:the |a )?(?:phone|screen|television|tv))\b"#,
                suffix
            ) else { continue }
            let name = String(action[span])
            let sex: String? = switch name.lowercased() {
            case "him", "his": "male"
            case "her": "female"
            default: nil
            }
            return DescriptionPerson(mention: name, count: 1, appearance: sex)
        }
        return nil
    }

    private static func anotherPerformer(in action: String) -> DescriptionPerson? {
        let pattern = #"(?i)\b(?:while|as|and|but)\s+(another|the other)(?=\s+(?:(?:slowly|quickly|carefully)\s+)?(?:approach\w*|walk\w*|enter\w*|leave\w*|wait\w*|sits?|stands?|waves?|speaks?|calls?|kneels?|carries|crouch\w*|runs?)\b)"#
        let span = NSRange(action.startIndex..., in: action)
        guard let match = try! NSRegularExpression(pattern: pattern).firstMatch(in: action, range: span),
              let mention = Range(match.range(at: 1), in: action), isVisible(mention, in: action) else { return nil }
        return DescriptionPerson(mention: String(action[mention]), count: 1, appearance: nil)
    }

    private static func completeMentions(in action: String, detected: [DescriptionPerson],
                                         known: [StoryEntity], hasObserver: Bool) -> [DescriptionPerson] {
        let concurrent = simultaneousNamedSubjects(in: action).map { DescriptionPerson(mention: $0, count: 1, appearance: nil) }
        let candidates = detected.map { person in
            DescriptionPerson(mention: personName(from: person.mention), count: person.count, appearance: person.appearance)
        } + annotatedMentions(in: action) + namedInteractionPartners(in: action) + concurrent
        var mentions: [(person: DescriptionPerson, range: Range<String.Index>)] = []
        for person in candidates {
            guard let range = presentMention(of: person.mention, in: action) else { continue }
            let label = person.mention.normalizedName
            if hasObserver, ["i", "we"].contains(label),
               SceneLayoutRules.matches(#"(?i)^\s+(?:can\s+)?(?:see|look|watch|view|follow)\b"#,
                                        String(action[range.upperBound...])) { continue }
            if let i = mentions.firstIndex(where: { prior in
                let earlier = prior.person.mention.normalizedName
                return label == earlier || (range.overlaps(prior.range) && (isAlias(label, for: earlier) || isAlias(earlier, for: label)))
            }) {
                let prior = mentions[i].person
                let formal = person.mention.first?.isUppercase == true && prior.mention.first?.isLowercase == true
                let selected = formal ? person.mention : prior.mention
                let count = max(prior.count ?? 1, person.count ?? 1)
                let appearance = [prior.appearance, person.appearance, formal ? prior.mention : nil]
                    .compactMap { $0 }.joined(separator: ", ")
                mentions[i] = (DescriptionPerson(mention: selected, count: count,
                                                 appearance: appearance.isEmpty ? nil : appearance),
                               formal ? range : mentions[i].range)
            } else {
                mentions.append((person, range))
            }
        }
        let namedRanges = mentions.compactMap { item -> Range<String.Index>? in
            roleKey(item.person.mention).isEmpty && item.person.mention.first?.isUppercase == true ? item.range : nil
        } + known.compactMap { person in
            roleKey(person.name).isEmpty ? presentMention(of: person.name, in: action) : nil
        }
        let appositions = namedRanges.compactMap { appositiveRole(after: $0, in: action) }
        var people = mentions.filter { item in
            roleKey(item.person.mention).isEmpty || !appositions.contains { $0.overlaps(item.range) }
        }.map(\.person)
        for candidate in roleMentions(in: action) {
            let key = roleKey(candidate.mention)
            let required = candidate.count ?? 1
            if required == 1, let range = presentMention(of: candidate.mention, in: action),
               appositions.contains(where: { $0.overlaps(range) }) { continue }
            let existing = people.firstIndex { roleKey($0.mention) == key }
            if let existing {
                let person = people[existing]
                if (person.count ?? 1) < required {
                    people[existing] = DescriptionPerson(mention: candidate.mention, count: required, appearance: person.appearance)
                }
            } else if !known.contains(where: { roleKey($0.name) == key }),
                      !people.contains(where: { person in
                          // The role may introduce a name already identified by the model.
                          let name = SceneLayoutRules.namePattern(person.mention, among: [])
                          let role = NSRegularExpression.escapedPattern(for: candidate.mention.lowercased())
                          return SceneLayoutRules.matches(role + #"\s+(?:named\s+)?(?:,\s*)?"# + name, action.lowercased())
                              || SceneLayoutRules.matches(name + #"\s*(?:,\s*|\(\s*)"# + role + #"\b"#, action.lowercased())
                      }) {
                people.append(candidate)
            }
        }
        if people.isEmpty, known.isEmpty, !hasObserver,
           let pronoun = action.range(
               of: #"(?i)\b(?:he|she|they|you|I|we)\b(?=\s+(?:(?:carefully|slowly|quickly|quietly|suddenly)\s+)?(?:stands?|stood|sits?|sat|walks?|runs?|reaches?|pulls?|pushes?|holds?|turns?|looks?|opens?|raises?|lifts?|goes?|comes?|waits?|kneels?|crouches?|lies?|drives?|is|are|was|were)\b)"#,
               options: .regularExpression
           ), isVisible(pronoun, in: action) {
            let name = String(action[pronoun])
            let count = ["they", "we"].contains(name.lowercased()) ? 2 : 1
            people.append(DescriptionPerson(mention: name, count: count, appearance: nil))
        }
        let namedCount = known.count + people.reduce(0) { total, person in
            total + (known.contains { isAlias(person.mention.normalizedName, for: $0.name.normalizedName) } ? 0 : person.count ?? 1)
        }
        if namedCount <= 1,
           let participant = (namedCount == 1 ? anotherPerformer(in: action) : nil) ?? impliedParticipant(in: action),
           !people.contains(where: { $0.mention.normalizedName == participant.mention.normalizedName }),
           !known.contains(where: { $0.name.normalizedName == participant.mention.normalizedName }) {
            people.append(participant)
        }
        let countPattern = #"(?i)\b(?:the\s+)?(two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|[2-9]|1[0-2])\s+of them\b"#
        if let phrase = action.range(of: countPattern, options: .regularExpression),
           isVisible(phrase, in: action) {
            let quantity = action[phrase].lowercased().split(separator: " ").dropLast(2).last.map(String.init) ?? ""
            let count = Int(quantity) ?? numberWords.firstIndex(of: quantity).map { $0 + 1 } ?? 0
            let represented = known.count + people.reduce(0) { total, person in
                total + (known.contains { isAlias(person.mention.normalizedName, for: $0.name.normalizedName) } ? 0 : person.count ?? 1)
            }
            if count > represented {
                people.append(DescriptionPerson(mention: "them", count: count - represented, appearance: nil))
            }
        }
        return people
    }

    static func characters(
        in action: String, detected: [DescriptionPerson], known: [StoryEntity], group: UUID
    ) -> [StoryEntity] {
        var characters = known
        var seen = Set(known.map { $0.name.normalizedName })
        let trimmed = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let viewpoints = viewpointMentions(in: action).map { DescriptionPerson(mention: $0, count: 1, appearance: nil) }
        let people = completeMentions(in: action, detected: detected, known: known, hasObserver: !viewpoints.isEmpty)
        let labels = Set(people.map { $0.mention.normalizedName }).union(seen)
        let annotated = viewpoints.isEmpty ? Set<String>() : Set(annotatedMentions(in: action).map { $0.mention.normalizedName })
        let viewpointAliases = Set(viewpoints.map { $0.mention.normalizedName }.filter { short in
            !short.contains(" ") && !annotated.contains(short) && roleKey(short).isEmpty && labels.filter { label in
                label != short && label.split(separator: " ").last == Substring(short)
            }.count == 1
        })
        for person in people + viewpoints {
            guard characters.count < 12 else { break }
            let mention = person.mention.trimmingCharacters(in: trimmed)
            let name = mention.replacingOccurrences(of: #"(?i)^(?:a|an|the|another|both|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|[1-9][0-9]?)\s+"#,
                                                     with: "", options: .regularExpression)
            let key = name.normalizedName
            guard !key.isEmpty, mention.count <= 100, !viewpointAliases.contains(key),
                  let mentionRange = presentMention(of: mention, in: action),
                  !known.contains(where: { isAlias(key, for: $0.name.normalizedName) }),
                  seen.insert(key).inserted else { continue }

            let afterMention = action[mentionRange.upperBound...]
            let parenthetical = afterMention.range(of: #"^\.?\s*\([^)]{1,100}\)"#, options: .regularExpression)
                .map { String(afterMention[$0]) } ?? ""
            let apposition = appositiveRole(after: mentionRange, in: action).map { String(action[$0]) } ?? ""
            let explicitLook = mention + " " + parenthetical + " " + apposition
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
            let statedAge = parenthetical.firstIndex(of: ",").flatMap {
                AgeRemap.detectedAge(in: String(parenthetical[..<$0]) + ")")
            }
            let inferredAge = AgeRemap.detectedAge(in: inferredLook) ?? ageCue(inferredLook)
            let adult = SceneLayoutRules.matches(
                #"(?i)\b(?:man|woman|gentleman|lady|adults?)\b"#, explicitLook
            )
            let age = statedAge ?? AgeRemap.detectedAge(in: explicitLook) ?? statedNumber ?? ageCue(explicitLook)
                ?? inferredAge.map { adult && $0 < 18 ? 35 : $0 }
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
            return isVisible(range, in: action) && !vehicleSide(range, in: action) &&
                (!SceneLayoutRules.matches(#"(?i)^['’]s\b"#, following)
                || SceneLayoutRules.matches(#"(?i)^['’]s\s+"# + visibleBody + #"\b"#, following))
        }
    }

    private static func isAlias(_ mention: String, for name: String) -> Bool {
        let parts = name.split(separator: " ")
        return mention == name || (parts.count > 1 && (parts.first.map(String.init) == mention || parts.last.map(String.init) == mention))
    }
}
