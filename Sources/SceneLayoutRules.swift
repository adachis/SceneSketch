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

    static func setCandidates(heading: String, location: String, action: String = "", catalog: Scene3DCatalog) -> [CatalogSetInfo] {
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
            if matches(#"\b(?:kitchen|dining room|across the table|at the table)\b"#, action.lowercased()),
               let kitchen = residential.first(where: { $0.id == "set.kitchen" }) { return [kitchen] }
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

    static func specificSpot(localAction: String, in spots: [CatalogSpotInfo]) -> String? {
        let action = localAction.lowercased()
        let matchesSpot: [(String, String)] = [
            (#"\b(?:drives?|steers?|behind the wheel|(?:in|from|at) the driver['’]s seat)\b"#, "driver_seat"),
            (#"\b(?:in|from|at) the passenger seat\b"#, "passenger_seat"),
            (#"\b(?:in|from|at) the (?:rear|back) seat\b"#, "rear_right"),
        ]
        return matchesSpot.first { pattern, id in
            matches(pattern, action) && spots.contains { $0.id == id }
        }?.1
    }

    static func isSeated(_ action: String) -> Bool {
        matches(#"\b(?:sits?|sitting|seated|takes? (?:a|his|her|their) seat|drives?|driver['’]s seat|passenger seat|(?:rear|back) seat|behind the wheel|(?:on|onto) (?:the|a|his|her) (?:couch|sofa|armchair|bench|stool)|(?:at|on) (?:the|a) bar stool|at the bar(?! counter))\b"#, action)
    }

    struct CameraCue {
        let size: CameraShot
        let anchor: Int
        let target: Int?
        let explicit: Bool
    }

    static func cameraCue(in action: String, names: [String]) -> CameraCue? {
        let text = action.lowercased()
        let patterns = names.map { namePattern($0, among: names) }
        for index in patterns.indices {
            let name = patterns[index]
            let pov = "(?:" + name + #"['’]s (?:eyes|point of view|pov|binoculars)|\b(?:pov|point of view)\s*(?:of|from|:)\s*"# + name + ")"
            if matches(pov, text) { return .init(size: .pov, anchor: index, target: nil, explicit: true) }
            if matches(#"\b(?:over|behind|past)\s+"# + name + #"['’]s shoulder\b"#, text) {
                return .init(size: .shoulder, anchor: index, target: nil, explicit: true)
            }
        }
        for index in patterns.indices {
            for target in patterns.indices where target != index {
                if matches(patterns[index] + #"\s*(?:\([^()]*\)\s*)?\s+(?:watches|observes|looks at)\s+(?:the )?"# + patterns[target], text) {
                    return .init(size: .shoulder, anchor: index, target: target, explicit: false)
                }
            }
        }
        return nil
    }

    struct PropMention {
        let id: String
        var missing: String? = nil
    }

    static func heldProps(in action: String, catalog: [CatalogPropInfo]) -> (mentions: [PropMention], handled: Bool) {
        let aliases: [(String, String)] = [
            (#"hand ax(?:e|es)|hatchets?"#, "prop.axe_a"),
            (#"axes|axe"#, "prop.axe_a"),
            (#"swords?|sabers?|broadswords?"#, "prop.sword_a"),
            (#"walking sticks?|staff|staves|canes?"#, "prop.staff_a"),
            (#"rope|cord|twine"#, "prop.rope_bundle_b"),
            (#"maps?|parchment"#, "prop.map"),
            (#"beer bottles?|bottles? of beer|bottles?"#, "prop.bottle_a_labeled_green"),
            (#"cups? of (?:tea|coffee)"#, "prop.cup_tea"),
            (#"cups?"#, "prop.cup"),
            (#"mugs?(?: of (?:ale|beer|mead))?|tankards?"#, "prop.mug_full"),
            (#"silver coins?|coins?"#, "prop.coin_stack_small"),
            (#"pairs? of binoculars|field glasses|binoculars"#, "prop.binoculars"),
            (#"suitcases?|valises?"#, "prop.suitcase"),
            (#"cell phones?|smartphones?"#, "prop.smartphone"),
            (#"flashlights?"#, "prop.flashlight"),
            (#"cigarettes?"#, "prop.cigarette"),
            (#"skulls?"#, "prop.skull"),
            (#"knives|knifes|knife"#, "prop.knife"),
            (#"small box(?:es)?|box(?:es)?"#, "prop.box_small"),
            (#"sacks?"#, "prop.sack"),
            (#"sodas?"#, "prop.soda"),
            (#"whiskey cartons?"#, "prop.whiskey_carton"),
            (#"backpacks?|rucksacks?"#, "prop.backpack"),
        ]
        let substitutions: [(String, String, String)] = [
            (#"ledgers?|account books?"#, "ledger", "prop.journal_closed"),
        ]
        let lower = action.lowercased().replacingOccurrences(of: #"(?<=\w)[’']s\b"#, with: "", options: .regularExpression)
        let release = #"\b(?:puts?|sets?|lays?|drops?|lowers?|releases?)\b[^.!?;]{0,70}?(?:\bdown\b|\bfrom (?:his|her|their) (?:eyes|hands)\b)"#
        let handling = #"\b(?:hold\w*|carr\w*|grip\w*|clasp\w*|sipp\w*|aim\w*|rais\w*|swing\w*|whittl\w*|switch(?:es|ed)? on|look(?:s|ing)? through|peer\w* through|armed with|lean\w* on|slips?|bring\w*|sweeping|in (?:his|her|their) (?:teeth|hand))\b"#
        let releases = matches(release, lower)
        let available = Dictionary(uniqueKeysWithValues: catalog.filter(\.isHoldable).map { ($0.id, $0) })
        let active = lower.replacingOccurrences(of: release, with: " ", options: .regularExpression)
        let handled = matches(handling, active)
            || matches(#"\b(?:shines?|shining)\b|\bthrough (?:a pair of )?binoculars\b|\bwear\w* (?:[\w-]+ ){0,3}(?:backpack|rucksack)\b"#, active)
        // Keep longer catalog names ahead of their generic aliases.
        var candidates: [(range: NSRange, mention: PropMention)] = []
        func collect(_ pattern: String, _ mention: PropMention) {
            guard available[mention.id] != nil,
                  let regex = try? NSRegularExpression(pattern: "\\b(?:" + pattern + ")\\b") else { return }
            let range = NSRange(active.startIndex..., in: active)
            candidates += regex.matches(in: active, range: range).map { ($0.range, mention) }
        }
        for (pattern, id) in aliases { collect(pattern, .init(id: id)) }
        for (pattern, item, id) in substitutions {
            let exact = "prop." + item.replacingOccurrences(of: " ", with: "_")
            let mention = available[exact] == nil ? PropMention(id: id, missing: item) : PropMention(id: exact)
            collect(pattern, mention)
        }
        for prop in catalog where prop.isHoldable {
            let name = prop.id.dropFirst("prop.".count).replacingOccurrences(of: "_", with: " ")
            collect(NSRegularExpression.escapedPattern(for: name), .init(id: prop.id))
            for alias in prop.aliases ?? [] { collect(NSRegularExpression.escapedPattern(for: alias.lowercased()), .init(id: prop.id)) }
        }

        var taken: [NSRange] = []
        var seen = Set<String>()
        var mentions: [PropMention] = []
        let activeText = active as NSString
        for candidate in candidates.sorted(by: {
            $0.range.location == $1.range.location ? $0.range.length > $1.range.length : $0.range.location < $1.range.location
        }) where !taken.contains(where: { NSIntersectionRange($0, candidate.range).length != 0 }) {
            let prefix = activeText.substring(to: candidate.range.location)
            let incidental = matches(#"\b(?:beside|near|by|wearing|studying|looking at) (?:[\w-]+ ){0,3}$"#, prefix)
            let wearable = candidate.mention.id == "prop.backpack" && matches(#"\bwear\w* (?:[\w-]+ ){0,3}$"#, prefix)
            if (!incidental || wearable) && seen.insert(candidate.mention.id).inserted {
                mentions.append(candidate.mention)
            }
            taken.append(candidate.range)
        }
        let descriptor = !mentions.isEmpty && matches(#"^\s*\([^()]*\)\s*$"#, active)
        return (mentions, handled || releases || descriptor)
    }

    static func namePattern(_ name: String, among names: [String]) -> String {
        let lower = name.lowercased()
        let words = lower.split(separator: " ")
        var alternatives = [lower]
        if words.count > 1, let last = words.last, last.count >= 4, !last.hasPrefix("#"),
           names.filter({ $0.lowercased().split(separator: " ").last == last }).count == 1 {
            alternatives.append(String(last))
        }
        if let marker = lower.range(of: #" #[0-9]+$"#, options: .regularExpression) {
            alternatives.append(String(lower[..<marker.lowerBound]))
        }
        return #"(?<![\p{L}\p{N}])(?:"# + alternatives.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + #")(?![\p{L}\p{N}])"#
    }

    static func actorActions(_ names: [String], in action: String) -> [String] {
        guard names.count > 1 else { return names.map { _ in action } }
        let text = action.lowercased()
        let patterns = names.map { namePattern($0, among: names) }
        var actions = names.map { _ in [String]() }
        var active: [Int] = []
        let breaks = #"\b(?:while|whereas|then|as)\b|[;!?]|(?<!\bmr)(?<!\bms)(?<!\bmrs)(?<!\bdr)(?<!\bjr)(?<!\bsr)(?<!\bst)\.|\n"#
        let separator = "\u{1f}"
        let clauses = text.replacingOccurrences(of: breaks, with: separator, options: .regularExpression)
            .components(separatedBy: separator)
        func mentions(in clause: String) -> [(index: Int, range: Range<String.Index>)] {
            var result: [(index: Int, range: Range<String.Index>)] = []
            let bounds = NSRange(clause.startIndex..., in: clause)
            for (index, pattern) in patterns.enumerated() {
                guard let regex = try? NSRegularExpression(pattern: pattern + #"(?!['’]s)"#) else { continue }
                for match in regex.matches(in: clause, range: bounds) {
                    if let range = Range(match.range, in: clause) { result.append((index, range)) }
                }
            }
            return result.sorted { left, right in
                if left.range.lowerBound == right.range.lowerBound { return left.range.upperBound > right.range.upperBound }
                return left.range.lowerBound < right.range.lowerBound
            }
        }
        for clause in clauses {
            let found = mentions(in: clause)
            if matches(#"\bthey (?:both |all )?"#, clause), found.isEmpty {
                for index in names.indices { actions[index].append(clause) }
                continue
            }
            // A named relative clause starts a new action for the preceding actor.
            let relative = clause.range(of: #",\s*(?:who|which)\s+"#, options: .regularExpression)
            let main = relative.map { String(clause[..<$0.lowerBound]) } ?? clause
            let mainNames = mentions(in: main)
            let grouped = names.indices.filter { index in
                let lower = names[index].lowercased()
                guard let suffix = lower.range(of: #" #[0-9]+$"#, options: .regularExpression) else { return false }
                let base = NSRegularExpression.escapedPattern(for: String(lower[..<suffix.lowerBound]))
                return matches(#"\b(?:two|three|four|several|both|all) (?:[\w-]+ )?"# + base + #"(?:s|ish)\b"#, main)
            }
            if !grouped.isEmpty {
                for index in grouped { actions[index].append(main) }
                active = grouped
            } else if let first = mainNames.first {
                var owners = [first.index]
                var end = first.range.upperBound
                var independent: (index: Int, range: Range<String.Index>)?
                for next in mainNames.dropFirst() where next.range.lowerBound >= end {
                    let between = String(main[end..<next.range.lowerBound])
                    if matches(#"^\s*(?:\([^()]*\)\s*)?,?\s*and\s+(?:the\s+)?$"#, between),
                       !owners.contains(next.index) {
                        owners.append(next.index)
                        end = next.range.upperBound
                    } else if matches(#"^\s*(?:\([^()]*\)\s*)?(?:standing|seated|sitting|lying|facing|hold\w*|walk\w*|run\w*)\b"#,
                                      String(main[next.range.upperBound...])) {
                        independent = next
                        break
                    }
                }
                let endOfAction = independent?.range.lowerBound ?? main.endIndex
                let owned = main[..<endOfAction]
                let otherDetails = mainNames.compactMap { reference -> Range<String.Index>? in
                    guard !owners.contains(reference.index) || owners.count > 1,
                          reference.range.upperBound < endOfAction else { return nil }
                    return main[reference.range.upperBound..<endOfAction]
                        .range(of: #"^\s*\([^()]*\)"#, options: .regularExpression)
                }
                var ownAction = String(owned)
                for detail in otherDetails.reversed() {
                    let detailRange = NSRange(detail, in: main)
                    if let range = Range(detailRange, in: ownAction) {
                        ownAction.replaceSubrange(range, with: "")
                    }
                }
                for index in owners { actions[index].append(ownAction) }
                active = owners
                if let independent {
                    actions[independent.index].append(String(main[independent.range.lowerBound...]))
                    active = [independent.index]
                }
                // Keep each actor's own parenthetical action, even when the actor is the object of a sentence.
                for (index, nameRange) in mainNames {
                    let tail = main[nameRange.upperBound...]
                    if let parenthetical = tail.range(of: #"^\s*\([^()]*\)"#, options: .regularExpression) {
                        actions[index].append(String(tail[parenthetical]))
                    }
                }
            } else {
                for index in active { actions[index].append(main) }
            }
            if let relative, let owner = mainNames.last {
                actions[owner.index].append(String(clause[relative.upperBound...]))
                active = [owner.index]
            }
        }
        return actions.map { $0.joined(separator: ". ") }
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
