import Foundation

enum SceneLayoutRules {
    static func look(for character: StoryEntity, period: ProductionPeriod) -> JSONValue {
        var look = Scene3DHelper.seedLook(for: character, frameText: "").objectValue ?? [:]
        let text = character.description.lowercased()
        let outfits: [(String, String)] = [
            (#"\b(?:pelts?|tunic|furs?|loincloth|armor)\b"#, "pelts_tunic"),
            (#"\b(?:pajamas|nightgown|sleepwear)\b"#, "pajamas"),
            (#"\b(?:uniform|badge)\b"#, "uniform"),
            (#"\b(?:suit|blazer)\b"#, "suit"),
            (#"\bcardigan\b"#, "cardigan"), (#"\boveralls\b"#, "overalls"),
            (#"\bdress\b"#, "dress"), (#"\bhoodie\b"#, "hoodie"),
            (#"\b(?:button|slacks|trousers)\b"#, "button_slacks"),
        ]
        let allowed: Set<String>
        let fallback: String
        switch period {
        case .modern:
            allowed = Set(Scene3DCatalog.empty.outfitStyles)
            fallback = "tshirt_jeans"
        case .period:
            allowed = ["pelts_tunic", "pajamas", "suit", "cardigan", "dress", "overalls", "button_slacks", "uniform"]
            fallback = "button_slacks"
        case .fantasy:
            allowed = ["pelts_tunic"]
            fallback = "pelts_tunic"
        }
        look["outfit"] = .string(outfits.first { allowed.contains($0.1) && matches($0.0, text) }?.1 ?? fallback)
        return .object(look)
    }

    static func setCandidates(heading: String, location: String, catalog: Scene3DCatalog) -> [CatalogSetInfo] {
        let text = (heading + " " + location).lowercased()
        let primary = heading.lowercased().split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
        let interior: Bool? = matches(#"^\s*int\b"#, primary) ? true : matches(#"^\s*ext\b"#, primary) ? false : nil
        if matches(#"\b(?:sedan|car|chrysler|truck|vehicle|taxi|cab|jeep)\b"#, primary),
           let car = catalog.set(for: "set.car_interior") { return [car] }
        let matching = catalog.sets.filter { interior == nil || $0.interior == interior }
        let pool = matching.isEmpty ? catalog.sets : matching
        let rules: [(String, String)] = [
            ("bedroom_small", #"\b(?:bedroom|nursery)\b"#),
            ("kitchen", #"\b(?:kitchen|pantry|scullery)\b"#),
            ("living_room", #"\b(?:living room|lounge|den|parlor|sitting room|farm house|farmhouse)\b"#),
            ("hospital_corridor", #"\b(?:hospital|clinic|operating room|emergency room|corridor)\b"#),
            ("car_interior", #"\b(?:sedan|car|chrysler|truck|vehicle|taxi|cab)\b"#),
            ("office", #"\b(?:office|news studio|police station|sheriff|precinct|guardhouse)\b"#),
            ("bar", #"\b(?:tavern|bar|pub|saloon|inn|alehouse)\b"#),
            ("back_yard", #"\b(?:back\s?yard|yard|treehouse|garden|porch)\b"#),
            ("forest_trail", #"\b(?:forest|woods|woodland|trail|clearing|thicket|jungle)\b"#),
            ("street", #"\b(?:street|sidewalk|alley|parking|road|market|town square|village|city)\b"#),
        ]
        for input in [primary, text] {
            if let chosen = rules.lazy.filter({ matches($0.1, input) })
                .compactMap({ rule in pool.first { $0.id == "set." + rule.0 } }).first {
                return [chosen]
            }
        }
        if interior != false && matches(#"\b(?:house|home|apartment|cottage)\b"#, text) {
            let residential = pool.filter { ["set.living_room", "set.kitchen", "set.bedroom_small"].contains($0.id) }
            if !residential.isEmpty { return residential }
        }
        let likely = Scene3DHelper.bestMatchingSet(for: text, in: pool)
        return Array((pool.filter { $0.id == likely?.id } + pool.filter { $0.id != likely?.id }).prefix(8))
    }

    static func periodAllows(tags: [String], period: ProductionPeriod) -> Bool {
        switch period {
        case .modern: !tags.contains("fantasy_only")
        case .period: !tags.contains("modern_only") && !tags.contains("fantasy_only")
        case .fantasy: !tags.contains("modern_only") && !tags.contains("period_only") && !tags.contains("industrial_only")
        }
    }

    static func rank(
        _ candidates: [(id: String, tags: [String])], action: String, limit: Int, threshold: Int = 1
    ) -> [String] {
        let words = vocabulary(action)
        let action = action.lowercased()
        var ranked: [(id: String, score: Int)] = []
        for item in candidates {
            let name = item.id.split(separator: ".", maxSplits: 1).last ?? Substring(item.id)
            let phrase = name.replacingOccurrences(of: "_", with: " ")
            let primary = vocabulary(phrase)
            let tags = vocabulary(item.tags.joined(separator: " "))
            let direct = words.intersection(primary).count * 7
            let related = words.intersection(tags.subtracting(primary)).count * 2
            let phraseMatch = phrase.count > 3 && matches("\\b" + NSRegularExpression.escapedPattern(for: phrase) + "\\b", action)
            let score = direct + related + (phraseMatch ? 12 : 0)
            if score >= threshold { ranked.append((item.id, score)) }
        }
        ranked.sort { left, right in
            left.score == right.score ? left.id < right.id : left.score > right.score
        }
        return ranked.prefix(limit).map(\.id)
    }

    static func specificSpot(for character: String, localAction: String, in spots: [CatalogSpotInfo]) -> String? {
        let action = localAction.lowercased()
        let name = NSRegularExpression.escapedPattern(for: character.lowercased())
        let named = "\\b" + name + #"\b[^.!?]{0,55}"#
        let matchesSpot: [(String, String)] = [
            (named + #"\b(?:drives?|steers?|(?:in|from|at) the driver['’]s seat)\b"#, "driver_seat"),
            (named + #"\b(?:in|from|at) the passenger seat\b"#, "passenger_seat"),
            (named + #"\b(?:in|from|at) the (?:rear|back) seat\b"#, "rear_left"),
            (named + #"\b(?:at|leans? (?:out|from|over|against)|peers? (?:through|out)) (?:of )?(?:the |her |his )?(?:bedroom )?window\b"#, "window_1"),
        ]
        return matchesSpot.first { pattern, id in
            matches(pattern, action) && spots.contains { $0.id == id }
        }?.1
    }

    static func isSeated(_ action: String) -> Bool {
        matches(#"\b(?:sits?|sitting|seated|takes? (?:a|his|her) seat|drives?|driver['’]s seat|passenger seat)\b"#, action)
    }

    static func holdsSomething(_ action: String) -> Bool {
        matches(#"\b(?:hold\w*|carr\w*|grip\w*|clasp\w*|sipp\w*|aim\w*|rais\w*|swings?|swings? around|whittl\w*|switch(?:es|ed)? on|look(?:s|ing)? through)\b"#, action)
    }

    static func actorAction(_ name: String, in action: String) -> String {
        let pattern = "(?i)\\b" + NSRegularExpression.escapedPattern(for: name) + "(?![\\p{L}\\p{N}]|['’]s)"
        // Parentheticals describe appearance.  Remove them before separating action beats.
        let text = action.replacingOccurrences(of: #"\([^()]*\)"#, with: "", options: .regularExpression)
        let breaks = #"(?i)\b(?:while|as|but|whereas|then)\b|[;.!?]|\n"#
        let separator = "\u{1f}"
        let clauses = text.replacingOccurrences(of: breaks, with: separator, options: .regularExpression)
            .components(separatedBy: separator)
        let matchingClauses = clauses.filter { matches(pattern, $0) }
        return matchingClauses.isEmpty ? action : matchingClauses.joined(separator: ". ")
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func vocabulary(_ text: String) -> Set<String> {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
            .subtracting(["a", "an", "the", "and", "to", "in", "on", "at", "is", "of", "as", "by", "with", "he", "her", "his", "she", "it", "for"])
        var expanded = words
        for word in words where word.count > 3 {
            for suffix in ["ing", "ed", "es", "s"] where word.hasSuffix(suffix) {
                let stem = String(word.dropLast(suffix.count))
                expanded.formUnion([stem, stem + "e"])
            }
        }
        let synonyms: [(String, [String])] = [
            ("sofa", ["couch"]), ("tankard", ["mug", "cup"]), ("beer", ["mug", "crate", "bottle"]),
            ("beef", ["meat", "raw"]), ("unconscious", ["lie", "floor", "facedown"]),
            ("collapses", ["fall", "lie", "floor"]), ("bench", ["seat", "sit"]),
            ("steer", ["sit", "drive", "driver"]), ("lower", ["reach"]), ("slips", ["give", "receive"]), ("drag", ["walk", "lie", "floor"]), ("sprint", ["run"]), ("elbow", ["shove", "past"]),
            ("peer", ["lean", "doorway"]), ("clasps", ["hold", "rope"]),
            ("tv", ["television"]), ("glance", ["look"]), ("toast", ["bread", "toaster"]),
            ("silver", ["coin"]), ("liquor", ["whiskey", "bottle"]), ("box", ["crate", "carton"]),
            ("treehouse", ["ladder"]), ("wait", ["stand", "sit"]), ("trudge", ["walk"]),
        ]
        for (word, links) in synonyms where expanded.contains(word) { expanded.formUnion(links) }
        return expanded
    }
}
