import Foundation

enum DescriptionBlocking {
    struct Role {
        var posture: LayoutPosture?
        var furniture: String?
        var peer: Int?
        var gesture: String?
    }

    // These are suggestions for the model's posture, pose, and blocking menus.
    static func roles(in action: String, names: [String]) -> [Role] {
        let text = action.lowercased()
        let patterns = names.map { SceneLayoutRules.namePattern($0, among: names) }
        let verbs: [(String, LayoutPosture?, LayoutPosture?, String?)] = [
            (#"\b(?:tuck(?:s|ed|ing)?|settl(?:e|es|ed|ing)|put(?:s|ting)?)\b"#, .lying, .standing, "reach"),
            (#"\b(?:help(?:s|ed|ing)?|assist(?:s|ed|ing)?|pull(?:s|ed|ing)?)\b"#, nil, .standing, "reach"),
            (#"\b(?:feed(?:s|ing)?|fed)\b"#, .sitting, .standing, "give"),
            (#"\b(?:lift(?:s|ed|ing)?|pick(?:s|ed|ing)? up|carr(?:y|ies|ied|ying))\b"#, .standing, .standing, "hug reach"),
            (#"\b(?:hug(?:s|ged|ging)?|embrac(?:e|es|ed|ing))\b"#, .standing, .standing, "hug reach"),
            (#"\b(?:pour(?:s|ed|ing)?|serv(?:e|es|ed|ing)|(?:tak(?:e|es|ing)|took) orders)\b"#, nil, .standing, "give"),
            (#"\b(?:giv(?:e|es|ing)|gave|hand(?:s|ed|ing)|pass(?:es|ed|ing)|slid(?:e|es|ing)?)\b[^.!?]{0,75}\bto\b"#, nil, nil, "give"),
        ]
        var roles = names.map { _ in Role() }
        for clause in text.components(separatedBy: CharacterSet(charactersIn: ".!?;\n")) {
            let bounds = NSRange(clause.startIndex..., in: clause)
            let mentionRanges = patterns.flatMap { pattern in
                (try? NSRegularExpression(pattern: pattern))?.matches(in: clause, range: bounds)
                    .compactMap { Range($0.range, in: clause) } ?? []
            }
            for (verb, initialPosture, actorPosture, gesture) in verbs {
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
                roles[actor] = Role(posture: actorPosture, furniture: furniture, peer: recipient, gesture: gesture)
                for (index, position) in recipients where position == firstMention {
                    roles[index] = Role(posture: posture, furniture: furniture, peer: nil, gesture: nil)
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
        if SceneLayoutRules.matches(#"\b(?:walkers?|hikers?|cyclists?|cross(?:es|ed|ing))\b"#, text) { return "pose.walk_casual" }
        return nil
    }
}
