import Foundation
import Synchronization

enum SceneLayoutRules {
    static func sceneHeading(_ scene: StoryScene?) -> String {
        guard let scene else { return "" }
        let title = scene.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = title.range(of: #"\p{Nd}+"#, options: .regularExpression),
           title == L("Scene %@", String(title[range])) { return "" }
        return title
    }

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

    static func setCandidates(heading: String, location: String, catalog: Scene3DCatalog,
                              includesInteriorView: Bool = false) -> (exact: CatalogSetInfo?, options: [CatalogSetInfo]) {
        let mixed = #"^\s*(?:int\.?\s*/\s*ext\.?|ext\.?\s*/\s*int\.?)\s+"#
        let prefix = #"^\s*(?:int\.?|ext\.?)\s+"#
        let headingText = heading.lowercased()
        let interior: Bool? = if matches(mixed, headingText) { nil }
            else if matches(#"^\s*int\.?\s+"#, headingText) { true }
            else if matches(#"^\s*ext\.?\s+"#, headingText) { false }
            else { nil }
        let options = catalog.sets.filter { interior == nil || $0.interior == interior || includesInteriorView && $0.interior == true }
        func key(_ name: String) -> String {
            name.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ").lowercased()
        }
        let names = [location, heading].flatMap { title in
            let text = title.lowercased().replacingOccurrences(of: mixed, with: "", options: .regularExpression)
                .replacingOccurrences(of: prefix, with: "", options: .regularExpression)
                .replacingOccurrences(of: " - ", with: "/")
            return text.split(separator: "/").flatMap { part in
                [key(String(part)), key(part.replacingOccurrences(of: #"^.*?['’]s\s+"#, with: "", options: .regularExpression))]
            }
        }
        let exact = catalog.sets.first { set in
            let displayName = key(set.name)
            let identifiers = [displayName, key(String(set.id.dropFirst("set.".count)))]
            let canonical = displayName.hasSuffix(" interior") ? String(displayName.dropLast(" interior".count)) : displayName
            return identifiers.contains(where: names.contains) || names.contains(canonical)
        }
        return (exact, options)
    }

    static func periodAllows(tags: [String], period: ProductionPeriod) -> Bool {
        switch period {
        case .modern: !tags.contains("fantasy_only")
        case .period: !tags.contains("modern_only") && !tags.contains("fantasy_only")
        case .fantasy: !tags.contains("modern_only") && !tags.contains("period_only") && !tags.contains("industrial_only")
        }
    }

    private struct RankingLabel: Hashable {
        let id: String
        let tags: [String]
    }

    private struct RankingTerms {
        let phrase: String
        let primary: Set<String>
        let related: Set<String>
    }

    private static let rankedCatalog = Mutex<[RankingLabel: RankingTerms]>([:])

    private static func rankingTerms(for label: RankingLabel) -> RankingTerms {
        if let cached = rankedCatalog.withLock({ $0[label] }) { return cached }
        let name = label.id.split(separator: ".", maxSplits: 1).last ?? Substring(label.id)
        let phrase = name.replacingOccurrences(of: "_", with: " ")
        let primary = vocabulary(phrase)
        let terms = RankingTerms(phrase: phrase, primary: primary,
                                 related: vocabulary(label.tags.joined(separator: " ")).subtracting(primary))
        rankedCatalog.withLock { entries in
            if entries.count >= 4_096 { entries.removeAll(keepingCapacity: true) }
            entries[label] = terms
        }
        return terms
    }

    static func rank(
        _ candidates: [(id: String, tags: [String])], action: String, limit: Int, threshold: Int = 1
    ) -> [String] {
        let words = vocabulary(action)
        let action = action.lowercased()
        var ranked: [(id: String, score: Int)] = []
        for item in candidates {
            let terms = rankingTerms(for: RankingLabel(id: item.id, tags: item.tags))
            let phrase = terms.phrase
            let direct = words.intersection(terms.primary).count * 7
            let related = words.intersection(terms.related).count * 2
            let phraseMatch = phrase.count > 3 && action.range(of: phrase, options: .literal) != nil &&
                matches("\\b" + NSRegularExpression.escapedPattern(for: phrase) + "\\b", action)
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
            (#"\b(?:(?:in|from|at) the passenger seat|(?:rid(?:es|ing)|rode|sit(?:s|ting)?|sat)\s+(?:beside|next to|alongside))\b"#, "passenger_seat"),
            (#"\b(?:in|from|at) the (?:rear|back) seat\b"#, "rear_right"),
        ]
        return matchesSpot.first { pattern, id in
            matches(pattern, action) && spots.contains { $0.id == id }
        }?.1
    }

    static let rearActor = #"\bbehind\s+(?:(?:the|a|an|his|her|their)\s+)?(?:(?:seated|standing|kneeling|crouching|reclining)\s+)?"#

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
            let viewpoints = [
                name + #"['’]s (?:point of view|pov)\b"#,
                #"\b(?:from|through) the eyes of\s+(?:the\s+)?"# + name,
                #"\b(?:from|through)\s+(?:the\s+)?"# + name + #"['’]s eyes\b"#,
                #"\b(?:pov|point of view)\s*(?:of|from|:)\s*"# + name,
            ]
            if viewpoints.contains(where: { matches($0, text) }) {
                return .init(size: .pov, anchor: index, target: nil, explicit: true)
            }
            let shoulder = #"\b(?:over|behind|past)\s+(?:the\s+)?"# + name + #"['’]s shoulder\b"#
            if let cue = text.range(of: shoulder, options: .regularExpression) {
                let tail = text[cue.upperBound...]
                let target = patterns.indices.compactMap { candidate -> (Int, String.Index)? in
                    guard candidate != index, let mention = tail.range(of: patterns[candidate],
                            options: .regularExpression) else { return nil }
                    return (candidate, mention.lowerBound)
                }.min { $0.1 < $1.1 }?.0
                return .init(size: .shoulder, anchor: index, target: target, explicit: true)
            }
            if matches(#"\bover[- ]the[- ]shoulder\b"#, text),
               matches(#"\bfrom (?:directly )?"# + rearActor + name, text) {
                return .init(size: .shoulder, anchor: index, target: nil, explicit: true)
            }
        }
        if names.count == 2 && matches(#"\b(?:pov|point of view)\b"#, text),
           let subject = patterns.indices.first(where: {
               matches(patterns[$0] + #"\s+(?:leans?|bends?|looks?) (?:over|toward|at|down at) us\b"#, text)
           }) {
            return .init(size: .pov, anchor: 1 - subject, target: subject, explicit: true)
        }
        if matches(#"\breverse angle\b"#, text) {
            let shoulder = #"\b(?:over|behind) (?:his|her|their) shoulder\b"#
            for sentence in text.split(whereSeparator: { ".!?;".contains($0) }) {
                guard let mention = sentence.range(of: shoulder, options: .regularExpression) else { continue }
                let lead = sentence[..<mention.lowerBound]
                let tail = sentence[mention.upperBound...]
                let after = patterns.indices.compactMap { index in
                    tail.range(of: patterns[index], options: .regularExpression).map { (index, $0.lowerBound) }
                }.min { $0.1 < $1.1 }?.0
                let before = patterns.indices.compactMap { index in
                    lead.range(of: patterns[index], options: [.regularExpression, .backwards]).map { (index, $0.upperBound) }
                }.max { $0.1 < $1.1 }?.0
                if let anchor = after ?? before { return .init(size: .shoulder, anchor: anchor, target: nil, explicit: true) }
            }
        }
        for index in patterns.indices {
            for target in patterns.indices where target != index {
                if matches(patterns[index] + #"(?:\s*+\([^()\r\n]{0,200}\))?\s++(?:watches|observes|looks at)\s++(?:the )?"# + patterns[target] + #"(?!['’]s)"#, text) {
                    return .init(size: .shoulder, anchor: index, target: target, explicit: false)
                }
            }
        }
        return nil
    }

    static let awayFromViewer = #"\b(?:away from|back to) (?:us|the (?:viewer|lens|camera))\b"#

    static func shotSize(in action: String) -> CameraShot? {
        let sizes: [(String, CameraShot)] = [
            (#"\b(?:extreme|tight) close[- ]up\b"#, .extremeClose),
            (#"\bmedium close[- ]up\b"#, .mediumClose),
            (#"\b(?:close[- ]up|close (?:on|from)|close(?:,\s*low)? (?:shot|view)|tight (?:on|from|shot|view|framing)|head[- ]and[- ]shoulders)\b"#, .close),
            (#"\b(?:extreme|very) wide (?:shot|view|angle)\b"#, .extremeWide),
            (#"\bwide (?:shot|view|angle)\b"#, .wide),
            (#"\bmedium (?:shot|view|angle)\b"#, .medium),
            (#"\b(?:pov|point of view)\b"#, .pov),
            (#"\bover[- ]the[- ]shoulder\b"#, .shoulder),
        ]
        return sizes.first { matches($0.0, action) }?.1
    }

    static func seatedActivity(in text: String) -> Bool {
        let posture = matches(#"\b(?:sit(?:s|ting)?|sat|seated)\b"#, text)
        let tableActivity = matches(#"\b(?:read\w*|work\w*|writ\w*|eat\w*|stud(?:y|ies|ying))\b"#, text) &&
            matches(#"\bat (?:[\p{L}’'-]+\s+){0,4}(?:desk|table)\b"#, text) &&
            !matches(#"\b(?:stand\w*|stood|walk\w*|pac\w*|lean\w*|ris\w*|rose)\b"#, text)
        let seatActivity = matches(#"\b(?:read\w*|write\w*|eat\w*|wait\w*|watch\w*)\b"#, text) &&
            matches(#"\b(?:on|in)\s+(?:(?:the|a|an|his|her|their)\s+)?(?:sofa|couch|armchair|chair|booth|bench)\b"#, text) &&
            !matches(#"\b(?:stand\w*|stood|walk\w*|lies|lie|lying|lay|reclin\w*|ris\w*|rose)\b"#, text)
        let inBed = matches(#"\b(?:read\w*|writ\w*|eat\w*|stud(?:y|ies|ying))\b[^.!?;]{0,65}\bin (?:the |his |her |their )?bed\b"#, text) &&
            !matches(#"\b(?:stand\w*|stood|lies|lie|lying|lay|reclin\w*|flat on)\b"#, text)
        return posture || tableActivity || seatActivity || inBed
    }

    static let liftingAbove = #"\b(?:hold\w*|held|lift\w*|rais\w*)\b[^.!?;,]{0,58}\b(?:above|over)\s+"#
    static let overheadGroup = #"(?:both(?: of (?:them|us))?(?!\s+(?:hands?|arms?)\b)|them|us)\b"#
    static let turnToSee = #"\bturn\w*\s+(?:(?:his|her|their) (?:head|shoulders?)\s+)?(?:to (?:look|glance|see|face)|towards?)\b"#
    static let leansForward = #"\blean(?:s|ed|ing)?\s+(?:forward\b|in(?=\s*(?:closer\b|toward\b|[.!?;,]|$)))"#

    static func actionPoses(in text: String, insideVehicle: Bool) -> [String] {
        let seated = seatedActivity(in: text)
        let actions: [(String, String)] = [
            (#"\b(?:collaps\w*|falls?|fell|falling|lies|lie|lying|lay|drops?)\b[^.!?;]{0,38}\b(?:face[- ]?down|prone|on (?:his|her|their) stomach)\b"#, "pose.lie_floor_facedown"),
            (#"\b(?:on (?:both|his|her|their) knees|kneel\w*[^.!?]{0,25}\b(?:prays?|praying))\b"#, "pose.kneel_both_knees"),
            (#"\b(?:kneels?|kneeling|knelt|on one knee)\b"#, "pose.kneel_one_knee"),
            (#"\b(?:crouch\w*|squat\w*|ducks? down)\b"#, "pose.crouch_hide"),
            (#"\b(?:climb\w*|(?:halfway|part[- ]?way)\s+up)\b[^.!?;,]{0,48}\bladders?\b"#, "pose.climb_ladder"),
            (#"\blean\w*[^.!?]{0,45}\b(?:counter|bar|desk|table|island)\b"#, "pose.lean_counter"),
            (leansForward, "pose.reach_lean"),
            (#"\b(?:glanc\w*|look\w*|looked|turn\w*) (?:back|over (?:his|her|their) shoulder)\b"#, "pose.look_back_shoulder"),
            (turnToSee,
             seated ? "pose.sit_turn_look" : "pose.look_back_shoulder"),
            (#"\b(?:lift\w*|hoist\w*|rais\w*)\b[^.!?;,]{0,40}\b(?:heavy|with (?:both|two) hands)\b"#, "pose.lift_two_hands"),
            (#"\breach(?:es|ed|ing)?\s+(?:over|across|past)\b"#, "pose.reach_lean"),
            (#"\breach(?:es|ed|ing)?\s+(?:out|forward|into|for|to|toward|back|down)\b"#, "pose.reach_forward"),
            (#"\b(?:reads?|reading)\b"#, seated ? "pose.sit_read" : "pose.stand_read"),
            (#"\b(?:hugs?|hugging|hugged|embrac(?:e|es|ing|ed)|to hug)\b"#, "pose.hug"),
        ]
        let exact = actions.compactMap { pattern, pose in
            matches(pattern, text) && !(pose == "pose.talk_phone" && (seated || insideVehicle)) ? pose : nil
        }
        let phone = phoneAtEar(in: text) && !seated && !insideVehicle ? ["pose.talk_phone"] : []
        let drink = drinking(in: text) && !seated && !insideVehicle ? ["pose.drink_cup"] : []
        let food = eating(in: text) && !seated && !insideVehicle ? ["pose.eat_bite"] : []
        let showing = showingHeldObject(in: text) && !seated && !insideVehicle ? ["pose.hold_out_give"] : []
        let overhead = !seated && !insideVehicle && matches(liftingAbove + "(?:" + overheadGroup
            + #"|(?:his|her|their|the)\s+heads?\b)"#, text) ? ["pose.hold_overhead"] : []
        let pull = !seated && !insideVehicle && matches(
            #"\b(?:yank\w*|tug(?:s|ged|ging)?|haul\w*|drag(?:s|ged|ging))\s+(?:the|a|an|his|her|their|him|them)\b|\bpull\w*\s+(?:(?:hard\s+)?on\s+(?:the|a|an|his|her|their)\s+(?:[^.!?;,]{0,28}\s+)?(?:ropes?|chains?|cords?|cables?|handles?)\b|[^.!?;,]{2,50}\s+towards?\s+(?:him|her|them|himself|herself|themselves)\b)"#,
            text
        ) ? ["pose.pull_back"] : []
        return exact + pull + phone + drink + food + showing + overhead + [DescriptionBlocking.travelPose(in: text, insideVehicle: insideVehicle)].compactMap { $0 }
    }

    static func phoneAtEar(in text: String) -> Bool {
        matches(#"\b(?:phone\b[^.!?]{0,34}\b(?:ear|cheek|face)|(?:talk\w* (?:on|into)|answer\w*|listen\w* (?:on|to)|murmur\w* into|speak\w* into)[^.!?]{0,28}\bphone|on the phone|(?:takes?|taking|answers?|answering) a (?:phone )?call)\b"#, text)
    }

    static func drinking(in text: String) -> Bool {
        matches(#"\b(?:drinks?|drinking|drank|sips?|sipping|sipped)\b"#, text)
            || matches(#"\b(?:bottle|cup|mug|glass|flask|can of [\p{L}-]+)\b[^.!?]{0,32}\b(?:mouth|lips|face|cheek)\b"#, text)
    }

    static func eating(in text: String) -> Bool {
        matches(#"\b(?:eats?|ate|eating|biting into|bites? into|takes? a bite|taking a bite)\b"#, text)
    }

    static func showingHeldObject(in text: String) -> Bool {
        matches(#"\b(?:holds?|holding|held|lifts?|lifting|lifted) up\b|\b(?:raises?|raising|raised)\s+[^.!?;]{1,40}\b(?:to show|for .+ to see)\b"#, text)
    }

    struct PropMention {
        let id: String
        var shared = false
    }

    static func propCandidates(in action: String, catalog: [CatalogPropInfo], asInstruments: Bool = false,
                               includingFixtures: Bool = false) -> [PropMention] {
        let aliases: [(String, String)] = [
            (#"hand ax(?:e|es)|hatchets?"#, "prop.axe_a"),
            (#"axes|axe"#, "prop.axe_a"),
            (#"swords?|sabers?|broadswords?"#, "prop.sword_a"),
            (#"walking sticks?|staff(?!\s+(?:side|members?|meeting|area|desk|room)\b)|staves|canes?"#, "prop.staff_a"),
            (#"rope|cord|twine"#, "prop.rope_bundle_b"),
            (#"maps?|parchment"#, "prop.map"),
            (#"beer bottles?|bottles? of beer|bottles?"#, "prop.bottle_a_labeled_green"),
            (#"cups? of (?:tea|coffee)"#, "prop.cup_tea"),
            (#"cups?"#, "prop.cup"),
            (#"mugs?(?: of (?:ale|beer|mead))?|tankards?"#, "prop.mug_full"),
            (#"bowls?(?: of soup)?"#, "prop.bowl_soup"),
            (#"silver coins?|coins?"#, "prop.coin_stack_small"),
            (#"pairs? of binoculars|field glasses|binoculars"#, "prop.binoculars"),
            (#"suitcases?|valises?|briefcases?"#, "prop.suitcase"),
            (#"clipboards?|(?:medical |patient )?charts?|folders?"#, "prop.medical_chart"),
            (#"wine glass(?:es)?|glass(?:es)? of wine|glass(?:es)?"#, "prop.glass_wine"),
            (#"open (?:books?|journals?|novels?|notebooks?)|(?:books?|journals?|novels?|notebooks?) (?:lies? )?open"#, "prop.journal_open"),
            (#"(?:cell |smart )?phones?|smartphones?|texting|texts?"#, "prop.smartphone"),
            (#"keys?|keychains?"#, "prop.keyring_hanging"),
            (#"books?|novels?"#, "prop.book_single"),
            (#"flashlights?"#, "prop.flashlight"),
            (#"cigarettes?"#, "prop.cigarette"),
            (#"skulls?"#, "prop.skull"),
            (#"knives|knifes|knife"#, "prop.knife"),
            (#"small box(?:es)?|box(?:es)?"#, "prop.box_small"),
            (#"sacks?"#, "prop.sack"),
            (#"sodas?"#, "prop.soda"),
            (#"back[- ]?packs?|ruck[- ]?sacks?"#, "prop.backpack"),
        ]
        let lower = splitCompoundWords(action).lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        let eligible = catalog.filter { $0.isHoldable || (includingFixtures && $0.aliases?.isEmpty == false) }
        let available = Set(eligible.map(\.id))
        // Keep longer catalog names ahead of their generic aliases.
        var candidates: [(range: NSRange, mention: PropMention)] = []
        func collect(_ pattern: String, _ mention: PropMention, requiresObjectCue: Bool = false) {
            guard available.contains(mention.id),
                  let regex = try? NSRegularExpression(pattern: "\\b(?:" + pattern + ")\\b") else { return }
            candidates += regex.matches(in: lower, range: range).compactMap { match in
                if asInstruments || requiresObjectCue {
                    guard let matched = Range(match.range, in: lower) else { return nil }
                    let lead = String(lower[..<matched.lowerBound].suffix(90))
                    let instrument = #"\b(?:through|with|using)\s+(?:(?:the|a|an|some|his|her|their|its|my|our|your)\s+)?(?:(?:pair|set) of\s+)?(?:[\p{L}-]+\s+){0,2}$"#
                    let modifiers = #"(?:(?!(?:at|to|towards?|from|with|in|on|of|and|or|as|while|for|beside|behind|through)\b)[\p{L}-]+\s+){0,3}"#
                    let directObject = #"\b(?:hold\w*|carr\w*|grip\w*|clutch\w*|rais\w*|lift\w*|offer\w*|pass\w*|give\w*|show\w*|read\w*)\s+(?:up\s+)?(?:the|a|an|some|his|her|their)\s+"# + modifiers + "$"
                    guard matches(asInstruments ? instrument : directObject, lead) else {
                        return nil
                    }
                }
                return (match.range, mention)
            }
        }
        func collectName(_ name: String, id: String, plural: Bool = false) {
            guard !name.isEmpty, lower.range(of: name, options: .literal) != nil else { return }
            let ending = plural ? #"(?:s|es)?"# : ""
            collect(NSRegularExpression.escapedPattern(for: name) + ending, .init(id: id))
        }
        for (pattern, id) in aliases { collect(pattern, .init(id: id)) }
        for prop in eligible {
            let name = prop.id.dropFirst("prop.".count).replacingOccurrences(of: "_", with: " ")
            collectName(name, id: prop.id, plural: true)
            if asInstruments {
                collectName(prop.displayName.lowercased(), id: prop.id)
            }
            for alias in prop.aliases ?? [] { collectName(alias.lowercased(), id: prop.id) }
        }
        if !asInstruments {
            var tagOwners: [String: Set<String>] = [:]
            for prop in catalog where prop.isHoldable {
                for tag in prop.tags ?? [] where tag.count >= 4 && lower.contains(tag) {
                    tagOwners[tag, default: []].insert(prop.id)
                }
            }
            for tag in tagOwners.keys.sorted() {
                guard let owners = tagOwners[tag], owners.count == 1, let id = owners.first else { continue }
                collect(NSRegularExpression.escapedPattern(for: tag), .init(id: id), requiresObjectCue: true)
            }
        }

        var endOfMatch = 0
        var seen = Set<String>()
        var mentions: [PropMention] = []
        for candidate in candidates.sorted(by: {
            $0.range.location == $1.range.location ? $0.range.length > $1.range.length : $0.range.location < $1.range.location
        }) where candidate.range.location >= endOfMatch {
            if seen.insert(candidate.mention.id).inserted {
                var mention = candidate.mention
                if includingFixtures, let range = Range(candidate.range, in: lower) {
                    let lead = String(lower[..<range.lowerBound].suffix(75))
                    mention.shared = matches(
                        #"\b(?:shar(?:e|es|ing|ed)|(?:crowd|gather|cluster|huddle)\w*\s+around)\s+(?:a|an|the|one|their)\s+(?:[\p{L}-]+\s+){0,2}$"#,
                        lead
                    )
                }
                mentions.append(mention)
            }
            endOfMatch = NSMaxRange(candidate.range)
        }
        return mentions
    }

    static func requiredProp(_ requirement: String, catalog: [CatalogPropInfo], preferred: [String]) -> CatalogPropInfo? {
        let available = catalog.filter(\.isHoldable)
        if let exact = available.first(where: { $0.id == requirement }) { return exact }
        let key = requirement.lowercased()
        let family = key.hasPrefix("prop.") ? String(key.dropFirst(5).split(separator: "_").first ?? "") : key
        let substitutes: [String: [String]] = [
            "sword": ["blade", "knife"], "book": ["journal", "notebook"],
            "box": ["crate", "package", "carton"], "cigarette": ["tobacco"],
        ]
        for term in [family] + (substitutes[family] ?? []) {
            let matching = available.filter { prop in
                let name = prop.id.dropFirst("prop.".count).split(separator: "_")
                return name.contains(Substring(term)) || (prop.tags ?? []).contains(term) || (prop.aliases ?? []).contains(term)
            }
            if let prop = preferred.lazy.compactMap({ id in matching.first { $0.id == id } }).first ?? matching.first {
                return prop
            }
        }
        return nil
    }

    static func namePattern(_ name: String, among names: [String]) -> String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "(?!)" }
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

    static func actorActions(_ names: [String], in action: String, sexes: [String?] = []) -> [String] {
        guard names.count > 1 else {
            return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : action }
        }
        let text = action.lowercased()
        let patterns = names.map { namePattern($0, among: names) }
        let namedIndices = names.indices.filter { patterns[$0] != "(?!)" }
        let mentionPatterns = patterns.map { try? NSRegularExpression(pattern: $0 + #"(?!['’]s)"#) }
        var actions = names.map { _ in [String]() }
        var active: [Int] = []
        let breaks = #"\b(?:while|whereas|then|as)\b|[;!?]|(?<!\bmr)(?<!\bms)(?<!\bmrs)(?<!\bdr)(?<!\bjr)(?<!\bsr)(?<!\bst)\.|\n"#
        let separator = "\u{1f}"
        let clauses = text.replacingOccurrences(of: breaks, with: separator, options: .regularExpression)
            .components(separatedBy: separator)
        func mentions(in clause: String) -> [(index: Int, range: Range<String.Index>)] {
            var result: [(index: Int, range: Range<String.Index>)] = []
            let bounds = NSRange(clause.startIndex..., in: clause)
            for index in namedIndices {
                guard let regex = mentionPatterns[index] else { continue }
                for match in regex.matches(in: clause, range: bounds) {
                    if let range = Range(match.range, in: clause) { result.append((index, range)) }
                }
            }
            return result.sorted { left, right in
                if left.range.lowerBound == right.range.lowerBound { return left.range.upperBound > right.range.upperBound }
                return left.range.lowerBound < right.range.lowerBound
            }
        }
        let groupBases = Set(names.compactMap { name -> String? in
            let lower = name.lowercased()
            guard let suffix = lower.range(of: #" #[0-9]+$"#, options: .regularExpression) else { return nil }
            return String(lower[..<suffix.lowerBound])
        })
        func startsSecondaryAction(_ tail: Substring) -> Bool {
            matches(#"^\s*(?:\([^()]*\)\s*)?(?:stand(?:s|ing)|seated|sits?|sitting|lying|asleep|sleep\w*|doz\w*|facing|hold\w*|walk\w*|run\w*|lagg?ing|following|trailing|behind [^,.;]{1,35} (?:in |giving )?(?:close )?pursuit)\b"#, String(tail))
        }
        for clause in clauses {
            let found = mentions(in: clause)
            if matches(#"^\s*(?:his|her|their) (?:eyes?|gaze)\b"#, clause), !active.isEmpty {
                for index in active { actions[index].append(clause) }
                continue
            }
            if matches(#"^\s*they\b"#, clause) {
                let objects = Set(found.map(\.index))
                for index in namedIndices where !objects.contains(index) { actions[index].append(clause) }
                continue
            }
            // A named relative clause starts a new action for the preceding actor.
            let relative = clause.range(of: #",\s*(?:who|which)(?:[’']s)?\s+"#, options: .regularExpression)
            let main = relative.map { String(clause[..<$0.lowerBound]) } ?? clause
            let mainNames = mentions(in: main)
            // A pronoun can refer to an earlier actor or to the only compatible member of the cast.
            let subjectSex: String? = if matches(#"^\s*he\b"#, main) { "male" }
                else if matches(#"^\s*she\b"#, main) { "female" } else { nil }
            if let subjectSex {
                let compatible = namedIndices.filter { sexes.indices.contains($0) && sexes[$0] == subjectSex }
                let owners = compatible.count == 1 ? compatible : active
                for index in owners { actions[index].append(main) }
                if let relative, let subject = mainNames.last?.index {
                    actions[subject].append(String(clause[relative.upperBound...]))
                }
                active = owners
                continue
            }
            let grouped = names.indices.filter { index in
                guard names[index].contains(" #") else { return false }
                let lower = names[index].lowercased()
                    .replacingOccurrences(of: #" #[0-9]+$"#, with: "", options: .regularExpression)
                guard groupBases.contains(lower) else { return false }
                let base = NSRegularExpression.escapedPattern(for: lower)
                return matches(#"\b(?:two|three|four|several|both|all) (?:[\w-]+ )?"# + base + #"s?\b"#, main)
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
                    if matches(#"^\s*(?:\([^()]*\)\s*)?(?:,\s*(?:and\s+)?|and\s+)(?:(?:the|a|an)\s+)?$"#, between),
                       !owners.contains(next.index) {
                        owners.append(next.index)
                        end = next.range.upperBound
                    } else if startsSecondaryAction(main[next.range.upperBound...]) {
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

    private static let compoundBoundary = try! NSRegularExpression(pattern: #"(?<=[a-z])(?=[A-Z])"#)
    private static let ignoredWords: Set<String> = [
        "a", "an", "the", "and", "to", "in", "on", "at", "is", "of", "as", "by", "with", "he", "her", "his", "she", "it", "for",
    ]

    private static func splitCompoundWords(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return compoundBoundary.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
    }

    private static func vocabulary(_ text: String) -> Set<String> {
        let compounds = splitCompoundWords(text)
        let words = Set((compounds == text ? text : text + " " + compounds).lowercased()
            .split { !$0.isLetter }.map(String.init)).subtracting(ignoredWords)
        var expanded = words
        for word in words where word.count > 3 {
            for suffix in ["ing", "ed", "es", "s"] where word.hasSuffix(suffix) {
                let stem = String(word.dropLast(suffix.count))
                expanded.formUnion([stem, stem + "e"])
            }
        }
        let synonyms: [(String, [String])] = [
            ("sofa", ["couch"]), ("tankard", ["mug", "cup"]), ("beer", ["mug", "crate", "bottle"]),
            ("unconscious", ["lie", "floor", "facedown"]),
            ("collapses", ["fall", "lie", "floor"]), ("bench", ["seat", "sit"]),
            ("steer", ["sit", "drive", "driver"]), ("lower", ["reach"]), ("slips", ["give", "receive"]), ("drag", ["walk", "lie", "floor"]), ("sprint", ["run"]),
            ("peer", ["lean", "doorway"]),
            ("tv", ["television"]), ("glance", ["look"]), ("toast", ["bread", "toaster"]),
            ("liquor", ["whiskey", "bottle"]), ("box", ["crate", "carton"]),
            ("wait", ["stand", "sit"]), ("trudge", ["walk"]),
        ]
        for (word, links) in synonyms where expanded.contains(word) { expanded.formUnion(links) }
        return expanded
    }
}
