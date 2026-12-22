import Foundation

enum DescriptionBlocking {
    static let verticalGaze = #"\b(?:look\w*|gaz\w*|peer\w*|glanc\w*|star(?:es?|ed|ing))\s+(?:straight\s+)?(?:up|down)\s+(?:at|to|toward)\s+(?:(?:the|a|an)\s+)?"#
    static let handContactVerb = #"\b(?:hold(?:s|ing)?|held|tak(?:e|es|ing)|took|grasp\w*|clasp\w*|grip\w*|grab\w*)\s+(?:on\s+to\s+)?"#
    static let handContactObject = #"\s+(?:hands?|wrists?)\b(?!\s+(?:up|over|against|off|on|in|back|away|above|across|out|to|under|near)\b)"#

    struct Role {
        var posture: LayoutPosture?
        var furniture: String?
        var peer: Int?
        var gesture: String?
        var addressingGroup = false
        var reachesPeer = false
        var handPeer: Int?
    }

    // These are suggestions for the model's posture, pose, and blocking menus.
    static func roles(in action: String, names: [String]) -> [Role] {
        let text = action.lowercased()
        let patterns = names.map { SceneLayoutRules.namePattern($0, among: names) }
        let verbs: [(String, LayoutPosture?, LayoutPosture?, String?, Bool)] = [
            (#"\b(?:tuck(?:s|ed|ing)?|settl(?:e|es|ed|ing)|put(?:s|ting)?)\b"#, .lying, .standing, "reach", false),
            (#"\b(?:help(?:s|ed|ing)?|assist(?:s|ed|ing)?|pull(?:s|ed|ing)?)\b"#, nil, .standing, "reach", true),
            (#"\b(?:feed(?:s|ing)?|fed)\b"#, .sitting, .standing, "give", true),
            (#"\b(?:lift(?:s|ed|ing)?|pick(?:s|ed|ing)? up|carr(?:y|ies|ied|ying))\b"#, .standing, .standing, "hug reach", false),
            (#"\b(?:hug(?:s|ged|ging)?|embrac(?:e|es|ed|ing))\b"#, .standing, .standing, "hug reach", true),
            (#"\b(?:pour(?:s|ed|ing)?|serv(?:e|es|ed|ing)|(?:tak(?:e|es|ing)|took) orders)\b"#, nil, .standing, "give", false),
            (#"\b(?:giv(?:e|es|ing)|gave|hand(?:s|ed|ing)|pass(?:es|ed|ing)|slid(?:e|es|ing)?)\b[^.!?]{0,75}\bto\b"#, nil, nil, "give", false),
        ]
        var roles = names.map { _ in Role() }
        for clause in text.components(separatedBy: CharacterSet(charactersIn: ".!?;\n")) {
            let bounds = NSRange(clause.startIndex..., in: clause)
            let mentionRanges = patterns.flatMap { pattern in
                (try? NSRegularExpression(pattern: pattern))?.matches(in: clause, range: bounds)
                    .compactMap { Range($0.range, in: clause) } ?? []
            }
            for (verb, initialPosture, actorPosture, gesture, reachesPeer) in verbs {
                let candidates = (try? NSRegularExpression(pattern: verb))?.matches(in: clause, range: bounds) ?? []
                guard let match = candidates.compactMap({ Range($0.range, in: clause) })
                    .first(where: { match in !mentionRanges.contains(where: { $0.overlaps(match) }) }) else { continue }
                let lead = clause[..<match.lowerBound]
                let tail = String(clause[match.upperBound...])
                let actor = patterns.indices.compactMap { index in
                    lead.range(of: patterns[index], options: [.regularExpression, .backwards]).map { (index, $0.upperBound) }
                }.max { $0.1 < $1.1 }?.0
                guard let actor else { continue }
                let recipients = patterns.indices.compactMap { index -> (Int, String.Index)? in
                    guard actor != index,
                          let range = tail.range(of: patterns[index] + #"(?!['’]s)"#, options: .regularExpression) else { return nil }
                    return (index, range.lowerBound)
                }
                guard let (recipient, firstMention) = recipients.min(by: { $0.1 < $1.1 }) else { continue }
                let furniture = furnitureMention(in: tail)
                var posture = initialPosture
                if posture == .lying && furniture != "bed" && furniture != "couch" { posture = nil }
                if posture == nil {
                    if SceneLayoutRules.matches(#"\b(?:to (?:his|her|their) feet|stands? up|stand upright|get up|rise)\b"#, tail) { posture = .standing }
                    else if SceneLayoutRules.matches(#"\b(?:sit\w*|sat|seated)\b"#, tail) { posture = .sitting }
                }
                roles[actor] = Role(posture: actorPosture, furniture: furniture, peer: recipient, gesture: gesture,
                                    reachesPeer: reachesPeer)
                for (index, position) in recipients where position == firstMention {
                    roles[index] = Role(posture: posture, furniture: furniture, peer: nil, gesture: nil)
                }
            }
            for peer in patterns.indices {
                let named = #"(?:(?:the|a|an|his|her|their)\s+)?"# + patterns[peer] + #"['’]s"#
                let owner = names.count == 2 ? "(?:" + named + "|his|her|their)" : named
                guard let cue = clause.range(of: handContactVerb + owner + handContactObject, options: .regularExpression) else { continue }
                let lead = clause[..<cue.lowerBound]
                let actor = patterns.indices.compactMap { index in
                    lead.range(of: patterns[index], options: [.regularExpression, .backwards]).map { (index, $0.upperBound) }
                }.max { $0.1 < $1.1 }?.0
                guard let actor, actor != peer,
                      !SceneLayoutRules.matches(#"\b(?:not|never|doesn't|don't|didn't)\s+$"#, String(lead)) else { continue }
                roles[actor].peer = peer
                roles[actor].gesture = roles[actor].gesture ?? "reach"
                roles[actor].reachesPeer = true
                roles[actor].handPeer = peer
                if roles[peer].peer == nil {
                    roles[peer].peer = actor
                    roles[peer].gesture = roles[peer].gesture ?? "offer"
                    roles[peer].reachesPeer = true
                }
            }
        }
        return roles
    }

    static func furnitureMention(in text: String) -> String? {
        let words = #"(?:beds?|mattress|couch|sofa|desk|table|booth|bench|steps|stairs)"#
        let relation = #"\b(?:in|into|on|onto|off|at|by|beside|around|near|from|of)\s+(?:[\p{L}’'-]+\s+){0,4}?("# + words + #")\b"#
        guard let phrase = text.range(of: relation, options: .regularExpression),
              let noun = text[phrase].range(of: words + #"$"#, options: .regularExpression) else { return nil }
        return switch text[noun] {
        case "beds", "mattress": "bed"
        case "sofa": "couch"
        case "stairs": "steps"
        default: String(text[noun])
        }
    }

    static func travelPose(in text: String, insideVehicle: Bool) -> String? {
        if insideVehicle && SceneLayoutRules.matches(#"\b(?:driv\w*|drove|steer\w*)\b"#, text) {
            return "pose.sit_drive"
        }
        let motion: [(String, String)] = [
            (#"\b(?:run(?:s|ning)?|ran|sprint(?:s|ed|ing)?|jog(?:s|ged|ging)?|dash(?:es|ed|ing)?|fle(?:e|es|eing|d))\b"#, "pose.run_sprint"),
            (#"\b(?:pedal\w*|cycl(?:es|ed|ing)|scooter\w*|rid(?:es|ing)|rode)\b"#, "pose.walk_casual"),
            (#"\b(?:walk(?:s|ed|ing)?|strid(?:e|es|ing)|strode|pac(?:es|ed|ing)|march(?:es|ed|ing)?|hurr(?:y|ies|ied|ying))\b"#, "pose.walk_casual"),
        ]
        guard !insideVehicle else { return nil }
        if let exact = motion.first(where: { SceneLayoutRules.matches($0.0, text) }) { return exact.1 }
        guard SceneLayoutRules.matches(#"\b(?:head\w*|mov\w*|cross\w*|approach\w*|travel\w*)\b"#, text) else { return nil }
        if SceneLayoutRules.matches(#"\b(?:runners?|sprinters?|joggers?)\b"#, text) { return "pose.run_sprint" }
        if SceneLayoutRules.matches(#"\b(?:walkers?|hikers?|cyclists?|cross(?:es|ed|ing)|approach\w*|head\w* (?:for|to|toward))\b"#, text) {
            return "pose.walk_casual"
        }
        return nil
    }

    static func namedFollowers(in action: String, names: [String]) -> [Int: Int] {
        guard names.count > 1 else { return [:] }
        let text = action.lowercased()
        let span = NSRange(text.startIndex..., in: text)
        let motion = #"\b(?:follow\w*|trail\w*|chas\w*|pursu\w*|(?:walk|run|sprint|jog|march|hurry|stride|dash)\w*\s+(?:(?:close|right|just)\s+)?(?:behind|after))\b"#
        let cues = try! NSRegularExpression(pattern: motion).matches(in: text, range: span)
        guard !cues.isEmpty else { return [:] }
        let patterns = names.map { SceneLayoutRules.namePattern($0, among: names) + #"(?!['’]s)"# }
        let mentions = patterns.enumerated().flatMap { index, pattern in
            (try? NSRegularExpression(pattern: pattern))?.matches(in: text, range: span).compactMap { match in
                Range(match.range, in: text).map { (actor: index, range: $0) }
            } ?? []
        }
        var followers: [Int: Int] = [:]
        for match in cues {
            guard let cue = Range(match.range, in: text) else { continue }
            let boundary = text[..<cue.lowerBound].lastIndex(where: { ".!?;".contains($0) }) ?? text.startIndex
            let subjects = mentions.filter { $0.range.lowerBound >= boundary && $0.range.upperBound <= cue.lowerBound }
            guard let subject = subjects.max(by: { $0.range.upperBound < $1.range.upperBound }),
                  subjects.filter({ $0.range == subject.range }).count == 1 else { continue }
            let suffix = String(text[cue.upperBound...].prefix(140).prefix { !".!?;".contains($0) })
            let leadIn = #"^\s*(?:(?:close|closely|right|directly|just)\s+)?(?:behind\s+)?"#
            let target = names.indices.first { peer in
                peer != subject.actor && SceneLayoutRules.matches(
                    leadIn + #"(?:(?:a|an|the|his|her|their)\s+)?"# + patterns[peer], suffix
                )
            }
            let pronoun = names.count == 2 && SceneLayoutRules.matches(leadIn + #"(?:him|her|them)\b"#, suffix)
            if let leader = target ?? (pronoun ? 1 - subject.actor : nil),
               followers[leader] != subject.actor {
                followers[subject.actor] = leader
            }
        }
        return followers
    }

    static func interactionPartners(in action: String, names: [String], activities: [String],
                                    roles: [Role]) -> [Int: Int] {
        let text = action.lowercased()
        let patterns = names.map { SceneLayoutRules.namePattern($0, among: names) }
        let interaction = #"(?:talk\w*|speak\w*|spoke|chat\w*|argu\w*|bicker\w*|convers\w*|whisper\w*|hug\w*|embrac\w*|kiss\w*|fac(?:e|es|ing)\s+off)"#
        var partners: [Int: Int] = [:]
        for index in names.indices {
            let local = activities[index].lowercased()
            let partner = roles[index].peer ?? names.indices.first { peer in
                guard index != peer else { return false }
                let mention = #"(?:(?:a|an|the|his|her|their)\s+)?"# + patterns[peer] + #"(?!['’]s)"#
                return SceneLayoutRules.matches(
                    "\\b" + interaction + #"\s+(?:(?:to|with|at)\s+)?"# + mention, local
                ) || SceneLayoutRules.matches(
                    #"\b(?:hands?|passes?|gives?|offers?)\s+[^.!?;]{0,55}\bto\s+"# + mention, local
                )
            }
            if let partner {
                partners[index] = partner
                if partners[partner] == nil { partners[partner] = index }
            }
        }
        if names.count == 2 {
            let reciprocal = #"\b(?:face[ -]to[ -]face|face off)\b|\b(?:\#(interaction)|look\w*|glanc\w*|turn\w*|fac(?:e|es|ing)|greet\w*)\s+(?:(?:at|to|with|toward)\s+)?(?:each other|one another)\b"#
            let joined = patterns[0] + #"\s+and\s+(?:(?:the|a|an|his|her|their)\s+)?"# + patterns[1]
            let together = "(?:" + joined + #"\b|\bboth\b|\bthey\b)[^.!?;]{0,55}\b"# + interaction + "\\b"
            let phone = SceneLayoutRules.matches(#"\b(?:on the phone|phone to (?:his|her|their) ear|on a call)\b"#, text)
            if SceneLayoutRules.matches(reciprocal, text) || !phone &&
                (SceneLayoutRules.matches(together, text) || SceneLayoutRules.matches("\\b" + interaction + "\\s+(?:across|opposite)\\b", text)) {
                partners[0] = 1
                partners[1] = 0
            }
        }
        return partners
    }

    static func sharedFacingSpot(in action: String, activities: [String], spots: [CatalogSpotInfo]) -> String? {
        let text = action.lowercased()
        if SceneLayoutRules.matches(
            #"\b(?:watch\w*|look\w* at|fac(?:e|es|ing))\s+(?:(?:the|a|an)\s+)?(?:television|tv|screen)\b"#, text
        ) {
            return spots.first { $0.id.hasPrefix("tv_") || $0.id.contains("screen") }?.id
        }
        if SceneLayoutRules.matches(#"\b(?:side by side|together|both)\b"#, text) {
            return activities.compactMap { SceneLayoutBlocking.destination(in: $0, spots: spots) }.first
        }
        return nil
    }

    static func groupTarget(for index: Int, names: [String], activity: String) -> [Int] {
        let cue = #"\b(?:speak\w*|talk\w*|chat\w*|whisper\w*|look\w*|turn\w*|wav\w*|shows?|showing|stands?|sits?|kneels?)\b[^.!?;]{0,55}\bthem\b"#
        guard SceneLayoutRules.matches(cue, activity.lowercased()) else { return [] }
        let groups = Dictionary(grouping: names.indices.filter { $0 != index }) { peer in
            names[peer].replacingOccurrences(of: #" #[0-9]+$"#, with: "", options: .regularExpression)
        }
        let candidates = groups.values.filter { $0.count > 1 }
        return candidates.count == 1 ? candidates[0] : []
    }
}
