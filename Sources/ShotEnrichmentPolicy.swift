import Foundation

struct SceneHeadingParts: Equatable, Sendable {
    var heading: String
    var intExt: String
    var place: String
    var timeOfDay: String
}

struct RawShotEnrichment: Codable, Equatable, Sendable {
    var inFrame: [String]
    var visualDescription: String
    var inferred: [String]

    enum CodingKeys: String, CodingKey {
        case inFrame = "in_frame"
        case visualDescription = "visual_description"
        case inferred
    }
}

enum ShotEnrichmentPolicy {
    static let systemPrompt = """
You convert a sparse screenplay action line into a concise, drawable storyboard frame description.
Output ONLY a single JSON object with keys: "in_frame", "visual_description", "inferred".

Rules:
- "in_frame": array of exact character names visible in this frame (from Characters in scene so far, or newly introduced in Current action). Use [] if no character is visible. Never include scene headings, locations, or camera terms in "in_frame".
- "visual_description": 1 to 3 short sentences (25-50 words, strictly under 60 words), describing one static visual frame:
  1. Resolve pronouns ("he", "she", "they", "him", "her") to exact character names using Preceding speaker, Previous enriched shots, and Characters in scene so far.
  2. State who is where, what they are doing, their visible pose and facial expression, framing-relevant staging, and the environment and light implied by the scene heading (INT/EXT, place, time of day) and Location description.
  3. Refer to characters ONLY by name. NEVER state, copy, or invent any character's age, hair, eye color, ethnicity/skin tone, build, or glasses (the app substitutes library descriptions). Strip any parenthetical age or trait tags from Current action.
  4. You MAY infer plausible character positions, spatial staging, expressions, set dressing, and lighting.
  5. Depict ONLY visible things: omit dialogue quotes, offscreen sounds, internal thoughts, camera directions, and scene headings.
  6. NO readable text, signs, title cards, labels, newspapers, or screens with words; describe any sign or surface as blank.
- "inferred": 2 to 5 short phrases listing visual details you added that were not explicitly stated in Current action.
"""

    private static let headingIORegex = try! NSRegularExpression(
        pattern: #"^(INT\.?/EXT\.?|EXT\.?/INT\.?|INT\.?|EXT\.?|I/E\.?)\s+(.*)$"#,
        options: .caseInsensitive
    )
    private static let headingTODRegex = try! NSRegularExpression(
        pattern: #"^(.*?)\s+[-–—]+\s+(DAY|NIGHT|DAWN|DUSK|MORNING|EARLY MORNING|LATE AFTERNOON|AFTERNOON|EVENING|SUNSET|SUNRISE|CONTINUOUS|LATER|SAME|MOMENTS LATER|THE PREVIOUS NIGHT.*)$"#,
        options: .caseInsensitive
    )
    private static let speakerLineRegex = try! NSRegularExpression(
        pattern: #"^([A-Za-z0-9'’ .,#&-]{1,45}):\s+(.+)$"#
    )
    private static let noisyEntityRegex = try! NSRegularExpression(
        pattern: #"(?:\bVoice\b|’s\s+Voice|'s\s+Voice|[“"?!]|  )"#,
        options: .caseInsensitive
    )

    static func parseSceneHeading(_ heading: String) -> SceneHeadingParts {
        let text = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = text as NSString
        var intExt = ""
        var rest = text
        if let m = headingIORegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            intExt = ns.substring(with: m.range(at: 1)).uppercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            rest = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let restNS = rest as NSString
        let place: String
        let timeOfDay: String
        if let m = headingTODRegex.firstMatch(in: rest, range: NSRange(location: 0, length: restNS.length)) {
            place = restNS.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            timeOfDay = restNS.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        } else {
            place = rest
            timeOfDay = "unspecified"
        }
        return SceneHeadingParts(
            heading: text,
            intExt: intExt.isEmpty ? "unspecified" : intExt,
            place: place,
            timeOfDay: timeOfDay
        )
    }

    static func formatContextPack(
        sceneHeading: String,
        locationDescription: String,
        charactersSoFar: [String],
        previousShots: [String],
        precedingSpeaker: String,
        currentAction: String
    ) -> String {
        let parsed = parseSceneHeading(sceneHeading)
        let chars = charactersSoFar.isEmpty ? "(none)" : charactersSoFar.joined(separator: ", ")
        let prevBlock = previousShots.isEmpty
            ? "- (none)"
            : previousShots.suffix(2).map { "- \($0)" }.joined(separator: "\n")
        let speaker = precedingSpeaker.isEmpty ? "(none — did not follow dialogue)" : precedingSpeaker
        let loc = locationDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
Scene heading: \(sceneHeading)
Parsed heading: INT/EXT=\(parsed.intExt) | Place=\(parsed.place) | Time of day=\(parsed.timeOfDay)
Location description: \(loc.isEmpty ? "(none)" : loc)
Characters in scene so far: \(chars)
Previous enriched shots:
\(prevBlock)
Preceding speaker: \(speaker)
Current action: \(currentAction)
"""
    }

    static func extractDialogueSpeakers(from sourceText: String) -> [String] {
        let lines = sourceText.components(separatedBy: .newlines)
        guard lines.count > 1 else { return [] }
        var speakers: [String] = []
        for rawLine in lines.dropFirst() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = line as NSString
            if let m = speakerLineRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                speakers.append(contentsOf: splitSpeakers(ns.substring(with: m.range(at: 1))))
            }
        }
        return speakers
    }

    static func splitSpeakers(_ rawSpeaker: String) -> [String] {
        let parts = rawSpeaker.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s*(?:&|,|/|  +)\s*"#, with: "\u{0001}", options: .regularExpression)
            .components(separatedBy: "\u{0001}")
        return parts.compactMap { part in
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let range = NSRange(location: 0, length: (trimmed as NSString).length)
            if noisyEntityRegex.firstMatch(in: trimmed, range: range) != nil { return nil }
            return trimmed
        }
    }

    static func actionText(for frame: StoryboardFrame, entities: [StoryEntity]) -> String {
        if let resolved = try? EntityTokens.resolve(frame.description, entities: entities),
           !resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return resolved.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var actionLines: [String] = []
        for line in frame.sourceText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = trimmed as NSString
            if speakerLineRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
                break
            }
            if !trimmed.isEmpty { actionLines.append(trimmed) }
        }
        return actionLines.joined(separator: "\n")
    }

    static func charactersInText(_ text: String, entities: [StoryEntity]) -> [String] {
        var found: [String] = []
        for entity in entities where entity.kind == .character {
            let name = entity.name
            let range = NSRange(location: 0, length: (name as NSString).length)
            if name.contains("&") || noisyEntityRegex.firstMatch(in: name, range: range) != nil { continue }
            let pattern = #"(?<![A-Za-z])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Za-z])"#
            if text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                found.append(name)
            }
        }
        return found
    }

    static func parseJSONObject(from raw: String) -> RawShotEnrichment? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let thinkEnd = text.range(of: "</think>") {
            text = String(text[thinkEnd.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        if let data = text.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(RawShotEnrichment.self, from: data),
           !decoded.visualDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return decoded
        }
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else {
            return nil
        }
        let slice = String(text[start...end])
        guard let data = slice.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(RawShotEnrichment.self, from: data),
              !decoded.visualDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return decoded
    }

    static func scrubShotDescription(_ text: String) -> String {
        var result = text.replacingOccurrences(of: #"\[\[entity:[^\]]*\]\]"#, with: "", options: .regularExpression)
        let removals: [(String, String)] = [
            // Strip camera instructions while preserving depicted motion and props such as a frying pan.
            (#"(?i)\b(?:the\s+)?(?:camera|shot|view)\s+(?:pans?|tilts?|zooms?|dollies|tracks?|cranes?|cuts?|moves?|pushes?|pulls?)\s+(?:(?:slowly|quickly|in|out|up|down|left|right|back|forward)\s+)*(?:to reveal|to show|revealing|showing)\s+"#, ""),
            (#"(?i)(?:^|(?<=[.!?])\s+)(?:the\s+)?camera\s+(?:pans?|tilts?|zooms?|dollies|tracks?|cranes?|cuts?|moves?|pushes?|pulls?)\b[^.!?]*[.!?]\s*"#, " "),
            (#"(?i)\b(?:the\s+)?(?:camera|shot|view)\s+(?:shows?|captures?|reveals?|focuses\s+on|frames?)\s+"#, ""),
            (#"(?i)\b(fac(?:e|es|ing)|look(?:s|ing)?|star(?:e|es|ing)|turn(?:s|ing)?|mov(?:e|es|ing))\s+away\s+from\s+(?:the\s+)?camera\b"#, "$1 away"),
            (#"(?i)\b(fac(?:e|es|ing)|look(?:s|ing)?|star(?:e|es|ing)|turn(?:s|ing)?|mov(?:e|es|ing))\s+(?:directly\s+)?(?:into|at|toward|towards|to)?\s*(?:the\s+)?camera\b"#, "$1 ahead"),
            (#"(?i)\b(?:straight\s+)?(?:towards?|away\s+from|into|at|from|to|behind|in\s+front\s+of|off)\s+(?:the\s+)?camera\b"#, ""),
            (#"(?i)\b(?:the\s+)?(?:top|bottom|upper|lower|left|right)\s+edge\s+of\s+(?:the\s+)?(?:shot|frame|screen)\b"#, "the edge"),
            (#"(?i),?\s+\b(?:creating|forming|composing|setting up)\s+(?:a|an|the)\s+(?:(?:extreme[- ]close|close|tight|medium|wide)[- ]+)?(?:two[- ]shot|close[- ]?up|(?:tracking|wide|medium) shot)\b(?:\s+(?:composition|framing)\b)?(?:\s+of\s+[^,.;!?]+)?"#, ""),
            (#"(?i)\b(?:(?:from|in|with|on)\s+)?(?:(?:a|an|the)\s+)?(?:extreme[- ]close[- ]?ups?|close[- ]?ups?|long shots?|(?:extreme[- ]wide|wide|medium(?:[- ]wide|[- ]close)?|tight|establishing|tracking|insert|reaction|reverse|over[- ]the[- ]shoulder|aerial|detail) (?:shots?|views?)|(?:(?:extreme[- ]close|close|tight|medium|wide)[- ]+)?(?:two-shots?|two shot)|(?:low|high|dutch|oblique|canted|camera)[- ]angles?|P\.?O\.?V|point[- ]of[- ]view)(?:\s+(?:composition|framing)\b)?(?:\s+(?:of|on|shows?|reveals?))?\.?\b"#, ""),
            (#"(?i)\b(?:pan|tilt|zoom|dolly|crane|rack focus|smash cut|match cut|cut|push in|pull back)\s*(?:(?:in|out|up|down|left|right|back|over|across)\s+)?(?:to|onto|on|across|over|towards?)\s*[:,-]?\s+"#, ""),
            (#"(?i)(?:^|(?<=[.!?])\s+)(?:pan|tilt|zoom|dolly|crane|rack focus|push in|pull back)\s*(?:left|right|up|down|in|out|back|forward)?\s*[:.!?,–—-]\s*"#, " "),
            (#"(?i)\b(?:camera|over[- ]the[- ]shoulder|off[- ]?screen|on[- ]?screen)\b"#, ""),
            // Parenthetical age/trait tags from script action lines
            (#"\(\s*(?:(?:white|black|biracial|bi-racial|asian|hispanic|early|mid|late)\s*,?\s*)*\d{1,3}\s*s?\s*(?:,\s*[^)]{1,60})?\)"#, ""),
            // Ages: "8-year-old", "in his 70s", "in her late 20s", "40s", "middle-aged"
            (#"(?i)\b(?:a|an)\s+\d{1,3}-year-old\s+(?=[a-z])"#, ""),
            (#"(?i)\b\d{1,3}-year-old\b"#, ""),
            (#"(?i)\bin\s+(?:his|her|their)\s+(?:early\s+|mid[- ]?|late\s+)?(?:\d{1,2}s|twenties|thirties|forties|fifties|sixties|seventies|eighties|nineties)\b"#, ""),
            (#"(?i)\b(?:aged?|age)\s+\d{1,3}s?\b"#, ""),
            (#"(?i)\b\d{1,3}\s+years?\s+old\b"#, ""),
            (#"(?i),\s*(?:a|an)\s+(?:(?:tall|short|slender|slim|strapping|muscular|wiry|stocky|young|older|elderly|middle-aged|and)\s+)*(?:teen(?:ager)?|child|adult|man|woman|person)\s*,"#, " "),
            (#"(?i)\b(?:middle[- ]aged|elderly|young|older)\b(?=\s+(?:man|woman|person|boy|girl|adult|teen|child)\b)"#, ""),
            (#"(?i)\b(?:middle[- ]aged|elderly)\b"#, ""),
            (#"(?i)\b(?:teen(?:ager)?|adult)\b"#, "person"),
            (#"(?i)\b(?:tall|short|slender|slim|strapping|muscular|wiry|stocky)\b(?=\s+(?:man|woman|person|boy|girl|adult|teen|child)\b)"#, ""),
            (#"(?i)\b(?:early|mid|late)\s+\d{2}s\b"#, ""),
            (#"(?<!\d)\b(?:1\d|20|30|40|50|60|70|80|90)s\b"#, ""),
            // Hair colors and hair descriptors
            (#"(?i)\bwith\s+(?:(?:short|long|curly|wavy|straight|glossy|shoulder-length|wild-maned|cropped|thinning|receding|thick|messy)\s+)?(?:gray|grey|white|black|brown|blonde?|brunette|red|ginger|auburn|silver|dark|light)\s+hair\b"#, ""),
            (#"(?i)\b(?:gray|grey|white|black|brown|blonde?|brunette|red|ginger|auburn|silver)-haired\b"#, ""),
            (#"(?i)\b(?:short|long|curly|wavy|straight|glossy|shoulder-length|wild-maned)?\s*(?:gray|grey|white|black|brown|blonde?|red|ginger|auburn|silver|dark|light)\s+hair\b"#, ""),
            (#"(?i)\b(?:blonde?|brunette|redhead|bald|balding|wild[- ]maned)\b"#, ""),
            // Eye colors
            (#"(?i)\bwith\s+(?:(?:bright|piercing|pale|dark|deep)\s+)?(?:blue|green|brown|hazel|gray|grey|amber)\s+eyes\b"#, ""),
            (#"(?i)\b(?:blue|green|brown|hazel|gray|grey|amber)-eyed\b"#, ""),
            (#"(?i)\b(?:blue|green|brown|hazel|gray|grey|amber|black|violet)\s+(?=eyes\b)"#, ""),
            // Preserve the hand movement when a person adjusts their glasses.
            (#"(?i)\b(?:adjusts|pushes up|straightens)\s+(?:(?:his|her|their|the|wire-rimmed|thick|round|horn-rimmed|reading)\s+)*(?:glasses|spectacles|eyeglasses)\b"#, "raises a hand"),
            (#"(?i)\b(?:adjusting|pushing up|straightening)\s+(?:(?:his|her|their|the|wire-rimmed|thick|round|horn-rimmed|reading)\s+)*(?:glasses|spectacles|eyeglasses)\b"#, "raising a hand"),
            (#"(?i)\b(?:wearing|behind|through|in)\s+(?:(?:his|her|their|wire-rimmed|thick|round|horn-rimmed|reading)\s+)*(?:glasses|spectacles|eyeglasses)\b"#, ""),
            (#"(?i)\b(?:bespectacled|glasses|spectacles|eyeglasses)\b"#, ""),
            // Skin tone / racial descriptors on people
            (#"(?i)\b(?:biracial|bi-racial|caucasian|dark-skinned|light-skinned|fair-skinned|olive-skinned|pale-skinned|brown-skinned|tan-skinned)\b"#, ""),
            (#"(?i)\b(?:very\s+light|light|medium|brown|dark|olive|fair|ebony|swarthy|pale|tan|tanned|bronze|copper)\s+skin(?:ned)?\b"#, ""),
            (#"(?i)\b(?:white|black)\s+(?=(?:man|woman|boy|girl|child|person|men|women|boys|girls|people|gentleman|lady)\b)"#, "")
        ]
        for (pattern, replacement) in removals {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        let cleanups: [(String, String)] = [
            (#"\s{2,}"#, " "),
            (#"\s+([,.;!?])"#, "$1"),
            (#",\s*,+"#, ","),
            (#",\s*\."#, "."),
            (#"\bwith\s*([,.])"#, "$1"),
            (#"^\s*[,;.:–—-]+\s*"#, "")
        ]
        for (pattern, replacement) in cleanups {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = cleaned.first else { return cleaned }
        return first.uppercased() + cleaned.dropFirst()
    }

    static func enforceWordLimit(_ text: String, maxWords: Int = 60) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > maxWords else { return text }
        var lastSentenceCount: Int?
        var count = 0
        for word in words.prefix(maxWords) {
            count += 1
            if let last = word.last, ".!?".contains(last), count >= 10 {
                lastSentenceCount = count
            }
        }
        if let endCount = lastSentenceCount {
            return words.prefix(endCount).joined(separator: " ")
        }
        var clipped = words.prefix(maxWords).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;:-"))
        if let last = clipped.last, !".!?".contains(last) {
            clipped += "."
        }
        return clipped
    }

    static func relinkEntities(
        in text: String,
        inFrame: [String],
        entities: [StoryEntity]
    ) -> (text: String, inFrameTokens: [String]) {
        let characters = entities.filter { $0.kind == .character }
        let known = entities.filter { $0.kind == .character || $0.kind == .prop }
        var replacements = known.map { (name: $0.name, id: $0.id) }
        var visible: [StoryEntity] = []
        var inFrameTokens: [String] = []
        for name in inFrame.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !name.isEmpty {
            guard let entity = matchCharacter(name, characters: characters) else {
                inFrameTokens.append(name)
                continue
            }
            guard !visible.contains(where: { $0.id == entity.id }) else { continue }
            visible.append(entity)
            inFrameTokens.append(EntityTokens.token(entity.id))

            let parts = entity.name.split(whereSeparator: \.isWhitespace)
                .map { $0.trimmingCharacters(in: .punctuationCharacters) }
                .filter { !["jr", "sr", "ii", "iii"].contains($0.lowercased()) }
            for alias in [name, parts.first, parts.last].compactMap({ $0 }) where alias.count >= 2 {
                guard !replacements.contains(where: { $0.name.normalizedName == alias.normalizedName }),
                      matchCharacter(alias, characters: characters)?.id == entity.id else { continue }
                replacements.append((alias, entity.id))
            }
        }

        var output = text
        for item in replacements.sorted(by: { $0.name.count > $1.name.count }) {
            output = replaceOutsideTokens(in: output, name: item.name, token: EntityTokens.token(item.id))
        }

        // Keep a visible character's library link even if the model only named them in in_frame.
        let mentioned = Set(EntityTokens.matches(output).map(\.id))
        let missing = visible.filter { !mentioned.contains($0.id) }
        var wordCount = 0
        var kept: [Substring] = []
        let words = output.split(whereSeparator: \.isWhitespace)
        for word in words {
            let resolved = (try? EntityTokens.resolve(String(word), entities: known)) ?? String(word)
            let count = resolved.split(whereSeparator: \.isWhitespace).count
            guard wordCount + count <= 60 else { break }
            kept.append(word)
            wordCount += count
        }
        if kept.count != words.count {
            output = kept.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",;:-"))
            if let end = output.last, !".!?".contains(end) { output += "." }
        }
        for character in missing {
            let extraWords = character.name.split(whereSeparator: \.isWhitespace).count + 2
            guard wordCount + extraWords <= 60 else { break }
            if let end = output.last, !".!?".contains(end) { output += "." }
            output += " " + EntityTokens.token(character.id) + " is visible."
            wordCount += extraWords
        }
        return (output, inFrameTokens)
    }

    private static func matchCharacter(_ raw: String, characters: [StoryEntity]) -> StoryEntity? {
        let norm = raw.normalizedName
        if let exact = characters.first(where: { $0.name.normalizedName == norm }) {
            return exact
        }
        let matches = characters.filter {
            let parts = $0.name.normalizedName.split(separator: " ").map(String.init)
            return parts.contains(norm)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func replaceOutsideTokens(in text: String, name: String, token: String) -> String {
        let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\p{L}\p{N}])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return text
        }
        let tokenRanges = EntityTokens.matches(text).map(\.range)
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let insideToken = tokenRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
            if !insideToken {
                mutable.replaceCharacters(in: match.range, with: token)
            }
        }
        return mutable as String
    }
}
