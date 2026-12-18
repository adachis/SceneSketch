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
            allowed = ["pelts_tunic", "pajamas", "suit", "cardigan", "dress", "overalls", "button_slacks"]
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
        let matching = catalog.sets.filter { interior == nil || $0.interior == interior }
        let pool = matching.isEmpty ? catalog.sets : matching
        let rules: [(String, String)] = [
            ("bedroom_small", #"\b(?:bedroom|nursery)\b"#),
            ("kitchen", #"\b(?:kitchen|pantry|scullery)\b"#),
            ("living_room", #"\b(?:living room|lounge|den|parlor|sitting room)\b"#),
            ("hospital_corridor", #"\b(?:hospital|clinic|operating room|emergency room|corridor)\b"#),
            ("car_interior", #"\b(?:sedan|car|chrysler|truck|vehicle|taxi|cab)\b"#),
            ("office", #"\b(?:office|news studio|police station|sheriff|precinct)\b"#),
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
        let likely = Scene3DHelper.bestMatchingSet(for: text, in: pool)
        return Array((pool.filter { $0.id == likely?.id } + pool.filter { $0.id != likely?.id }).prefix(8))
    }

    static func periodAllows(tags: [String], period: ProductionPeriod) -> Bool {
        switch period {
        case .modern: !tags.contains("fantasy_only")
        case .period: !tags.contains("modern_only") && !tags.contains("fantasy_only")
        case .fantasy: !tags.contains("modern_only") && !tags.contains("period_only")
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
            ("steer", ["sit", "drive", "driver"]), ("sprint", ["run"]), ("elbow", ["shove", "past"]),
            ("peer", ["lean", "doorway"]), ("clasps", ["hold", "rope"]),
            ("tv", ["television"]), ("glance", ["look"]), ("toast", ["bread", "toaster"]),
            ("silver", ["coin"]), ("liquor", ["whiskey", "bottle"]), ("box", ["crate", "carton"]),
            ("treehouse", ["ladder"]), ("wait", ["stand", "sit"]), ("trudge", ["walk"]),
        ]
        for (word, links) in synonyms where expanded.contains(word) { expanded.formUnion(links) }
        return expanded
    }
}
