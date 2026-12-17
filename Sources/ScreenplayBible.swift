import Foundation

enum ScreenplayBible {
    private static let stopWords: Set<String> = [
        "a", "an", "the", "of", "in", "on", "at", "by", "to", "for", "with", "and", "or",
        "mr", "mrs", "ms", "dr", "sr", "jr", "sir", "old", "young", "man", "woman", "boy", "girl",
        "voice", "radio", "crowd", "news", "bbc"
    ]

    private static let noBareTokenMatchTokens: Set<String> = [
        "white", "black", "elder", "young", "female", "male", "crowd", "voice", "voices",
        "sentry", "guard", "monk", "wife", "mother", "father", "commander", "raider", "prisoner",
        "thief", "driver", "conductor", "inspector", "worker", "vendor", "merchant", "preacher",
        "drunk", "pirate", "pirates", "sailor", "soldier", "officer", "captain", "lieutenant",
        "barkeep", "chef", "chefs", "colleague", "couple", "hiker", "farmer", "doctor", "anchorwoman",
        "others", "warden", "wardens", "policeman", "teen", "cimmerian", "aquilonian", "shemish",
        "turanian", "kushite", "aesir", "pict", "sikh", "jewish", "blind", "eyed", "heavy", "red", "headed",
        "winer", "mrs", "ms", "mr"
    ]

    private static let badCharacterCue = try! NSRegularExpression(
        pattern: #"[“"?!]|^(?:VOICE|SUPER|TITLE|CARD|NOTE|ALL|BOTH|MAN|WOMAN|BOY|GIRL)$"#,
        options: .caseInsensitive
    )

    private static let introHint = try! NSRegularExpression(
        pattern: #"\([^)]*(?:\d{1,2}|white|black|biracial|bi-racial|hair|glasses|bespectacled|beard|mustache|tall|short|old|young|age|red-cheeked)[^)]*\)|(?:,|\s)\s*(?:late\s+|early\s+|mid[- ]?)?\d{1,2}\s*[s'’]*(?=\s*(?:[,.)\n]|and\b))|\b(?:age|ages|years?\s+old|year\s+old|hair|haired|maned|bald|glasses|bespectacled|spectacles|beard|mustache|moustache|stubble|goatee|clean-shaven|tall|short|wiry|stocky|slender|slight|thin|heavy|massive|muscular|built|strapping|pudgy|rop[ey]|scar|scars|freckled|red-cheeked|tooth|teeth|toothed|blind|one-eyed|(?:blue|green|brown|hazel|gray|amber)\s+eyes|handsome|beauty|elder|middle-aged|youngish|pregnant|twenties|thirties|forties|fifties|sixties|seventies|eighties|fleshier|3ft\d|foot-five|foot-six|foot-four|armored|silver-armored|gold-toothed|painted|rheumy|broken nose|side parting|period clothes|pounds of flesh|lookalike)\b"#,
        options: .caseInsensitive
    )

    private static let locationHint = try! NSRegularExpression(
        pattern: #"\b(?:wall|walls|floor|ceiling|room|bedroom|kitchen|corridor|hall|hallway|house|cabin|cottage|hut|huts|village|building|road|street|lane|path|trail|bridge|field|hill|hills|mountain|mountains|valley|forest|woods|trees|river|lake|abyss|fissure|pit|porch|bench|table|tables|chair|bed|desk|bookshelf|shelf|cupboard|piano|stove|counter|aisle|rack|bar|jukebox|forge|furnace|stone|wooden|brick|curtain|curtains|spartan|neat|cramped|desolate|muddy|fog|rain|storm|sky|cockpit|station|platform|carriage|honkytonk|market|church|camp|tent|cliff|ridge|yard|garden|fence|lantern|reeds|operating room|sofa|lair|waterfront|port|galleys|structure)\b"#,
        options: .caseInsensitive
    )

    private static let trailingActionStop = try! NSRegularExpression(
        pattern: #"(?:\s+-\s+|\s+—\s+|,?\s*\band\s+(?:[Aa]n?|[Tt]he|[A-Z]{2,})\b|\b(?:opens?|walks?|runs?|looks?|looking|enters?|sits?|sitting|stands?|standing|says?|exits?|steps?|turns?|turning|peers?|watches?|watching|approaches?|approaching|trudging|interviewed|speaks?|shouts?|hikes?|drives?|escorts?|inspects?|leans?|leaning|cries?|grovels?|pulls?|pulling|withdraws?|rallies?|spots?|until|then|slumps?|slumped|waits?|waiting|reaches?|appears?|stops?|lags?|passes?|clutches?|clutching|stares?|staring|carries?|carrying|lying|lies?|adjusts?|peeking|rubs?|leads?|leading|now\s+clutching|at the window|on the doorstep|from hard work|with his family)\b)"#,
        options: .caseInsensitive
    )

    private static let wordNumbers: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19
    ]

    private static let decadeWords: [String: String] = [
        "twenties": "20s", "thirties": "30s", "forties": "40s", "fifties": "50s",
        "sixties": "60s", "seventies": "70s", "eighties": "80s", "nineties": "90s"
    ]

    static func isNoiseCharacterCue(_ cue: String) -> Bool {
        let range = NSRange(location: 0, length: (cue as NSString).length)
        return badCharacterCue.firstMatch(in: cue, range: range) != nil
    }

    static func nameTokens(_ name: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"[A-Za-z]+"#)
        let ns = name as NSString
        return regex.matches(in: name, range: NSRange(location: 0, length: ns.length)).compactMap {
            let tok = ns.substring(with: $0.range).lowercased()
            return (!stopWords.contains(tok) && tok.count >= 2) ? tok : nil
        }
    }

    static func discoverExtraCharacters(in paragraphs: [ScriptParagraph], existing: [StoryEntity]) -> [String] {
        var existingNorm = Set(existing.filter { $0.kind == .character }.map { $0.name.normalizedName })
        var existingTokens = Set<String>()
        for e in existing where e.kind == .character {
            existingTokens.formUnion(nameTokens(e.name))
        }
        let ageIntro = try! NSRegularExpression(
            pattern: #"\b([A-Z][A-Z'’ .-]{1,28}?)\s*(?:\(([^)]{1,60})\)|,\s*(?:late\s+|early\s+|mid[- ]?)?(\d{1,2}\s*[s'’]*)\b)"#
        )
        let traitIntro = try! NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}'’-])([A-Z][A-Z'’.-]+(?:[ \t]+[A-Z][A-Z'’.-]+){0,3}(?:,\s+(?:SR|JR)\.)?)(?![\p{L}\p{N}])"#
        )
        let excludedWords = try! NSRegularExpression(
            pattern: #"\b(?:SUPER|TITLE|CARD|POV|CUT|INT|EXT|SCENE|TIME|DAY|NIGHT|FLASHBACK|MONTAGE|CLOTHES|COSTUME|ARMOR|UNIFORM|NOW|OVER|FRAYING|SNAP|MEN|WOMEN)\b"#
        )
        let identifyingTrait = try! NSRegularExpression(
            pattern: #"(?i)\b(?:year-old|in (?:his|her|their) (?:early |mid[- ]?|late )?\d{2}s|elder|freckled|bespectacled|(?:blue|green|brown|hazel|gray|amber) eyes|hair|haired|maned|bald|beard|mustache|toothed|clean-shaven|wiry|ropy|powerfully built|stocky|slender)\b"#
        )
        var discovered: [String] = []
        for p in paragraphs where p.kind == "Action" {
            let line = p.text.components(separatedBy: .newlines).first ?? p.text
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            var candidates = ageIntro.matches(in: line, range: range)
            if introHint.firstMatch(in: line, range: range) != nil {
                candidates += traitIntro.matches(in: line, range: range)
            }
            for match in candidates {
                var rawName = ns.substring(with: match.range(at: 1))
                rawName = rawName.replacingOccurrences(of: #"^(?:A|AN|THE)\s+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ,-"))
                guard rawName.count >= 2, rawName.split(whereSeparator: \.isWhitespace).count <= 4 else { continue }
                let rawRange = NSRange(location: 0, length: (rawName as NSString).length)
                if excludedWords.firstMatch(in: rawName, range: rawRange) != nil { continue }
                let candidate = rawName.capitalized
                let norm = candidate.normalizedName
                if existingNorm.contains(norm) { continue }
                let toks = nameTokens(candidate)
                if toks.isEmpty || toks.contains(where: { existingTokens.contains($0) }) { continue }
                let traits = extractCharacterTraits(name: candidate, lines: [line])
                let traitRange = NSRange(location: 0, length: (traits as NSString).length)
                guard identifyingTrait.firstMatch(in: traits, range: traitRange) != nil else { continue }
                existingNorm.insert(norm)
                existingTokens.formUnion(toks)
                discovered.append(candidate)
            }
        }
        return discovered
    }

    static func populateBible(entities: inout [StoryEntity], scenes: [StoryScene], frames: [StoryboardFrame]) {
        let actionsByScene = Dictionary(grouping: frames, by: \.sceneID).mapValues { frames in
            frames.compactMap { frame -> String? in
                let first = frame.sourceText.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return first.isEmpty || first.hasPrefix("Establishing view") ? nil : first
            }
        }
        let sceneActions = scenes.map { actionsByScene[$0.id, default: []] }
        let actionLines = sceneActions.flatMap { $0 }
        let characterNames = entities.filter { $0.kind == .character }.map(\.name)
        for index in entities.indices where entities[index].kind == .character {
            guard entities[index].description.isEmpty else { continue }
            let name = entities[index].name
            if name.contains("&") || name.localizedCaseInsensitiveContains("voice") || name.normalizedName == "crowd" { continue }
            let lines = findIntroLines(for: name, in: actionLines)
            let desc = extractCharacterTraits(name: name, lines: lines)
            entities[index].description = desc.isEmpty
                ? extractExplicitTraits(name: name, sceneActions: sceneActions, characterNames: characterNames)
                : desc
        }
        populateLocations(entities: &entities, scenes: scenes, frames: frames)
    }

    private static func exactNamePattern(_ name: String) -> String {
        let words = name.split { $0.isWhitespace || $0 == "-" }
        return #"(?<![\p{L}\p{N}'’-])"#
            + words.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"[\s-]+"#)
    }

    // These forms bind a physical trait to its named subject without ranking whole
    // paragraphs by nearby hints or assigning a second character's traits to it.
    private static func extractExplicitTraits(name: String, sceneActions: [[String]], characterNames: [String]) -> String {
        let exact = exactNamePattern(name)
        let full = exact + #"(?![\p{L}\p{N}'’-])"#
        let alias = name.split(separator: " ").last.map(String.init)
        let uniqueAlias = alias.flatMap { word -> String? in
            guard word.count >= 4, name.contains(" "),
                  characterNames.filter({ $0.split(separator: " ").last?.lowercased() == word.lowercased() }).count == 1 else { return nil }
            return exactNamePattern(word) + #"(?![\p{L}\p{N}'’-])"#
        }
        let traitPattern = #"(?:shark[- ]like|pointed|filed|needle[- ]like) teeth"#
        let position = #"(?:out|in|up|down)\s+(?:runs?|steps?|walks?|comes?)\s+"#
        let rules: [(String, String)] = [
            (exact + #"s?\s*,\s*ages?\s+(\d{1,2}\s*[-–]\s*\d{1,2})(?![\d-])"#, "ages $1"),
            (#"\b((?:blue|green|brown|hazel|gray|amber) eyes)\s+of\s+(?:the\s+)?"# + full, "$1"),
            (full + #"['’]s\s+((?:blue|green|brown|hazel|gray|amber) eyes)\b"#, "$1"),
            (#"\b(youngest)\s+"# + full, "$1"),
            (#"\b(stronger)[- ]looking\s+(?:men|women|boys|girls|people),\s+(?:a|an|the)\s+"# + full, "$1-looking"),
            (position + full + #"\.\s+(?:[^.!?]{1,45},\s*)?(?:he|she)(?:['’]s|\s+has)\s+(?:gotten|grown)\s+(fleshier|heavier|thinner)\s+with age\b"#, "$1 with age"),
            (full + #"[^.!?]{0,60},\s*(?:baring|showing)\s+(?:his|her|their)\s+("# + traitPattern + #")\b"#, "$1")
        ]
        let patterns = rules.map { (try! NSRegularExpression(pattern: $0.0, options: .caseInsensitive), $0.1) }
        let nameMatch = try! NSRegularExpression(pattern: full, options: .caseInsensitive)
        let teethMatch = uniqueAlias.map {
            try! NSRegularExpression(
                pattern: #"^(?:The\s+)?"# + $0 + #"[^.!?]{0,60},\s*(?:baring|showing)\s+(?:his|her|their)\s+("# + traitPattern + #")\b"#,
                options: .caseInsensitive
            )
        }
        var traits: [String] = []
        func append(_ trait: String) {
            let normalized = trait.lowercased().replacingOccurrences(of: #"(?<=\d)\s*[-–]\s*(?=\d)"#, with: "-", options: .regularExpression)
            if !traits.contains(normalized) { traits.append(normalized) }
        }
        for lines in sceneActions {
            var lastFullName: Int?
            for (index, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                let isNamed = nameMatch.firstMatch(in: line, range: range) != nil
                if isNamed {
                    lastFullName = index
                    if name.range(of: #"(?i)^one[- ]eyed\b"#, options: .regularExpression) != nil {
                        append("one-eyed")
                    }
                }
                if isNamed || line.localizedCaseInsensitiveContains("ages ") {
                    for (pattern, template) in patterns {
                        guard let match = pattern.firstMatch(in: line, range: range) else { continue }
                        append(pattern.replacementString(for: match, in: line, offset: 0, template: template))
                    }
                }
                if let lastFullName, index - lastFullName <= 6, let teethMatch {
                    for sentence in splitSentences(line) {
                        let range = NSRange(sentence.startIndex..., in: sentence)
                        guard let match = teethMatch.firstMatch(in: sentence, range: range) else { continue }
                        append(teethMatch.replacementString(for: match, in: sentence, offset: 0, template: "$1"))
                    }
                }
            }
        }
        return traits.joined(separator: "; ")
    }

    private static func allowedSubtokens(for name: String) -> [String] {
        if name.contains("’") || name.contains("'") || name.contains("&") { return [] }
        let first = name.split(whereSeparator: \.isWhitespace).first.map(String.init)?.lowercased().trimmingCharacters(in: .punctuationCharacters) ?? ""
        if noBareTokenMatchTokens.contains(first) || ["mrs", "ms", "mr", "dr"].contains(first) { return [] }
        return nameTokens(name).filter { $0.count >= 4 && !noBareTokenMatchTokens.contains($0) }
    }

    private static func findIntroLines(for name: String, in actionLines: [String]) -> [String] {
        let toks = allowedSubtokens(for: name)
        let full = try! NSRegularExpression(pattern: #"(?<![A-Za-z])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Za-z])"#, options: .caseInsensitive)
        let capsFull = try! NSRegularExpression(pattern: #"(?<![A-Za-z])"# + NSRegularExpression.escapedPattern(for: name.uppercased()) + #"(?![A-Za-z])"#)
        let tokens = toks.map { try! NSRegularExpression(pattern: #"(?<![A-Za-z])"# + NSRegularExpression.escapedPattern(for: $0) + #"(?![A-Za-z])"#, options: .caseInsensitive) }
        let capsTokens = toks.map { try! NSRegularExpression(pattern: #"(?<![A-Za-z])"# + NSRegularExpression.escapedPattern(for: $0.uppercased()) + #"(?![A-Za-z])"#) }

        var hits: [(score: Int, order: Int, line: String)] = []
        var seen = Set<String>()
        for (order, line) in actionLines.enumerated() where seen.insert(line).inserted {
            let range = NSRange(location: 0, length: (line as NSString).length)
            let isFullCaps = capsFull.firstMatch(in: line, range: range) != nil
            let isTokCaps = capsTokens.contains { $0.firstMatch(in: line, range: range) != nil }
            let isCaps = isFullCaps || isTokCaps
            let isAny = isCaps || full.firstMatch(in: line, range: range) != nil || tokens.contains { $0.firstMatch(in: line, range: range) != nil }
            guard isAny else { continue }
            let hasHint = introHint.firstMatch(in: line, range: range) != nil
            let score = (isFullCaps && hasHint) ? 4 : (isCaps && hasHint ? 3 : (hasHint ? 2 : (isCaps ? 1 : 0)))
            if score > 0 { hits.append((score, order, line)) }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        let strong = hits.filter { $0.score >= 2 }.prefix(2).map(\.line)
        return strong.isEmpty ? Array(hits.prefix(1).map(\.line)) : Array(strong)
    }

    static func extractCharacterTraits(name: String, lines: [String]) -> String {
        guard !lines.isEmpty else { return "" }
        let toks = allowedSubtokens(for: name)
        let nameAlts = [NSRegularExpression.escapedPattern(for: name)] + toks.map { NSRegularExpression.escapedPattern(for: $0) }
        let namePat = "(?:" + nameAlts.joined(separator: "|") + ")"
        // A full introduction can include a surname or a quoted nickname absent from the dialogue cue.
        let capsName = NSRegularExpression.escapedPattern(for: name.uppercased())
        let expandedName = name.split(whereSeparator: \.isWhitespace).count == 1
            ? #"|(?-i:"# + capsName + #"(?:\s+[A-Z][A-Z'’.-]{1,20}){1,2}|[A-Z][A-Z'’.-]+\s+['‘’"]"# + capsName + #"['’"]\s+[A-Z][A-Z'’.-]+)"#
            : ""
        let fullIntroNamePat = #"(?<![\p{L}\p{N}'’-])(?:"# + namePat + expandedName + #")(?![\p{L}\p{N}'’-]|\s*,?\s*(?i:SR|JR)\b)"#

        var ageText = ""
        var traits: [String] = []

        func addTrait(_ raw: String) {
            let cleaned = cleanTraitClause(raw)
            guard !cleaned.isEmpty, cleaned.count <= 90 else { return }
            let lower = cleaned.lowercased()
            if !traits.contains(where: { $0.lowercased() == lower || $0.lowercased().contains(lower) }) {
                traits.append(cleaned)
            }
        }

        // 1. Parenthetical format: SARAH (8), freckled, missing a front tooth / RITA (white, 27) / GODFREY BASELY (50, ...)
        let parenRegex = try! NSRegularExpression(
            pattern: fullIntroNamePat + #"\s*\(([^)]{1,110})\)(?:\s*,?\s*([^.!?\n]{0,120}))?"#,
            options: .caseInsensitive
        )
        for line in lines {
            let ns = line as NSString
            for m in parenRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let inner = ns.substring(with: m.range(at: 1))
                let after = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
                let matchContext = ns.substring(with: m.range(at: 0))
                let (parsedAge, innerRest) = extractAgeAndRemainder(from: inner, context: matchContext + " " + line)
                if ageText.isEmpty, !parsedAge.isEmpty { ageText = parsedAge }
                for part in splitTraitList(innerRest) where isLikelyPhysicalClause(part) { addTrait(part) }
                if !after.isEmpty {
                    let trimmedAfter = truncateAtAction(after)
                    for part in splitTraitList(trimmedAfter) where isLikelyPhysicalClause(part) {
                        addTrait(part)
                    }
                }
            }
        }

        // 2. Comma / space age after name: MARA, 30s, short black hair / GERALD HANWAY, 50's / MICKEY DAVIS 29, suited, white, 3ft6
        let commaAgeRegex = try! NSRegularExpression(
            pattern: fullIntroNamePat + #"(?:\s*,\s*|\s+)((?:early\s+|mid[- ]?|late\s+)?(?:\d{1,2}\s*[s'’]*|twenties|thirties|forties|fifties|sixties|seventies|eighties))\b(?:\s*(?:,|and)\s*([^.!?\n]{0,120}))?"#,
            options: .caseInsensitive
        )
        for line in lines {
            let ns = line as NSString
            for m in commaAgeRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let rawAge = ns.substring(with: m.range(at: 1))
                let matchWindow = lineWindow(in: line, around: m.range)
                if ageText.isEmpty { ageText = formatAge(rawAge, context: matchWindow) }
                if m.range(at: 2).location != NSNotFound {
                    let rest = truncateAtAction(ns.substring(with: m.range(at: 2)))
                    for part in splitTraitList(rest) where isLikelyPhysicalClause(part) {
                        addTrait(part)
                    }
                }
            }
        }

        // 3. Appositive or comma trait immediately after ALL-CAPS name
        let capsAlts = [NSRegularExpression.escapedPattern(for: name.uppercased())] + toks.map { NSRegularExpression.escapedPattern(for: $0.uppercased()) }
        let capsPat = "(?:" + capsAlts.joined(separator: "|") + ")"
        let appositiveRegex = try! NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}])(?:"# + capsPat + #"(?!\s*,?\s*(?i:SR|JR)\b)(?:\s*,\s*(?:a|an|the)\s+|\s+-\s+(?:a|an|the)\s+|\.\s+[Aa]\s+|,\s+(?=[a-z]))|(?i:"# + namePat + #"\s+is\s+(?:a|an)\s+))([^.!?\n]{3,120})"#
        )
        for line in lines {
            let ns = line as NSString
            for m in appositiveRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let clause = truncateAtAction(ns.substring(with: m.range(at: 1)))
                let (parsedAge, rest) = extractAgeAndRemainder(from: clause, context: lineWindow(in: line, around: m.range))
                if ageText.isEmpty, !parsedAge.isEmpty { ageText = parsedAge }
                for part in splitTraitList(rest) where isLikelyPhysicalClause(part) {
                    addTrait(part)
                }
            }
        }

        // 4. Pre-name modifiers before CAPS name: the powerfully built CORIN / A middle-aged woman with very curly red hair, DOTTY / a white woman in her fifties, BERYL
        let preNameRegex = try! NSRegularExpression(
            pattern: #"(?:^|[.!?;:]\s+|,\s+|\band\s+|\bwhich\s+|\bwhere\s+)(?:[Tt]he|[Aa]n?)\s+([^.!?;:()"\n]{3,80}?)(?:,\s*|\s+)\b"# + capsPat + #"\b"#
        )
        for line in lines {
            let ns = line as NSString
            for m in preNameRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let phrase = ns.substring(with: m.range(at: 1))
                // Skip relative clauses and action verbs between article and name.
                if phrase.range(of: #"\b(?:which|where|whom|whose|atop|beside|behind|between|inside|outside|before|after)\b"#, options: [.regularExpression, .caseInsensitive]) != nil { continue }
                if trailingActionStop.firstMatch(in: phrase, range: NSRange(location: 0, length: (phrase as NSString).length)) != nil { continue }
                let (parsedAge, rest) = extractAgeAndRemainder(from: phrase, context: phrase)
                if ageText.isEmpty, !parsedAge.isEmpty { ageText = parsedAge }
                for sub in rest.components(separatedBy: " with ") {
                    for part in splitTraitList(sub) where isLikelyPhysicalClause(part) {
                        addTrait(part)
                    }
                }
            }
        }

        // 5. Explicit sentence-local traits when this character is the subject/focus
        let adjacentAge = try! NSRegularExpression(
            pattern: fullIntroNamePat + #"s?\s*,\s*(?:ages?\s+(\d{1,2}\s*[-–]\s*\d{1,2})|(?:his|her|their)\s+(infant)\b)"#,
            options: .caseInsensitive
        )
        if ageText.isEmpty {
            for line in lines {
                let ns = line as NSString
                guard let match = adjacentAge.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
                if match.range(at: 1).location != NSNotFound {
                    ageText = "ages " + ns.substring(with: match.range(at: 1)).replacingOccurrences(of: " ", with: "")
                } else {
                    ageText = "infant"
                }
                break
            }
        }
        let groupAgeRegex = try! NSRegularExpression(
            pattern: #"\b(?:ages?\s+(\d{1,2}\s*-\s*\d{1,2})|(?:about\s+)?(\d{1,2})\s+years?\s+old)\b"#,
            options: .caseInsensitive
        )
        let glassesRegex = try! NSRegularExpression(pattern: #"\b(?:wears|wearing|adjusts|pushes up|peeking over|pair of|thick|wire-rimmed|reading)\s+(?:(?:his|her|their)\s+)?(?:glasses|spectacles)\b|\bbespectacled\b"#, options: .caseInsensitive)
        let beardRegex = try! NSRegularExpression(pattern: #"\b(?:beard|mustache|moustache|goatee|clean-shaven)\b"#, options: .caseInsensitive)
        let eyesRegex = try! NSRegularExpression(pattern: #"\b(?:blue|green|brown|hazel|gray|grey|amber|beady)\s+eyes\b"#, options: .caseInsensitive)

        for line in lines {
            var previousSentenceMatchedSubject = false
            for sentence in splitSentences(line) {
                let sRange = NSRange(location: 0, length: (sentence as NSString).length)
                let startsWithName = sentence.range(of: #"^(?:(?:a|an|the)\s+)?"# + namePat + #"s?(?=\b|[,.])"#, options: [.regularExpression, .caseInsensitive]) != nil
                let startsWithPronoun = previousSentenceMatchedSubject && sentence.range(of: #"^(?:He|She|His|Her|They|Their)\b"#, options: .regularExpression) != nil
                previousSentenceMatchedSubject = startsWithName
                guard startsWithName || startsWithPronoun else { continue }
                let ns = sentence as NSString
                if ageText.isEmpty, let m = groupAgeRegex.firstMatch(in: sentence, range: sRange) {
                    if m.range(at: 1).location != NSNotFound {
                        ageText = "ages " + ns.substring(with: m.range(at: 1)).replacingOccurrences(of: " ", with: "")
                    } else if m.range(at: 2).location != NSNotFound {
                        ageText = formatAge(ns.substring(with: m.range(at: 2)), context: sentence)
                    }
                }
                if let m = glassesRegex.firstMatch(in: sentence, range: sRange) {
                    let word = ns.substring(with: m.range).lowercased()
                    addTrait(word == "bespectacled" ? "bespectacled" : "glasses")
                }
                if let m = beardRegex.firstMatch(in: sentence, range: sRange) {
                    addTrait(ns.substring(with: m.range).lowercased())
                }
                if let m = eyesRegex.firstMatch(in: sentence, range: sRange) {
                    addTrait(ns.substring(with: m.range).lowercased())
                }
            }
        }

        var parts: [String] = []
        if !ageText.isEmpty { parts.append(ageText) }
        parts.append(contentsOf: traits)
        return parts.joined(separator: "; ")
    }

    private static func lineWindow(in line: String, around range: NSRange) -> String {
        let ns = line as NSString
        let start = max(0, range.location - 20)
        let end = min(ns.length, NSMaxRange(range) + 90)
        return ns.substring(with: NSRange(location: start, length: end - start))
    }

    private static func extractAgeAndRemainder(from text: String, context: String) -> (String, String) {
        let agePat = try! NSRegularExpression(
            pattern: #"\b(?:in\s+(?:his|her|their)\s+((?:early\s+|mid[- ]?|late\s+)?(?:\d{1,2}\s*[s'’]*|twenties|thirties|forties|fifties|sixties|seventies|eighties))|((?:early\s+|mid[- ]?|late\s+)?(?:\d{1,2}\s*[s'’]*|twenties|thirties|forties|fifties|sixties|seventies|eighties))|(?:about\s+)?((?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|\d{1,2})(?:[- ]years?[- ]old)))\b"#,
            options: .caseInsensitive
        )
        let ns = text as NSString
        guard let m = agePat.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return ("", text)
        }
        let matched: String
        if m.range(at: 1).location != NSNotFound { matched = ns.substring(with: m.range(at: 1)) }
        else if m.range(at: 2).location != NSNotFound { matched = ns.substring(with: m.range(at: 2)) }
        else { matched = ns.substring(with: m.range(at: 3)) }
        let formatted = formatAge(matched, context: text + " " + context)
        let remainder = ns.replacingCharacters(in: m.range, with: "")
        return (formatted, remainder)
    }

    static func formatAge(_ raw: String, context: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'s", with: "s", options: .caseInsensitive)
            .replacingOccurrences(of: #"s$"#, with: "s", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if normalized.contains("year") {
            let numPart = normalized.components(separatedBy: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-"))).first ?? ""
            if let intVal = Int(numPart) { return "\(intVal)-year-old" }
            if let wordVal = wordNumbers[numPart] { return "\(wordVal)-year-old" }
        }
        if normalized.contains("teens") {
            return "in \(pronounPossessive(for: context)) \(normalized)"
        }
        for (word, decade) in decadeWords {
            if normalized.contains(word) {
                let prefix = normalized.replacingOccurrences(of: word, with: "").trimmingCharacters(in: .whitespaces)
                let label = prefix.isEmpty ? decade : "\(prefix) \(decade)"
                return "in \(pronounPossessive(for: context)) \(label)"
            }
        }
        if normalized.hasSuffix("s") {
            return "in \(pronounPossessive(for: context)) \(normalized)"
        }
        if let n = Int(normalized) {
            return "\(n)-year-old"
        }
        if let n = wordNumbers[normalized] {
            return "\(n)-year-old"
        }
        return normalized
    }

    private static func pronounPossessive(for context: String) -> String {
        let lower = " " + context.lowercased() + " "
        let femaleScore = lower.range(of: #"\b(?:she|her|hers|woman|girl|mother|mom|daughter|sister|queen|lady|mrs|ms)\b"#, options: .regularExpression) != nil
        let maleScore = lower.range(of: #"\b(?:he|his|him|man|boy|father|dad|grandfather|husband|son|brother|king|mr)\b"#, options: .regularExpression) != nil
        if maleScore && !femaleScore { return "his" }
        if femaleScore && !maleScore { return "her" }
        if maleScore && femaleScore {
            // Prefer immediate pronoun ("dad", "grandfather", "He", "She") over subordinate mentions.
            if lower.range(of: #"\b(?:dad|grandfather|he|his)\b"#, options: .regularExpression) != nil { return "his" }
            return "her"
        }
        return "their"
    }

    private static func truncateAtAction(_ text: String) -> String {
        let ns = text as NSString
        if let m = trailingActionStop.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(to: m.range.location)
        }
        return text
    }

    private static func splitTraitList(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",;"))
            .map { cleanTraitClause($0) }
            .filter { !$0.isEmpty }
    }

    private static func cleanTraitClause(_ text: String) -> String {
        var s = text.replacingOccurrences(
            of: #"(?i)(?:^|\s+)(?:dressed\s+in|wearing|suited\b|(?:silver[- ])?armored\b|painted\b|in\s+[^,;]{0,45}\b(?:clothes|coat|uniform|dress|suit)\b).*$"#,
            with: "", options: .regularExpression
        ).replacingOccurrences(of: #"[()]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-."))
        s = s.replacingOccurrences(of: #"^(?:and|with|in|of|who['’]s|who\s+is|who|a|an|the)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-."))
        return s
    }

    private static func isLikelyPhysicalClause(_ clause: String) -> Bool {
        let lower = clause.lowercased()
        if lower.count < 3 { return false }
        if lower.range(of: #"\b(?:son|daughter|father|mother|dad|mom|husband|wife|brother|sister|friend|colleague|officer|fellow worker|jack of all trades)\b"#, options: .regularExpression) != nil {
            return false
        }
        return introHint.firstMatch(in: clause, range: NSRange(location: 0, length: (clause as NSString).length)) != nil
            || lower.range(of: #"\b(?:freckled|red-cheeked|cheeked|tooth|teeth|toothed|hair|haired|maned|blonde?|brunette|redhead|bald|glasses|bespectacled|beard|mustache|moustache|clean-shaven|tall|short|wiry|stocky|slender|slight|thin|heavy|massive|muscular|built|strapping|pudgy|ropy|scar|scars|pregnant|white|black|biracial|bi-racial|armored|silver-armored|gold-toothed|painted|blind|one-eyed|lookalike|dressed in|wearing|suited|3ft\d|foot-five|foot-six|(?:blue|green|brown|hazel|gray|amber)\s+eyes|handsome|beauty|elder|middle-aged|youngish|rheumy|little|fleshier|broken nose|side parting|period clothes|pounds of flesh)\b"#, options: .regularExpression) != nil
    }

    private static func headingMatchesLocation(_ heading: String, locationName: String) -> Bool {
        let trimmed = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let locNorm = locationName.normalizedName
        guard !locNorm.isEmpty else { return true }
        let importerPlace = trimmed
            .replacingOccurrences(of: #"^\d+[A-Z]?\s+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            .replacingOccurrences(of: #"\s*#[^#]+#\s*$|\s+\d+[A-Z]?$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:INT\.?/EXT\.?|EXT\.?/INT\.?|INT\.?|EXT\.?|I/E\.?)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+[-–—]+\s+(?:DAY|NIGHT|DAWN|DUSK|MORNING|EVENING|AFTERNOON|CONTINUOUS|LATER|SAME).*"#, with: "", options: [.regularExpression, .caseInsensitive])
            .normalizedName
        let parsedPlace = ShotEnrichmentPolicy.parseSceneHeading(trimmed).place.normalizedName
        return importerPlace == locNorm || parsedPlace == locNorm
    }

    private static func locationCandidates(for entities: [StoryEntity], scenes: [StoryScene], frames: [StoryboardFrame]) -> [UUID: [String]] {
        var firstActionByScene: [UUID: String] = [:]
        for frame in frames {
            guard let sceneID = frame.sceneID, firstActionByScene[sceneID] == nil else { continue }
            let first = frame.sourceText.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !first.isEmpty && !first.hasPrefix("Establishing view") {
                firstActionByScene[sceneID] = first
            }
        }
        let characterNames = entities.filter { $0.kind == .character }.map(\.name)
        var byLocation: [UUID: [String]] = [:]
        for entity in entities where entity.kind == .location {
            let locID = entity.id
            let locNorm = entity.name.normalizedName
            var rawCandidates: [String] = []
            for scene in scenes where scene.locationID == locID && headingMatchesLocation(scene.title, locationName: entity.name) {
                guard let fa = firstActionByScene[scene.id], !rawCandidates.contains(fa) else { continue }
                rawCandidates.append(fa)
                if rawCandidates.count >= 2 { break }
            }
            var filtered: [String] = []
            for fa in rawCandidates {
                let faRange = NSRange(location: 0, length: (fa as NSString).length)
                guard locationHint.firstMatch(in: fa, range: faRange) != nil else { continue }
                let sentences = splitSentences(fa).compactMap { sentence -> String? in
                    var s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                    if s.range(of: #"^(?:FROM ABOVE|ON THE |CLOSE ON|ANGLE ON|POV|P\.O\.V\.|BY [A-Z]{2,}|INSERT|PULL BACK|PAN|TILT|CRANE|TRACK)\b"#, options: .regularExpression) != nil {
                        return nil
                    }
                    if s.range(of: #"(?i)^(?:You['’]?re|You\s+are)\s+(?:gliding|flying|moving|floating|soaring|panning|tracking|looking)\b|^(?:HIS|HER|THEIR)\s+P\.?O\.?V\.?\b|\b(?:DISSOLVES?|CUTS?)\s+TO[:.]?$"#, options: .regularExpression) != nil || s.hasSuffix(":") {
                        return nil
                    }
                    if let colon = s.range(of: #"^(?:PULL BACK|PAN|TILT|CRANE|TRACK)[^:]{0,60}:\s*"#, options: [.regularExpression, .caseInsensitive]) {
                        s = String(s[colon.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    let sRange = NSRange(location: 0, length: (s as NSString).length)
                    guard locationHint.firstMatch(in: s, range: sRange) != nil else { return nil }
                    let mentionsChar = characterNames.contains { name in
                        let pat = #"(?<![A-Za-z])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Za-z])"#
                        return s.range(of: pat, options: [.regularExpression, .caseInsensitive]) != nil
                    }
                    if mentionsChar && s.range(of: #"\b(?:walls?|ceiling|bedroom|kitchen|corridor|hall|house|cabin|cottage|hut|village|valley|mountains?|forest|trees?|river|lake|abyss|fissure|pit|porch|bookshelf|cupboard|forge|furnace|curtains?|ridge|hills?|lair|waterfront)\b"#, options: [.regularExpression, .caseInsensitive]) == nil {
                        return nil
                    }
                    if !mentionsChar && s.range(of: #"^The door opens\.?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                        return nil
                    }
                    return s
                }
                let joined = String(sentences.joined(separator: " ").prefix(280)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty && joined.normalizedName != locNorm {
                    filtered.append(joined)
                }
            }
            if !filtered.isEmpty {
                byLocation[locID] = filtered
            }
        }
        return byLocation
    }

    private static func populateLocations(entities: inout [StoryEntity], scenes: [StoryScene], frames: [StoryboardFrame]) {
        let candidates = locationCandidates(for: entities, scenes: scenes, frames: frames)
        for index in entities.indices where entities[index].kind == .location && entities[index].description.isEmpty {
            if let first = candidates[entities[index].id]?.first {
                entities[index].description = first
            }
        }
    }

    /// Parses a yes/no model reply conservatively so uncertain responses leave the description blank.
    static func isAffirmativeLocationJudgment(_ raw: String) -> Bool {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let thinkEnd = text.range(of: "</think>") {
            text = String(text[thinkEnd.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let token = text.lowercased()
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
            .first
        return token == "yes"
    }

    /// Filters candidate location descriptions using the supplied judge, leaving non-place lines blank.
    static func filterLocations(
        entities: inout [StoryEntity],
        scenes: [StoryScene],
        frames: [StoryboardFrame],
        judge: (String, String) async throws -> Bool
    ) async {
        let candidates = locationCandidates(for: entities, scenes: scenes, frames: frames)
        for index in entities.indices where entities[index].kind == .location {
            let name = entities[index].name
            let list = candidates[entities[index].id] ?? (entities[index].description.isEmpty ? [] : [entities[index].description])
            var accepted = ""
            for candidate in list {
                if (try? await judge(name, candidate)) == true {
                    accepted = candidate
                    break
                }
            }
            entities[index].description = accepted
        }
    }

    private static func splitSentences(_ text: String) -> [String] {
        let protected = text
            .replacingOccurrences(of: "Mr.", with: "Mr\u{0001}")
            .replacingOccurrences(of: "Mrs.", with: "Mrs\u{0001}")
            .replacingOccurrences(of: "Ms.", with: "Ms\u{0001}")
            .replacingOccurrences(of: "Dr.", with: "Dr\u{0001}")
            .replacingOccurrences(of: "Sr.", with: "Sr\u{0001}")
            .replacingOccurrences(of: "Jr.", with: "Jr\u{0001}")
        let regex = try! NSRegularExpression(pattern: #"(?<=[.!?])\s+"#)
        let ns = protected as NSString
        var out: [String] = []
        var last = 0
        for m in regex.matches(in: protected, range: NSRange(location: 0, length: ns.length)) {
            let part = ns.substring(with: NSRange(location: last, length: m.range.location - last))
                .replacingOccurrences(of: "\u{0001}", with: ".")
            if !part.isEmpty { out.append(part) }
            last = NSMaxRange(m.range)
        }
        let tail = ns.substring(from: last).replacingOccurrences(of: "\u{0001}", with: ".")
        if !tail.isEmpty { out.append(tail) }
        return out
    }
}
