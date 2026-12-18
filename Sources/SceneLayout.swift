import Foundation

struct LayoutSlot: Sendable {
    let name: String
    let options: [String]
    var labels: [String: String] = [:]
    var selector: String? = nil
    var optionsByAnswer: [String: [String]] = [:]

    init(_ name: String, _ options: [String]) {
        self.name = name
        var seen = Set<String>()
        self.options = Array(options.filter { seen.insert($0).inserted }.prefix(26))
    }

    init(_ name: String, selector: LayoutSlot, optionsByAnswer: [String: [String]]) {
        self.init(name, [])
        self.selector = selector.name
        self.optionsByAnswer = optionsByAnswer.mapValues { Array($0.prefix(26)) }
    }

    func options(after answers: [String: String]) -> [String] {
        guard let selector, let answer = answers[selector] else { return options }
        return optionsByAnswer[answer] ?? []
    }
}

struct LayoutQuestionGroup: Sendable {
    let context: String
    let slots: [LayoutSlot]

    var activeSlots: [LayoutSlot] {
        let fixed = Dictionary(uniqueKeysWithValues: slots.compactMap { slot in
            slot.selector == nil && slot.options.count == 1 ? (slot.name, slot.options[0]) : nil
        })
        return slots.compactMap { slot in
            if let selector = slot.selector, let answer = fixed[selector] {
                let options = slot.optionsByAnswer[answer] ?? []
                // Keep an empty dependent choice active so validation still rejects it.
                guard options.count != 1 else { return nil }
                var resolved = LayoutSlot(slot.name, options)
                resolved.labels = slot.labels
                return resolved
            }
            return slot.selector != nil || slot.options.count != 1 ? slot : nil
        }
    }

    func resolving(_ values: [String]) throws -> [String] {
        guard values.count == activeSlots.count else { throw SceneLayoutError.invalidChoices }
        let activeNames = Set(activeSlots.map(\.name))
        var selected = values.makeIterator()
        var answers: [String: String] = [:]
        return try slots.map { slot in
            let options = slot.options(after: answers)
            guard let value = activeNames.contains(slot.name) ? selected.next() : options.first,
                  options.contains(value) else { throw SceneLayoutError.invalidChoices }
            answers[slot.name] = value
            return value
        }
    }
}

protocol SceneLayoutChoosing: Sendable {
    func choose(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String]
    func chooseForCast(scene: String, groups: [LayoutQuestionGroup]) async throws -> [[String]]
}

extension SceneLayoutChoosing {
    func chooseForCast(scene: String, groups: [LayoutQuestionGroup]) async throws -> [[String]] {
        var values: [[String]] = []
        for group in groups {
            let choices = try await choose(context: scene + "\n" + group.context, slots: group.activeSlots, scratchpad: false)
            values.append(choices)
        }
        return values
    }
}

enum SceneLayoutError: Error {
    case unavailableCatalog, invalidChoices, invalidScene
}

struct SceneLayoutResult: Sendable {
    struct Shot: Sendable {
        let scene: JSONValue
        let size: CameraShot
        let seconds: Double
    }

    var shots: [UUID: Shot] = [:]
    var looks: [UUID: JSONValue] = [:]
}

struct SceneLayout: Sendable {
    let catalog: Scene3DCatalog
    let model: any SceneLayoutChoosing
    var scratchpad = false

    func run(
        _ document: StoryboardDocument,
        ids: Set<UUID>,
        replaceEdited: UUID? = nil,
        castByFrame: [UUID: Set<UUID>] = [:],
        progress: @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async throws -> SceneLayoutResult {
        guard !catalog.sets.isEmpty, !catalog.poses.isEmpty else { throw SceneLayoutError.unavailableCatalog }
        let frames = document.frames.filter { ids.contains($0.id) && ($0.scene3D == nil || $0.scene3DOrigin == .automatic || $0.id == replaceEdited) }
        let period = document.production.period ?? .modern
        let scenes = Dictionary(document.scenes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entities = Dictionary(document.entities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let selected = Set(frames.map(\.id))
        let protected = document.frames.filter {
            $0.scene3D != nil && $0.scene3DOrigin != .automatic && $0.id != replaceEdited
        }
        let protectedCast = protected.reduce(into: Set<UUID>()) {
            $0.formUnion(Scene3DHelper.castIDs(in: $1.scene3D))
        }
        var sets: [UUID: CatalogSetInfo] = [:]
        let pinnedTarget = document.frames.first { frame in
            guard frame.id == replaceEdited, let scene = frame.scene3D else { return false }
            return scene["camera"]?["pinned"] == .bool(true) ||
                ["cast", "props"].contains { key in
                    scene[key]?.arrayValue?.contains { $0["pinned"] == .bool(true) } == true
                }
        }
        for frame in [pinnedTarget].compactMap({ $0 }) + protected {
            let sceneID = frame.sceneID ?? frame.id
            if sets[sceneID] == nil,
               let setID = frame.scene3D?["set"]?["id"]?.stringValue {
                sets[sceneID] = catalog.set(for: setID)
            }
        }
        var previous: [UUID: JSONValue] = [:]
        var firstFrames: [UUID: StoryboardFrame] = [:]
        for frame in document.frames {
            let group = frame.sceneID ?? frame.id
            if firstFrames[group] == nil { firstFrames[group] = frame }
        }
        func remember(_ scene: JSONValue, in group: UUID) {
            let current = scene["cast"]?.arrayValue ?? []
            let currentIDs = Set(current.compactMap { $0["id"]?.stringValue?.lowercased() })
            let absent = (previous[group]?["cast"]?.arrayValue ?? []).filter {
                guard let id = $0["id"]?.stringValue else { return false }
                return !currentIDs.contains(id.lowercased())
            }
            var continuity = scene.objectValue ?? [:]
            continuity["cast"] = .array(current + absent)
            previous[group] = .object(continuity)
        }
        var result = SceneLayoutResult()
        for frame in document.frames {
            try Task.checkCancellation()
            let group = frame.sceneID ?? frame.id
            guard selected.contains(frame.id) else {
                if let existing = frame.scene3D,
                   let setID = existing["set"]?["id"]?.stringValue, let set = catalog.set(for: setID) {
                    if sets[group] == nil { sets[group] = set }
                    if sets[group]?.id == setID { remember(existing, in: group) }
                }
                continue
            }

            await progress(result.shots.count + 1, frames.count)
            let start = ContinuousClock.now
            let storyScene = frame.sceneID.flatMap { scenes[$0] }
            let location = storyScene?.locationID.flatMap { entities[$0] }
            let heading = storyScene?.title ?? ""
            let action = ShotEnrichmentPolicy.actionText(for: frame, entities: document.entities)
            let locationName = location?.name ?? ""
            let candidates = SceneLayoutRules.setCandidates(heading: heading, location: locationName, catalog: catalog)
            let set: CatalogSetInfo
            if let prior = sets[group] { set = prior }
            else if let exact = candidates.exact { set = exact }
            else {
                let firstAction = ShotEnrichmentPolicy.actionText(for: firstFrames[group] ?? frame, entities: document.entities)
                let task = """
                Choose a physical stand-in for the screenplay location.  Match the space's main use before matching a single prop or fixture.  Reserve specialized sets for the activities they are built around.  A domestic kitchen is for preparing meals.  For an unavailable indoor workplace or gathering area, consider a spacious room with a clear floor and usable furniture.  For outdoor settings, use the production period to avoid conspicuously anachronistic roads, vehicles, or fixtures.
                Period: \(period.rawValue)
                Heading: \(heading)
                Location: \(locationName)
                Description: \(location?.description ?? "")
                First shot: \(String(firstAction.prefix(900)))
                """
                // Put catalog matches first and leave the final choice to the model.
                let natural = candidates.options.filter { set in
                    set.interior == false && (set.tags ?? []).contains(where: { ["wilderness", "woods", "meadow"].contains($0) })
                }
                let options = period == .fantasy && candidates.options.allSatisfy { $0.interior == false } && !natural.isEmpty
                    ? natural : candidates.options
                let ranked = SceneLayoutRules.rank(options.map { ($0.id, $0.tags ?? []) },
                                                   action: locationName + " " + (location?.description ?? heading),
                                                   limit: candidates.options.count)
                let bySize = options.sorted { left, right in
                    let leftArea = (left.size?.first ?? 0) * (left.size?.last ?? 0)
                    let rightArea = (right.size?.first ?? 0) * (right.size?.last ?? 0)
                    return leftArea == rightArea ? left.id < right.id : leftArea > rightArea
                }
                var slot = LayoutSlot("set", ranked + bySize.map(\.id))
                slot.labels = Dictionary(uniqueKeysWithValues: candidates.options.map { set in
                    let marks = (set.spots ?? []).prefix(7).map {
                        Scene3DHelper.humanLabel($0.id.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression))
                    }
                    return (set.id, "\(set.name) (\(marks.joined(separator: ", ")))")
                })
                let selected = try await choices(context: task, slots: [slot], scratchpad: false)[0]
                guard let chosen = candidates.options.first(where: { $0.id == selected }) else {
                    throw SceneLayoutError.invalidChoices
                }
                set = chosen
            }
            sets[group] = set
            let requestedLocation = locationName.isEmpty ? heading : locationName
            let setSubstitution: JSONValue? = candidates.exact == nil && !requestedLocation.isEmpty
                ? .object(["requested": .string(requestedLocation), "used": .string(set.id),
                           "reason": .string("Location unavailable in the catalog")])
                : nil

            let linked = Set(EntityTokens.mentioned(frame.description, entities: document.entities).map(\.id))
            let named = Set(ShotEnrichmentPolicy.charactersInText(action, entities: document.entities).map(\.normalizedName))
            let explicitCast = castByFrame[frame.id]
            let characters = document.entities.filter { entity in
                entity.kind == .character && (explicitCast?.contains(entity.id)
                    ?? (linked.contains(entity.id) || named.contains(entity.name.normalizedName)))
            }
            for character in characters where result.looks[character.id] == nil {
                let canRefresh = document.automaticCharacterLookIDs.contains(character.id) && !protectedCast.contains(character.id)
                if canRefresh || document.characterLooks[character.id] == nil {
                    result.looks[character.id] = SceneLayoutRules.look(for: character, period: period)
                }
            }
            let shot = try await layoutShot(
                frame: frame, set: set, characters: characters, action: action, period: period,
                previous: previous[group], setSubstitution: setSubstitution, looks: document.characterLooks.merging(result.looks) { _, generated in generated }
            )
            try Task.checkCancellation()
            let time = start.duration(to: .now).components
            let seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
            result.shots[frame.id] = .init(scene: shot.0, size: shot.1, seconds: seconds)
            remember(shot.0, in: group)
        }
        return result
    }

    func choices(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String] {
        let group = LayoutQuestionGroup(context: context, slots: slots)
        let active = group.activeSlots
        let values = active.isEmpty ? [] : try await model.choose(context: context, slots: active, scratchpad: scratchpad)
        return try group.resolving(values)
    }

    private func layoutShot(
        frame: StoryboardFrame, set: CatalogSetInfo, characters: [StoryEntity],
        action: String, period: ProductionPeriod, previous: JSONValue?, setSubstitution: JSONValue?, looks: [UUID: JSONValue]
    ) async throws -> (JSONValue, CameraShot) {
        let spots = set.spots ?? []
        let spotIDs = spots.map(\.id)
        let windows = spots.filter { $0.kind == "window" }.map(\.id)
        let charactersByCode = Dictionary(uniqueKeysWithValues: characters.enumerated().map { ("person_\($0 + 1)", $1) })
        let codes = characters.indices.map { "person_\($0 + 1)" }
        let priorCast = Dictionary((previous?["cast"]?.arrayValue ?? []).compactMap { value in
            value["id"]?.stringValue.map { ($0.lowercased(), value) }
        }, uniquingKeysWith: { first, _ in first })
        let validPoses = catalog.poses.filter { SceneLayoutRules.periodAllows(tags: $0.layoutTags, period: period) }
        let validProps = catalog.props.filter { SceneLayoutRules.periodAllows(tags: $0.layoutTags, period: period) }
        guard !validPoses.isEmpty else { throw SceneLayoutError.unavailableCatalog }
        let names = characters.map(\.name)
        let actorActions = SceneLayoutRules.actorActions(names, in: action)
        let decisions = try await characterChoices(action: action, characters: characters, codes: codes, set: set,
                                                   poses: validPoses, props: validProps, priorCast: priorCast, actorActions: actorActions)
        let staticCandidates = SceneLayoutRules.rank(
            validProps.filter { prop in
                let name = prop.id.dropFirst(5).split(separator: "_").first.map(String.init) ?? ""
                return !spots.contains { $0.id.hasPrefix(name + "_") && ["seat", "bed", "table", "counter", "ladder"].contains($0.kind ?? "") }
            }.map { ($0.id, $0.layoutTags) }, action: action, limit: 4, threshold: 13
        )
        let namePatterns = names.map { SceneLayoutRules.namePattern($0, among: names) }
        let lowerAction = action.lowercased()
        let lookOutPattern = #"\b(?:look\w* out|peer\w* out|watch\w*|lean\w* at|clasps?[^.]{0,90}rope)[^.]{0,130}\b(?:window|yard)\b"#
        let actorOutsidePattern = #"\b(?:stand\w*|press\w*|wait\w*|lean\w*)[^.]{0,40} outside (?:of )?(?:the |a )?window\b"#
        let outsideView = SceneLayoutRules.matches(#"\b(?:from|viewed from) outside\b"#, lowerAction)
            && SceneLayoutRules.matches(#"\bwindow\b"#, lowerAction)
        let lookingOut = actorActions.indices.map { index in
            decisions.characters[index].facing.hasPrefix("window:")
                && SceneLayoutRules.matches(lookOutPattern, actorActions[index].lowercased())
        }
        let locomotion = decisions.characters.indices.filter {
            actorActions[$0].isEmpty && decisions.characters[$0].pose.group == "locomotion"
        }
        let motionActions = actorActions.enumerated().map { index, local in
            local.isEmpty && locomotion == [index] ? lowerAction : local.lowercased()
        }
        let watchedDepartures = names.indices.map { index in
            names.indices.contains { observer in
                observer != index && SceneLayoutRules.matches(
                    SceneLayoutBlocking.watchesDeparture + namePatterns[index] + #"\s+(?:go|leave|walk\w* (?:out|away)|run\w* (?:off|away))\b"#,
                    actorActions[observer].lowercased())
            }
        }
        let movements = decisions.characters.indices.map { index -> LayoutMovement in
            let selected = decisions.characters[index].movement
            if watchedDepartures[index] { return .leaving }
            return selected
        }
        let isMoving = movements.indices.map { index in
            movements[index] != .staying || (
                decisions.characters[index].pose.group == "locomotion" &&
                SceneLayoutRules.matches(SceneLayoutBlocking.movement, motionActions[index]))
        }
        let isLeading = actorActions.map { SceneLayoutRules.matches(SceneLayoutBlocking.leads, $0.lowercased()) }
        let isFollowing = actorActions.indices.map {
            movements[$0] == .following || (isMoving[$0] && !movements[$0].departs &&
                SceneLayoutRules.matches(SceneLayoutBlocking.follows, actorActions[$0].lowercased()))
        }
        let driverWindow = windows.first { $0.hasPrefix("driver_") }
        let windowViewers = actorActions.map {
            SceneLayoutRules.matches(#"\b(?:look\w*|gaz\w*|peer\w*) (?:out|through) (?:the )?driver(?:['’]s)? window\b"#,
                                     $0.lowercased())
        }
        let outsideViewers = Set(windowViewers.indices.compactMap { index in
            outsideView && driverWindow != nil && windowViewers[index] ? decisions.characters[index].facing : nil
        })
        var locked = Set<String>()
        var slots: [LayoutSlot] = []
        var castContext: [String] = []
        for (index, character) in characters.enumerated() {
            let code = codes[index]
            let localAction = actorActions[index]
            let lowerAction = localAction.lowercased()
            let prior = priorCast[character.id.uuidString.lowercased()]
            let priorAt = prior?["at"]
            let canKeep = priorAt?["spot"]?.stringValue.map(spotIDs.contains) ?? (priorAt?["position"]?.arrayValue?.count == 3)
            let previousSpot = spots.first { $0.id == priorAt?["spot"]?.stringValue }
            let wasSeated = validPoses.first { $0.id == prior?["pose"]?.stringValue }?.layoutPosture == .sitting
            let actorOutside = outsideViewers.contains(code) || SceneLayoutRules.matches(actorOutsidePattern, lowerAction)
            let decision = decisions.characters[index]
            let window = decision.facing.hasPrefix("window:") ? String(decision.facing.dropFirst("window:".count)) : nil
            let windowMark = spots.first { $0.id == (window ?? windows.first) && $0.sides?.contains("inside") == true }?.id
            let seated = decision.posture == .sitting && decision.pose.id != "pose.sit_floor"
            let bed = spots.first { $0.kind == "bed" }
            let onBed = (decision.posture == .lying && !SceneLayoutRules.matches(#"\b(?:floor|ground)\b"#, lowerAction)) ||
                (seated && (decision.pose.id == "pose.sit_bed_edge" || SceneLayoutRules.matches(SceneLayoutBlocking.sitsUp, lowerAction)))
            let specificSpot = (onBed ? bed?.id : nil)
                ?? (seated ? SceneLayoutRules.specificSpot(localAction: localAction, in: spots) : nil)
                ?? (actorOutside || lookingOut[index] || (outsideView && names.count == 1) ? windowMark : nil)
            let explicitSeat = seated && SceneLayoutRules.matches(
                #"\b(?:bench|chair|stool|booth|couch|sofa|bed|mattress|rock|boulder|table|steps|stairs)\b"#, lowerAction)
            let canStay = canKeep && (!isMoving[index] || (seated && wasSeated)) &&
                (specificSpot == nil || specificSpot == previousSpot?.id) &&
                (!explicitSeat || wasSeated || ["seat", "bed"].contains(previousSpot?.kind ?? ""))
            let key = character.id.uuidString.lowercased()
            if canStay { locked.insert(key) }
            let availableSeats = SceneLayoutBlocking.seatSpots(in: spots, for: lowerAction)
            let actionMarks = spots.filter {
                $0.kind != "seat" && $0.kind != "bed" && (set.interior != true || $0.kind != "yard")
                    && ($0.kind != "counter" || decision.pose.id == "pose.lean_counter")
            }
            let spotOptions: [String]
            if canStay { spotOptions = ["keep"] }
            else if let specificSpot { spotOptions = [specificSpot] }
            else if seated && !availableSeats.isEmpty {
                let primarySeats = Array(availableSeats.prefix(min(2, availableSeats.count))).map(\.id)
                spotOptions = primarySeats
            } else { spotOptions = actionMarks.isEmpty ? (spotIDs.isEmpty ? ["center"] : spotIDs) : actionMarks.map(\.id) }

            let otherIndices = names.indices.filter { $0 != index }
            let facesPeer = otherIndices.contains { codes[$0] == decision.facing }
            let destination = isMoving[index] ? SceneLayoutBlocking.destination(in: motionActions[index], spots: spots) : nil
            let motionOptions = facesPeer && !isFollowing[index] && !isLeading[index] && !movements[index].departs
                ? ["none"] : destination.map { [$0] } ?? (isMoving[index] ? ["none"] + spotIDs : ["none"])
            let followingTargets = otherIndices.filter { isLeading[$0] }
            let leadingTargets = otherIndices.filter { isFollowing[$0] }
            let namedPeer = otherIndices.first { SceneLayoutRules.matches(namePatterns[$0], lowerAction) }
            func targets(_ preferred: [Int], prefix: String) -> [String] {
                let candidates = preferred.isEmpty ? namedPeer.map { [$0] } ?? otherIndices : preferred
                return candidates.map { prefix + ":" + codes[$0] }
            }
            let relation: [String]
            if movements[index].departs {
                let observers = otherIndices.filter { observer in
                    SceneLayoutRules.matches(SceneLayoutBlocking.watchesDeparture + namePatterns[index], actorActions[observer].lowercased())
                }
                let departureTargets = targets(observers, prefix: "leaving_from")
                relation = departureTargets.isEmpty ? ["leaving_from:set"] : departureTargets
            }
            else if isFollowing[index] { relation = targets(followingTargets, prefix: "follows") }
            else if isLeading[index] { relation = targets(leadingTargets, prefix: "leads") }
            else { relation = ["none"] }
            let label = "\(code) (\(character.name))"
            castContext.append("\(label): \(String(character.description.prefix(90)))" +
                (canKeep ? "; previous spot: " + (priorAt?["spot"]?.stringValue ?? "on set") : "") +
                (localAction == action ? "" : "; relevant action: " + String(localAction.prefix(170))))
            slots += [
                LayoutSlot("\(label) spot (keep when unchanged)", spotOptions),
                LayoutSlot("\(label) moving toward", motionOptions),
                LayoutSlot("\(label) movement relation", relation.isEmpty ? ["none"] : relation),
            ]
        }
        for propID in staticCandidates {
            slots.append(LayoutSlot("place \(propID) on set (omit if held, absent, or incidental)", ["omit", "center"] + spotIDs))
        }

        let lowered = action.lowercased()
        let cameraOutside = SceneLayoutRules.matches(#"\b(?:(?:from|viewed from) outside|outside (?:the house|the car).{0,100}looking inside)\b"#, lowered)
        let cue = SceneLayoutRules.cameraCue(in: lowered, names: names)
        let namedShoulder = cue?.size == .shoulder ? cue?.anchor : nil
        let namedEyes = cue?.size == .pov ? cue?.anchor : nil
        let statedSize: CameraShot? = cue?.explicit == true ? cue?.size : nil
        let sizes = (frame.layoutShotSize ?? statedSize).map { [$0] } ?? (characters.isEmpty
            ? [.wide, .close, .medium, .extremeWide]
            : characters.count > 1 ? [.medium, .wide, .extremeWide]
                : lookingOut.first == true && !windows.isEmpty && !outsideView
                    ? [.medium, .wide]
                    : [.medium, .wide, .mediumClose, .close, .extremeClose, .extremeWide])
        let sideOptions: [String]
        if outsideView && !codes.isEmpty && sizes != [.pov] { sideOptions = ["front"] }
        else if sizes == [.shoulder], !codes.isEmpty {
            sideOptions = namedShoulder.map { ["over_shoulder:" + codes[$0]] } ?? codes.map { "over_shoulder:" + $0 }
        } else if sizes == [.pov], !codes.isEmpty {
            sideOptions = namedEyes.map { ["pov:" + codes[$0]] } ?? codes.map { "pov:" + $0 }
        } else if characters.count == 1 && lookingOut.first == true && !windows.isEmpty {
            sideOptions = ["through_window"]
        } else {
            let observer = cue.flatMap { $0.explicit ? nil : "over_shoulder:" + codes[$0.anchor] }
            sideOptions = ["front", "behind"] + (windows.isEmpty ? [] : ["through_window"])
                + (frame.layoutShotSize == nil ? observer.map { [$0] } ?? [] : [])
        }
        slots += [
            LayoutSlot("camera shot size", sizes.map { Scene3DHelper.sceneShotString(for: $0) }),
            LayoutSlot("camera subject", codes + codes.map { $0 + ".hands" } + spotIDs.map { "spot:" + $0 } + ["set"]),
            LayoutSlot("camera side", sideOptions),
        ]
        let spotContext = spots.map { "\($0.id) (\($0.kind ?? "mark"))" }.joined(separator: ", ")
        let context = """
        Block the visible action.  Keep unchanged positions.  Frame action medium or wide and details close.  Use an interior view for indoor action.
        Period: \(period.rawValue)
        Set: \(set.name)
        Spots: \(spotContext)
        Cast:
        \(castContext.joined(separator: "\n"))
        Action: \(String(action.prefix(1100)))
        """
        let selected = try await choices(context: context, slots: slots, scratchpad: scratchpad)
        var cast: [JSONValue] = []
        var props: [JSONValue] = []
        var held = Set<String>()
        var substitutions = [setSubstitution].compactMap { $0 }
        let all = selected
        func id(for code: String) -> String? { charactersByCode[code]?.id.uuidString.lowercased() }
        func at(_ spot: CatalogSpotInfo) -> JSONValue {
            var value: [String: JSONValue] = ["spot": .string(spot.id)]
            let side = set.interior == true ? "inside" : "outside"
            if spot.sides?.contains(side) == true { value["side"] = .string(side) }
            return .object(value)
        }

        // Reserve positions for returning characters before placing new arrivals.
        let currentIDs = Set(characters.map { $0.id.uuidString.lowercased() })
        let returning = priorCast.filter { !currentIDs.contains($0.key) || locked.contains($0.key) }
        var occupied = Set(returning.values.compactMap { $0["at"]?["spot"]?.stringValue })
        for (index, character) in characters.enumerated() {
            let key = character.id.uuidString.lowercased()
            let values = Array(all[(index * 3)..<(index * 3 + 3)])
            let decision = decisions.characters[index]
            let selectedSpot = spots.first { $0.id == values[0] }
            let needsSeat = decision.posture == .sitting && decision.pose.id != "pose.sit_floor"
            let preferred = needsSeat ? SceneLayoutBlocking.seatSpots(in: spots, for: actorActions[index].lowercased())
                : spots.filter { $0.kind != "seat" && $0.kind != "bed" }
            let fallback = preferred.first { !occupied.contains($0.id) }
            let chosenSpot = selectedSpot.flatMap { occupied.contains($0.id) ? fallback : $0 } ?? fallback
            let placement: JSONValue
            if values[0] == "keep", let priorAt = priorCast[key]?["at"] { placement = priorAt }
            else if let spot = chosenSpot {
                occupied.insert(spot.id)
                if spot.kind == "window", spot.sides?.contains("outside") == true,
                   (outsideViewers.contains(codes[index]) || SceneLayoutRules.matches(actorOutsidePattern, actorActions[index].lowercased())) {
                    placement = .object(["spot": .string(spot.id), "side": .string("outside")])
                } else if spot.kind == "window", spot.sides?.contains("inside") == true, outsideView {
                    placement = .object(["spot": .string(spot.id), "side": .string("inside")])
                } else {
                    placement = at(spot)
                }
            } else {
                placement = .object(["position": .array([.double(Double(index) * 0.75), .int(0), .int(0)])])
            }

            let movement = values[1] == "none" ? nil : values[1]
            let relation = values[2].split(separator: ":", maxSplits: 1)
            let peer = relation.count == 2 ? id(for: String(relation[1])) : nil
            let departure = relation.first == "leaving_from"
            var face = id(for: decision.facing) ?? decision.facing
            if windowViewers[index], let driverWindow { face = "window:" + driverWindow }
            var through = false
            var openingYaw: JSONValue?
            if face.hasPrefix("window:") {
                let window = String(face.dropFirst("window:".count))
                face = "spot:" + window
                through = placement["spot"]?.stringValue == window
                if through, placement["side"] == .string("outside"),
                   let opening = spots.first(where: { $0.id == window }), let yaw = opening.inside?.yaw {
                    openingYaw = .double(yaw + 180)
                } else if through, let outside = spots.first(where: { $0.kind == "yard" && $0.id.hasSuffix("_center") }) {
                    face = "spot:" + outside.id
                }
            } else if face == "camera", let movement, movement != placement["spot"]?.stringValue {
                face = "spot:" + movement
            }
            // A mark can be inside a doorway while the opening itself is farther ahead.
            let openingTarget = face.hasPrefix("opening:") ? String(face.dropFirst("opening:".count))
                : placement["spot"]?.stringValue.flatMap { face == "spot:" + $0 && !through ? $0 : nil }
            if let openingTarget, let origin = SceneLayoutBlocking.position(placement, in: spots),
               let point = set.openings?.first(where: { $0.id == openingTarget })?.position, point.count == 3,
               let direction = SceneLayoutBlocking.direction(from: origin, to: SIMD3(point[0], point[1], point[2])) {
                openingYaw = SceneLayoutBlocking.facing(direction)["yaw"]
            }
            var facing: [String: JSONValue] = ["toward": .string(face)]
            if let openingYaw { facing = ["yaw": openingYaw] }
            if through { facing["through"] = .bool(true) }
            let walking = validPoses.first { $0.id == "pose.walk_casual" }
            let travelPose = movements[index] == .fleeing ? validPoses.first { $0.id == "pose.run_sprint" } ?? walking : walking
            let pose: CatalogPoseInfo
            if (peer != nil || departure) && !locked.contains(key) && decision.pose.group != "locomotion" {
                pose = travelPose ?? decision.pose
            } else if decision.posture == .sitting, values[0] == "keep",
                      let spot = spots.first(where: { $0.id == placement["spot"]?.stringValue }),
                      !["seat", "bed"].contains(spot.kind ?? ""), let floor = validPoses.first(where: { $0.id == "pose.sit_floor" }) {
                pose = floor
            } else {
                pose = decision.pose
            }
            var member: [String: JSONValue] = [
                "id": .string(key), "at": placement, "pose": .string(pose.id), "facing": .object(facing),
                "layout_lock": .bool(true),
            ]
            if let look = looks[character.id] { member["look"] = look }
            if let movement { member["moving_toward"] = .string(movement) }
            if departure, !locked.contains(key) { member["leaving_from"] = .string(peer ?? "set") }
            else if let peer, !departure { member[String(relation[0])] = .string(peer) }
            if let prop = decision.prop {
                member["hold"] = .object([prop.holdable == "two_hands" ? "both" : "right": .string(prop.id)])
                held.insert(prop.id)
                if let missing = decisions.mentions.first(where: { $0.id == prop.id })?.missing {
                    substitutions.append(.object([
                        "requested": .string(missing), "used": .string(prop.id),
                        "reason": .string("Named prop unavailable in the catalog"), "cast": .string(key),
                    ]))
                }
            }
            cast.append(.object(member))
        }

        let staticStart = characters.count * 3
        for (index, propID) in staticCandidates.enumerated() where !held.contains(propID) {
            let spot = all[staticStart + index]
            guard spot != "omit" else { continue }
            let placement = spots.first { $0.id == spot }.map(at)
                ?? .object(["position": .array([.double(Double(index) * 0.35), .int(0), .int(0)])])
            props.append(.object(["id": .string(propID), "at": placement]))
        }

        SceneLayoutBlocking.resolve(in: &cast, set: set, locked: locked)
        let side = all[all.count - 1]
        let requestedSize: CameraShot = side.hasPrefix("over_shoulder:") ? .shoulder : Scene3DHelper.cameraShot(from: all[all.count - 3])
        var subject = all[all.count - 2]
        if cast.isEmpty, frame.layoutShotSize == nil, requestedSize != .pov,
           let mark = props.first?["at"]?["spot"]?.stringValue {
            subject = "spot:" + mark
        } else if cast.isEmpty, subject == "set",
                  let mark = SceneLayoutBlocking.focusSpot(in: lowered, spots: spots) {
            subject = "spot:" + mark
        }
        if side == "through_window", let window = cast.first(where: { $0["facing"]?["through"] == .bool(true) })?["at"]?["spot"]?.stringValue {
            subject = "spot:" + window
        }
        let chosenAnchor = side.split(separator: ":", maxSplits: 1).last.flatMap { codes.firstIndex(of: String($0)) }
        if requestedSize == .pov, let anchor = chosenAnchor {
            let gaze = cast[anchor]["facing"]?["toward"]?.stringValue ?? ""
            let aim = lowered.range(of: #"\b(?:look\w*|views?|seeing)\b"#, options: .regularExpression)
                .map { String(lowered[$0.upperBound...].prefix { !".!?;".contains($0) }) }
            let outside = spots.first { $0.kind == "yard" && $0.id.hasSuffix("_center") }
            let targetSpot = aim.flatMap { text in
                text.contains("window") && SceneLayoutRules.matches(#"\b(?:out|outside|yard)\b"#, text)
                    ? outside?.id : SceneLayoutBlocking.focusSpot(in: text, spots: spots)
            }
            if let targetSpot { subject = "spot:" + targetSpot }
            else if let target = cue?.target { subject = codes[target] }
            else if gaze.hasPrefix("spot:") { subject = gaze }
            else if let target = codes.first(where: { $0 != codes[anchor] && id(for: $0) == gaze }) { subject = target }
            else if codes.count == 2 && (subject == "set" || subject == codes[anchor] || subject == codes[anchor] + ".hands"),
                    let peer = codes.first(where: { $0 != codes[anchor] }) { subject = peer }
            if var actor = cast[anchor].objectValue {
                if !locked.contains(actor["id"]?.stringValue ?? "") {
                    if lowered.contains("driver"), let seat = spots.first(where: { $0.id == "driver_seat" }) {
                        actor["at"] = at(seat)
                    } else if aim?.contains("window") == true, set.interior == true,
                              let window = spots.first(where: { $0.kind == "window" }) {
                        var inset = at(window).objectValue ?? [:]
                        inset["offset"] = .array([.int(0), .int(0), .double(0.45)])
                        actor["at"] = .object(inset)
                    } else if (lowered.contains("ladder") || lowered.contains("treehouse")),
                              let ladder = spots.first(where: { $0.id.contains("ladder") }) {
                        actor["at"] = at(ladder)
                    }
                }
                if subject == actor["at"]?["spot"]?.stringValue.map({ "spot:" + $0 }) {
                    if let mark = spots.first(where: { $0.id == actor["at"]?["spot"]?.stringValue }) {
                        let yaw = mark.yaw ?? 0
                        actor["facing"] = .object(["yaw": .double(yaw)])
                    }
                    subject = codes[anchor]
                } else if subject.hasPrefix("spot:") {
                    actor["facing"] = .object(["toward": .string(subject)])
                } else if let target = id(for: subject), target != actor["id"]?.stringValue {
                    actor["facing"] = .object(["toward": .string(target)])
                }
                cast[anchor] = .object(actor)
            }
        } else if requestedSize == .pov && cast.isEmpty {
            let focusText = lowered.range(of: #"\b(?:along|at|toward) the\b"#, options: .regularExpression)
                .map { String(lowered[$0.upperBound...]) } ?? lowered
            if let focus = SceneLayoutBlocking.focusSpot(in: focusText, spots: spots)
                ?? SceneLayoutRules.rank(spots.map { ($0.id, [$0.kind ?? ""]) }, action: action, limit: 1).first {
                subject = "spot:" + focus
            }
        }
        if requestedSize == .shoulder, let anchor = chosenAnchor {
            let gaze = cast[anchor]["facing"]?["toward"]?.stringValue
            let other = cue?.target.flatMap { $0 == anchor ? nil : $0 }
                ?? codes.firstIndex(where: { $0 != codes[anchor] && id(for: $0) == gaze })
                ?? codes.firstIndex(where: { $0 == subject && $0 != codes[anchor] })
                ?? characters.indices.first { $0 != anchor }
            if let other {
                subject = codes[other]
                for (actor, target) in [(anchor, other), (other, anchor)] {
                    guard var member = cast[actor].objectValue, let targetID = id(for: codes[target]) else { continue }
                    if member["moving_toward"] == nil && member["follows"] == nil && member["leaving_from"] == nil && member["flees_from"] == nil {
                        member["facing"] = .object(["toward": .string(targetID)])
                        cast[actor] = .object(member)
                    }
                }
            }
        }
        var camera = camera(size: requestedSize, subject: subject, side: side, cast: cast, id: id)
        if !outsideView, frame.layoutShotSize == nil, requestedSize == .wide || requestedSize == .medium,
           let index = codes.firstIndex(of: subject), let anchor = id(for: subject),
           let position = SceneLayoutBlocking.position(cast[index]["at"], in: spots),
           decisions.characters[index].facing.hasPrefix("opening:"),
           let opening = set.openings?.first(where: {
               $0.kind == "window" && "opening:" + $0.id == decisions.characters[index].facing
           }), let point = opening.position, point.count == 3 {
            // Keep the actor and the end of the eyeline within the same frame.
            let center = (position + SIMD3(point[0], point[1], point[2])) / 2
            camera["from"] = .object(["behind": .string(anchor), "distance": .double(2.6), "height": .string("eye")])
            camera["look_at"] = .array([.double(center.x), .double(center.y + 1.15), .double(center.z)])
        }
        camera["frame_action"] = .bool(true)
        camera["geometry_clearance"] = .bool(true)
        if outsideView, let window = windows.first {
            camera["outside_opening"] = .string(window)
        } else if set.id == "set.car_interior" {
            if cameraOutside { camera["outside_opening"] = .string("driver_window") }
            else { camera["inside_vehicle"] = .bool(true) }
        }
        if let anchor = chosenAnchor, requestedSize == .pov,
           let mark = cast[anchor]["at"]?["spot"]?.stringValue, windows.contains(mark), subject != "spot:" + mark {
            camera["through_opening"] = .string(mark)
        }
        let cameraFocus = camera.removeValue(forKey: "focus")
        var root: [String: JSONValue] = [
            "format": .string("scenesketch.scene/1"), "set": .object(["id": .string(set.id)]),
            "cast": .array(cast), "props": .array(props), "camera": .object(camera),
        ]
        root["focus"] = cameraFocus
        if !substitutions.isEmpty { root["substitutions"] = .array(substitutions) }
        preservePins(from: frame.scene3D, in: &root, set: set)
        let scene = JSONValue.object(root)
        guard validate(scene, set: set) else { throw SceneLayoutError.invalidScene }
        return (scene, requestedSize)
    }

    private func camera(
        size: CameraShot, subject: String, side: String, cast: [JSONValue], id: (String) -> String?
    ) -> [String: JSONValue] {
        let isHands = subject.hasSuffix(".hands")
        let subjectCode = String(subject.split(separator: ".").first ?? "")
        let subjectID = id(subjectCode) ?? cast.first?["id"]?.stringValue
        let focus: String? = subject.hasPrefix("spot:") ? subject : subjectID.map { $0 + (isHands ? ".hands" : ".head") }
        let focalLengths: [CameraShot: Int64] = [.extremeWide: 24, .wide: 28, .medium: 35, .mediumClose: 50,
                                                .close: 65, .extremeClose: 85, .shoulder: 50, .pov: 28]
        var camera: [String: JSONValue] = [
            "shot": .string(Scene3DHelper.sceneShotString(for: size)), "lens_mm": .int(focalLengths[size] ?? 35),
        ]
        guard let subjectID else {
            if let focus { camera["focus"] = .string(focus) }
            return camera
        }
        let anchorCode = side.split(separator: ":").dropFirst().first.map(String.init)
        let windowID = cast.first { $0["facing"]?["through"] == .bool(true) }?["id"]?.stringValue
        let anchor = anchorCode.flatMap(id) ?? (side == "through_window" ? windowID : nil) ?? subjectID
        let fromSide = side == "front" || (side == "through_window" && windowID == nil) ? "front" : "behind"
        if size == .pov || side.hasPrefix("pov:") {
            camera["side_intent"] = .string("pov")
        } else if side.hasPrefix("over_shoulder:") {
            camera["side_intent"] = .string("over_shoulder")
            if anchor == subjectID, let other = cast.first(where: { $0["id"]?.stringValue != anchor })?["id"]?.stringValue {
                camera["look_at"] = .string(other + ".head")
            }
        }
        if camera["look_at"] == nil, let focus { camera["look_at"] = .string(focus) }
        camera["from"] = .object([fromSide: .string(anchor), "distance": .double(size == .shoulder ? 1.8 : 2.6), "height": .string("eye")])
        return camera
    }

    private func preservePins(from previous: JSONValue?, in scene: inout [String: JSONValue], set: CatalogSetInfo) {
        guard previous?["set"]?["id"]?.stringValue == set.id, let previous else { return }
        for list in ["cast", "props"] {
            let pinned = previous[list]?.arrayValue?.filter { $0["pinned"] == .bool(true) } ?? []
            let pinnedIDs = Set(pinned.compactMap { $0["id"]?.stringValue?.lowercased() })
            scene[list] = .array((scene[list]?.arrayValue ?? []).filter {
                !pinnedIDs.contains($0["id"]?.stringValue?.lowercased() ?? "")
            } + pinned)
        }
        if previous["camera"]?["pinned"] == .bool(true) { scene["camera"] = previous["camera"] }
    }

    private func validate(_ scene: JSONValue, set: CatalogSetInfo) -> Bool {
        guard scene["format"] == .string("scenesketch.scene/1"),
              scene["set"]?["id"] == .string(set.id),
              let cast = scene["cast"]?.arrayValue, let props = scene["props"]?.arrayValue,
              scene["camera"]?.objectValue != nil else { return false }
        let ids = cast.compactMap { $0["id"]?.stringValue?.lowercased() }
        let spots = Set((set.spots ?? []).map(\.id))
        func validPlacement(_ value: JSONValue) -> Bool {
            if let spot = value["at"]?["spot"]?.stringValue { return spots.contains(spot) }
            return value["at"]?["position"]?.arrayValue?.count == 3
        }
        guard ids.count == cast.count, Set(ids).count == ids.count else { return false }
        for member in cast where member["pinned"] != .bool(true) {
            guard validPlacement(member),
                  catalog.poses.contains(where: { $0.id == member["pose"]?.stringValue }),
                  (member["hold"]?.objectValue?.values ?? [:].values).allSatisfy({
                      $0.stringValue.flatMap { catalog.prop(for: $0)?.isHoldable } == true
                  }) else { return false }
        }
        return props.allSatisfy { prop in
            prop["pinned"] == .bool(true) || (validPlacement(prop) && prop["id"]?.stringValue.flatMap { catalog.prop(for: $0) } != nil)
        }
    }
}
