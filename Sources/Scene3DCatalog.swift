import Foundation

struct CatalogSpotInfo: Codable, Equatable, Identifiable, Sendable {
    struct Side: Codable, Equatable, Sendable {
        let position: [Double]
        let yaw: Double?
    }

    let id: String
    let kind: String?
    let sides: [String]?
    var position: [Double]? = nil
    var yaw: Double? = nil
    var inside: Side? = nil
    var outside: Side? = nil
    var affordances: [String]? = nil
    var layoutFeature: String? = nil
    var layoutSide: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, kind, sides, position, yaw, inside, outside
        case affordances = "for"
        case layoutFeature = "layout_feature"
        case layoutSide = "layout_side"
    }
}

struct CatalogSetInfo: Codable, Equatable, Identifiable, Sendable {
    struct Opening: Codable, Equatable, Sendable {
        let id: String
        let kind: String?
        let position: [Double]?
        var inside: CatalogSpotInfo.Side? = nil
        var outside: CatalogSpotInfo.Side? = nil
    }

    struct Wall: Codable, Equatable, Sendable {
        let id: String
        let node: String?
        let center: [Double]?
        let normal: [Double]?
    }

    let id: String
    let name: String
    let interior: Bool?
    let tags: [String]?
    let spots: [CatalogSpotInfo]?
    var size: [Double]? = nil
    var openings: [Opening]? = nil
    var walls: [Wall]? = nil
    var description: String? = nil
    var file: String? = nil
    var geometry: LayoutGeometry? = nil

    private enum CodingKeys: String, CodingKey {
        case id, name, interior, tags, spots, size, openings, walls, description, file
    }

    var layoutDescription: String {
        let setting = interior == true ? "interior" : "outdoors"
        let features = description ?? (tags ?? []).prefix(10).joined(separator: ", ")
        let marks = (spots ?? []).map { spot in
            let use = spot.affordances?.filter { ["sit", "stand", "lie"].contains($0) }.joined(separator: "/") ?? ""
            return spot.id + (use.isEmpty ? "" : " [\(use)]")
        }.joined(separator: ", ")
        return "\(name), \(setting). Features: \(features). Marks: \(marks)"
    }
}

struct CatalogPoseInfo: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let group: String?
    let tags: [String]?

    var needsProp: String? = nil
    var posture: LayoutPosture? = nil
    var actionPhrases: [String]? = nil

    private enum CodingKeys: String, CodingKey {
        case id, group, tags, posture
        case needsProp = "needs_prop"
        case actionPhrases = "action_phrases"
    }

    var layoutPosture: LayoutPosture {
        if let posture { return posture }
        if group == "sit" || id.hasPrefix("pose.sit_") { return .sitting }
        if id.hasPrefix("pose.lie_") { return .lying }
        if id.hasPrefix("pose.kneel_") { return .kneeling }
        if id.hasPrefix("pose.crouch_") { return .crouching }
        return .standing
    }

    var requiredProp: String? {
        if let needsProp { return needsProp }
        if let tag = tags?.first(where: { $0.hasPrefix("needs_prop:") }) {
            return String(tag.dropFirst("needs_prop:".count))
        }
        // Older catalog releases omit the prop requirements.
        switch id {
        case "pose.fight_sword_ready", "pose.fight_swing": return "sword"
        case "pose.fight_block": return "shield"
        case "pose.sit_read", "pose.stand_read": return "book"
        case "pose.carry_box": return "box"
        case "pose.talk_phone": return "smartphone"
        case "pose.hold_out_give": return "any"
        case "pose.smoke", "pose.stand_smoke", "pose.sit_smoke": return "cigarette"
        case "pose.lean_binoculars", "pose.look_binoculars": return "binoculars"
        case "pose.hold_flashlight": return "flashlight"
        case "pose.lean_staff": return "staff"
        default: return nil
        }
    }

    var layoutTags: [String] {
        let industrial = ["pose.talk_phone", "pose.hold_flashlight", "pose.lean_binoculars",
                          "pose.look_binoculars", "pose.sit_drive", "pose.stand_hands_pockets"]
        return (tags ?? []) + (industrial.contains(id) ? ["industrial_only"] : [])
    }

    var displayName: String {
        Scene3DHelper.humanLabel(id, droppingPrefix: "pose.")
    }
}

struct CatalogPropInfo: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let category: String?
    let holdable: String?
    let tags: [String]?

    var placeOn: String? = nil
    var aliases: [String]? = nil

    private enum CodingKeys: String, CodingKey {
        case id, category, holdable, tags, aliases
        case placeOn = "place_on"
    }

    var layoutTags: [String] {
        let industrial = #"^(?:radio|television.*|car_.*|streetlight|flashlight|binoculars|steering_wheel|turntable|toaster|kitchen_coffee_machine|soda.*|cardboard_box.*|money_bills|whiskey_carton|medical_chart|blueprint|lamp_(?:table|standing))$"#
        let name = String(id.dropFirst("prop.".count))
        if name == "smartphone" || name == "laptop" { return (tags ?? []) + ["modern_only"] }
        return (tags ?? []) + (SceneLayoutRules.matches(industrial, name) ? ["industrial_only"] : [])
    }

    var isHoldable: Bool {
        holdable != nil && holdable != "none"
    }

    var displayName: String {
        Scene3DHelper.humanLabel(id, droppingPrefix: "prop.")
    }
}

struct CatalogCastEntry: Codable, Equatable, Sendable {
    let kind: String
    let style: String?
}

struct Scene3DCatalog: Sendable {
    let rootPath: String
    let sets: [CatalogSetInfo]
    let poses: [CatalogPoseInfo]
    let props: [CatalogPropInfo]
    let hairStyles: [String]
    let outfitStyles: [String]

    static let empty = Scene3DCatalog(
        rootPath: "",
        sets: [],
        poses: [],
        props: [],
        hairStyles: [
            "bob_bangs", "bob_blunt", "bob_curled", "bob_inverted",
            "bun", "long_mane", "long_straight", "medium_shaggy",
            "short_cropped", "short_curly", "short_sideswept", "short_textured",
        ],
        outfitStyles: [
            "button_slacks", "cardigan", "dress", "hoodie", "overalls",
            "pajamas", "pelts_tunic", "suit", "tshirt_jeans", "uniform",
        ]
    )

    static let hairColors = [
        "black", "dark_brown", "chestnut", "brown", "light_brown",
        "auburn", "red", "ginger", "blond", "gray", "silver", "white",
    ]
    static let builds = ["thin", "average", "heavy"]
    static let grayModes = ["none", "temples", "full"]
    static let glassesOptions = ["none", "rectangular", "round"]
    static let beardOptions = ["none", "trimmed", "full"]
    static let sexes = ["female", "male"]

    var poseGroups: [(group: String, label: String, poses: [CatalogPoseInfo])] {
        let preferredOrder = ["stand", "sit", "lean_look", "daily", "gestures", "locomotion", "ground", "combat"]
        let grouped = Dictionary(grouping: poses) { $0.group ?? "other" }
        var keys = grouped.keys.sorted { lhs, rhs in
            let li = preferredOrder.firstIndex(of: lhs) ?? preferredOrder.count
            let ri = preferredOrder.firstIndex(of: rhs) ?? preferredOrder.count
            if li != ri { return li < ri }
            return lhs < rhs
        }
        keys = keys.filter { !(grouped[$0]?.isEmpty ?? true) }
        return keys.map { key in
            let sortedPoses = (grouped[key] ?? []).sorted { $0.displayName < $1.displayName }
            return (group: key, label: Scene3DHelper.poseGroupLabel(key), poses: sortedPoses)
        }
    }

    var holdableProps: [CatalogPropInfo] {
        props.filter(\.isHoldable).sorted { $0.displayName < $1.displayName }
    }

    func set(for id: String) -> CatalogSetInfo? {
        sets.first { $0.id == id }
    }

    func prop(for id: String) -> CatalogPropInfo? {
        props.first { $0.id == id }
    }
}

@MainActor
final class Scene3DCatalogStore {
    static let shared = Scene3DCatalogStore()
    nonisolated static let didChange = Notification.Name("Scene3DCatalogDidChange")
    private var cached: Scene3DCatalog?

    func current() -> Scene3DCatalog {
        CatalogPaths.withStableDirectory(loadCurrent)
    }

    private func loadCurrent() -> Scene3DCatalog {
        guard let root = CatalogPaths.existingRoot() else {
            if cached != nil { invalidate() }
            return .empty
        }
        if let cached {
            if cached.rootPath == root.path { return cached }
            invalidate()
        }
        let decoder = JSONDecoder()
        var sets = (try? decoder.decode([CatalogSetInfo].self, from: Data(contentsOf: root.appendingPathComponent("sets/manifest.json")))) ?? []
        for index in sets.indices {
            guard let file = sets[index].file, URL(fileURLWithPath: file).lastPathComponent == file else { continue }
            let url = root.appendingPathComponent("sets").appendingPathComponent(file)
            sets[index].geometry = LayoutGeometry.load(set: sets[index], from: url)
        }
        let poses = (try? decoder.decode([CatalogPoseInfo].self, from: Data(contentsOf: root.appendingPathComponent("poses/manifest.json")))) ?? []
        let props = (try? decoder.decode([CatalogPropInfo].self, from: Data(contentsOf: root.appendingPathComponent("props/manifest.json")))) ?? []
        let cast = (try? decoder.decode([CatalogCastEntry].self, from: Data(contentsOf: root.appendingPathComponent("cast/manifest.json")))) ?? []

        let hairStyles = Array(Set(cast.filter { $0.kind == "hair" }.compactMap(\.style))).sorted()
        let outfitStyles = Array(Set(cast.filter { $0.kind == "outfit" }.compactMap(\.style))).sorted()

        let loaded = Scene3DCatalog(
            rootPath: root.path,
            sets: sets,
            poses: poses,
            props: props,
            hairStyles: hairStyles.isEmpty ? Scene3DCatalog.empty.hairStyles : hairStyles,
            outfitStyles: outfitStyles.isEmpty ? Scene3DCatalog.empty.outfitStyles : outfitStyles
        )
        cached = loaded
        return loaded
    }

    func invalidate() {
        cached = nil
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

struct Scene3DDiagnostics: Codable, Equatable, Sendable {
    struct Substitution: Codable, Equatable, Sendable {
        let requested: String
        let used: String
        let reason: String?
    }

    struct CastMember: Codable, Equatable, Sendable {
        let id: String
        let inFrustum: Bool
        let occluded: Bool
        let occlusionFraction: Double?
        let screenBox: [Double]?
        let facingCamera: Double?
        var headVisible: Double? = nil
        var torsoVisible: Double? = nil
    }

    struct RequiredElement: Codable, Equatable, Sendable {
        let id: String
        let kind: String
        let inFrustum: Bool
        let visible: Double
    }

    struct Camera: Codable, Equatable, Sendable {
        let side: String?
        let requestedSide: String?
        let sideAdjustment: String?
        var position: [Double]? = nil
        var target: [Double]? = nil
    }

    var camera: Camera? = nil
    let substitutions: [Substitution]?
    let cast: [CastMember]?
    let hiddenWalls: [String]?
    let warnings: [String]?
    var requiredVisibility: [RequiredElement]? = nil
}

enum Scene3DHelper {
    static func humanLabel(_ raw: String, droppingPrefix prefix: String = "") -> String {
        var text = raw
        if !prefix.isEmpty, text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        let words = text.replacingOccurrences(of: "_", with: " ").split(separator: " ")
        guard let first = words.first else { return raw }
        let rest = words.dropFirst().map { $0.lowercased() }
        let head = first.prefix(1).uppercased() + first.dropFirst().lowercased()
        return ([head] + rest).joined(separator: " ")
    }

    static func poseGroupLabel(_ group: String) -> String {
        switch group {
        case "stand": return L("Stand")
        case "sit": return L("Sit")
        case "lean_look": return L("Lean & look")
        case "daily": return L("Daily")
        case "gestures": return L("Gestures")
        case "locomotion": return L("Locomotion")
        case "ground": return L("Ground")
        case "combat": return L("Combat")
        default: return humanLabel(group)
        }
    }

    static func sceneShotString(for shot: CameraShot) -> String {
        switch shot {
        case .extremeWide: return "extreme wide"
        case .wide: return "wide"
        case .medium: return "medium"
        case .mediumClose: return "medium close-up"
        case .close: return "close-up"
        case .extremeClose: return "extreme close-up"
        case .shoulder: return "over the shoulder"
        case .pov: return "POV"
        }
    }

    static func cameraShot(from raw: String?) -> CameraShot {
        switch (raw ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "extreme wide", "extreme wide shot": return .extremeWide
        case "wide", "wide shot": return .wide
        case "medium", "medium shot": return .medium
        case "medium close-up": return .mediumClose
        case "close-up": return .close
        case "extreme close-up": return .extremeClose
        case "over the shoulder": return .shoulder
        case "pov": return .pov
        default: return .wide
        }
    }

    static func seedLook(for entity: StoryEntity, frameText: String) -> JSONValue {
        let entityText = entity.description
        let combined = entityText + "\n" + frameText
        let age = AgeRemap.detectedAge(in: entityText) ?? AgeRemap.detectedAge(in: frameText) ?? 35

        let glasses: String
        if matchesRegex(#"(?i)\bround\s+(?:eye)?glasses\b"#, in: combined) {
            glasses = "round"
        } else if matchesRegex(#"(?i)\b(?:glasses|eyeglasses|spectacles|bespectacled)\b"#, in: combined) {
            glasses = "rectangular"
        } else {
            glasses = "none"
        }

        let beard: String
        if matchesRegex(#"(?i)\bfull\s+beard\b"#, in: combined) {
            beard = "full"
        } else if matchesRegex(#"(?i)\b(?:beard|bearded|goatee|stubble)\b"#, in: combined) {
            beard = "trimmed"
        } else {
            beard = "none"
        }

        let femaleHits = countRegex(#"(?i)\b(?:she|her|hers|woman|girl|lady|mother|mom|sister|daughter|wife|aunt|grandmother)\b"#, in: combined)
        let maleHits = countRegex(#"(?i)\b(?:he|him|his|man|boy|gentleman|guy|father|dad|brother|son|husband|uncle|grandfather)\b"#, in: combined)
        let sex: String
        if matchesRegex(#"(?i)\bfemale\b"#, in: entityText) {
            sex = "female"
        } else if matchesRegex(#"(?i)\bmale\b"#, in: entityText) || beard != "none" {
            sex = "male"
        } else if maleHits > femaleHits {
            sex = "male"
        } else if femaleHits > 0 {
            sex = "female"
        } else {
            sex = "female"
        }

        let build: String
        if age <= 13 {
            build = "average"
        } else if matchesRegex(#"(?i)\b(?:thin|slim|slender|lean|gaunt|slight|gangly)\b"#, in: combined) {
            build = "thin"
        } else if matchesRegex(#"(?i)\b(?:heavy|heavyset|stout|burly|stocky|large|hulking|muscular)\b"#, in: combined) {
            build = "heavy"
        } else {
            build = "average"
        }

        let hairColor: String
        if matchesRegex(#"(?i)\bdark\s+brown\b"#, in: combined) { hairColor = "dark_brown" }
        else if matchesRegex(#"(?i)\blight\s+brown\b"#, in: combined) { hairColor = "light_brown" }
        else if matchesRegex(#"(?i)\bchestnut\b"#, in: combined) { hairColor = "chestnut" }
        else if matchesRegex(#"(?i)\bauburn\b"#, in: combined) { hairColor = "auburn" }
        else if matchesRegex(#"(?i)\bginger\b"#, in: combined) { hairColor = "ginger" }
        else if matchesRegex(#"(?i)\b(?:blond|blonde)\b"#, in: combined) { hairColor = "blond" }
        else if matchesRegex(#"(?i)\bsilver\b"#, in: combined) { hairColor = "silver" }
        else if matchesRegex(#"(?i)\b(?:white\s+hair|white-haired)\b"#, in: combined) { hairColor = "white" }
        else if matchesRegex(#"(?i)\b(?:gray|grey)\b"#, in: combined) { hairColor = "gray" }
        else if matchesRegex(#"(?i)\b(?:redhead|red\s+hair|red-haired)\b"#, in: combined) { hairColor = "red" }
        else if matchesRegex(#"(?i)\b(?:black\s+hair|raven|jet\s+black)\b"#, in: combined) { hairColor = "black" }
        else { hairColor = "brown" }

        let hairStyle: String
        if matchesRegex(#"(?i)\b(?:bald|shaved\s+head)\b"#, in: combined) { hairStyle = "none" }
        else if matchesRegex(#"(?i)\b(?:bun|topknot)\b"#, in: combined) { hairStyle = "bun" }
        else if matchesRegex(#"(?i)\bbangs\b"#, in: combined) { hairStyle = "bob_bangs" }
        else if matchesRegex(#"(?i)\bbob\b"#, in: combined) { hairStyle = "bob_inverted" }
        else if matchesRegex(#"(?i)\bbraids?\b"#, in: combined) { hairStyle = "long_straight" }
        else if matchesRegex(#"(?i)\blong\s+straight\b"#, in: combined) { hairStyle = "long_straight" }
        else if matchesRegex(#"(?i)\blong\b"#, in: combined) { hairStyle = "long_straight" }
        else if matchesRegex(#"(?i)\bcurly\b"#, in: combined) { hairStyle = "short_curly" }
        else if matchesRegex(#"(?i)\bcropped\b"#, in: combined) { hairStyle = "short_cropped" }
        else { hairStyle = sex == "female" ? "bob_inverted" : "short_textured" }

        let gray: String
        if age >= 60 { gray = "full" }
        else if age >= 45 { gray = "temples" }
        else { gray = "none" }

        let resolvedBeard = (sex == "male" && age >= 15) ? beard : "none"

        return .object([
            "age": .int(Int64(age)),
            "sex": .string(sex),
            "build": .string(build),
            "hair": .object([
                "style": .string(hairStyle),
                "color": .string(hairColor),
            ]),
            "gray": .string(gray),
            "glasses": .string(glasses),
            "beard": .string(resolvedBeard),
            "outfit": .string("tshirt_jeans"),
        ])
    }

    static func createInitialScene(
        for frame: StoryboardFrame,
        in document: StoryboardDocument,
        catalog: Scene3DCatalog
    ) -> (scene: JSONValue, seededLooks: [UUID: JSONValue]) {
        // 1. Pick set: previous 3D frame in same story scene -> best match for scene location name -> first interior set
        let currentIndex = document.frames.firstIndex(where: { $0.id == frame.id }) ?? document.frames.count
        var chosenSet: CatalogSetInfo?
        if let sceneID = frame.sceneID {
            for idx in stride(from: currentIndex - 1, through: 0, by: -1) {
                let candidate = document.frames[idx]
                if candidate.sceneID == sceneID,
                   let setID = candidate.scene3D?.objectValue?["set"]?.objectValue?["id"]?.stringValue,
                   let found = catalog.set(for: setID) {
                    chosenSet = found
                    break
                }
            }
        }
        if chosenSet == nil,
           let storyScene = document.scenes.first(where: { $0.id == frame.sceneID }),
           let locationID = storyScene.locationID,
           let location = document.entities.first(where: { $0.id == locationID }) {
            chosenSet = bestMatchingSet(for: location.name, in: catalog.sets)
        }
        if chosenSet == nil {
            chosenSet = catalog.sets.first(where: { $0.interior == true }) ?? catalog.sets.first
        }
        let setID = chosenSet?.id ?? "set.bedroom_small"

        // 2. Mentioned characters from frame text
        var characters = EntityTokens.mentioned(frame.description, entities: document.entities)
            .filter { $0.kind == .character }
        let resolvedText = (try? EntityTokens.resolve(frame.description, entities: document.entities)) ?? frame.description
        for entity in document.entities where entity.kind == .character && !characters.contains(where: { $0.id == entity.id }) {
            let trimmed = entity.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty,
               matchesRegex(#"(?i)\b"# + NSRegularExpression.escapedPattern(for: trimmed) + #"\b"#, in: resolvedText) {
                characters.append(entity)
            }
        }

        // 3. Place cast on free spots, standing, facing camera
        let allSpots = chosenSet?.spots ?? []
        let preferredSpots = allSpots.filter { $0.kind != "seat" && $0.kind != "bed" }
            + allSpots.filter { $0.kind == "seat" || $0.kind == "bed" }
        var usedSpotIDs = Set<String>()
        var seededLooks: [UUID: JSONValue] = [:]
        var castArray: [JSONValue] = []
        let frameTextForLook = resolvedText + "\n" + frame.sourceText

        for (index, character) in characters.enumerated() {
            if document.characterLooks[character.id] == nil {
                seededLooks[character.id] = seedLook(for: character, frameText: frameTextForLook)
            }
            let atValue: JSONValue
            if let spot = preferredSpots.first(where: { !usedSpotIDs.contains($0.id) }) {
                usedSpotIDs.insert(spot.id)
                if spot.sides?.contains("inside") == true {
                    atValue = .object(["spot": .string(spot.id), "side": .string("inside")])
                } else {
                    atValue = .object(["spot": .string(spot.id)])
                }
            } else {
                let offsetX = Double(index) * 0.85 - Double(max(0, characters.count - 1)) * 0.425
                atValue = .object(["position": .array([.double(offsetX), .double(0), .double(0)])])
            }
            castArray.append(.object([
                "id": .string(character.id.uuidString),
                "at": atValue,
                "facing": .object(["toward": .string("camera")]),
                "pose": .string("pose.stand_neutral"),
            ]))
        }

        // 4. Wide shot of the first cast member (or empty-cast wide shot)
        let cameraValue: JSONValue
        if let first = characters.first {
            let firstID = first.id.uuidString
            cameraValue = .object([
                "shot": .string("wide"),
                "from": .object([
                    "front": .string(firstID),
                    "distance": .double(2.6),
                    "height": .string("eye"),
                ]),
                "look_at": .string("\(firstID).head"),
                "lens_mm": .int(28),
            ])
        } else {
            cameraValue = .object([
                "shot": .string("wide"),
                "lens_mm": .int(28),
            ])
        }

        let sceneValue: JSONValue = .object([
            "format": .string("scenesketch.scene/1"),
            "set": .object(["id": .string(setID)]),
            "cast": .array(castArray),
            "props": .array([]),
            "camera": cameraValue,
        ])
        return (sceneValue, seededLooks)
    }

    static func bestMatchingSet(for locationName: String, in sets: [CatalogSetInfo]) -> CatalogSetInfo? {
        let tokens = tokenize(locationName)
        guard !tokens.isEmpty else { return nil }
        var bestSet: CatalogSetInfo?
        var bestScore = 0
        for set in sets {
            var setTokens = Set(tokenize(set.name))
            for tag in set.tags ?? [] {
                setTokens.formUnion(tokenize(tag))
            }
            setTokens.formUnion(tokenize(set.id.replacingOccurrences(of: "set.", with: "")))
            var score = 0
            for tok in tokens {
                if setTokens.contains(tok) {
                    score += 4
                } else if setTokens.contains(where: { $0.contains(tok) || tok.contains($0) }) {
                    score += 1
                }
            }
            if score > bestScore {
                bestScore = score
                bestSet = set
            }
        }
        return bestScore > 0 ? bestSet : nil
    }

    static func blockingMessages(
        from diagnostics: Scene3DDiagnostics,
        scene: JSONValue,
        entities: [StoryEntity]
    ) -> [String] {
        guard let root = scene.objectValue else { return [] }
        let castSpecs = root["cast"]?.arrayValue ?? []
        let cameraFromFront = root["camera"]?.objectValue?["from"]?.objectValue?["front"]?.stringValue
        let substitutions = diagnostics.substitutions ?? []
        let castDiagByID = Dictionary((diagnostics.cast ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var messages: [String] = []
        for item in castSpecs {
            guard let obj = item.objectValue, let id = obj["id"]?.stringValue else { continue }
            let name = displayName(for: obj, entities: entities)
            if let diag = castDiagByID[id] {
                if !diag.inFrustum {
                    messages.append(L("%@ is out of frame.", name))
                }
                if diag.occluded || (diag.occlusionFraction ?? 0) > 0.6 {
                    messages.append(L("%@ is mostly hidden.", name))
                }
                if cameraFromFront == id, diagnostics.camera?.side ?? "front" == "front",
                   let facing = diag.facingCamera, facing < 0 {
                    messages.append(L("%@ is facing away from the camera.", name))
                }
            }
            if let pose = obj["pose"]?.stringValue,
               substitutions.contains(where: { $0.requested == pose }) {
                messages.append(L("%@’s pose was substituted.", name))
            }
            if let hold = obj["hold"]?.objectValue {
                let heldIDs = Set(hold.values.compactMap(\.stringValue))
                if substitutions.contains(where: { heldIDs.contains($0.requested) }) {
                    messages.append(L("%@’s held prop was substituted.", name))
                }
            }
        }
        return messages
    }

    static func displayName(forCastID id: String, entities: [StoryEntity]) -> String {
        if let uuid = UUID(uuidString: id),
           let entity = entities.first(where: { $0.id == uuid }) {
            return entity.name
        }
        return humanLabel(id)
    }

    static func castIDs(in scene: JSONValue?) -> Set<UUID> {
        guard let cast = scene?.objectValue?["cast"]?.arrayValue else { return [] }
        return Set(cast.compactMap { $0.objectValue?["id"]?.stringValue }.compactMap(UUID.init(uuidString:)))
    }

    static func framesAffectedByLookChange(
        previousLooks: [UUID: JSONValue],
        currentLooks: [UUID: JSONValue],
        frames: [StoryboardFrame],
        excluding excludedFrameID: UUID
    ) -> [StoryboardFrame] {
        let changedIDs = Set(previousLooks.keys)
            .union(currentLooks.keys)
            .filter { previousLooks[$0] != currentLooks[$0] }
        guard !changedIDs.isEmpty else { return [] }
        return frames.filter { frame in
            frame.id != excludedFrameID
                && frame.scene3D != nil
                && frame.canAccept3DPreview
                && !castIDs(in: frame.scene3D).isDisjoint(with: changedIDs)
        }
    }

    static func requiresPinnedSet(_ scene: JSONValue?) -> Bool {
        scene?["set"]?["pinned"] == .bool(true)
            || scene?["camera"]?["outside_opening"] != nil && scene?["camera"]?["pinned"] == .bool(true)
            || ["cast", "props"].contains { list in
                pinnedMembers(in: scene, list: list).contains { $0["at"]?["spot"] != nil }
            }
    }

    static func displayName(for member: [String: JSONValue], entities: [StoryEntity]) -> String {
        member["name"]?.stringValue ?? displayName(forCastID: member["id"]?.stringValue ?? "", entities: entities)
    }

    static func hasPins(_ scene: JSONValue?) -> Bool {
        scene?["set"]?["pinned"] == .bool(true) || scene?["camera"]?["pinned"] == .bool(true) ||
            ["cast", "props"].contains { !pinnedMembers(in: scene, list: $0).isEmpty }
    }

    static func pinnedMembers(in scene: JSONValue?, list: String) -> [JSONValue] {
        guard let members = scene?[list] else { return [] }
        return sceneList(members).filter { $0["pinned"] == .bool(true) }
    }

    static func canonicalizeCastIDs(_ scene: JSONValue) -> JSONValue {
        canonicalizeCastIDs(scene, lowercase: false)
    }

    static func canonicalizeCastIDs(_ scene: JSONValue, lowercase: Bool) -> JSONValue {
        guard let cast = scene.objectValue?["cast"] else { return scene }
        let ids = Set(sceneList(cast).compactMap { $0.objectValue?["id"]?.stringValue }.compactMap(UUID.init(uuidString:)))
        guard !ids.isEmpty else { return scene }

        func canonicalize(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(let raw):
                let idPart = raw.prefix(while: { $0 != "." })
                guard let id = UUID(uuidString: String(idPart)), ids.contains(id) else { return value }
                return .string((lowercase ? id.uuidString.lowercased() : id.uuidString) + raw.dropFirst(idPart.count))
            case .array(let items):
                return .array(items.map(canonicalize))
            case .object(let object):
                return .object(object.mapValues(canonicalize))
            default:
                return value
            }
        }
        return canonicalize(scene)
    }

    private static func sceneList(_ value: JSONValue) -> [JSONValue] {
        if case .object = value { return [value] }
        return value.arrayValue ?? []
    }

    static func deduplicateIDs(in scene: JSONValue) -> JSONValue {
        guard var root = canonicalizeCastIDs(scene).objectValue else { return scene }
        if let cast = root["cast"] {
            root["cast"] = .array(deduplicateIDArray(sceneList(cast), cast: true))
        }
        if let props = root["props"] {
            root["props"] = .array(deduplicateIDArray(sceneList(props), cast: false))
        }
        return .object(root)
    }

    private static func deduplicateIDArray(_ items: [JSONValue], cast: Bool) -> [JSONValue] {
        func explicitID(_ item: JSONValue) -> String? {
            guard let id = item.objectValue?["id"] else { return nil }
            if let string = id.stringValue, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return string
            }
            guard cast, let number = id.doubleValue, number.isFinite else { return nil }
            return rendererNumberID(number)
        }

        // Reserve every explicit spelling before assigning any suffixes.
        let ids = items.map(explicitID)
        var reserved = Set(ids.compactMap { $0.map { Data($0.utf8) } })
        var seen = Set<Data>()
        return items.enumerated().compactMap { index, item in
            guard var object = item.objectValue else { return nil }
            let explicit = ids[index]
            guard let base = explicit ?? (cast ? "cast-\(index + 1)" : nil) else { return item }
            let baseBytes = Data(base.utf8)
            let available = explicit == nil ? reserved.insert(baseBytes).inserted : seen.insert(baseBytes).inserted
            var id = base
            if !available {
                var suffix = 2
                repeat {
                    id = "\(base)-\(suffix)"
                    suffix += 1
                } while !reserved.insert(Data(id.utf8)).inserted
            }
            object["id"] = .string(id)
            return .object(object)
        }
    }

    private static func rendererNumberID(_ number: Double) -> String {
        guard number != 0 else { return "0" }
        let sign = number < 0 ? "-" : ""
        let parts = String(abs(number)).split(separator: "e")
        let mantissa = parts[0].hasSuffix(".0") ? String(parts[0].dropLast(2)) : String(parts[0])
        guard parts.count == 2, let exponent = Int(parts[1]) else { return sign + mantissa }
        if exponent < -6 || exponent >= 21 {
            return sign + mantissa + "e" + (exponent >= 0 ? "+" : "") + String(exponent)
        }
        let digits = mantissa.replacingOccurrences(of: ".", with: "")
        let position = exponent + 1
        if position <= 0 { return sign + "0." + String(repeating: "0", count: -position) + digits }
        if position >= digits.count { return sign + digits + String(repeating: "0", count: position - digits.count) }
        return sign + digits.prefix(position) + "." + digits.dropFirst(position)
    }

    static func removeCastMember(_ id: String, from scene: JSONValue) -> JSONValue {
        guard var root = scene.objectValue else { return .object([:]) }
        if let props = root["props"] {
            root["props"] = .array(sceneList(props).filter { $0.objectValue != nil })
        }
        var remainingCast = sceneList(root["cast"] ?? .null).filter { item in
            guard let obj = item.objectValue else { return false }
            return obj["id"]?.stringValue != id
        }
        let fallbackID = remainingCast
            .compactMap { $0.objectValue?["id"]?.stringValue }
            .first { !$0.isEmpty }

        remainingCast = remainingCast.map { item in
            guard var obj = item.objectValue,
                  var facing = obj["facing"]?.objectValue,
                  let toward = facing["toward"]?.stringValue,
                  referencesCastID(toward, id: id) else {
                return item
            }
            facing["toward"] = .string("camera")
            facing.removeValue(forKey: "through")
            obj["facing"] = .object(facing)
            return .object(obj)
        }
        root["cast"] = .array(remainingCast)

        if var cam = root["camera"]?.objectValue {
            let fromObj = cam["from"]?.objectValue
            let dirKey = fromObj.flatMap { from in
                ["behind", "front", "left", "right"].first { from[$0]?.stringValue == id }
            }
            let lookAtMatches = cam["look_at"]?.stringValue.map { referencesCastID($0, id: id) } ?? false

            if dirKey != nil || lookAtMatches {
                if let fallbackID {
                    if let dirKey {
                        var nextFrom = fromObj ?? [:]
                        nextFrom[dirKey] = .string(fallbackID)
                        cam["from"] = .object(nextFrom)
                    } else if fromObj == nil || fromObj?.isEmpty == true {
                        cam["from"] = .object([
                            "front": .string(fallbackID),
                            "distance": .double(2.6),
                            "height": .string("eye"),
                        ])
                    }
                    if lookAtMatches, let lookAt = cam["look_at"]?.stringValue {
                        let part: String
                        if let dotIndex = lookAt.firstIndex(of: ".") {
                            let suffix = String(lookAt[lookAt.index(after: dotIndex)...])
                            part = suffix.isEmpty ? "head" : suffix
                        } else {
                            part = "head"
                        }
                        cam["look_at"] = .string("\(fallbackID).\(part)")
                    } else if isFalsyJSON(cam["look_at"]) {
                        cam["look_at"] = .string("\(fallbackID).head")
                    }
                    if isFalsyJSON(cam["shot"]) {
                        let fallbackShot = root["shot_type"]?.stringValue
                        cam["shot"] = .string((fallbackShot?.isEmpty == false ? fallbackShot! : nil) ?? "wide")
                    }
                    root["camera"] = .object(cam)
                } else {
                    root["camera"] = .object([
                        "shot": .string("wide"),
                        "lens_mm": .int(28),
                    ])
                }
            }
        }

        if let focus = root["focus"]?.stringValue, referencesCastID(focus, id: id) {
            if let fallbackID {
                if let dotIndex = focus.firstIndex(of: ".") {
                    let suffix = String(focus[dotIndex...])
                    root["focus"] = .string("\(fallbackID)\(suffix)")
                } else {
                    root["focus"] = .string(fallbackID)
                }
            } else {
                root.removeValue(forKey: "focus")
            }
        }
        return .object(root)
    }

    private static func referencesCastID(_ value: String, id: String) -> Bool {
        !value.hasPrefix("spot:") && (value == id || value.hasPrefix(id + "."))
    }

    private static func isFalsyJSON(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null:
            return true
        case .bool(let b):
            return !b
        case .int(let i):
            return i == 0
        case .double(let d):
            return d == 0 || d.isNaN
        case .string(let s):
            return s.isEmpty
        case .array, .object:
            return false
        }
    }

    private static func tokenize(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !["int", "ext", "day", "night", "morning", "evening", "the", "a", "an", "and", "of", "in", "at"].contains($0) }
    }

    private static func matchesRegex(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func countRegex(_ pattern: String, in text: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.numberOfMatches(in: text, range: range)
    }
}
