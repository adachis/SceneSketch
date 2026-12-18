import Foundation

struct LayoutSlot: Sendable {
    let name: String
    let options: [String]

    init(_ name: String, _ options: [String]) {
        self.name = name
        var seen = Set<String>()
        self.options = Array(options.filter { seen.insert($0).inserted }.prefix(26))
    }
}

protocol SceneLayoutChoosing: Sendable {
    func choose(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String]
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
                Select the available set closest to the screenplay location.  Use the location's main function, physical features, and surroundings.
                Heading: \(heading)
                Location: \(locationName)
                Description: \(location?.description ?? "")
                First shot: \(String(firstAction.prefix(900)))
                """
                let options = candidates.options.map { "\($0.name) (\(($0.tags ?? []).prefix(8).joined(separator: ", ")))" }
                let selected = try await choices(context: task, slots: [LayoutSlot("set", options)], scratchpad: false)[0]
                guard let index = options.firstIndex(of: selected) else { throw SceneLayoutError.invalidChoices }
                set = candidates.options[index]
            }
            sets[group] = set
            let requestedLocation = locationName.isEmpty ? heading : locationName
            let setSubstitution: JSONValue? = candidates.exact?.id != set.id && !requestedLocation.isEmpty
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

    private func choices(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String] {
        let active = slots.filter { $0.options.count > 1 }
        let values = active.isEmpty ? [] : try await model.choose(context: context, slots: active, scratchpad: scratchpad)
        guard values.count == active.count,
              zip(values, active).allSatisfy({ $1.options.contains($0) }) else { throw SceneLayoutError.invalidChoices }
        var selected = values.makeIterator()
        return try slots.map { slot in
            guard let value = slot.options.count == 1 ? slot.options.first : selected.next() else { throw SceneLayoutError.invalidChoices }
            return value
        }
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
        let neutral = validPoses.first { $0.id == "pose.stand_neutral" }?.id ?? validPoses.first?.id
        guard let neutral else { throw SceneLayoutError.unavailableCatalog }
        let staticCandidates = SceneLayoutRules.rank(
            validProps.filter { prop in
                let name = prop.id.dropFirst(5).split(separator: "_").first.map(String.init) ?? ""
                return !spots.contains { $0.id.hasPrefix(name + "_") && ["seat", "bed", "table", "counter", "ladder"].contains($0.kind ?? "") }
            }.map { ($0.id, $0.layoutTags) }, action: action, limit: 4, threshold: 13
        )
        let names = characters.map(\.name)
        let namePatterns = names.map { SceneLayoutRules.namePattern($0, among: names) }
        let actorActions = SceneLayoutRules.actorActions(names, in: action)
        let namedProps = actorActions.map { SceneLayoutRules.heldProps(in: $0, catalog: validProps) }
        let lowerAction = action.lowercased()
        let lookOutPattern = #"\b(?:look\w* out|peer\w* out|watch\w*|lean\w* at|clasps?[^.]{0,90}rope)[^.]{0,130}\b(?:window|yard)\b"#
        let actorOutsidePattern = #"\b(?:stand\w*|press\w*|wait\w*|lean\w*)[^.]{0,40} outside (?:of )?(?:the |a )?window\b"#
        let outsideView = SceneLayoutRules.matches(#"\b(?:from|viewed from) outside\b"#, lowerAction)
            && SceneLayoutRules.matches(#"\bwindow\b"#, lowerAction)
        let lookingOut = actorActions.map { SceneLayoutRules.matches(lookOutPattern, $0.lowercased()) }
        let anybodyLooksAtPeer = characters.count == 2 && actorActions.contains {
            SceneLayoutRules.matches(#"\b(?:look\w*|stare\w*) at (?:her|him|them)\b"#, $0.lowercased())
        }
        let acrossTable = SceneLayoutRules.matches(#"\bsits? across (?:the|a) table\b.*\b(?:talk\w* to|faces?|facing|across from)\b"#, lowerAction)
        let isMoving = actorActions.map { SceneLayoutRules.matches(SceneLayoutBlocking.movement, $0.lowercased()) }
        let isLeading = actorActions.map { SceneLayoutRules.matches(SceneLayoutBlocking.leads, $0.lowercased()) }
        let isFollowing = actorActions.map { SceneLayoutRules.matches(SceneLayoutBlocking.follows, $0.lowercased()) }
        let isFleeing = actorActions.map { SceneLayoutRules.matches(SceneLayoutBlocking.flees, $0.lowercased()) }
        var locked = Set<String>()
        var slots: [LayoutSlot] = []
        var castContext: [String] = []
        for (index, character) in characters.enumerated() {
            let code = codes[index]
            let localAction = actorActions[index]
            let lowerAction = localAction.lowercased()
            let prior = priorCast[character.id.uuidString.lowercased()]
            let priorAt = prior?["at"]
            let others = codes.filter { $0 != code }
            let canKeep = priorAt?["spot"]?.stringValue.map(spotIDs.contains) ?? (priorAt?["position"]?.arrayValue?.count == 3)
            let previousSpot = spots.first { $0.id == priorAt?["spot"]?.stringValue }
            let actorOutside = SceneLayoutRules.matches(actorOutsidePattern, lowerAction)
            let facingWindow = SceneLayoutRules.matches(#"\blook\w* (?:out|through) (?:the |of the )?driver(?:['’]s)? window\b"#, lowerAction)
                ? windows.first { $0.hasPrefix("driver_") } : windows.first
            let windowMark = facingWindow.flatMap { id in
                spots.first { $0.id == id && $0.sides?.contains("inside") == true }?.id
            }
            let specificSpot = SceneLayoutRules.specificSpot(localAction: localAction, in: spots)
                ?? (actorOutside || lookingOut[index] || (outsideView && names.count == 1) ? windowMark : nil)
            let atSeat = specificSpot.map { id in spots.contains { $0.id == id && $0.kind == "seat" } } ?? false
            let acrossSeat = acrossTable && SceneLayoutRules.matches(
                #"\b(?:talk\w* to|faces?|facing|across from)(?: the)?\s+"# + namePatterns[index], action.lowercased())
            let priorSeated = catalog.poses.first { $0.id == prior?["pose"]?.stringValue }?.group == "sit"
            let changesPose = SceneLayoutRules.matches(#"\b(?:stands? up|stands? beside|rises?|gets? up|kneel\w*|lies? down|collaps\w*)\b"#, lowerAction)
            let groupSeated = SceneLayoutRules.matches(#"\b(?:sitting|seated) together\b"#, action.lowercased())
                || SceneLayoutRules.matches(#"\bsits? (?:down )?with[^;.!?]{0,130}"# + namePatterns[index], action.lowercased())
            let seated = SceneLayoutRules.isSeated(lowerAction) || atSeat || acrossSeat || groupSeated
                || (priorSeated && !changesPose && !isMoving[index])
            let canStay = canKeep && !isMoving[index] && (specificSpot == nil || specificSpot == previousSpot?.id)
                && (!seated || ["seat", "bed"].contains(previousSpot?.kind ?? ""))
            let key = character.id.uuidString.lowercased()
            if canStay { locked.insert(key) }
            let availableSeats = SceneLayoutBlocking.seatSpots(in: spots, for: lowerAction)
            let actionMarks = spots.filter { $0.kind != "seat" && $0.kind != "bed" && (set.interior != true || $0.kind != "yard") }
            let spotOptions: [String]
            if canStay { spotOptions = ["keep"] }
            else if let specificSpot { spotOptions = [specificSpot] }
            else if seated && !availableSeats.isEmpty {
                let primarySeats = Array(availableSeats.prefix(min(2, availableSeats.count))).map(\.id)
                spotOptions = primarySeats
            } else { spotOptions = actionMarks.isEmpty ? (spotIDs.isEmpty ? ["center"] : spotIDs) : actionMarks.map(\.id) }

            let faceOptions = ["camera", "away_from_camera"] + others
                + spotIDs.filter { !windows.contains($0) }.map { "spot:" + $0 } + windows.map { "window:" + $0 }
            let otherIndices = names.indices.filter { $0 != index }
            let namedFacing = otherIndices.first { candidate in
                SceneLayoutRules.matches(
                    #"\b(?:faces?|facing|look\w* (?:over )?at|star\w* at|confront\w*|(?:walk\w*|moves?|step\w*) toward|swing\w* [^.!?]{0,55} at|(?:hurl|throw|toss)\w* [^.!?]{0,65} toward) (?:the |his |her |young |old )?(?:father |mother )?"# + namePatterns[candidate],
                    lowerAction)
            }
            let explicitPronoun = characters.count == 2 && SceneLayoutRules.matches(
                #"\b(?:watch\w*|observ\w*|look\w* at|(?:walk\w*|step\w*|runs?) [^.!?]{0,55}toward) (?:her|him|them)\b"#,
                lowerAction)
            let inferredPeer = explicitPronoun || (anybodyLooksAtPeer && SceneLayoutRules.matches(
                #"\b(?:look\w* at (?:her|him|them)|peer\w*|turn\w*)\b"#, lowerAction)) ? otherIndices.first : nil
            let explicitWindow = (actorOutside || ((lookingOut[index] || facingWindow == "driver_window"
                && SceneLayoutRules.matches(#"\blook\w* out (?:the )?driver"#, lowerAction)) && inferredPeer == nil))
                ? facingWindow : nil
            let locomotion = !seated && (isFollowing[index] || isLeading[index] || isFleeing[index])
            let preferredPoses = validPoses.filter { pose in
                seated ? pose.group == "sit" : locomotion ? pose.group == "locomotion" : pose.group != "sit"
            }
            let rankedPoses = SceneLayoutRules.rank(preferredPoses.map { ($0.id, $0.layoutTags) }, action: localAction, limit: 7)
            let poseFallback = seated
                ? (specificSpot == "driver_seat" ? "pose.sit_drive" : specificSpot == "bed_1" ? "pose.sit_bed_edge" : "pose.sit_chair")
                : (locomotion ? "pose.walk_casual" : neutral)
            let validFallback = preferredPoses.contains { $0.id == poseFallback } ? poseFallback : preferredPoses.first?.id ?? neutral
            let named = namedProps[index].mentions.map(\.id)
            let propOptions = named.isEmpty || !namedProps[index].handled ? ["none"] + named : named

            let destination = isMoving[index] ? SceneLayoutBlocking.destination(in: lowerAction, spots: spots) : nil
            let motionOptions = (namedFacing != nil || explicitPronoun) && !isFollowing[index] && !isLeading[index] && !isFleeing[index]
                ? ["none"] : destination.map { [$0] } ?? (isMoving[index] ? ["none"] + spotIDs : ["none"])
            let followingTargets = otherIndices.filter { isLeading[$0] }
            let leadingTargets = otherIndices.filter { isFollowing[$0] }
            let namedPeer = otherIndices.first { SceneLayoutRules.matches(namePatterns[$0], lowerAction) }
            func targets(_ preferred: [Int], prefix: String) -> [String] {
                let candidates = preferred.isEmpty ? namedPeer.map { [$0] } ?? otherIndices : preferred
                return candidates.map { prefix + ":" + codes[$0] }
            }
            let relation: [String]
            if isFleeing[index] { relation = targets([], prefix: "flees_from") }
            else if isFollowing[index] { relation = targets(followingTargets, prefix: "follows") }
            else if isLeading[index] { relation = targets(leadingTargets, prefix: "leads") }
            else { relation = ["none"] }
            let label = "\(code) (\(character.name))"
            castContext.append("\(label): \(String(character.description.prefix(90)))" +
                (canKeep ? "; previous spot: " + (priorAt?["spot"]?.stringValue ?? "on set") : "") +
                (localAction == action ? "" : "; relevant action: " + String(localAction.prefix(170))))
            slots += [
                LayoutSlot("\(label) spot (keep when unchanged)", spotOptions),
                LayoutSlot("\(label) facing", explicitWindow.map { ["window:" + $0] }
                           ?? (namedFacing ?? inferredPeer).map { [codes[$0]] } ?? faceOptions),
                LayoutSlot("\(label) pose", rankedPoses + [validFallback]),
                LayoutSlot("\(label) held prop", propOptions),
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
        Block this screenplay shot.  Give each person only their own actions and props.  If someone sets down a prop, pick none for their held prop.  Use a seat for sitting and a window for looking out.  Use the window facing option when looking through that window.  Keep previous positions unless the action changes them.  Frame action using a medium or wide shot and use close-up for emphasized details.  Keep the camera inside for action inside.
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
            let values = Array(all[(index * 6)..<(index * 6 + 6)])
            let pose = values[2]
            let selectedSpot = spots.first { $0.id == values[0] }
            let needsSeat = catalog.poses.first { $0.id == pose }?.group == "sit"
            let preferred = needsSeat ? SceneLayoutBlocking.seatSpots(in: spots, for: actorActions[index].lowercased())
                : spots.filter { $0.kind != "seat" && $0.kind != "bed" }
            let fallback = preferred.first { !occupied.contains($0.id) }
            let chosenSpot = selectedSpot.flatMap { occupied.contains($0.id) ? fallback : $0 } ?? fallback
            let placement: JSONValue
            if values[0] == "keep", let priorAt = priorCast[key]?["at"] { placement = priorAt }
            else if let spot = chosenSpot {
                occupied.insert(spot.id)
                if spot.kind == "window", spot.sides?.contains("outside") == true,
                   SceneLayoutRules.matches(actorOutsidePattern, actorActions[index].lowercased()) {
                    placement = .object(["spot": .string(spot.id), "side": .string("outside")])
                } else if spot.kind == "window", spot.sides?.contains("inside") == true, outsideView {
                    placement = .object(["spot": .string(spot.id), "side": .string("inside")])
                } else {
                    placement = at(spot)
                }
            } else {
                placement = .object(["position": .array([.double(Double(index) * 0.75), .int(0), .int(0)])])
            }

            let movement = values[4] == "none" ? nil : values[4]
            let relation = values[5].split(separator: ":", maxSplits: 1)
            let peer = relation.count == 2 ? id(for: String(relation[1])) : nil
            var face = id(for: values[1]) ?? values[1]
            var through = false
            var windowYaw: JSONValue?
            if face.hasPrefix("window:") {
                let window = String(face.dropFirst("window:".count))
                face = "spot:" + window
                through = placement["spot"]?.stringValue == window
                if through, placement["side"] == .string("outside"),
                   let opening = spots.first(where: { $0.id == window }), let yaw = opening.inside?.yaw {
                    windowYaw = .double(yaw + 180)
                } else if through, let outside = spots.first(where: { $0.kind == "yard" && $0.id.hasSuffix("_center") }) {
                    face = "spot:" + outside.id
                }
            } else if face == "camera", let movement, movement != placement["spot"]?.stringValue {
                face = "spot:" + movement
            }
            var facing: [String: JSONValue] = ["toward": .string(face)]
            if let windowYaw { facing = ["yaw": windowYaw] }
            if through { facing["through"] = .bool(true) }
            var member: [String: JSONValue] = [
                "id": .string(key), "at": placement, "pose": .string(pose), "facing": .object(facing),
                "layout_lock": .bool(true),
            ]
            if let look = looks[character.id] { member["look"] = look }
            if let movement { member["moving_toward"] = .string(movement) }
            if let peer { member[String(relation[0])] = .string(peer) }
            if let prop = catalog.prop(for: values[3]), prop.isHoldable {
                member["hold"] = .object([prop.holdable == "two_hands" ? "both" : "right": .string(prop.id)])
                held.insert(prop.id)
                if let missing = namedProps[index].mentions.first(where: { $0.id == prop.id })?.missing {
                    substitutions.append(.object([
                        "requested": .string(missing), "used": .string(prop.id),
                        "reason": .string("Named prop unavailable in the catalog"), "cast": .string(key),
                    ]))
                }
            }
            cast.append(.object(member))
        }

        let staticStart = characters.count * 6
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
        if side == "through_window", let window = cast.first(where: { $0["facing"]?["through"] == .bool(true) })?["at"]?["spot"]?.stringValue {
            subject = "spot:" + window
        }
        let chosenAnchor = side.split(separator: ":", maxSplits: 1).last.flatMap { codes.firstIndex(of: String($0)) }
        if requestedSize == .pov, let anchor = chosenAnchor {
            let gaze = cast[anchor]["facing"]?["toward"]?.stringValue ?? ""
            let aim = lowered.range(of: #"\b(?:look\w*|views?|seeing)\b"#, options: .regularExpression)
                .map { String(lowered[$0.upperBound...]) } ?? lowered
            let outside = spots.first { $0.kind == "yard" && $0.id.hasSuffix("_center") }
            let targetSpot = aim.contains("window") && SceneLayoutRules.matches(#"\b(?:out|outside|yard)\b"#, aim)
                ? outside?.id
                : SceneLayoutBlocking.focusSpot(in: aim, spots: spots)
            if let targetSpot { subject = "spot:" + targetSpot }
            else if let target = cue?.target { subject = codes[target] }
            else if gaze.hasPrefix("spot:") { subject = gaze }
            if var actor = cast[anchor].objectValue {
                if !locked.contains(actor["id"]?.stringValue ?? "") {
                    if lowered.contains("driver"), let seat = spots.first(where: { $0.id == "driver_seat" }) {
                        actor["at"] = at(seat)
                    } else if lowered.contains("window"), set.interior == true,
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
            let other = cue?.target.flatMap { $0 == anchor ? nil : $0 }
                ?? codes.firstIndex(where: { $0 == subject && $0 != codes[anchor] })
                ?? characters.indices.first { $0 != anchor }
            if let other {
                subject = codes[other]
                for (actor, target) in [(anchor, other), (other, anchor)] {
                    guard var member = cast[actor].objectValue, let targetID = id(for: codes[target]) else { continue }
                    if member["moving_toward"] == nil && member["follows"] == nil && member["flees_from"] == nil {
                        member["facing"] = .object(["toward": .string(targetID)])
                        cast[actor] = .object(member)
                    }
                }
            }
        }
        var camera = camera(size: requestedSize, subject: subject, side: side, cast: cast, id: id)
        camera["frame_action"] = .bool(true)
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
