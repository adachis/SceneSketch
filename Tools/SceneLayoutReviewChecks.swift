import Foundation
import SwiftUI

@MainActor
enum SceneLayoutReviewChecks {
    struct Chooser: SceneLayoutChoosing {
        var selections: [String: String] = [:]
        var rejectEmpty = false

        func choose(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String] {
            if rejectEmpty && slots.isEmpty { throw SceneLayoutError.invalidChoices }
            var answers: [String: String] = [:]
            return slots.map { slot in
                let options = slot.options(after: answers)
                let preferred = selections.first { slot.name.hasPrefix($0.key) }?.value
                let answer = preferred.flatMap { options.contains($0) ? $0 : nil } ?? options.first ?? ""
                answers[slot.name] = answer
                return answer
            }
        }
    }

    private final class Board {
        var document: StoryboardDocument
        init(_ document: StoryboardDocument) { self.document = document }
    }

    private static func expect(_ pass: Bool, _ message: String) throws {
        guard pass else { throw NSError(domain: "SceneLayoutReview", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    static func run(filter: String?) async throws {
        let catalog = Scene3DCatalogStore.shared.current()
        let alice = StoryEntity(kind: .character, name: "Alice", description: "")
        let bob = StoryEntity(kind: .character, name: "Bob", description: "")
        let cara = StoryEntity(kind: .character, name: "Cara", description: "")
        let names = [alice.name, bob.name, cara.name]
        guard let kitchen = catalog.set(for: "set.kitchen"),
              let car = catalog.set(for: "set.car_interior"),
              let trail = catalog.set(for: "set.forest_trail")
        else { throw SceneLayoutError.unavailableCatalog }

        func document(_ heading: String, _ action: String) -> StoryboardDocument {
            var document = StoryboardDocument()
            document.entities = [alice, bob]
            document.scenes[0].title = heading
            document.frames[0].description = action
            return document
        }

        func mark(_ spot: String) -> JSONValue { .object(["spot": .string(spot)]) }
        func actor(_ entity: StoryEntity, _ spot: String, pinned: Bool = false) -> JSONValue {
            .object(["id": .string(entity.id.uuidString), "at": mark(spot), "pose": .string("pose.sit_chair"), "pinned": .bool(pinned)])
        }
        func scene(_ set: CatalogSetInfo, _ cast: [JSONValue], props: [JSONValue] = [],
                   camera: [String: JSONValue] = [:]) -> JSONValue {
            .object(["format": .string("scenesketch.scene/1"), "set": .object(["id": .string(set.id)]),
                     "camera": .object(camera), "cast": .array(cast), "props": .array(props)])
        }
        func layout(_ document: StoryboardDocument, _ chooser: Chooser, index: Int = 0, replace: Bool = false) async throws -> SceneLayoutResult {
            let id = document.frames[index].id
            return try await SceneLayout(catalog: catalog, model: chooser).run(document, ids: [id],
                replaceEdited: replace ? id : nil, castByFrame: [id: [alice.id, bob.id]])
        }
        func member(_ result: SceneLayoutResult, _ entity: StoryEntity) -> JSONValue? {
            result.shots.values.first?.scene["cast"]?.arrayValue?.first { $0["id"]?.stringValue.flatMap(UUID.init(uuidString:)) == entity.id }
        }
        func choices(_ action: String, _ selections: [String: String], prior: [String: JSONValue] = [:],
                     set: CatalogSetInfo? = nil) async throws -> [SceneLayoutCharacter] {
            try await SceneLayout(catalog: catalog, model: Chooser(selections: selections))
                .characterChoices(action: action, characters: [alice, bob, cara], codes: ["person_1", "person_2", "person_3"],
                                  set: set ?? kitchen, poses: catalog.poses, props: catalog.props, priorCast: prior,
                                  actorActions: SceneLayoutRules.actorActions(names, in: action))
        }

        let checks: [(String, () async throws -> Void)] = [
            ("04 pinned placement and provenance", {
                guard let seat = kitchen.spots?.first(where: { $0.kind == "seat" }) else { throw SceneLayoutError.unavailableCatalog }
                let prop: JSONValue = .object(["id": .string("prop.crate"), "at": mark("door_1"), "pinned": .bool(true)])
                var draft = document("INT. BEDROOM", "Alice and Bob talk by a crate.")
                draft.frames[0].scene3D = scene(kitchen, [actor(alice, seat.id, pinned: true)], props: [prop])
                let id = draft.frames[0].id
                let result = try await layout(draft, Chooser(selections: ["How is Bob": "sitting",
                    "person_2": seat.id, "place prop.crate": "door_1"]), replace: true)
                let board = Board(draft)
                let binding = Binding(get: { board.document }, set: { board.document = $0 })
                _ = DocumentEditing.applyLayout(result, from: draft, to: binding, undoManager: nil, replaceEdited: id)
                let shot = result.shots[id]?.scene
                try expect(shot?["set"]?["id"] == .string(kitchen.id) && shot?["props"]?.arrayValue?.contains(prop) == true
                           && board.document.frames[0].scene3DOrigin == .userEdited
                           && member(result, alice)?["at"] == mark(seat.id)
                           && member(result, bob)?["at"] != mark(seat.id), "Relayout must retain pins and reserve their marks")
                let boardRun = try await layout(board.document, Chooser())
                try expect(boardRun.shots[id] == nil, "Whole-board layout must skip retained edits")
            }),
            ("04 pinned scenes survive catalog changes", {
                var draft = document("INT. KITCHEN", "Alice and Bob talk.")
                let pin = actor(alice, "chair_1", pinned: true)
                var legacy = scene(kitchen, []).objectValue ?? [:]
                legacy["cast"] = pin
                draft.frames[0].scene3D = .object(legacy)
                let result = try await layout(draft, Chooser(), replace: true)
                try expect(member(result, alice)?["pinned"] == .bool(true), "Legacy single-object cast pin survives")
                legacy["set"] = .object(["id": .string("set.missing")])
                draft.frames[0].scene3D = .object(legacy)
                let missing = try await layout(draft, Chooser(), replace: true)
                try expect(missing.shots.isEmpty && missing.unavailablePinnedSets == ["set.missing"],
                           "A pin whose set is unavailable keeps the authored scene")
            }),
            ("05 shared leader spacing", {
                func movable(_ id: String, _ z: Double, _ extra: [String: JSONValue]) -> JSONValue {
                    .object(["id": .string(id), "at": SceneLayoutBlocking.at(SIMD3(0, 0, z))]
                        .merging(extra, uniquingKeysWith: { _, new in new }))
                }
                var cast = [movable("leader", 0, ["moving_toward": .string("trail_clearing")]),
                            movable("first", 3, ["follows": .string("leader")]),
                            movable("second", 4, ["follows": .string("leader")])]
                SceneLayoutBlocking.resolve(in: &cast, set: trail, locked: ["leader"])
                let points = cast.compactMap { SceneLayoutBlocking.position($0["at"], in: trail.spots ?? []) }
                try expect(points.count == 3 && hypot(points[1].x - points[2].x, points[1].z - points[2].z) >= 0.55,
                           "Followers of a shared leader require distinct marks")
            }),
            ("02 lens pin records resolved camera coordinates", {
                let root = ["camera": JSONValue.object(["shot": .string("POV"), "side_intent": .string("pov"),
                    "from": .object(["behind": .string("a")]), "look_at": .string("spot:window")])]
                let camera = Scene3DDiagnostics.Camera(side: "behind", requestedSide: "behind", sideAdjustment: nil,
                    position: [0, 1.56, -0.055], target: [0, 1.25, -2])
                let pinned = Scene3DInspector.applyingCameraLens(35, to: root, resolved: camera)
                try expect(pinned["camera"]?["from"]?["position"] == .array([.double(0), .double(1.56), .double(-0.055)])
                           && pinned["camera"]?["look_at"] == .array([.double(0), .double(1.25), .double(-2)])
                           && pinned["camera"]?["pinned"] == .bool(true),
                           "Lens editing pins the resolved position and target, independent of the actor")
            }),
            ("07 change POV and shoulder shot sizes", {
                for side in ["pov", "over_shoulder"] {
                    let root = ["camera": JSONValue.object([
                        "shot": .string(side == "pov" ? "POV" : "over-the-shoulder"),
                        "side_intent": .string(side), "through_opening": .string("window"),
                        "outside_opening": .string("door"), "pinned": .bool(true),
                    ])]
                    let wide = Scene3DInspector.applyingCameraShot(.wide, to: root, castMembers: [])
                    try expect(wide["camera"]?["side_intent"] == nil && wide["camera"]?["through_opening"] == nil &&
                               wide["camera"]?["pinned"] == nil,
                               "Shot-size change must clear incompatible camera intent")
                    try expect(wide["camera"]?["outside_opening"] == (side == "pov" ? nil : .string("door")),
                               "Leaving a POV clears its opening, while changing an exterior shoulder shot preserves it")
                }
            }),
            ("Exterior view survives a shot-size change", {
                for opening in ["window_1", "driver_window"] {
                    let root = ["camera": JSONValue.object([
                        "shot": .string("wide"), "outside_opening": .string(opening),
                        "from": .object(["front": .string("a")]), "look_at": .string("a.head"),
                    ])]
                    let medium = Scene3DInspector.applyingCameraShot(.medium, to: root, castMembers: [])
                    try expect(medium["camera"]?["outside_opening"] == .string(opening),
                               "Changing shot size must preserve an exterior view through \(opening)")
                }
            }),
            ("08 seated departure", {
                let seat = kitchen.spots?.first { $0.kind == "seat" }?.id ?? "chair_1"
                var draft = document("INT. KITCHEN", "Alice leaps to her feet and runs out of the room.")
                var first = draft.frames[0].duplicated()
                first.scene3D = scene(kitchen, [actor(alice, seat)])
                draft.frames.insert(first, at: 0)
                let result = try await layout(draft, Chooser(selections: ["How is Alice": "sitting", "How does Alice": "leaving"]), index: 1)
                let traveler = member(result, alice)
                try expect(traveler?["leaving_from"] != nil && traveler?["at"] != mark(seat),
                           "The model-selected departure must leave the old seat")
            }),
            ("08 POV occupancy and pinned reference case", {
                var draft = document("INT. CAR INTERIOR", "Through the eyes of Alice. Alice looks at Bob, the driver.")
                draft.frames[0].scene3D = scene(car, [actor(bob, "driver_seat", pinned: true)])
                let result = try await layout(draft, Chooser(selections: ["camera subject": "person_2"]), replace: true)
                let current = result.shots.values.first?.scene
                let id = member(result, bob)?["id"]?.stringValue
                try expect(member(result, alice)?["at"]?["spot"] != .string("driver_seat")
                           && id.map { current?["camera"]?["look_at"] == .string($0 + ".head") } == true,
                           "The POV anchor must respect occupied marks and refer to the exact pinned cast ID")
            }),
            ("08 an explicit viewpoint pronoun identifies its one possible viewer", {
                var draft = document("INT. KITCHEN", "HER POV — Bob slides the cup toward her.")
                draft.frames[0].shot = .pov
                draft.frames[0].hasExplicitShotSize = true
                draft.characterLooks[alice.id] = .object(["sex": .string("female")])
                draft.characterLooks[bob.id] = .object(["sex": .string("male")])
                let result = try await layout(draft, Chooser(selections: ["camera side": "pov:person_2", "camera subject": "person_2"]))
                let camera = result.shots.values.first?.scene["camera"]
                try expect(camera?["from"]?["behind"]?.stringValue == alice.id.uuidString.lowercased()
                           && camera?["look_at"]?.stringValue == bob.id.uuidString.lowercased() + ".head",
                           "The explicit POV directive belongs to the viewer, and the camera aims at the other actor")
            }),
            ("09 an unmentioned actor keeps continuity without a model question", {
                let action = "Alice reaches for the door."
                let prior = [bob.id.uuidString.lowercased(): actor(bob, "chair_1")]
                let result = try await SceneLayout(catalog: catalog, model: Chooser(rejectEmpty: true))
                    .characterChoices(action: action, characters: [alice, bob], codes: ["person_1", "person_2"],
                                      set: kitchen, poses: catalog.poses, props: catalog.props, priorCast: prior,
                                      actorActions: SceneLayoutRules.actorActions(["Alice", "Bob"], in: action))
                try expect(result[1].pose.id == "pose.sit_chair" && result[1].movement == .staying,
                           "The continuing actor needs no inference")
            }),
            ("10 empty names are never mentions", {
                for name in ["", "  \n"] {
                    try expect(!SceneLayoutRules.matches(SceneLayoutRules.namePattern(name, among: [name, "Bob"]), "   "),
                               "Blank names must never match")
                    try expect(SceneLayoutRules.actorActions([name, "Bob"], in: "  watches the Bob.")[0].isEmpty
                                && SceneLayoutRules.cameraCue(in: "  watches the Bob", names: [name, "Bob"]) == nil,
                               "Blank names must never anchor action or cameras")
                }
            }),
            ("10 a pronoun subject stays with its preceding actor", {
                let actions = SceneLayoutRules.actorActions(["Alice", "Bob"],
                    in: "Alice sighs. She lifts the glass and hands it to Bob.")
                try expect(actions[0].contains("lifts the glass") && !actions[1].contains("lifts the glass"),
                           "The recipient of a handoff must not become its giver")
                let group = SceneLayoutRules.actorActions(["Alice", "Bob"],
                    in: "Alice heads toward the door, Bob lagging behind.")
                try expect(!group[0].contains("lagging") && group[1].contains("lagging"),
                           "A named trailing actor must own their own movement")
            }),
            ("13 posture cue counterexamples", {
                let actions = [
                    "Alice walks past the chair where a hat sits on the cushion.",
                    "Bob inspects the dusty ledger that sat on the desk for years.",
                    "Cara kneels beside the seated guest and pours tea.",
                    "Alice glances at Bob, who is seated by the window, then steps outside.",
                    "Alice leaps to her feet and bolts for the door.",
                    "Bob jumps up and runs outside into the yard.",
                    "Cara pushes back her chair and strides toward the window.",
                    "Alice slides off the barstool and kneels beside the crate.",
                ]
                let prior = Dictionary(uniqueKeysWithValues: [alice, bob, cara].map { ($0.id.uuidString.lowercased(), actor($0, "chair_1")) })
                for action in actions {
                    let decisions = try await choices(action, ["How is Alice": "standing", "How is Bob": "standing",
                        "How is Cara": "kneeling"], prior: action == actions[0] ? [:] : prior)
                    let index = names.firstIndex { action.hasPrefix($0) } ?? 0
                    try expect(decisions[index].posture == (index == 2 ? .kneeling : .standing), action)
                }
                let selected = try await choices("Alice sits and drinks tea. Bob and Cara wait.",
                    ["How is Alice": "sitting", "What is Alice [person_1] doing": "pose.sit_read"])
                try expect(selected[0].pose.id == "pose.sit_read", "The sitting cue must permit a model-selected seated pose")
            }),
            ("14 departure cue counterexamples", {
                let actions = [
                    "Alice sets her keys on the left side of the desk.",
                    "Bob pushes off the wall and sits down at the counter.",
                    "Cara runs out of breath and leans against the door.",
                    "Alice leaves her coat on the chair and pours a mug of tea.",
                    "Bob goes out of his way to hand Alice the map.",
                    "Alice watches Bob go pale and collapse onto the floor.",
                    "Alice watches Bob leave his coat on the chair and sit down.",
                    "Alice watches Bob go over the ledger on the desk.",
                ]
                for action in actions {
                    let decisions = try await choices(action, ["Whom or what does Alice": "camera"])
                    let result = try await layout(document("INT. KITCHEN", action), Chooser())
                    try expect(decisions.allSatisfy { $0.movement == .staying } && decisions[0].facing == "camera"
                               && member(result, alice)?["leaving_from"] == nil && member(result, bob)?["leaving_from"] == nil, action)
                }
            }),
            ("15 following cue counterexamples", {
                for action in ["Alice follows the recipe on the counter while stirring the soup.",
                               "Bob trails his fingers along the dusty bookshelf.",
                               "Cara chases the fly away from her plate.",
                               "Alice walks behind the bar counter to grab a bottle.",
                               "Silence follows as Bob stares across the table."] {
                    let decisions = try await choices(action, [:])
                    try expect(decisions.allSatisfy { $0.movement == .staying }, action)
                }
            }),
            ("15 leading and close pursuit remain model choices", {
                let action = "Alice leads Bob through the courtyard. Bob sprints close behind her."
                let selected = try await choices(action, ["How does Alice": "passing", "How does Bob": "following"])
                try expect(selected[0].movement == .passing && selected[1].movement == .following,
                           "The model must be able to select the lead and trailing positions separately")
                let figurative = try await choices("Alice leads the discussion from her chair while Bob follows the agenda.", [:])
                try expect(figurative.allSatisfy { $0.movement == .staying }, "Leading a discussion does not force movement")
                let roles = SceneLayoutRules.actorActions(names, in: "He heads off as Alice stays seated.",
                                                          sexes: ["female", "male", "female"])
                try expect(roles[1].contains("heads off") && !roles[0].contains("heads off"), "An opening pronoun can identify the actor")
            }),
            ("16 grasp and gaze cue counterexamples", {
                for action in ["Alice grabs a book, then puts it on the shelf and picks up a mug.",
                               "Bob holds back a laugh as he looks at the bottle on the table.",
                               "Cara grasps what Bob means about the knife on the counter.",
                               "Alice holds her breath and stares at the skull on the desk.",
                               "Alice grabs Bob's arm and knocks the flashlight onto the floor.",
                               "Alice turns to Bob, then walks out through the doorway toward the yard.",
                               "Alice glances at Bob briefly, then peers out the window.",
                               "Alice looks at Bob's coffee mug on the counter.",
                               "Alice stares at Bob in the framed photograph on the desk.",
                               "Alice does not look at Bob and keeps her eyes on the door."] {
                    let index = names.firstIndex { action.hasPrefix($0) } ?? 0
                    let name = names[index]
                    let decisions = try await choices(action, ["What prop is " + name: "none", "Whom or what does " + name: "camera"])
                    try expect(decisions[index].prop == nil && decisions[index].facing == "camera", action)
                }
                try expect(SceneLayoutRules.cameraCue(in: "Alice watches Bob's coat.", names: ["Alice", "Bob"]) == nil,
                           "A possessive is not a person target")
            }),
            ("17 bounded regex work", {
                let clock = ContinuousClock()
                let start = clock.now
                try expect(SceneLayoutRules.cameraCue(in: "Alice" + String(repeating: " ", count: 30_000) + "!", names: names) == nil,
                           "Whitespace alone is not an observation cue")
                _ = try await choices("Alice " + String(repeating: "wakes up ", count: 2_000) + "end.", [:])
                try expect(start.duration(to: clock.now) < .milliseconds(750), "Long misses must finish within a subsecond budget")
            }),
            ("18 modern script numbers and figurative fantasy", {
                for heading in ["INT. APARTMENT 1408 - NIGHT", "1420 Oak St", "ROOM 1602", "1800 hours", "1998",
                                "She shows her dragon tattoo."] {
                    try expect(ProductionPeriod.guess(from: heading + "\nShe checks her smartphone.") == .modern, heading)
                }
                try expect(ProductionPeriod.guess(from: "EXT. VILLAGE - 1680") == .period, "Explicit historical heading")
                try expect(ProductionPeriod.guess(from: "The dragon breathes fire over the battlements.") == .fantasy, "Fantastic action")
            }),
            ("19 road vehicles remain selectable", {
                for heading in ["INT. SEDAN AT RAILROAD CROSSING - NIGHT", "INT. CAR NEAR TRAIN STATION - DAY",
                                "INT. BRIDAL SHOP - WEDDING TRAIN FITTING"] {
                    let candidates = SceneLayoutRules.setCandidates(heading: heading, location: "", catalog: catalog)
                    try expect(candidates.options.contains { $0.id == car.id }, heading)
                }
                let outside = SceneLayoutRules.setCandidates(heading: "EXT. WAGON TRAIN - DUSK", location: "", catalog: catalog)
                try expect(outside.options.allSatisfy { $0.interior == false }, "Exterior candidates follow the heading")
                let crossBoundary = SceneLayoutRules.setCandidates(heading: "EXT. COTTAGE WINDOW - DUSK", location: "", catalog: catalog,
                                                                   includesInteriorView: true)
                try expect(crossBoundary.options.contains(where: { $0.interior == true }) &&
                           crossBoundary.options.contains(where: { $0.interior == false }), "An exterior viewpoint can show either side of an opening")
            }),
            ("20 catalog language generalizes", {
                let described = StoryEntity(kind: .character, name: "Alice", description: "red, two braids")
                let look = SceneLayoutRules.look(for: described, period: .modern)
                try expect(look["hair"]?["color"] != .string("red"), "An outfit color is independent of hairstyle")
                let marks = catalog.sets.flatMap { $0.spots ?? [] }.filter { $0.id.contains("ladder") }
                try expect(!marks.isEmpty && SceneLayoutBlocking.focusSpot(in: "treehouse", spots: marks) == nil,
                           "A structure is not a synonym for a climbing mark")
            }),
            ("21 queued layout reads the catalog after waiting for the drawing batch", {
                let installed = catalog.rootPath
                let oldRoot = ProcessInfo.processInfo.environment["SCENESKETCH_CATALOG_DIR"]
                let service = RenderService.shared
                await service.beginRenderBatch()
                let draft = document("INT. KITCHEN", "Alice waits.")
                let queued = Task {
                    try await service.layoutScenes(in: draft, ids: [draft.frames[0].id])
                }
                try await Task.sleep(for: .milliseconds(10))
                setenv("SCENESKETCH_CATALOG_DIR", installed + "/missing-test-catalog", 1)
                defer {
                    if let oldRoot { setenv("SCENESKETCH_CATALOG_DIR", oldRoot, 1) }
                    else { unsetenv("SCENESKETCH_CATALOG_DIR") }
                    Scene3DCatalogStore.shared.invalidate()
                }
                await service.endRenderBatch()
                do {
                    _ = try await queued.value
                    try expect(false, "Queued layout must see the missing catalog")
                } catch SceneLayoutError.unavailableCatalog {}
            }),
            ("21 complete and unique slot options", {
                let choices = (0..<30).map { "mark_\($0)" } + ["set"]
                let direct = LayoutSlot("camera subject", choices + ["set"])
                let selector = LayoutSlot("size", ["wide"])
                let dependent = LayoutSlot("subject", selector: selector, optionsByAnswer: ["wide": choices + ["set"]])
                try expect(direct.options == choices && dependent.options(after: ["size": "wide"]) == choices,
                           "All unique candidates must survive slot construction")
            }),
            ("22 joint staging uses opposite free marks", {
                func mark(_ x: Double, score: Double) -> SceneLayoutJointStaging.Mark {
                    let point = SIMD3(x, 0, 0)
                    return .init(token: "floor", placement: SceneLayoutBlocking.at(point), point: point, yaw: 0,
                                 support: nil, posture: .standing, score: score)
                }
                let divider = LayoutBounds(min: SIMD3(-0.5, 0, -0.5), max: SIMD3(0.5, 1, 0.5))
                let relation = SceneLayoutJointStaging.Relation(actor: 0, peer: 1, kind: .across, surfaces: [divider])
                let placement = SceneLayoutJointStaging.solve(
                    [[mark(-1, score: 8), mark(1, score: 1)], [mark(-1.7, score: 8), mark(-1, score: 2)]],
                    relations: [relation]
                )
                try expect(placement?[0]?.point.x == 1 && (placement?[1]?.point.x ?? 0) < -0.5,
                           "The best pair moves the first actor to allow a divider between them")
                let contact = SceneLayoutJointStaging.Relation(actor: 0, peer: 1, kind: .beside, withinReach: true)
                let reachable = SceneLayoutJointStaging.solve(
                    [[mark(1.75, score: 48), mark(0.8, score: 12)], [mark(0, score: 0)]],
                    relations: [contact]
                )
                try expect(reachable?[0]?.point.x == 0.8,
                           "A contact action favors a physically reachable approach to its partner")
            }),
            ("23 descriptions distinguish people from seat and window modifiers", {
                let text = "Seen through the passenger window, a man with a book waves to his aunt. The guard is offscreen."
                let detected = [
                    DescriptionPerson(mention: "man with a book", count: 1, appearance: nil),
                    DescriptionPerson(mention: "guard", count: 1, appearance: nil),
                ]
                let cast = DescriptionCast.characters(in: text, detected: detected, known: [], group: UUID())
                try expect(cast.count == 2 && cast.contains { $0.name == "his aunt" },
                           "The cast includes an implied relative and omits offscreen people and the window modifier")
                let seatNames = ["Mina", "Luis"]
                let carAction = "Mina in the front passenger seat and Luis at the wheel watch the road."
                let seats = SceneLayoutRules.vehicleSeats(names: seatNames,
                    activities: SceneLayoutRules.actorActions(seatNames, in: carAction, descriptionDriven: true), action: carAction)
                try expect(seats == ["passenger_seat", "driver_seat"], "Named seats stay with the actors they describe")
                let driverSide = "From the driver's side of the van, see Mina at the wheel and Luis in the passenger seat."
                let present = seatNames.map { StoryEntity(kind: .character, name: $0) }
                try expect(DescriptionCast.presentMention(of: "driver", in: driverSide) == nil &&
                           DescriptionCast.missingPossessors(in: driverSide, placed: present, group: UUID()).isEmpty,
                           "A vehicle-side viewpoint does not add a duplicate occupant")
                let occupants = ["woman at the wheel", "her companion"]
                let occupantsAction = "A woman at the wheel and her companion in the passenger seat watch the road."
                let describedSeats = SceneLayoutRules.vehicleSeats(names: occupants,
                    activities: [occupantsAction, occupantsAction], action: occupantsAction)
                try expect(describedSeats == ["driver_seat", "passenger_seat"],
                           "A seat embedded in an occupant's description belongs to that occupant")
                let portrayed = "The driver's face fills the frame."
                try expect(DescriptionCast.presentMention(of: "driver", in: portrayed) != nil &&
                           DescriptionCast.missingPossessors(in: portrayed, placed: [], group: UUID()).count == 1,
                           "A visible feature of the driver's body still identifies an occupant")
            }),
            ("24 post-layout cast audit recovers visible possessors", {
                var draft = StoryboardDocument()
                draft.scenes[0].title = "INT. BEDROOM"
                draft.frames[0].description = "A book lies on the desk. Priya's wrists rest beside it. A guard stays out of frame."
                let id = draft.frames[0].id
                let result = try await SceneLayout(catalog: catalog, model: Chooser(), descriptionDriven: true)
                    .run(draft, ids: [id])
                let names = result.shots[id]?.scene["cast"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
                try expect(names == ["Priya"], "The layout recovers the visible person and excludes the person outside the frame")
                let person = DescriptionPerson(mention: "Priya's wrists", count: 1, appearance: nil)
                let detected = DescriptionCast.characters(in: draft.frames[0].description, detected: [person], known: [], group: id)
                try expect(detected.map(\.name) == ["Priya"], "A model mention of a body part keeps the owner's identity")
                let shoulder = "Over Priya’s shoulder, the desk is visible."
                try expect(DescriptionCast.personName(from: "Over Priya’s shoulder") == "Priya" &&
                           DescriptionCast.missingPossessors(in: shoulder, placed: detected, group: id).isEmpty,
                           "A camera preposition cannot become part of a second actor's name")
            }),
            ("25 named pursuit has a single direction", {
                let links = DescriptionBlocking.namedFollowers(in: "Remy runs after Val along the path.", names: ["Remy", "Val"])
                try expect(links == [0: 1], "The pursued actor does not start a reverse follow link")
            }),
        ]
        var failures = 0
        for (name, check) in checks where filter.map({ name.hasPrefix($0) }) ?? true {
            do {
                try await check()
                print("PASS \(name)")
            } catch {
                failures += 1
                print("FAIL \(name) — \(error.localizedDescription)")
            }
        }
        try expect(failures == 0, "\(failures) layout regression checks failed")
    }
}
