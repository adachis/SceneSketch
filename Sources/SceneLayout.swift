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
        progress: @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async throws -> SceneLayoutResult {
        guard !catalog.sets.isEmpty, !catalog.poses.isEmpty else { throw SceneLayoutError.unavailableCatalog }
        let frames = document.frames.filter { ids.contains($0.id) && ($0.scene3D == nil || $0.scene3DOrigin == .automatic || $0.id == replaceEdited) }
        let period = document.production.period ?? .modern
        let scenes = Dictionary(document.scenes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entities = Dictionary(document.entities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let selected = Set(frames.map(\.id))
        var sets: [UUID: CatalogSetInfo] = [:]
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
            let characters = document.entities.filter { $0.kind == .character && (linked.contains($0.id) || named.contains($0.name.normalizedName)) }
            for character in characters where document.characterLooks[character.id] == nil && result.looks[character.id] == nil {
                result.looks[character.id] = SceneLayoutRules.look(for: character, period: period)
            }
            let shot = try await layoutShot(
                frame: frame, set: set, characters: characters, action: action, period: period,
                previous: previous[group], looks: document.characterLooks.merging(result.looks) { existing, _ in existing }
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
            value["id"]?.stringValue.map { ($0, value) }
        }, uniquingKeysWith: { first, _ in first })
        let validPoses = catalog.poses.filter { SceneLayoutRules.periodAllows(tags: $0.layoutTags, period: period) }
        let validProps = catalog.props.filter { SceneLayoutRules.periodAllows(tags: $0.layoutTags, period: period) }
        let poseCandidates = SceneLayoutRules.rank(validPoses.map { ($0.id, $0.layoutTags) }, action: action, limit: 7)
        let neutral = validPoses.first { $0.id == "pose.stand_neutral" }?.id ?? validPoses.first?.id
        guard let neutral else { throw SceneLayoutError.unavailableCatalog }
        let heldCandidates = SceneLayoutRules.rank(validProps.filter(\.isHoldable).map { ($0.id, $0.layoutTags) }, action: action, limit: 6, threshold: 6)
        let staticCandidates = SceneLayoutRules.rank(validProps.map { ($0.id, $0.layoutTags) }, action: action, limit: 4, threshold: 10)
        let hasMovement = SceneLayoutRules.matches(#"\b(?:walk\w*|run\w*|follow\w*|head\w*|turn\w*|approach\w*|step\w*|mov\w*|enter\w*|exit\w*|reach\w*|rush\w*|sprint\w*|flee\w*|toward|charge\w*|trudg\w*|leav\w*|past|into|across)\b"#, action.lowercased())
        let follow = SceneLayoutRules.matches(#"\b(?:follow\w*|trail\w*|behind|chase\w*)\b"#, action.lowercased())
        var slots: [LayoutSlot] = []
        var castContext: [String] = []
        for (index, character) in characters.enumerated() {
            let code = codes[index]
            let priorAt = priorCast[character.id.uuidString.lowercased()]?["at"]
            let others = codes.filter { $0 != code }
            let spotOptions = (priorAt == nil ? [] : ["keep"]) + (spotIDs.isEmpty ? ["center"] : spotIDs)
            let faceOptions = ["camera", "away_from_camera"] + others + spotIDs.map { "spot:" + $0 } + windows.map { "window:" + $0 }
            castContext.append("\(code): \(character.name) (\(String(character.description.prefix(120))))" +
                (priorAt.map { "; previous position: " + ($0["spot"]?.stringValue ?? "on set") } ?? ""))
            slots += [
                LayoutSlot("\(code) spot (use keep unless action changes position)", spotOptions),
                LayoutSlot("\(code) facing", faceOptions),
                LayoutSlot("\(code) pose", poseCandidates + [neutral]),
                LayoutSlot("\(code) held prop", ["none"] + heldCandidates),
                LayoutSlot("\(code) moving toward", hasMovement ? ["none"] + spotIDs : ["none"]),
                LayoutSlot("\(code) follows", follow ? ["none"] + others : ["none"]),
            ]
        }
        for propID in staticCandidates {
            slots.append(LayoutSlot("place \(propID) on set (omit if held, absent, or incidental)", ["omit", "center"] + spotIDs))
        }

        let sizes = frame.layoutShotSize.map { [$0] } ?? (characters.isEmpty
            ? [.wide, .close, .medium, .extremeWide] : [.medium, .wide, .mediumClose, .close, .extremeClose, .extremeWide, .shoulder])
        slots += [
            LayoutSlot("camera shot size", sizes.map { Scene3DHelper.sceneShotString(for: $0) }),
            LayoutSlot("camera subject", codes + codes.map { $0 + ".hands" } + spotIDs.map { "spot:" + $0 } + ["set"]),
            LayoutSlot("camera side", ["front", "behind"] + codes.map { "over_shoulder:" + $0 } + codes.map { "pov:" + $0 } + (windows.isEmpty ? [] : ["through_window"])),
        ]
        let spotContext = spots.map { "\($0.id) (\($0.kind ?? "mark"))" }.joined(separator: ", ")
        let context = """
        Block this screenplay shot using the available set and cast.  Copy the action closely.  Use a seat for a seated person and a window for a person looking out.  A person looking through a window faces the window.  If the action does not move someone, keep their previous spot.  Use medium or wide to show full actions and multiple people.  Use close-up for emphasized details.  Keep the camera inside for action inside.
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
            let fallback = spots.first { !occupied.contains($0.id) && (pose.hasPrefix("pose.sit_") ? $0.kind == "seat" : $0.kind != "seat" && $0.kind != "bed") }
            let chosenSpot = selectedSpot.flatMap { occupied.contains($0.id) ? fallback : $0 }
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

        let requestedSize = Scene3DHelper.cameraShot(from: all[all.count - 3])
        let subject = all[all.count - 2]
        let side = all[all.count - 1]
        var camera = camera(size: requestedSize, subject: subject, side: side, cast: cast, id: id)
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
        let focalLengths: [CameraShot: Int64] = [.extremeWide: 24, .wide: 28, .medium: 35, .mediumClose: 50, .close: 65, .extremeClose: 85, .shoulder: 50]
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
        let fromSide = side == "front" ? "front" : "behind"
        if side.hasPrefix("pov:") {
            camera["side_intent"] = .string("pov")
        } else if side.hasPrefix("over_shoulder:") && size == .shoulder && anchor == subjectID,
                  let other = cast.first(where: { $0["id"]?.stringValue != anchor })?["id"]?.stringValue {
            camera["look_at"] = .string(other + ".head")
        }
        if camera["look_at"] == nil, let focus { camera["look_at"] = .string(focus) }
        camera["from"] = .object([fromSide: .string(anchor), "distance": .double(size == .shoulder ? 1.8 : 2.6), "height": .string("eye")])
        return camera
    }

    private func preservePins(from previous: JSONValue?, in scene: inout [String: JSONValue], set: CatalogSetInfo) {
        guard previous?["set"]?["id"]?.stringValue == set.id, let previous else { return }
        for list in ["cast", "props"] {
            let pinned = previous[list]?.arrayValue?.filter { $0["pinned"] == .bool(true) } ?? []
            let pinnedIDs = Set(pinned.compactMap { $0["id"]?.stringValue })
            scene[list] = .array((scene[list]?.arrayValue ?? []).filter { !pinnedIDs.contains($0["id"]?.stringValue ?? "") } + pinned)
        }
        if previous["camera"]?["pinned"] == .bool(true) { scene["camera"] = previous["camera"] }
    }

    private func validate(_ scene: JSONValue, set: CatalogSetInfo) -> Bool {
        guard scene["format"] == .string("scenesketch.scene/1"),
              scene["set"]?["id"] == .string(set.id),
              let cast = scene["cast"]?.arrayValue, let props = scene["props"]?.arrayValue,
              scene["camera"]?.objectValue != nil else { return false }
        let ids = cast.compactMap { $0["id"]?.stringValue }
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
