import Foundation

enum PromptFidelity {
    // A small language model may tidy a fragment, but cannot drop its concrete content.
    static func preservesContent(original: String, candidate: String) -> Bool {
        let ignored: Set<String> = ["a", "an", "the", "and", "of", "to", "is", "are", "please", "draw", "show", "me", "image", "frame", "shot"]
        func words(_ value: String) -> Set<String> {
            Set(value.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty && !ignored.contains($0) })
        }
        let source = words(original), output = words(candidate)
        return !candidate.isEmpty && candidate.count <= max(original.count * 3, 120) && source == output
    }
}

enum ShotStaging {
    private enum PronounSet {
        case she, he, they

        var subject: String {
            switch self { case .she: "she"; case .he: "he"; case .they: "they" }
        }
        var possessive: String {
            switch self { case .she: "her"; case .he: "his"; case .they: "their" }
        }
        var be: String {
            switch self { case .she, .he: "is"; case .they: "are" }
        }
        func present(_ singular: String, _ plural: String) -> String {
            self == .they ? plural : singular
        }
    }

    private struct OpeningObservation {
        let subject: String
        let place: String
        let openingRef: String
        let openingNoun: String
        let stance: String?
        let gazeContinuous: String
        let optics: String?
        let destination: String?
        let directTarget: String?
        let extraClauses: [String]
        let pronouns: PronounSet
        let isPluralSubject: Bool
    }

    private static let openingNounCore = #"(?:window|doorway|door|porthole|hatch|skylight|casement|transom|slit)s?"#
    private static let openingAdjectives = #"(?:open|closed|tall|narrow|small|large|round|wooden|cracked|frosted|arched|heavy|steel|iron|dark|wide|high|low|glass|screen|sliding|front|back|side|french|bay|observation|casement)"#
    private static let placeNouns = #"(?:bedroom|kitchen|cabin|study|office|attic|cellar|basement|parlor|living\s+room|dining\s+room|classroom|hospital\s+room|dorm\s+room|waiting\s+room|room|barn|cottage|house|apartment|hall|hallway|corridor|ship(?:'s|’s)?|boat(?:'s|’s)?|submarine|bunker|watchtower|tower|lighthouse|wheelhouse|cockpit|nursery|library|workshop|garage|hut|tent|compartment|observatory|dome|alcove|loft|shed|trailer|car|truck|van|bus|train)"#
    private static let gazeVerbPattern = #"(?:look(?:s|ing|ed)?|peer(?:s|ing|ed)?|gaz(?:e|es|ing|ed)|star(?:e|es|ing|ed)|watch(?:es|ing|ed)?|sp(?:y|ies|ying|ied))"#
    private static let stanceVerbPattern = #"(?:stand(?:s|ing)?|stood|sit(?:s|ting)?|sat|kneel(?:s|ing|ed)?|knelt|crouch(?:es|ing|ed)?|perch(?:es|ing|ed)?|lean(?:s|ing|ed)?)"#
    private static let opticsPattern = #"(?:with|using|holding|through)\s+((?:a\s+pair\s+of\s+)?(?:binoculars|opera\s+glasses|field\s+glasses|night[- ]vision\s+goggles)|(?:a|an|the|her|his|their)?\s*(?:[a-z-]+\s+){0,2}(?:telescope|spyglass|monocular|camera))"#

    private static let cameraOrAngleRegex = try! NSRegularExpression(
        pattern: #"\b(?:(?<!with\s)(?<!using\s)(?<!holding\s)(?<!with\s(?:a|an|the|her|his|their)\s)(?<!using\s(?:a|an|the|her|his|their)\s)(?<!holding\s(?:a|an|the|her|his|their)\s)(?<!through\s(?:a|an|the|her|his|their)\s)camera|p\.?\s*o\.?\s*v\.?|point[- ]of[- ]view|over[- ]the[- ]shoulder|close[- ]?up|two[- ]shot|wide shot|medium shot|establishing shot|(?:high|low|dutch|reverse|wide|tight|camera)[- ]angles?|(?<!in )\bangle\b|(?:side|rear|front|overhead|aerial|bird['’]?s[- ]eye)\s+view)\b"#,
        options: .caseInsensitive
    )

    private static let outsideLookingInRegex = try! NSRegularExpression(
        pattern: #"(?:\b(?:look(?:s|ing|ed)?|peer(?:s|ing|ed)?|gaz(?:e|es|ing|ed)|star(?:e|es|ing|ed)|watch(?:es|ing|ed)?|sp(?:y|ies|ying|ied))\s+(?:in|inside|inward|inwards)\b|\b(?:from\s+)?outside\b.*\b(?:look(?:s|ing|ed)?|peer(?:s|ing|ed)?|gaz(?:e|es|ing|ed)|star(?:e|es|ing|ed)|watch(?:es|ing|ed)?|sp(?:y|ies|ying|ied))\s+(?:in|into|through)\b|\b(?:in|from|on)\s+(?:the\s+|a\s+|an\s+)?(?:back\s*yard|front\s+yard|yard|garden|street|road|alley|driveway|sidewalk|porch|patio|courtyard|outside)\b.*\b(?:look(?:s|ing|ed)?|peer(?:s|ing|ed)?|gaz(?:e|es|ing|ed)|star(?:e|es|ing|ed)|watch(?:es|ing|ed)?|sp(?:y|ies|ying|ied))\s+(?:in|into|through)\b|\bthrough\s+(?:the|a|an)\s+(?:\w+\s+){0,2}(?:window|doorway|door|porthole|hatch)\s+into\s+(?:the\s+)?(?:room|bedroom|kitchen|living\s+room|house|cabin|cottage|hall|office|study|shop|store|cafe|bar|classroom|attic|cellar|basement)\b)"#,
        options: .caseInsensitive
    )

    private static let sourceDestinationRegex = try! NSRegularExpression(
        pattern: #"\b(?:looks?|looking|peers?|peering|gazes?|gazing|stares?|staring|watches?|watching|spies|spying)\s+(?:(?:out(?:\s+of|\s+through)?|through)\s+(?:(?:the|a|an|her|his|their)\s+)?(?:[^,.;:!?\n]{0,30})\s*,?\s*)?(into|at|toward|towards|over|across|down\s+at|down\s+into|up\s+at)\s+((?:the\s+)?[^,.;:!?\n]+)"#,
        options: .caseInsensitive
    )

    private static let femaleNames: Set<String> = [
        "ava", "mildred", "mara", "elena", "claire", "nora", "sarah", "emma", "olivia", "sophia",
        "mia", "anna", "alice", "lucy", "mary", "jane", "kate", "laura", "julia", "rachel",
        "hannah", "dotty", "zo", "pearl", "amber", "angelina", "maya", "rosa", "iris"
    ]
    private static let maleNames: Set<String> = [
        "tom", "marco", "leo", "john", "james", "mark", "paul", "peter", "luke", "max",
        "jack", "ben", "david", "daniel", "michael", "robert", "william", "richard", "henry",
        "george", "arthur", "charles", "edward", "frank", "harry", "walter", "arnold", "strawn",
        "conan", "oliver", "nathan", "winer", "hardin", "corin"
    ]
    private static let femaleNouns: Set<String> = [
        "woman", "girl", "lady", "mother", "mom", "mum", "daughter", "sister", "aunt",
        "grandmother", "queen", "princess", "waitress", "actress", "wife", "bride", "mrs", "ms"
    ]
    private static let maleNouns: Set<String> = [
        "man", "boy", "guy", "father", "dad", "son", "brother", "uncle", "grandfather",
        "king", "prince", "waiter", "actor", "husband", "groom", "mr", "sir", "bearded"
    ]
    private static let pluralStarters: Set<String> = [
        "two", "three", "four", "five", "six", "both", "several", "many", "some", "the"
    ]

    /// Rewrites an inside-looking-out shot into camera-first staging while leaving all other shots unchanged.
    static func prepare(_ text: String, sourceText: String = "") -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }

        if let rewritten = rewriteInsideLookingOut(trimmed, sourceText: sourceText) {
            return rewritten
        }
        return applyDefaultStaging(text)
    }

    private static func applyDefaultStaging(_ text: String) -> String {
        var result = text.replacingOccurrences(of: #"\bglancing\s+(?:over\s+)?(?:to|toward)\s+"#, with: "turning their head and looking at ", options: [.regularExpression, .caseInsensitive])
        // Translate motion into its visible end state without replacing the user's action.
        let negated = text.range(of: #"\b(?:not|never|don't|doesn't)\s+lower(?:s|ing|ed)?\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        if !negated, text.range(of: #"\blower(?:s|ing|ed)?\s+(?:the\s+|her\s+|his\s+|their\s+)?binoculars\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            for (motion, pose) in [("lowers", "holds"), ("lowering", "holding"), ("lowered", "held"), ("lower", "hold")] {
                result = result.replacingOccurrences(of: "\\b" + motion + #"(\s+(?:(?:the|her|his|their)\s+)?binoculars)\b"#, with: pose + "$1 down at waist level", options: [.regularExpression, .caseInsensitive])
            }
            result += " The hands and binoculars are near the hips, far below the uncovered face."
        }
        return result
    }

    private static func rewriteInsideLookingOut(_ text: String, sourceText: String) -> String? {
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        guard cameraOrAngleRegex.firstMatch(in: text, range: fullRange) == nil else { return nil }
        guard outsideLookingInRegex.firstMatch(in: text, range: fullRange) == nil else { return nil }

        let sentences = splitSentences(text)
        guard !sentences.isEmpty else { return nil }

        var outputSentences: [String] = []
        var transformed = false

        for sentence in sentences {
            if !transformed, let obs = parseOpeningObservation(sentence, fullShotText: text, sourceText: sourceText) {
                outputSentences.append(renderObservation(obs))
                transformed = true
            } else {
                outputSentences.append(applyDefaultStaging(sentence))
            }
        }

        return transformed ? outputSentences.joined(separator: " ") : nil
    }

    private static func parseOpeningObservation(_ sentence: String, fullShotText: String, sourceText: String) -> OpeningObservation? {
        let ns = sentence as NSString
        let range = NSRange(location: 0, length: ns.length)

        // Ensure the sentence expresses looking/leaning out/through/from an opening, not acting on it or looking at it.
        guard let openingMatch = findOutwardOpening(in: sentence) else { return nil }

        let explicitPlace = findExplicitInsidePlace(in: sentence)
        let impliedPlace = openingMatch.impliedPlace
        guard let rawPlace = explicitPlace?.place ?? impliedPlace else { return nil }
        let place = normalizePlace(rawPlace)

        guard let subjectInfo = extractSubject(from: sentence, explicitPlaceRange: explicitPlace?.range, openingRange: openingMatch.fullRange) else {
            return nil
        }

        let (pronouns, isPluralSubject) = inferPronouns(subject: subjectInfo.subject, fullText: fullShotText)
        let stance = extractStance(in: sentence, excluding: subjectInfo.range)
        let gazeContinuous = extractGazeContinuous(in: sentence, excluding: subjectInfo.range)
        let opticsInfo = extractOptics(in: sentence)
        let (destination, directTarget, destRange) = extractDestination(
            in: sentence,
            gazeVerb: gazeContinuous,
            openingRange: openingMatch.fullRange,
            opticsRange: opticsInfo?.range,
            sourceText: sourceText
        )

        var consumed: [NSRange] = [subjectInfo.range, openingMatch.fullRange]
        if let explicitPlace { consumed.append(explicitPlace.range) }
        if let opticsInfo { consumed.append(opticsInfo.range) }
        if let destRange { consumed.append(destRange) }
        let extraClauses = extractExtraClauses(
            from: sentence,
            subjectRange: subjectInfo.range,
            consumed: consumed,
            stance: stance,
            gazeContinuous: gazeContinuous
        )

        // Ensure we didn't capture a mere "at the window" or "leans against the door" without outward sight line.
        if gazeContinuous == "looking", stance == nil,
           sentence.range(of: #"\b(?:leaning|leans|leaned|lean)\s+out\b"#, options: [.regularExpression, .caseInsensitive]) == nil,
           sentence.range(of: #"\b(?:looks?|looking|looked)\s+(?:out|through)\b"#, options: [.regularExpression, .caseInsensitive]) == nil {
            return nil
        }
        _ = range
        return OpeningObservation(
            subject: subjectInfo.subject,
            place: place,
            openingRef: openingMatch.ref,
            openingNoun: openingMatch.noun,
            stance: stance,
            gazeContinuous: gazeContinuous,
            optics: opticsInfo?.cleaned,
            destination: destination,
            directTarget: directTarget,
            extraClauses: extraClauses,
            pronouns: pronouns,
            isPluralSubject: isPluralSubject
        )
    }

    private struct OpeningMatch {
        let fullRange: NSRange
        let ref: String
        let noun: String
        let impliedPlace: String?
    }

    private static func findOutwardOpening(in sentence: String) -> OpeningMatch? {
        let pattern = #"\b((?:the|a|an|her|his|their)\s+)?((?:"# + placeNouns + #"\s+)*)((?:"# + openingAdjectives + #"\s+)*)("# + openingNounCore + #")\b"#
        let regex = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        let ns = sentence as NSString
        let matches = regex.matches(in: sentence, range: NSRange(location: 0, length: ns.length))
        for m in matches {
            let det = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces) : ""
            let placeMod = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces) : ""
            let adjMod = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces) : ""
            let noun = ns.substring(with: m.range(at: 4)).lowercased()

            var impliedPlace: String?
            if !placeMod.isEmpty {
                let cleanPlace = placeMod.replacingOccurrences(of: #"(?:'s|’s)$"#, with: "", options: .regularExpression)
                let prefix = det.isEmpty ? "the" : (["a", "an"].contains(det.lowercased()) ? "the" : det.lowercased())
                impliedPlace = "\(prefix) \(cleanPlace)"
            }
            let refPieces = [det.isEmpty ? "the" : det.lowercased(), placeMod, adjMod, noun].filter { !$0.isEmpty }
            let ref = refPieces.joined(separator: " ")
            let candidate = OpeningMatch(fullRange: m.range, ref: ref, noun: noun, impliedPlace: impliedPlace)
            if hasOutwardGazeOrLean(in: sentence, openingMatch: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func hasOutwardGazeOrLean(in sentence: String, openingMatch: OpeningMatch) -> Bool {
        let lower = sentence.lowercased()
        let hasGazeVerb = sentence.range(of: #"\b"# + gazeVerbPattern + #"\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        let hasLeanOut = sentence.range(of: #"\blean(?:s|ing|ed)?\s+(?:out(?:\s+of|\s+through)?|across|through)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        guard hasGazeVerb || hasLeanOut else { return false }

        // Reject looking AT the opening itself (e.g., "looks at the window", "stares at the closed door").
        let lookingAtOpening = #"\b"# + gazeVerbPattern + #"\s+(?:directly\s+|back\s+|over\s+)?(?:at|to|toward|towards)\s+(?:[^,.;!?]*\b)?\Q"# + openingMatch.noun + #"\E\b"#
        if sentence.range(of: lookingAtOpening, options: [.regularExpression, .caseInsensitive]) != nil,
           sentence.range(of: #"\b(?:out|through)\b"#, options: [.regularExpression, .caseInsensitive]) == nil {
            return false
        }

        // Accept: outward preposition with opening, "through <opening>", "from <opening>", or "at/by <opening>, <gaze> out".
        let outwardPatterns = [
            #"\b(?:out(?:\s+of|\s+through)?|through|from)\s+(?:[^,.;!?]*\b)?\Q"# + openingMatch.noun + #"\E\b"#,
            #"\b(?:at|by|near|beside|in\s+front\s+of)\s+(?:[^,.;!?]*\b)?\Q"# + openingMatch.noun + #"\E\b.*\b(?:looking|peering|gazing|staring|watching|spying|looks|peers|gazes|stares|watches|spies)\s+out\b"#,
            #"\b(?:looking|peering|gazing|staring|spying|looks|peers|gazes|stares|spies)\s+out\b.*\b(?:from|at|through)\s+(?:[^,.;!?]*\b)?\Q"# + openingMatch.noun + #"\E\b"#
        ]
        if outwardPatterns.contains(where: { sentence.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) {
            return true
        }
        _ = lower
        return false
    }

    private static func findExplicitInsidePlace(in sentence: String) -> (place: String, range: NSRange)? {
        let patterns = [
            #"(?:^|[,\s])(?:from\s+)?(?:inside|within)\s+((?:the|a|an|her|his|their)\s+[^,.;:!?\n]+?)(?=\s*(?:,|;|—|--|\.|$|\b(?:and|as|while|leaning|leans|looking|looks|peering|peers|gazing|gazes|staring|stares|watching|watches|spying|spies|standing|stands|sitting|sits|at|by|near|with)\b))"#,
            #"(?:^|[,\s])(?:from\s+)?in\s+((?:the|a|an|her|his|their)\s+"# + placeNouns + #")\b"#
        ]
        let ns = sentence as NSString
        for pattern in patterns {
            let regex = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
            if let m = regex.firstMatch(in: sentence, range: NSRange(location: 0, length: ns.length)) {
                let place = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                return (place, m.range)
            }
        }
        return nil
    }

    private static func normalizePlace(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:"))
        if trimmed.range(of: #"^(?:the|a|an|her|his|their)\s+"#, options: [.regularExpression, .caseInsensitive]) != nil {
            if trimmed.lowercased().hasPrefix("a ") || trimmed.lowercased().hasPrefix("an ") {
                return "the " + trimmed.split(separator: " ", maxSplits: 1).dropFirst().joined(separator: " ")
            }
            return trimmed
        }
        return "the " + trimmed
    }

    private static func extractSubject(from sentence: String, explicitPlaceRange: NSRange?, openingRange: NSRange) -> (subject: String, range: NSRange)? {
        let ns = sentence as NSString
        var searchStart = 0

        // Skip leading "Inside <place>," or "At/From <opening>," clauses before the subject.
        while true {
            let tail = ns.substring(from: searchStart)
            if let explicitPlaceRange, explicitPlaceRange.location >= searchStart,
               ns.substring(with: NSRange(location: searchStart, length: explicitPlaceRange.location - searchStart)).trimmingCharacters(in: .whitespaces).isEmpty {
                let afterPlace = NSMaxRange(explicitPlaceRange)
                let afterTail = ns.substring(from: afterPlace)
                let commaOffset = afterTail.range(of: #"^\s*,\s*"#, options: .regularExpression)?.upperBound.utf16Offset(in: afterTail) ?? 0
                if commaOffset > 0 {
                    searchStart = afterPlace + commaOffset
                    continue
                }
            }
            if openingRange.location >= searchStart,
               let leadingPrep = tail.range(of: #"^(?:at|by|near|beside|from|through)\s+"#, options: [.regularExpression, .caseInsensitive]),
               leadingPrep.lowerBound == tail.startIndex,
               openingRange.location - searchStart <= 32 {
                let afterOpening = NSMaxRange(openingRange)
                let afterTail = ns.substring(from: afterOpening)
                if let comma = afterTail.range(of: #"^\s*,\s*"#, options: .regularExpression) {
                    searchStart = afterOpening + comma.upperBound.utf16Offset(in: afterTail)
                    continue
                }
            }
            break
        }

        let tail = ns.substring(from: searchStart)
        let stopPattern = #"(?:,\s*(?:inside|within|in\s+(?:the|a|an|her|his|their)|wearing|holding|clutching|gripping|carrying)\b|\s+(?:is|are|was|were)\s+(?:inside|within|at|by|standing|sitting|kneeling|crouching|leaning|looking|peering|gazing|staring|watching|spying)\b|\s+(?:"# + stanceVerbPattern + #"|"# + gazeVerbPattern + #")\b|,\s*(?:leaning|looking|peering|gazing|staring|watching|spying|standing|sitting|kneeling|crouching)\b)"#
        let stopRegex = try! NSRegularExpression(pattern: stopPattern, options: .caseInsensitive)
        let tailNS = tail as NSString
        let limit = min(tailNS.length, max(0, openingRange.location - searchStart))
        let matchRange = NSRange(location: 0, length: tailNS.length)
        let stopLoc = stopRegex.firstMatch(in: tail, range: matchRange)?.range.location ?? limit
        let subjectEnd = min(stopLoc, tailNS.length)
        guard subjectEnd > 0 else { return nil }

        let rawSubject = tailNS.substring(with: NSRange(location: 0, length: subjectEnd))
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:"))
        guard !rawSubject.isEmpty else { return nil }
        return (rawSubject, NSRange(location: searchStart, length: subjectEnd))
    }

    private static func inferPronouns(subject: String, fullText: String) -> (PronounSet, Bool) {
        let lowerSubj = subject.lowercased()
        let subjectHead = lowerSubj.split(separator: ",", maxSplits: 1).first.map(String.init) ?? lowerSubj
        let headWords = subjectHead.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let pluralWords: Set<String> = ["kids", "children", "siblings", "twins", "guards", "friends", "parents", "people", "men", "women", "boys", "girls", "soldiers", "sailors", "officers"]
        let isPlural = subjectHead.contains(" and ") || subjectHead.contains(" & ")
            || (headWords.first.map { pluralStarters.contains($0) } == true && headWords.count >= 2 && headWords[1].hasSuffix("s"))
            || headWords.contains(where: { pluralWords.contains($0) })
        if isPlural { return (.they, true) }

        let lowerFull = fullText.lowercased()
        if lowerFull.range(of: #"\b(?:they|their|theirs|themselves)\b"#, options: .regularExpression) != nil {
            return (.they, false)
        }
        if lowerFull.range(of: #"\b(?:she|her|hers|herself)\b"#, options: .regularExpression) != nil {
            return (.she, false)
        }
        if lowerFull.range(of: #"\b(?:he|his|him|himself)\b"#, options: .regularExpression) != nil {
            return (.he, false)
        }
        let words = lowerSubj.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if words.contains(where: { femaleNouns.contains($0) }) { return (.she, false) }
        if words.contains(where: { maleNouns.contains($0) }) { return (.he, false) }
        if let first = words.first {
            if femaleNames.contains(first) { return (.she, false) }
            if maleNames.contains(first) { return (.he, false) }
        }
        return (.they, false)
    }

    private static func extractStance(in sentence: String, excluding subjectRange: NSRange) -> String? {
        let ns = sentence as NSString
        let tailStart = NSMaxRange(subjectRange)
        guard tailStart < ns.length else { return nil }
        let tail = ns.substring(from: tailStart)
        let regex = try! NSRegularExpression(pattern: #"\b("# + stanceVerbPattern + #")\b"#, options: .caseInsensitive)
        guard let m = regex.firstMatch(in: tail, range: NSRange(location: 0, length: (tail as NSString).length)) else {
            return nil
        }
        let word = (tail as NSString).substring(with: m.range(at: 1)).lowercased()
        if word.hasPrefix("stand") || word == "stood" { return "stand" }
        if word.hasPrefix("sit") || word == "sat" { return "sit" }
        if word.hasPrefix("kneel") || word == "knelt" { return "kneel" }
        if word.hasPrefix("crouch") { return "crouch" }
        if word.hasPrefix("perch") { return "perch" }
        if word.hasPrefix("lean") { return "lean" }
        return nil
    }

    private static func extractGazeContinuous(in sentence: String, excluding subjectRange: NSRange) -> String {
        let ns = sentence as NSString
        let tailStart = min(ns.length, NSMaxRange(subjectRange))
        let tail = ns.substring(from: tailStart)
        let regex = try! NSRegularExpression(pattern: #"\b("# + gazeVerbPattern + #")\b"#, options: .caseInsensitive)
        guard let m = regex.firstMatch(in: tail, range: NSRange(location: 0, length: (tail as NSString).length)) else {
            return "looking"
        }
        let word = (tail as NSString).substring(with: m.range(at: 1)).lowercased()
        if word.hasPrefix("peer") { return "peering" }
        if word.hasPrefix("gaz") { return "gazing" }
        if word.hasPrefix("star") { return "staring" }
        if word.hasPrefix("watch") { return "watching" }
        if word.hasPrefix("sp") { return "spying" }
        return "looking"
    }

    private static func extractOptics(in sentence: String) -> (cleaned: String, range: NSRange)? {
        let regex = try! NSRegularExpression(pattern: opticsPattern, options: .caseInsensitive)
        let ns = sentence as NSString
        guard let m = regex.firstMatch(in: sentence, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var raw = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        raw = raw.replacingOccurrences(of: #"^(?:a\s+pair\s+of\s+|the\s+|her\s+|his\s+|their\s+)"#, with: "", options: [.regularExpression, .caseInsensitive])
        let lower = raw.lowercased()
        if ["telescope", "spyglass", "monocular", "camera"].contains(lower) {
            raw = "a " + raw
        }
        return (raw, m.range)
    }

    private static func extractDestination(
        in sentence: String,
        gazeVerb: String,
        openingRange: NSRange,
        opticsRange: NSRange?,
        sourceText: String
    ) -> (destination: String?, directTarget: String?, range: NSRange?) {
        let ns = sentence as NSString

        // 1. Direct object of "watches" / "watching" before "from/through/at <opening>".
        if gazeVerb == "watching" {
            let watchRegex = try! NSRegularExpression(
                pattern: #"\bwatch(?:es|ing|ed)?\s+([^,.;:!?\n]+?)(?=\s+(?:from|through|out|with|while|as)\b)"#,
                options: .caseInsensitive
            )
            if let m = watchRegex.firstMatch(in: sentence, range: NSRange(location: 0, length: ns.length)) {
                let target = cleanDestination(ns.substring(with: m.range(at: 1)))
                if !target.isEmpty {
                    return (nil, target, m.range(at: 1))
                }
            }
        }

        // 2. Explicit outward destination in the shot sentence itself.
        let prepRegex = try! NSRegularExpression(
            pattern: #"(?:\b"# + gazeVerbPattern + #"\s+(?:(?:out(?:\s+of|\s+through)?(?:\s+[^,.;:!?\n]{0,40}?)?|through\s+[^,.;:!?\n]{0,40}?)\s+)?|\blean(?:s|ing|ed)?\s+out(?:\s+of|\s+through)?\s+[^,.;:!?\n]{0,40}?\s+)(into|at|toward|towards|over|across|down\s+at|down\s+into|up\s+at|onto|on)\s+([^,.;:!?\n]+)"#,
            options: .caseInsensitive
        )
        if let m = prepRegex.firstMatch(in: sentence, range: NSRange(location: 0, length: ns.length)) {
            let prep = ns.substring(with: m.range(at: 1)).lowercased()
            var target = ns.substring(with: m.range(at: 2))
            if let opticsCut = target.range(of: #"\s+(?:with|using|holding)\s+(?:a\s+pair\s+of\s+)?(?:binoculars|telescope|spyglass|camera|opera\s+glasses|monocular)"#, options: [.regularExpression, .caseInsensitive]) {
                target = String(target[..<opticsCut.lowerBound])
            }
            if let fromCut = target.range(of: #"\s+(?:(?:from|through)\s+(?:the|her|his|their|a|an)\b|(?:while|as)\b)"#, options: [.regularExpression, .caseInsensitive]) {
                target = String(target[..<fromCut.lowerBound])
            }
            let cleanedTarget = cleanDestination(target)
            let rangeLen = m.range(at: 1).length + 1 + (cleanedTarget as NSString).length
            let destRange = NSRange(location: m.range(at: 1).location, length: min(rangeLen, ns.length - m.range(at: 1).location))
            if !cleanedTarget.isEmpty, NSIntersectionRange(destRange, openingRange).length == 0 {
                return ("\(prep) \(cleanedTarget)", nil, destRange)
            }
        }

        // 3. Carry over destination from screenplay action lines when the shot doesn't name one.
        let actionSource = sourceText.components(separatedBy: .newlines).prefix { line in
            line.range(of: #"^[A-Za-z0-9'’ .,#&-]{1,45}:\s+"#, options: .regularExpression) == nil
        }.joined(separator: "\n")
        if !actionSource.isEmpty {
            let srcNS = actionSource as NSString
            if let m = sourceDestinationRegex.firstMatch(in: actionSource, range: NSRange(location: 0, length: srcNS.length)) {
                let prep = srcNS.substring(with: m.range(at: 1)).lowercased()
                let target = cleanDestination(srcNS.substring(with: m.range(at: 2)))
                if !target.isEmpty {
                    return ("\(prep) \(target)", nil, nil)
                }
            }
        }

        _ = opticsRange
        return (nil, nil, nil)
    }

    private static func cleanDestination(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:!?\"'"))
            .replacingOccurrences(of: #"\bbackyard\b"#, with: "back yard", options: [.regularExpression, .caseInsensitive])
    }

    private static func extractExtraClauses(
        from sentence: String,
        subjectRange: NSRange,
        consumed: [NSRange],
        stance: String?,
        gazeContinuous: String
    ) -> [String] {
        // Preserve comma-separated or "while/as ..." clauses that introduce details not restated by the rule.
        let ns = sentence as NSString
        let tailStart = NSMaxRange(subjectRange)
        guard tailStart < ns.length else { return [] }
        let tail = ns.substring(from: tailStart)
        let parts = tail.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .")) }
            .filter { !$0.isEmpty }
        var extras: [String] = []
        let restatedPattern = #"(?i)^(?:(?:inside|within|in|from|at|by|near|beside)\s+|(?:"# + stanceVerbPattern + #"|"# + gazeVerbPattern + #")\b|out\s+(?:of|through)\b|through\s+)"#
        for part in parts {
            if part.range(of: restatedPattern, options: .regularExpression) != nil {
                // Check for a trailing "while ..." or "as ..." clause attached after the destination.
                if let subMatch = part.range(of: #"\s+(while|as)\s+([^,.;!?]+)$"#, options: [.regularExpression, .caseInsensitive]) {
                    let sub = String(part[subMatch]).trimmingCharacters(in: .whitespaces)
                    if sub.split(whereSeparator: \.isWhitespace).count >= 3 {
                        extras.append(sub)
                    }
                }
                continue
            }
            if part.range(of: #"^(?:with|using|holding|through)\s+(?:a\s+pair\s+of\s+)?(?:binoculars|opera\s+glasses|field\s+glasses|night[- ]vision\s+goggles|(?:a|an|the|her|his|their)?\s*(?:[a-z-]+\s+){0,2}(?:telescope|spyglass|monocular|camera))\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                continue
            }
            if part.split(whereSeparator: \.isWhitespace).count >= 2 {
                extras.append(part)
            }
        }
        _ = (consumed, stance, gazeContinuous)
        return extras
    }

    private static func renderObservation(_ obs: OpeningObservation) -> String {
        let p = obs.pronouns
        let outsideParens = obs.subject.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        let subjectJoin = outsideParens.contains(",") ? "\(obs.subject)," : obs.subject
        let firstSentence = obs.isPluralSubject
            ? "The camera is behind \(subjectJoin) from inside \(obs.place)."
            : "The camera looks over the shoulder of \(subjectJoin) from inside \(obs.place)."

        let isWindow = obs.openingNoun.hasPrefix("window")
        let isLeaning = obs.stance == "lean"
        let isSingleEyeOptic = obs.optics.map {
            let lower = $0.lowercased()
            return lower.contains("telescope") || lower.contains("spyglass") || lower.contains("monocular") || lower.contains("camera")
        } ?? false

        let foregroundBody: String
        if let optics = obs.optics {
            let target = isSingleEyeOptic ? "to \(p.possessive) eye" : "against \(p.possessive) eyes"
            let posture: String
            if isLeaning {
                let leanVerb = p.present("leans", "lean")
                posture = isWindow ? "as \(p.subject) \(leanVerb) across the open sill" : "as \(p.subject) \(leanVerb) out the open \(obs.openingNoun)"
            } else if let stance = obs.stance {
                posture = "as \(p.subject) \(conjugate(stance, pronouns: p)) at \(obs.openingRef)"
            } else {
                let faceVerb = p.present("faces", "face")
                posture = "as \(p.subject) \(faceVerb) outward through \(obs.openingRef)"
            }
            foregroundBody = "\(p.possessive) hands hold \(optics) \(target) \(posture)"
        } else if isLeaning {
            let leanVerb = p.present("leans", "lean")
            foregroundBody = isWindow
                ? "\(p.subject) \(leanVerb) across the open sill"
                : "\(p.subject) \(leanVerb) out the open \(obs.openingNoun)"
        } else if let stance = obs.stance {
            foregroundBody = obs.isPluralSubject
                ? "seen from behind, \(p.subject) \(conjugate(stance, pronouns: p)) side by side at \(obs.openingRef), facing outward"
                : "\(p.subject) \(conjugate(stance, pronouns: p)) at \(obs.openingRef)"
        } else {
            let faceVerb = p.present("faces", "face")
            foregroundBody = "\(p.subject) \(faceVerb) outward at \(obs.openingRef)"
        }

        let secondSentence = "In the foreground, \(foregroundBody)."

        let thirdSentence: String
        if let directTarget = obs.directTarget {
            thirdSentence = "\(p.subject.capitalized) \(p.be) watching \(directTarget) outside."
        } else if let destination = obs.destination {
            thirdSentence = "\(p.subject.capitalized) \(p.be) \(obs.gazeContinuous) out \(destination)."
        } else {
            thirdSentence = "\(p.subject.capitalized) \(p.be) \(obs.gazeContinuous) out through \(obs.openingRef)."
        }

        var parts = [firstSentence, secondSentence, thirdSentence]
        for clause in obs.extraClauses {
            let clean = clause.trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
            guard !clean.isEmpty else { continue }
            let capitalized = clean.prefix(1).uppercased() + clean.dropFirst()
            parts.append(capitalized + ".")
        }
        return parts.joined(separator: " ")
    }

    private static func conjugate(_ base: String, pronouns: PronounSet) -> String {
        switch base {
        case "stand": return pronouns.present("stands", "stand")
        case "sit": return pronouns.present("sits", "sit")
        case "kneel": return pronouns.present("kneels", "kneel")
        case "crouch": return pronouns.present("crouches", "crouch")
        case "perch": return pronouns.present("perches", "perch")
        case "lean": return pronouns.present("leans", "lean")
        default: return base
        }
    }

    private static func splitSentences(_ text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"(?<=[.!?])\s+"#)
        let ns = text as NSString
        var out: [String] = []
        var last = 0
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let part = ns.substring(with: NSRange(location: last, length: m.range.location - last)).trimmingCharacters(in: .whitespaces)
            if !part.isEmpty { out.append(part) }
            last = NSMaxRange(m.range)
        }
        let tail = ns.substring(from: last).trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { out.append(tail) }
        return out
    }
}
