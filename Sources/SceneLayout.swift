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
        var result = SceneLayoutResult()
        for frame in document.frames {
            try Task.checkCancellation()
            let group = frame.sceneID ?? frame.id
            guard selected.contains(frame.id) else {
                if let existing = frame.scene3D,
                   let setID = existing["set"]?["id"]?.stringValue, let set = catalog.set(for: setID) {
                    if sets[group] == nil { sets[group] = set }
                    if sets[group]?.id == setID { previous[group] = existing }
                }
                continue
            }

            await progress(result.shots.count + 1, frames.count)
            let start = ContinuousClock.now
            let storyScene = frame.sceneID.flatMap { scenes[$0] }
            let location = storyScene?.locationID.flatMap { entities[$0] }
            let heading = storyScene?.title ?? ""
            let action = ShotEnrichmentPolicy.actionText(for: frame, entities: document.entities)
            let set: CatalogSetInfo
            if let prior = sets[group] { set = prior }
            else {
                let options = SceneLayoutRules.setCandidates(heading: heading, location: location?.name ?? "", catalog: catalog)
                guard let first = options.first else { throw SceneLayoutError.unavailableCatalog }
                if options.count == 1 { set = first }
                else {
                    let task = "Match a screenplay location to a set.\nHeading: \(heading)\nLocation: \(location?.name ?? "")\nDescription: \(location?.description ?? "")\nAction: \(String(action.prefix(600)))"
                    let id = try await choices(context: task, slots: [LayoutSlot("set", options.map(\.id))], scratchpad: false)[0]
                    set = options.first { $0.id == id } ?? first
                }
                sets[group] = set
            }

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
                previous: previous[group], looks: document.characterLooks.merging(result.looks) { _, generated in generated }
            )
            try Task.checkCancellation()
            let time = start.duration(to: .now).components
            let seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
            result.shots[frame.id] = .init(scene: shot.0, size: shot.1, seconds: seconds)
            previous[group] = shot.0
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
        action: String, period: ProductionPeriod, previous: JSONValue?, looks: [UUID: JSONValue]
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
        let movementPattern = #"\b(?:walk\w*|runs?|running|follow\w*|approach\w*|step\w*|mov\w*|enter\w*|exit\w*|rush\w*|sprint\w*|flee\w*|charge\w*|trudg\w*|leav\w*|pass(?:es|ing)|elbow\w*)\b"#
        let followPattern = #"\b(?:follow\w*|chase\w*|trails|trailing)\b"#
        let actorActions = characters.map { SceneLayoutRules.actorAction($0.name, in: action) }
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
            let specificSpot = SceneLayoutRules.specificSpot(for: character.name, localAction: localAction, in: spots)
            let keepAtSpecificSpot = specificSpot != nil && priorAt?["spot"]?.stringValue == specificSpot
            let spotOptions = specificSpot.map { [keepAtSpecificSpot ? "keep" : $0] }
                ?? ((canKeep ? ["keep"] : []) + (spotIDs.isEmpty ? ["center"] : spotIDs))
            let faceOptions = ["camera", "away_from_camera"] + others
                + spotIDs.filter { !windows.contains($0) }.map { "spot:" + $0 } + windows.map { "window:" + $0 }
            let seated = SceneLayoutRules.isSeated(lowerAction) || specificSpot.map { $0.hasSuffix("_seat") || $0.hasPrefix("rear_") } == true
            let running = SceneLayoutRules.matches(#"\b(?:sprints?|sprinting|flee\w*|runs? away|running away)\b"#, lowerAction)
            let preferredPoses = validPoses.filter { seated ? $0.group == "sit" : !running || $0.group == "locomotion" }
            var poseCandidates = SceneLayoutRules.rank(preferredPoses.map { ($0.id, $0.layoutTags) }, action: localAction, limit: 7)
            if seated && poseCandidates.isEmpty {
                poseCandidates = preferredPoses.filter { $0.id == "pose.sit_chair" }.map(\.id)
            }
            let canHold = SceneLayoutRules.holdsSomething(lowerAction)
            let heldCandidates = SceneLayoutRules.rank(validProps.filter(\.isHoldable).map { ($0.id, $0.layoutTags) },
                                                       action: localAction, limit: 6, threshold: 8)
            let mentionsHandling = lowerAction.range(of: #"\b(?:puts?|sets?|lays?|lower\w*) .{0,45} down\b"#, options: .regularExpression)
            let exactHeld = heldCandidates.filter { propID in
                let name = propID.dropFirst("prop.".count).replacingOccurrences(of: "_", with: " ")
                return SceneLayoutRules.matches("\\b" + NSRegularExpression.escapedPattern(for: name) + "\\b", lowerAction)
            }
            let strongHold = canHold && !exactHeld.isEmpty && mentionsHandling == nil
            let hasMovement = SceneLayoutRules.matches(movementPattern, lowerAction)
            let canFollow = SceneLayoutRules.matches(followPattern, lowerAction)
            let label = "\(code) (\(character.name))"
            castContext.append("\(label): \(String(character.description.prefix(90)))" +
                (canKeep ? "; previous spot: " + (priorAt?["spot"]?.stringValue ?? "on set") : "") +
                (localAction == action ? "" : "; relevant action: " + String(localAction.prefix(170))))
            slots += [
                LayoutSlot("\(label) spot (keep when unchanged)", spotOptions),
                LayoutSlot("\(label) facing", faceOptions),
                LayoutSlot("\(label) pose", poseCandidates + (seated && !poseCandidates.isEmpty ? [] : [neutral])),
                LayoutSlot("\(label) held prop", strongHold ? exactHeld : ["none"] + heldCandidates),
                LayoutSlot("\(label) moving toward", hasMovement ? ["none"] + spotIDs : ["none"]),
                LayoutSlot("\(label) follows", canFollow ? ["none"] + others : ["none"]),
            ]
        }
        for propID in staticCandidates {
            slots.append(LayoutSlot("place \(propID) on set (omit if held, absent, or incidental)", ["omit", "center"] + spotIDs))
        }

        let lowered = action.lowercased()
        let cameraOutside = SceneLayoutRules.matches(#"\b(?:(?:from|viewed from) outside|outside (?:the house|the car).{0,100}looking inside)\b"#, lowered)
        let namedShoulder = characters.firstIndex { character in
            let name = NSRegularExpression.escapedPattern(for: character.name.lowercased())
            return SceneLayoutRules.matches("\\b" + name + #"['’]s shoulder\b"#, lowered)
        }
        let namedEyes = characters.firstIndex { character in
            let name = NSRegularExpression.escapedPattern(for: character.name.lowercased())
            return SceneLayoutRules.matches("\\b" + name + #"['’]s (?:eyes|point of view|pov)\b"#, lowered)
        }
        let statedSize: CameraShot? = namedShoulder != nil ? .shoulder : namedEyes != nil ? .pov : nil
        let sizes = (frame.layoutShotSize ?? statedSize).map { [$0] } ?? (characters.isEmpty
            ? [.wide, .close, .medium, .extremeWide] : [.medium, .wide, .mediumClose, .close, .extremeClose, .extremeWide, .shoulder])
        let sideOptions: [String]
        if sizes == [.shoulder], !codes.isEmpty {
            sideOptions = namedShoulder.map { ["over_shoulder:" + codes[$0]] } ?? codes.map { "over_shoulder:" + $0 }
        } else if sizes == [.pov], !codes.isEmpty {
            sideOptions = namedEyes.map { ["pov:" + codes[$0]] } ?? codes.map { "pov:" + $0 }
        } else {
            sideOptions = ["front", "behind"] + (windows.isEmpty ? [] : ["through_window"])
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
        let all = selected
        func id(for code: String) -> String? { charactersByCode[code]?.id.uuidString.lowercased() }
        func at(_ spot: CatalogSpotInfo) -> JSONValue {
            var value: [String: JSONValue] = ["spot": .string(spot.id)]
            let side = set.interior == true ? "inside" : "outside"
            if spot.sides?.contains(side) == true { value["side"] = .string(side) }
            return .object(value)
        }

        // Reserve positions for returning characters before placing new arrivals.
        var occupied = Set(characters.enumerated().compactMap { index, character in
            all[index * 6] == "keep" ? priorCast[character.id.uuidString.lowercased()]?["at"]?["spot"]?.stringValue : nil
        })
        for (index, character) in characters.enumerated() {
            let key = character.id.uuidString.lowercased()
            let values = Array(all[(index * 6)..<(index * 6 + 6)])
            let pose = values[2]
            let selectedSpot = spots.first { $0.id == values[0] }
            let needsSeat = pose.hasPrefix("pose.sit_") && pose != "pose.sit_floor" && pose != "pose.sit_bed_edge"
            let fallback = spots.first {
                !occupied.contains($0.id) && (needsSeat ? $0.kind == "seat" : $0.kind != "seat" && $0.kind != "bed")
            }
            let chosenSpot = selectedSpot.flatMap {
                occupied.contains($0.id) || (needsSeat && $0.kind != "seat") ? fallback ?? $0 : $0
            }
            let placement: JSONValue
            if values[0] == "keep", let priorAt = priorCast[key]?["at"] { placement = priorAt }
            else if let spot = chosenSpot {
                occupied.insert(spot.id)
                placement = at(spot)
            } else {
                placement = .object(["position": .array([.double(Double(index) * 0.75), .int(0), .int(0)])])
            }

            let movement = values[4] == "none" ? nil : values[4]
            let follows = id(for: values[5])
            var face = id(for: values[1]) ?? values[1]
            var through = false
            if face.hasPrefix("window:") {
                let window = String(face.dropFirst("window:".count))
                face = "spot:" + window
                through = placement["spot"]?.stringValue == window
                if through, let outside = spots.first(where: { $0.id == "yard_center" }) {
                    face = "spot:" + outside.id
                }
            } else if face == "camera", let movement, movement != placement["spot"]?.stringValue {
                face = "spot:" + movement
            } else if face == "camera", let follows {
                face = follows
            }
            var facing: [String: JSONValue] = ["toward": .string(face)]
            if through { facing["through"] = .bool(true) }
            var member: [String: JSONValue] = [
                "id": .string(key), "at": placement, "pose": .string(pose), "facing": .object(facing),
            ]
            if let look = looks[character.id] { member["look"] = look }
            if let movement { member["moving_toward"] = .string(movement) }
            if let follows { member["follows"] = .string(follows) }
            if let prop = catalog.prop(for: values[3]), prop.isHoldable {
                member["hold"] = .object([prop.holdable == "two_hands" ? "both" : "right": .string(prop.id)])
                held.insert(prop.id)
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

        resolveDirectedMovement(in: &cast, actions: actorActions, spots: spots)
        resolveFollowing(in: &cast, spots: spots, set: set)
        let requestedSize = Scene3DHelper.cameraShot(from: all[all.count - 3])
        let side = all[all.count - 1]
        var subject = all[all.count - 2]
        if let anchor = namedEyes, requestedSize == .pov {
            let gaze = cast[anchor]["facing"]?["toward"]?.stringValue ?? ""
            if lowered.contains("windshield"), spotIDs.contains("windshield") { subject = "spot:windshield" }
            else if lowered.contains("window"), lowered.contains("yard"), spotIDs.contains("yard_center") { subject = "spot:yard_center" }
            else if gaze.hasPrefix("spot:") { subject = gaze }
            if var actor = cast[anchor].objectValue {
                if lowered.contains("window"), set.interior == true,
                   let window = spots.first(where: { $0.id == "window_1" }) {
                    actor["at"] = at(window)
                }
                if subject.hasPrefix("spot:") {
                    actor["facing"] = .object(["toward": .string(subject)])
                }
                cast[anchor] = .object(actor)
            }
        } else if requestedSize == .pov && cast.isEmpty,
                  let focus = SceneLayoutRules.rank(spots.map { ($0.id, [$0.kind ?? ""]) },
                                                    action: action, limit: 1).first {
            subject = "spot:" + focus
        }
        if requestedSize == .shoulder, characters.count == 2,
           let anchorCode = side.split(separator: ":").last, let anchor = codes.firstIndex(of: String(anchorCode)) {
            let other = 1 - anchor
            subject = codes[other]
            for (actor, target) in [(anchor, other), (other, anchor)] {
                if var member = cast[actor].objectValue, let targetID = id(for: codes[target]) {
                    member["facing"] = .object(["toward": .string(targetID)])
                    cast[actor] = .object(member)
                }
            }
        }
        var camera = camera(size: requestedSize, subject: subject, side: side, cast: cast, id: id)
        if set.id == "set.car_interior" {
            if cameraOutside { camera["outside_opening"] = .string("driver_window") }
            else { camera["inside_vehicle"] = .bool(true) }
        }
        let cameraFocus = camera.removeValue(forKey: "focus")
        var root: [String: JSONValue] = [
            "format": .string("scenesketch.scene/1"), "set": .object(["id": .string(set.id)]),
            "cast": .array(cast), "props": .array(props), "camera": .object(camera),
        ]
        root["focus"] = cameraFocus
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
        } else if side.hasPrefix("over_shoulder:") && size == .shoulder && anchor == subjectID,
                  let other = cast.first(where: { $0["id"]?.stringValue != anchor })?["id"]?.stringValue {
            camera["look_at"] = .string(other + ".head")
        }
        if camera["look_at"] == nil, let focus { camera["look_at"] = .string(focus) }
        camera["from"] = .object([fromSide: .string(anchor), "distance": .double(size == .shoulder ? 1.8 : 2.6), "height": .string("eye")])
        return camera
    }

    private func resolveDirectedMovement(in cast: inout [JSONValue], actions: [String], spots: [CatalogSpotInfo]) {
        guard cast.count == 2 else { return }
        let original = cast
        for index in cast.indices {
            let other = 1 - index
            let action = actions[index].lowercased()
            let rival = actions[other].lowercased()
            guard action != rival, var actor = cast[index].objectValue else { continue }
            let runningAway = #"\b(?:sprints? away|runs? away|flee\w*|walks? away)\b"#
            if SceneLayoutRules.matches(runningAway, action) && !SceneLayoutRules.matches(runningAway, rival),
               let from = worldPosition(original[index], spots: spots),
               let fromOther = worldPosition(original[other], spots: spots) {
                let dx = from[0] - fromOther[0], dz = from[2] - fromOther[2]
                if hypot(dx, dz) > 0.05 {
                    actor["facing"] = .object(["yaw": .double(atan2(-dx, -dz) * 180 / .pi)])
                }
            }
            let clearlyFollows = SceneLayoutRules.matches(#"\b(?:follows?|following|trails?)\b"#, action)
            let rivalTakesLead = SceneLayoutRules.matches(#"\b(?:into the lead|elbows? past|steps? ahead|walks? ahead)\b"#, rival)
            if clearlyFollows || rivalTakesLead { actor["follows"] = original[other]["id"] }
            cast[index] = .object(actor)
        }
    }

    private func worldPosition(_ member: JSONValue, spots: [CatalogSpotInfo]) -> [Double]? {
        let position = member["at"]?["position"]?.arrayValue?.compactMap(\.doubleValue)
            ?? spots.first { $0.id == member["at"]?["spot"]?.stringValue }?.position
        return position?.count == 3 ? position : nil
    }

    private func resolveFollowing(in cast: inout [JSONValue], spots: [CatalogSpotInfo], set: CatalogSetInfo) {
        let original = cast
        for index in cast.indices {
            guard var follower = cast[index].objectValue,
                  let leaderID = follower["follows"]?.stringValue,
                  let leaderIndex = original.firstIndex(where: { $0["id"]?.stringValue == leaderID }),
                  var leader = cast[leaderIndex].objectValue,
                  leader["follows"]?.stringValue == nil,
                  let leaderPoint = worldPosition(original[leaderIndex], spots: spots),
                  let followerPoint = worldPosition(original[index], spots: spots)
            else { continue }
            let destination = leader["moving_toward"]?.stringValue ?? follower["moving_toward"]?.stringValue
            let target = spots.first { $0.id == destination }?.position
            let usableTarget = target.flatMap { point in
                point.count == 3 && hypot(point[0] - leaderPoint[0], point[2] - leaderPoint[2]) > 0.05 ? point : nil
            }
            let dx = usableTarget.map { $0[0] - leaderPoint[0] } ?? (leaderPoint[0] - followerPoint[0])
            let dz = usableTarget.map { $0[2] - leaderPoint[2] } ?? (leaderPoint[2] - followerPoint[2])
            let distance = hypot(dx, dz)
            guard distance > 0.05 else { continue }
            let lead = ((leaderPoint[0] - followerPoint[0]) * dx + (leaderPoint[2] - followerPoint[2]) * dz) / distance
            if lead < 0.45 {
                let x = leaderPoint[0] - dx / distance * 0.75
                let z = leaderPoint[2] - dz / distance * 0.75
                let limitX = (set.size?.first ?? 16) / 2 - 0.25
                let limitZ = (set.size?.last ?? 16) / 2 - 0.25
                let position = [max(-limitX, min(limitX, x)), leaderPoint[1], max(-limitZ, min(limitZ, z))]
                follower["at"] = .object(["position": .array(position.map(JSONValue.double))])
            }
            let yaw = JSONValue.double(atan2(-dx, -dz) * 180 / .pi)
            leader["facing"] = .object(["yaw": yaw])
            follower["facing"] = .object(["yaw": yaw])
            cast[leaderIndex] = .object(leader)
            cast[index] = .object(follower)
        }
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
