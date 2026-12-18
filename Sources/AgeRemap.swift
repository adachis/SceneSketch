import Foundation

enum StyleAdapter {
    static let scale: Float = 2.5
}

enum AgeRemap {
    struct Table: Codable, Sendable {
        let adapterScale: Float
        let source: String
        let promptedAgeByWantedAge: [String: Int]
    }

    private struct LoadedTable: Sendable {
        let adapterScale: Float
        let map: [Int: Int]
    }

    private static let loaded: LoadedTable = loadDefaultTable()

    static var adapterScale: Float { loaded.adapterScale }

    static func promptedAge(for wanted: Int) -> Int? {
        loaded.map[wanted]
    }

    static func detectedAge(in text: String) -> Int? {
        guard !text.isEmpty else { return nil }
        let source = text as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        var hits: [(range: NSRange, priority: Int, age: Int)] = []

        for match in yearOldRegex.matches(in: text, range: fullRange) {
            if let wanted = parseNumber(source.substring(with: match.range(at: 2))) {
                hits.append((match.range, 1, wanted))
            }
        }
        for match in agedRegex.matches(in: text, range: fullRange) {
            if let wanted = parseNumber(source.substring(with: match.range(at: 2))) {
                hits.append((match.range, 2, wanted))
            }
        }
        for match in parentheticalNameRegex.matches(in: text, range: fullRange) {
            let name = source.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let loweredWords = name.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            if loweredWords.count == 1, let single = loweredWords.first, nonPersonParentheticalLabels.contains(single) { continue }
            if let first = loweredWords.first, first == "int." || first == "ext." { continue }
            let digitRange = match.range(at: 2)
            if digitRange.location != NSNotFound, let wanted = Int(source.substring(with: digitRange)) {
                hits.append((digitRange, 3, wanted))
            } else if let wanted = wantedDecadeAge(source: source, qualifierRange: match.range(at: 3), numericDecadeRange: match.range(at: 6), spelledDecadeRange: match.range(at: 8)) {
                hits.append((match.range, 3, wanted))
            }
        }
        let decadeMatches: [(NSRegularExpression, Int, Int, Int, Int, Int)] = [
            (possessiveDecadeRegex, 4, 1, 4, 6, 0),
            (qualifiedDecadeRegex, 4, 2, 5, 7, 1),
            (standaloneParenDecadeRegex, 5, 1, 4, 6, 0),
            (commaIntroDecadeRegex, 5, 1, 4, 6, 0),
            (articlePersonDecadeRegex, 4, 2, 5, 7, 0),
        ]
        for (regex, priority, qIdx, numIdx, spIdx, checkDefinite) in decadeMatches {
            for match in regex.matches(in: text, range: fullRange) {
                if checkDefinite == 1 && isPrecededByDefiniteArticle(source: source, location: match.range.location) { continue }
                if let wanted = wantedDecadeAge(source: source, qualifierRange: match.range(at: qIdx), numericDecadeRange: match.range(at: numIdx), spelledDecadeRange: match.range(at: spIdx)) {
                    hits.append((match.range, priority, wanted))
                }
            }
        }
        hits.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.range.length > $1.range.length
        }
        return hits.first?.age
    }

    private static func wantedDecadeAge(source: NSString, qualifierRange: NSRange, numericDecadeRange: NSRange, spelledDecadeRange: NSRange) -> Int? {
        let decade: Int
        if numericDecadeRange.location != NSNotFound, let val = Int(source.substring(with: numericDecadeRange)) {
            decade = val
        } else if spelledDecadeRange.location != NSNotFound, let val = decadeWordValues[source.substring(with: spelledDecadeRange).lowercased()] {
            decade = val
        } else {
            return nil
        }
        let qualifier = qualifierRange.location != NSNotFound ? source.substring(with: qualifierRange).lowercased() : nil
        let offset = qualifier == "early" ? 2 : (qualifier == "late" ? 8 : 5)
        return decade + offset
    }

    static func apply(_ text: String) -> String {
        guard !text.isEmpty, !loaded.map.isEmpty else { return text }
        let source = text as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        var candidates: [Candidate] = []

        collectYearOldMatches(in: text, source: source, range: fullRange, into: &candidates)
        collectAgedMatches(in: text, source: source, range: fullRange, into: &candidates)
        collectParentheticalNameMatches(in: text, source: source, range: fullRange, into: &candidates)
        collectDecadeMatches(in: text, source: source, range: fullRange, into: &candidates)

        guard !candidates.isEmpty else { return text }
        candidates.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.range.length > $1.range.length
        }

        let result = NSMutableString()
        var cursor = 0
        for candidate in candidates {
            guard candidate.range.location >= cursor else { continue }
            if candidate.range.location > cursor {
                result.append(source.substring(with: NSRange(location: cursor, length: candidate.range.location - cursor)))
            }
            result.append(candidate.replacement)
            cursor = candidate.range.location + candidate.range.length
        }
        if cursor < source.length {
            result.append(source.substring(with: NSRange(location: cursor, length: source.length - cursor)))
        }
        return result as String
    }

    // MARK: - Loading

    private static func loadDefaultTable() -> LoadedTable {
        guard let url = resolveResourceURL(),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Table.self, from: data) else {
            return LoadedTable(adapterScale: 0, map: [:])
        }
        var map: [Int: Int] = [:]
        map.reserveCapacity(decoded.promptedAgeByWantedAge.count)
        for (key, value) in decoded.promptedAgeByWantedAge {
            if let wanted = Int(key) {
                map[wanted] = value
            }
        }
        return LoadedTable(adapterScale: decoded.adapterScale, map: map)
    }

    private static func resolveResourceURL() -> URL? {
        if let bundled = Bundle.main.url(forResource: "AgeRemap", withExtension: "json") {
            return bundled
        }
        let fileManager = FileManager.default
        var candidates: [URL] = []
        if let envDir = ProcessInfo.processInfo.environment["SCENESKETCH_RESOURCE_DIR"] {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true).appendingPathComponent("AgeRemap.json"))
        }
        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("AgeRemap.json"))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("AgeRemap.json"))
        candidates.append(
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/AgeRemap.json")
        )
        candidates.append(
            URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("Resources/AgeRemap.json")
        )
        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }

    // MARK: - Matching

    private struct Candidate {
        let range: NSRange
        let priority: Int
        let replacement: String
    }

    private static let numberSubpattern = #"(?:\d+|(?:one[-\s]+)?hundred|(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[-\s]+(?:one|two|three|four|five|six|seven|eight|nine))?|(?:ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen)|(?:zero|one|two|three|four|five|six|seven|eight|nine))"#
    private static let decadeCoreSubpattern = #"(?i:(?:(early|mid|middle|late)([-\s]+))?(?:(['’]?)([1-9]0)(['’]?s)\b|\b(twenties|thirties|forties|fifties|sixties|seventies|eighties|nineties)\b))"#

    private static let yearOldRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:(\b(?:a|an))\s+)?\b("# + numberSubpattern + #")([-\s]+)(years?)([-\s]+)(olds?)\b"#
    )

    private static let agedRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(aged?|at\s+the\s+age\s+of)\s+("# + numberSubpattern + #")\b(?![.,]\d)"#
    )

    private static let parentheticalNameRegex = try! NSRegularExpression(
        pattern: #"\b([A-Z][A-Za-z'’.-]*(?:\s+[A-Z][A-Za-z'’.-]*){0,3})\s*\(\s*(?:(\d+)|"# + decadeCoreSubpattern + #")\s*\)"#
    )

    private static let possessiveDecadeRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:in|into|through|past|around|about)\s+(?:his|her|their|my|your|our)\s+"# + decadeCoreSubpattern
    )

    private static let qualifiedDecadeRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:(\b(?:a|an))\s+)?\b(early|mid|middle|late)([-\s]+)(?:(['’]?)([1-9]0)(['’]?s)\b|\b(twenties|thirties|forties|fifties|sixties|seventies|eighties|nineties)\b)"#
    )

    private static let standaloneParenDecadeRegex = try! NSRegularExpression(
        pattern: #"(?i)\(\s*"# + decadeCoreSubpattern + #"\s*\)"#
    )

    private static let commaIntroDecadeRegex = try! NSRegularExpression(
        pattern: #"(?m)(?:^|\b[A-Z][A-Za-z'’.-]*(?:\s+[A-Z][A-Za-z'’.-]*){0,3},\s*)"# + decadeCoreSubpattern + #"(?=\s*[,.;)]|\s*$)"#
    )

    private static let articlePersonDecadeRegex = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:a|an))\s+"# + decadeCoreSubpattern + #"(?=\s+(?:man|woman|boy|girl|person|guy|lady|gentleman|character|actor|actress|worker|officer|detective|doctor|nurse|teacher|student|child|teen|kid|adult|elder|soldier|clerk|driver|chef|waiter|waitress|bartender|mother|father|parent|couple)\b)"#
    )

    private static let nonPersonParentheticalLabels: Set<String> = [
        "scene", "shot", "take", "act", "part", "page", "figure", "fig",
        "step", "room", "table", "gate", "track", "platform", "channel",
        "line", "item", "version", "option", "case", "level", "floor",
        "unit", "box", "set", "note", "frame", "panel", "number", "no",
        "vol", "volume", "ch", "chapter", "sec", "section", "eq"
    ]

    private static func collectYearOldMatches(in text: String, source: NSString, range: NSRange, into candidates: inout [Candidate]) {
        for match in yearOldRegex.matches(in: text, range: range) {
            let articleRange = match.range(at: 1)
            let numberText = source.substring(with: match.range(at: 2))
            guard let wanted = parseNumber(numberText), let prompted = promptedAge(for: wanted) else { continue }

            let sep1 = source.substring(with: match.range(at: 3))
            var unit = source.substring(with: match.range(at: 4))
            let sep2 = source.substring(with: match.range(at: 5))
            let oldWord = source.substring(with: match.range(at: 6))

            if wanted == 1 && prompted != 1 && unit.lowercased() == "year" && !sep1.contains("-") && !sep2.contains("-") {
                unit = unit == "YEAR" ? "YEARS" : unit.first?.isUppercase == true ? "Years" : "years"
            }

            let ageCore = "\(prompted)\(sep1)\(unit)\(sep2)\(oldWord)"
            var replacement = ageCore
            if articleRange.location != NSNotFound {
                let article = source.substring(with: articleRange)
                let newArticle = adjustedArticle(article, vowelSound: isVowelSound(prompted), followingText: ageCore)
                replacement = "\(newArticle) \(ageCore)"
            }
            candidates.append(Candidate(range: match.range, priority: 1, replacement: replacement))
        }
    }

    private static func collectAgedMatches(in text: String, source: NSString, range: NSRange, into candidates: inout [Candidate]) {
        for match in agedRegex.matches(in: text, range: range) {
            let prefix = source.substring(with: match.range(at: 1))
            let numberText = source.substring(with: match.range(at: 2))
            guard let wanted = parseNumber(numberText), let prompted = promptedAge(for: wanted) else { continue }
            candidates.append(Candidate(range: match.range, priority: 2, replacement: "\(prefix) \(prompted)"))
        }
    }

    private static func collectParentheticalNameMatches(in text: String, source: NSString, range: NSRange, into candidates: inout [Candidate]) {
        for match in parentheticalNameRegex.matches(in: text, range: range) {
            let name = source.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let loweredWords = name.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            if loweredWords.count == 1, let single = loweredWords.first, nonPersonParentheticalLabels.contains(single) {
                continue
            }
            if let first = loweredWords.first, first == "int." || first == "ext." {
                continue
            }

            let digitRange = match.range(at: 2)
            if digitRange.location != NSNotFound {
                guard let wanted = Int(source.substring(with: digitRange)),
                      let prompted = promptedAge(for: wanted) else { continue }
                candidates.append(Candidate(range: digitRange, priority: 3, replacement: String(prompted)))
                continue
            }

            let decadeReplacement = formatDecadeMatch(
                source: source,
                qualifierRange: match.range(at: 3),
                separatorRange: match.range(at: 4),
                leadingQuoteRange: match.range(at: 5),
                numericDecadeRange: match.range(at: 6),
                suffixRange: match.range(at: 7),
                spelledDecadeRange: match.range(at: 8)
            )
            if let decadeReplacement {
                let start = match.range(at: 3).location != NSNotFound
                    ? match.range(at: 3).location
                    : (match.range(at: 5).location != NSNotFound && match.range(at: 5).length > 0
                        ? match.range(at: 5).location
                        : (match.range(at: 6).location != NSNotFound ? match.range(at: 6).location : match.range(at: 8).location))
                let endCandidates = [match.range(at: 7), match.range(at: 8)].filter { $0.location != NSNotFound }
                guard let endRange = endCandidates.max(by: { $0.location + $0.length < $1.location + $1.length }) else { continue }
                let span = NSRange(location: start, length: endRange.location + endRange.length - start)
                candidates.append(Candidate(range: span, priority: 3, replacement: decadeReplacement))
            }
        }
    }

    private static func collectDecadeMatches(in text: String, source: NSString, range: NSRange, into candidates: inout [Candidate]) {
        for match in possessiveDecadeRegex.matches(in: text, range: range) {
            if let spanAndReplacement = buildDecadeSpanReplacement(
                source: source,
                qualifierIndex: 1,
                separatorIndex: 2,
                leadingQuoteIndex: 3,
                numericDecadeIndex: 4,
                suffixIndex: 5,
                spelledDecadeIndex: 6,
                match: match
            ) {
                candidates.append(Candidate(range: spanAndReplacement.0, priority: 4, replacement: spanAndReplacement.1))
            }
        }

        for match in qualifiedDecadeRegex.matches(in: text, range: range) {
            if isPrecededByDefiniteArticle(source: source, location: match.range.location) { continue }
            guard let decadeReplacement = formatDecadeMatch(
                source: source,
                qualifierRange: match.range(at: 2),
                separatorRange: match.range(at: 3),
                leadingQuoteRange: match.range(at: 4),
                numericDecadeRange: match.range(at: 5),
                suffixRange: match.range(at: 6),
                spelledDecadeRange: match.range(at: 7)
            ) else { continue }
            let articleRange = match.range(at: 1)
            if articleRange.location != NSNotFound {
                let article = source.substring(with: articleRange)
                let newArticle = adjustedArticle(article, vowelSound: startsWithVowelSound(decadeReplacement), followingText: decadeReplacement)
                candidates.append(Candidate(range: match.range, priority: 4, replacement: "\(newArticle) \(decadeReplacement)"))
            } else {
                candidates.append(Candidate(range: match.range, priority: 4, replacement: decadeReplacement))
            }
        }

        for match in standaloneParenDecadeRegex.matches(in: text, range: range) {
            if let spanAndReplacement = buildDecadeSpanReplacement(
                source: source,
                qualifierIndex: 1,
                separatorIndex: 2,
                leadingQuoteIndex: 3,
                numericDecadeIndex: 4,
                suffixIndex: 5,
                spelledDecadeIndex: 6,
                match: match
            ) {
                candidates.append(Candidate(range: spanAndReplacement.0, priority: 5, replacement: spanAndReplacement.1))
            }
        }

        for match in commaIntroDecadeRegex.matches(in: text, range: range) {
            if let spanAndReplacement = buildDecadeSpanReplacement(
                source: source,
                qualifierIndex: 1,
                separatorIndex: 2,
                leadingQuoteIndex: 3,
                numericDecadeIndex: 4,
                suffixIndex: 5,
                spelledDecadeIndex: 6,
                match: match
            ) {
                candidates.append(Candidate(range: spanAndReplacement.0, priority: 5, replacement: spanAndReplacement.1))
            }
        }

        for match in articlePersonDecadeRegex.matches(in: text, range: range) {
            if let spanAndReplacement = buildDecadeSpanReplacement(
                source: source,
                qualifierIndex: 2,
                separatorIndex: 3,
                leadingQuoteIndex: 4,
                numericDecadeIndex: 5,
                suffixIndex: 6,
                spelledDecadeIndex: 7,
                match: match
            ) {
                let articleRange = match.range(at: 1)
                let article = source.substring(with: articleRange)
                let newArticle = adjustedArticle(article, vowelSound: startsWithVowelSound(spanAndReplacement.1), followingText: spanAndReplacement.1)
                let fullSpan = NSRange(location: articleRange.location, length: spanAndReplacement.0.location + spanAndReplacement.0.length - articleRange.location)
                candidates.append(Candidate(range: fullSpan, priority: 4, replacement: "\(newArticle) \(spanAndReplacement.1)"))
            }
        }
    }

    private static func buildDecadeSpanReplacement(
        source: NSString,
        qualifierIndex: Int,
        separatorIndex: Int,
        leadingQuoteIndex: Int,
        numericDecadeIndex: Int,
        suffixIndex: Int,
        spelledDecadeIndex: Int,
        match: NSTextCheckingResult
    ) -> (NSRange, String)? {
        let qRange = match.range(at: qualifierIndex)
        let sepRange = match.range(at: separatorIndex)
        let lqRange = match.range(at: leadingQuoteIndex)
        let numRange = match.range(at: numericDecadeIndex)
        let sufRange = match.range(at: suffixIndex)
        let spRange = match.range(at: spelledDecadeIndex)

        guard let replacement = formatDecadeMatch(
            source: source,
            qualifierRange: qRange,
            separatorRange: sepRange,
            leadingQuoteRange: lqRange,
            numericDecadeRange: numRange,
            suffixRange: sufRange,
            spelledDecadeRange: spRange
        ) else { return nil }

        let start: Int
        if qRange.location != NSNotFound {
            start = qRange.location
        } else if lqRange.location != NSNotFound && lqRange.length > 0 {
            start = lqRange.location
        } else if numRange.location != NSNotFound {
            start = numRange.location
        } else {
            start = spRange.location
        }

        let endRange = sufRange.location != NSNotFound ? sufRange : spRange
        let span = NSRange(location: start, length: endRange.location + endRange.length - start)
        return (span, replacement)
    }

    private static func formatDecadeMatch(
        source: NSString,
        qualifierRange: NSRange,
        separatorRange: NSRange,
        leadingQuoteRange: NSRange,
        numericDecadeRange: NSRange,
        suffixRange: NSRange,
        spelledDecadeRange: NSRange
    ) -> String? {
        let sourceQualifier = qualifierRange.location != NSNotFound ? source.substring(with: qualifierRange) : nil
        let sourceSeparator = separatorRange.location != NSNotFound ? source.substring(with: separatorRange) : " "

        let wantedDecade: Int
        let isSpelled: Bool
        let leadingQuote: String
        let suffix: String
        let originalFirstToken: String

        if numericDecadeRange.location != NSNotFound {
            guard let value = Int(source.substring(with: numericDecadeRange)) else { return nil }
            wantedDecade = value
            isSpelled = false
            leadingQuote = leadingQuoteRange.location != NSNotFound ? source.substring(with: leadingQuoteRange) : ""
            suffix = suffixRange.location != NSNotFound ? source.substring(with: suffixRange) : "s"
            originalFirstToken = sourceQualifier ?? source.substring(with: numericDecadeRange)
        } else if spelledDecadeRange.location != NSNotFound {
            let word = source.substring(with: spelledDecadeRange)
            guard let value = decadeWordValues[word.lowercased()] else { return nil }
            wantedDecade = value
            isSpelled = true
            leadingQuote = ""
            suffix = ""
            originalFirstToken = sourceQualifier ?? word
        } else {
            return nil
        }

        let offset: Int
        switch sourceQualifier?.lowercased() {
        case "early": offset = 2
        case "late": offset = 8
        default: offset = 5
        }

        let wantedAge = wantedDecade + offset
        guard let prompted = promptedAge(for: wantedAge) else { return nil }

        let newDecade = max(10, min(90, (prompted / 10) * 10))
        let remainder = prompted % 10
        let newQualifier: String?
        switch remainder {
        case 0...3: newQualifier = "early"
        case 4...6: newQualifier = sourceQualifier == nil ? nil : "mid"
        default: newQualifier = "late"
        }

        let decadeToken: String
        if isSpelled {
            decadeToken = decadeWordsByValue[newDecade] ?? "\(newDecade)s"
        } else {
            decadeToken = "\(leadingQuote)\(newDecade)\(suffix)"
        }

        var result: String
        if let newQualifier {
            result = "\(newQualifier)\(sourceSeparator)\(decadeToken)"
        } else {
            result = decadeToken
        }

        if originalFirstToken.first?.isUppercase == true {
            let isAllCaps = originalFirstToken.unicodeScalars.filter { CharacterSet.letters.contains($0) }.allSatisfy { CharacterSet.uppercaseLetters.contains($0) }
            if isAllCaps && originalFirstToken.count > 1 {
                result = result.uppercased()
            } else if let first = result.first {
                result = String(first).uppercased() + result.dropFirst()
            }
        }
        return result
    }

    private static func isPrecededByDefiniteArticle(source: NSString, location: Int) -> Bool {
        guard location >= 4 else { return false }
        let prefix = source.substring(with: NSRange(location: 0, length: location)).lowercased()
        return prefix.range(of: #"\bthe\s+$"#, options: .regularExpression) != nil
    }

    // MARK: - Number & Article Helpers

    private static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9
    ]

    private static let teens: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19
    ]

    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]

    private static let decadeWordValues: [String: Int] = [
        "twenties": 20, "thirties": 30, "forties": 40, "fifties": 50,
        "sixties": 60, "seventies": 70, "eighties": 80, "nineties": 90
    ]

    private static let decadeWordsByValue: [Int: String] = [
        20: "twenties", 30: "thirties", 40: "forties", 50: "fifties",
        60: "sixties", 70: "seventies", 80: "eighties", 90: "nineties"
    ]

    private static func parseNumber(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed.allSatisfy(\.isASCII) && trimmed.allSatisfy(\.isNumber) {
            return Int(trimmed)
        }
        let normalized = trimmed.lowercased().replacingOccurrences(of: "-", with: " ")
        let words = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        if words == ["hundred"] || words == ["one", "hundred"] { return 100 }
        if words.count == 1 {
            let word = words[0]
            return units[word] ?? teens[word] ?? tens[word]
        }
        if words.count == 2, let ten = tens[words[0]], let unit = units[words[1]], (1...9).contains(unit) {
            return ten + unit
        }
        return nil
    }

    private static func isVowelSound(_ number: Int) -> Bool {
        number == 8 || number == 11 || number == 18 || (80...89).contains(number)
    }

    private static func startsWithVowelSound(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed.hasPrefix("early") || trimmed.hasPrefix("eighties") { return true }
        if trimmed.hasPrefix("mid") || trimmed.hasPrefix("late") { return false }
        let stripped = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
        let digits = String(stripped.prefix(while: \.isNumber))
        if let n = Int(digits) { return isVowelSound(n) }
        return false
    }

    private static func adjustedArticle(_ original: String, vowelSound: Bool, followingText: String) -> String {
        let isCapitalized = original.first?.isUppercase == true
        let followingLetters = followingText.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        let isAllCapsContext = !followingLetters.isEmpty && followingLetters.allSatisfy { CharacterSet.uppercaseLetters.contains($0) }
        if vowelSound {
            if isCapitalized && isAllCapsContext { return "AN" }
            return isCapitalized ? "An" : "an"
        } else {
            return isCapitalized ? "A" : "a"
        }
    }
}
