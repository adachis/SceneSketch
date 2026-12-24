import Foundation

enum DescriptionBlocking {
    static let handContactVerb = #"\b(?:hold(?:s|ing)?|held|tak(?:e|es|ing)|took|grasp\w*|clasp\w*|grip\w*|grab\w*)\s+(?:on\s+to\s+)?"#
    static let handContactObject = #"\s+(?:hands?|wrists?)\b(?!\s+(?:up|over|against|off|on|in|back|away|above|across|out|to|under|near)\b)"#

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
}
