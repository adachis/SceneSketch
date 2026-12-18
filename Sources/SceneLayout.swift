import Foundation
import os

struct LayoutSlot: Sendable {
    let name: String
    let options: [String]
    var labels: [String: String] = [:]
    var sharedMenu: String?
    var selector: String? = nil
    var optionsByAnswer: [String: [String]] = [:]

    init(_ name: String, _ options: [String]) {
        self.name = name
        var seen = Set<String>()
        self.options = options.filter { seen.insert($0).inserted }
    }

    init(_ name: String, selector: LayoutSlot, optionsByAnswer: [String: [String]]) {
        self.init(name, [])
        self.selector = selector.name
        self.optionsByAnswer = optionsByAnswer.mapValues { options in
            var seen = Set<String>()
            return options.filter { seen.insert($0).inserted }
        }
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
                resolved.sharedMenu = slot.sharedMenu.map { $0 + " (" + answer + ")" }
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
    func choose(context: String, slots: [LayoutSlot], scratchpad: Bool, question: String) async throws -> [String]
    func chooseForCast(scene: String, groups: [LayoutQuestionGroup]) async throws -> [[String]]
}

extension SceneLayoutChoosing {
    func choose(context: String, slots: [LayoutSlot], scratchpad: Bool, question: String) async throws -> [String] {
        try await choose(context: context, slots: slots, scratchpad: scratchpad)
    }

    func chooseForCast(scene: String, groups: [LayoutQuestionGroup]) async throws -> [[String]] {
        var values: [[String]] = []
        for group in groups {
            let active = group.activeSlots
            let choices = active.isEmpty ? [] : try await choose(context: scene + "\n" + group.context, slots: active, scratchpad: false)
            values.append(choices)
        }
        return values
    }
}

struct LayoutPromptContext: Equatable, Sendable {
    let shotID: UUID
    let scene: String
    let shot: String
    var poses: [CatalogPoseInfo] = []

    static func == (left: Self, right: Self) -> Bool {
        left.shotID == right.shotID && left.scene == right.scene && left.shot == right.shot
    }

    @TaskLocal static var current: LayoutPromptContext?

    static let setRules = "Choose a physical stand-in for the screenplay location.  Match the space's main use before matching a single prop or fixture.  Reserve specialized sets for the activities they are built around.  A domestic kitchen is for preparing meals.  For an unavailable indoor workplace or gathering area, consider a spacious room with a clear floor and usable furniture.  For outdoor settings, use the production period to avoid conspicuously anachronistic roads, vehicles, or fixtures."
    static let castRules = """
    Stage the actor named in the question.  The whole shot identifies actors and resolves pronouns.  The actor's own action takes priority.  In "one person watches another leave," only the person leaving changes location.  Someone who trails a moving companion follows even if they move slowly.  A look or turn changes facing without moving the actor to another mark.  Keep the previous seat or standing mark unless the actor physically changes location.  Relative motion is measured on the set: someone driving a moving vehicle stays seated in the cabin.  A person watching someone leave can stay and face the person leaving.  Use following when the actor travels behind a person.  Use approaching when the actor travels toward a person or place in the shot.  Use fleeing for escape from a threat.  For an object transfer, show the prop with the person reaching out to pass it and with anyone explicitly shown accepting it.  If someone handles several objects, choose the one still in their hands or in the middle of being passed.  Someone who lowers or raises a prop still holds it.  A released object is absent from the hands after it has been put down or passed.  When depicting the decisive moment of a throw, include the object as it leaves the hands.  For pose, choose the body action that best fits both the selected posture and the actor's activity.
    """
    static let blockingRules = "Block the visible action.  Choose keep for an actor with a continuing pose and position.  Frame everybody involved in the action unless the screenplay names a tight insert or a viewpoint.  An over-the-shoulder shot foregrounds one specific observer.  An explicit POV is from the eyes of the viewer, who is off camera while the other actors and objects are visible.  A pronoun in the POV heading identifies the viewer.  Choose the performer or object visible to that viewer as the camera subject.  Use an interior view for indoor action."

    static let promptRules = """
    Set: match the location's main use.  Use specialized sets for their intended activity.  Substitute spacious rooms for unavailable interiors, and respect the period outdoors.
    Actor: stage the named actor at the decisive visible moment.  Use the actor's own action first, and the shot to resolve pronouns.  An observer can stay and face someone leaving.  Turns and looks do not move the actor.  Keep the previous mark unless they travel on the set.  Driving stays in the seat.  Following means traveling behind a companion, approaching means traveling toward a person or place, and fleeing means escaping danger.  Show props still held, being given or explicitly accepted, or leaving the hand in a throw.  Omit props already released.  Match the pose to the posture and action.
    Blocking: keep a continuing position.  Frame involved actors unless a tight insert or viewpoint is specified.  Over-shoulder foregrounds the observer.  Explicit POV uses the off-camera viewer's eyes and frames what they see.  Use an interior view for indoor action.
    """

}

enum SceneLayoutError: Error {
    case unavailableCatalog, invalidChoices, invalidScene
}

struct LayoutInferenceMetrics: Codable, Sendable {
    var turns = 0
    var generatedTokens = 0
    var maxTurnsPerCharacter = 0
    var promptTokens = 0
    var prefilledTokens = 0
    var cachedTokens = 0
    var prefillSeconds = 0.0
    var decodeSeconds = 0.0

    final class Counter: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: LayoutInferenceMetrics())

        func record(tokens: Int, turns: Int = 1) {
            value.withLock {
                $0.turns += turns
                $0.generatedTokens += tokens
            }
        }

        func recordPrompt(tokens: Int = 0, prefilled: Int, cached: Int = 0, since start: ContinuousClock.Instant) {
            let seconds = start.duration(to: .now).seconds
            value.withLock {
                $0.promptTokens += tokens
                $0.prefilledTokens += prefilled
                $0.cachedTokens += cached
                $0.prefillSeconds += seconds
            }
        }

        func recordDecode(since start: ContinuousClock.Instant) {
            let seconds = start.duration(to: .now).seconds
            value.withLock { $0.decodeSeconds += seconds }
        }

        func recordCharacter(turns: Int) {
            value.withLock { $0.maxTurnsPerCharacter = max($0.maxTurnsPerCharacter, turns) }
        }

        var snapshot: LayoutInferenceMetrics { value.withLock { $0 } }
    }

    @TaskLocal static var current: Counter?
}

private extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

struct SceneLayoutResult: Sendable {
    struct Shot: Sendable {
        let scene: JSONValue
        let size: CameraShot
        let seconds: Double
        var inference = LayoutInferenceMetrics()
    }

    var shots: [UUID: Shot] = [:]
    var looks: [UUID: JSONValue] = [:]
    var unavailablePinnedSets: Set<String> = []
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
        try await SceneLayoutModel.$promptCache.withValue(SceneLayoutModel.PromptCache()) {
            try await runDocument(document, ids: ids, replaceEdited: replaceEdited,
                                  castByFrame: castByFrame, progress: progress)
        }
    }

    private func runDocument(
        _ document: StoryboardDocument, ids: Set<UUID>, replaceEdited: UUID?,
        castByFrame: [UUID: Set<UUID>], progress: @Sendable (Int, Int) async -> Void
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
        let pinnedFrames = document.frames.filter { Scene3DHelper.hasPins($0.scene3D) }
        for frame in pinnedFrames + protected {
            let sceneID = frame.sceneID ?? frame.id
            if sets[sceneID] == nil, let setID = frame.scene3D?["set"]?["id"]?.stringValue {
                sets[sceneID] = catalog.set(for: setID)
            }
        }
        var previous: [UUID: JSONValue] = [:]
        var firstFrames: [UUID: StoryboardFrame] = [:]
        var sceneCast: [UUID: Set<UUID>] = [:]
        for frame in document.frames {
            let group = frame.sceneID ?? frame.id
            if firstFrames[group] == nil { firstFrames[group] = frame }
            let linked = castByFrame[frame.id] ?? Set(EntityTokens.mentioned(frame.description, entities: document.entities)
                .filter { $0.kind == .character }.map(\.id))
            sceneCast[group, default: []].formUnion(linked)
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

            let requiredSet = Scene3DHelper.hasPins(frame.scene3D) ? frame.scene3D?["set"]?["id"]?.stringValue : nil
            if let requiredSet, catalog.set(for: requiredSet) == nil {
                result.unavailablePinnedSets.insert(requiredSet)
                continue
            }
            await progress(result.shots.count + 1, frames.count)
            let start = ContinuousClock.now
            let metrics = LayoutInferenceMetrics.Counter()
            try await LayoutInferenceMetrics.$current.withValue(metrics) {
                let storyScene = frame.sceneID.flatMap { scenes[$0] }
                let location = storyScene?.locationID.flatMap { entities[$0] }
                let heading = storyScene?.title ?? ""
                let action = ShotEnrichmentPolicy.actionText(for: frame, entities: document.entities)
                let locationName = location?.name ?? ""
                let description = location?.description ?? ""
                let sceneNames = document.entities.filter { sceneCast[group]?.contains($0.id) == true }.map(\.name)
                let sceneContext = """
                Period: \(period.rawValue)
                Heading: \(heading)
                Location: \(locationName)
                Description: \(description)
                Scene cast: \(sceneNames.joined(separator: ", "))
                """
                let outsideLookingIn = SceneLayoutRules.matches(#"\boutside\b[^.!?]{0,120}\b(?:look\w*|view\w*)\s+(?:inside|in)\b"#,
                                                                 description.lowercased())
                let candidates = SceneLayoutRules.setCandidates(heading: heading, location: locationName, catalog: catalog,
                                                                includesInteriorView: outsideLookingIn)
                let set: CatalogSetInfo
                if let pinned = requiredSet.flatMap(catalog.set(for:)) { set = pinned }
                else if let prior = sets[group] { set = prior }
                else if let exact = candidates.exact { set = exact }
                else {
                    let firstAction = ShotEnrichmentPolicy.actionText(for: firstFrames[group] ?? frame, entities: document.entities)
                    let task = """
                    \(LayoutPromptContext.setRules)
                    Period: \(period.rawValue)
                    Heading: \(heading)
                    Location: \(locationName)
                    Description: \(description)
                    First shot: \(String(firstAction.prefix(900)))
                    """ + (outsideLookingIn ? "\nConsider an interior set that shows the action through its exterior opening." : "")
                    // Put catalog matches first and leave the final choice to the model.
                    let options = candidates.options
                    let ranked = SceneLayoutRules.rank(options.map { ($0.id, $0.tags ?? []) },
                                                       action: locationName + " " + (location?.description ?? heading),
                                                       limit: candidates.options.count)
                    let bySize = options.sorted { left, right in
                        let leftArea = (left.size?.first ?? 0) * (left.size?.last ?? 0)
                        let rightArea = (right.size?.first ?? 0) * (right.size?.last ?? 0)
                        return leftArea == rightArea ? left.id < right.id : leftArea > rightArea
                    }
                    let natural = options.filter { candidate in
                        period == .fantasy && candidate.interior == false &&
                            (candidate.tags ?? []).contains(where: { ["wilderness", "woods", "meadow"].contains($0) })
                    }
                    var slot = LayoutSlot("set", ranked + natural.map(\.id) + bySize.map(\.id))
                    slot.labels = Dictionary(uniqueKeysWithValues: candidates.options.map { set in
                        let marks = (set.spots ?? []).prefix(7).map {
                            Scene3DHelper.humanLabel($0.id.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression))
                        }
                        return (set.id, "\(set.name) (\(marks.joined(separator: ", ")))")
                    })
                    let promptContext = LayoutPromptContext(shotID: frame.id, scene: sceneContext, shot: "First shot: " + String(firstAction.prefix(900)))
                    let values = try await LayoutPromptContext.$current.withValue(promptContext) {
                        try await choices(context: task, slots: [slot], scratchpad: false,
                                          question: outsideLookingIn ? "Choose a set. Consider showing the interior through an exterior opening." : "Choose a set.")
                    }
                    let selected = values[0]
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
                let cast = characters.enumerated().map { "person_\($0.offset + 1): \($0.element.name)" }.joined(separator: ", ")
                let spots = (set.spots ?? []).map(\.id).joined(separator: ", ")
                let promptContext = LayoutPromptContext(shotID: frame.id, scene: sceneContext + "\nSet: \(set.name)\nSpots: \(spots)",
                                                        shot: "People: \(cast)\nShot: \(String(action.prefix(1100)))",
                                                        poses: catalog.poses.filter { SceneLayoutRules.periodAllows(tags: $0.layoutTags, period: period) })
                let shot = try await LayoutPromptContext.$current.withValue(promptContext) {
                    try await layoutShot(
                        frame: frame, set: set, characters: characters, action: action, period: period,
                        previous: previous[group]?["set"]?["id"] == .string(set.id) ? previous[group] : nil,
                        setSubstitution: setSubstitution, looks: document.characterLooks.merging(result.looks) { _, generated in generated }
                    )
                }
                try Task.checkCancellation()
                let time = start.duration(to: .now).components
                let seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
                result.shots[frame.id] = .init(scene: shot.0, size: shot.1, seconds: seconds, inference: metrics.snapshot)
                if previous[group]?["set"]?["id"] != .string(set.id) { previous[group] = nil }
                remember(shot.0, in: group)
            }
        }
        return result
    }

    func choices(context: String, slots: [LayoutSlot], scratchpad: Bool, question: String) async throws -> [String] {
        let group = LayoutQuestionGroup(context: context, slots: slots)
        let active = group.activeSlots
        let values = active.isEmpty ? [] : try await model.choose(context: context, slots: active, scratchpad: scratchpad, question: question)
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
        let existing = frame.scene3D.map { Scene3DHelper.canonicalizeCastIDs($0, lowercase: true) }
        let pinnedCast = Scene3DHelper.pinnedMembers(in: existing, list: "cast")
        let pinnedProps = Scene3DHelper.pinnedMembers(in: existing, list: "props")
        let pinnedIDs = Set(pinnedCast.compactMap { $0["id"]?.stringValue })
        let pinnedByID = Dictionary(pinnedCast.compactMap { actor in actor["id"]?.stringValue.map { ($0, actor) } },
                                    uniquingKeysWith: { first, _ in first })
        let pinnedPropIDs = Set(pinnedProps.compactMap { $0["id"]?.stringValue })
        let names = characters.map(\.name)
        let sexes = characters.map { looks[$0.id]?["sex"]?.stringValue }
        let actorActions = SceneLayoutRules.actorActions(names, in: action, sexes: sexes)
        let decisions = try await characterChoices(action: action, characters: characters, codes: codes, set: set,
                                                   poses: validPoses, props: validProps, priorCast: priorCast.merging(pinnedByID) { _, pin in pin }, actorActions: actorActions)
        let staticCandidates = SceneLayoutRules.rank(
            validProps.filter { prop in
                let name = prop.id.dropFirst(5).split(separator: "_").first.map(String.init) ?? ""
                return !pinnedPropIDs.contains(prop.id) && !spots.contains { $0.id.hasPrefix(name + "_") && ["seat", "bed", "table", "counter", "ladder"].contains($0.kind ?? "") }
            }.map { ($0.id, $0.layoutTags) }, action: action, limit: 4, threshold: 13
        )
        let namePatterns = names.map { SceneLayoutRules.namePattern($0, among: names) }
        let lowerAction = action.lowercased()
        let lookOutPattern = #"\b(?:look\w* out|peer\w* out|watch\w*|lean\w* at)[^.]{0,130}\b(?:window|yard)\b"#
        let actorOutsidePattern = #"\b(?:stand\w*|press\w*|wait\w*|lean\w*)[^.]{0,40} outside (?:of )?(?:the |a )?window\b"#
        let outsideView = SceneLayoutRules.matches(#"\b(?:from|viewed from) outside\b"#, lowerAction)
            && SceneLayoutRules.matches(#"\bwindow\b"#, lowerAction)
        let lookingOut = actorActions.indices.map { index in
            decisions[index].facing.hasPrefix("window:")
                && SceneLayoutRules.matches(lookOutPattern, actorActions[index].lowercased())
        }
        let movements = decisions.map(\.movement)
        let motionActions = actorActions.map { $0.isEmpty && characters.count == 1 ? lowerAction : $0.lowercased() }
        let driverWindow = windows.first { $0.hasPrefix("driver_") }
        let windowViewers = actorActions.map {
            SceneLayoutRules.matches(#"\b(?:look\w*|gaz\w*|peer\w*) (?:out|through) (?:the )?driver(?:['’]s)? window\b"#,
                                     $0.lowercased())
        }
        let outsideViewers = Set(windowViewers.indices.compactMap { index in
            outsideView && driverWindow != nil && windowViewers[index] ? decisions[index].facing : nil
        })
        var locked = pinnedIDs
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
            let decision = decisions[index]
            let window = decision.facing.hasPrefix("window:") ? String(decision.facing.dropFirst("window:".count)) : nil
            let windowMark = spots.first { $0.id == (window ?? windows.first) && $0.sides?.contains("inside") == true }?.id
            let seated = decision.posture == .sitting && decision.pose.id != "pose.sit_floor"
            let bed = spots.first { $0.kind == "bed" }
            let onBed = (decision.posture == .lying && !SceneLayoutRules.matches(#"\b(?:floor|ground)\b"#, lowerAction)) ||
                (seated && (decision.pose.id == "pose.sit_bed_edge" || previousSpot?.kind == "bed"))
            let specificSpot = (onBed ? bed?.id : nil)
                ?? (seated ? SceneLayoutRules.specificSpot(localAction: localAction, in: spots) : nil)
                ?? (actorOutside || lookingOut[index] || (outsideView && names.count == 1) ? windowMark : nil)
            let explicitSeat = seated && SceneLayoutRules.matches(
                #"\b(?:bench|chair|stool|booth|couch|sofa|bed|mattress|rock|boulder|table|steps|stairs)\b"#, lowerAction)
            let canStay = canKeep && movements[index] == .staying &&
                (specificSpot == nil || specificSpot == previousSpot?.id) &&
                (!explicitSeat || wasSeated || ["seat", "bed"].contains(previousSpot?.kind ?? ""))
            let key = character.id.uuidString.lowercased()
            if canStay && !pinnedIDs.contains(key) { locked.insert(key) }
            let availableSeats = SceneLayoutBlocking.seatSpots(in: spots, for: lowerAction)
            let actionMarks = spots.filter {
                $0.kind != "seat" && $0.kind != "bed" && (set.interior != true || $0.kind != "yard")
                    && ($0.kind != "counter" || decision.pose.id == "pose.lean_counter")
            }
            let spotOptions: [String]
            if canStay || pinnedIDs.contains(key) { spotOptions = ["keep"] }
            else if let specificSpot { spotOptions = [specificSpot] }
            else if seated && !availableSeats.isEmpty {
                let primarySeats = Array(availableSeats.prefix(min(2, availableSeats.count))).map(\.id)
                spotOptions = primarySeats
            } else { spotOptions = actionMarks.isEmpty ? (spotIDs.isEmpty ? ["center"] : spotIDs) : actionMarks.map(\.id) }

            let otherIndices = names.indices.filter { $0 != index }
            let moves = movements[index] != .staying && !pinnedIDs.contains(key)
            let destination = moves ? SceneLayoutBlocking.destination(in: motionActions[index], spots: spots) : nil
            let facesPeer = otherIndices.contains { decisions[index].facing == codes[$0] }
            let motionOptions = moves && (!facesPeer || movements[index] != .approaching)
                ? [destination, "none"].compactMap { $0 } + spotIDs : ["none"]
            let namedPeer = otherIndices.first { SceneLayoutRules.matches(namePatterns[$0] + #"(?!['’]s)"#, lowerAction) }
            let facingPeer = otherIndices.first { decisions[index].facing == codes[$0] }
            func targets(_ preferred: [Int], prefix: String) -> [String] {
                (preferred + [namedPeer, facingPeer].compactMap { $0 } + otherIndices).map { prefix + ":" + codes[$0] }
            }
            let relation: [String]
            if moves && movements[index].departs {
                let observers = otherIndices.filter { decisions[$0].facing == code }
                relation = targets(observers, prefix: "leaving_from") + (observers.isEmpty ? ["leaving_from:set"] : [])
            } else if moves && movements[index] == .following {
                relation = targets([], prefix: "follows")
            } else if moves && movements[index] == .passing {
                relation = targets([], prefix: "leads")
            } else {
                relation = ["none"]
            }
            let label = "\(code) (\(character.name))"
            castContext.append("\(label): \(decision.posture.rawValue), \(movements[index].rawValue), faces \(decision.facing)" +
                (canKeep ? "; prior " + (priorAt?["spot"]?.stringValue ?? "on set") : "") +
                (localAction.isEmpty || localAction == action ? "" : "; " + String(localAction.prefix(140))))
            var destinationSlot = LayoutSlot("\(code) destination" + (destination.map { " (stated: " + $0 + ")" } ?? ""), motionOptions)
            destinationSlot.sharedMenu = "Marks"
            var spotSlot = LayoutSlot("\(label) spot (keep when unchanged)", spotOptions)
            spotSlot.sharedMenu = "Marks"
            slots += [
                spotSlot,
                destinationSlot,
                LayoutSlot("\(label) movement relation", relation.isEmpty ? ["none"] : relation),
            ]
        }
        for propID in staticCandidates {
            var propSlot = LayoutSlot("Place \(propID) (omit if held, absent, or incidental)", ["omit", "center"] + spotIDs)
            propSlot.sharedMenu = "Marks"
            slots.append(propSlot)
        }

        let lowered = action.lowercased()
        let cameraOutside = SceneLayoutRules.matches(#"\b(?:(?:from|viewed from) outside|outside (?:the house|the car).{0,100}looking inside)\b"#, lowered)
        let cue = SceneLayoutRules.cameraCue(in: lowered, names: names)
        let namedShoulder = cue?.size == .shoulder ? cue?.anchor : nil
        let namedEyes = cue?.size == .pov ? cue?.anchor : nil
        let pronounViewer: Int? = {
            let sex: String
            if SceneLayoutRules.matches(#"^\s*her (?:pov|point of view)\s*(?:--|—|:)"#, lowered) { sex = "female" }
            else if SceneLayoutRules.matches(#"^\s*his (?:pov|point of view)\s*(?:--|—|:)"#, lowered) { sex = "male" }
            else { return nil }
            let matches = characters.indices.filter { looks[characters[$0].id]?["sex"] == .string(sex) }
            return matches.count == 1 ? matches.first : nil
        }()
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
            sideOptions = (namedEyes ?? pronounViewer).map { ["pov:" + codes[$0]] } ?? codes.map { "pov:" + $0 }
        } else if characters.count == 1 && lookingOut.first == true && !windows.isEmpty {
            sideOptions = ["through_window"]
        } else {
            let observer = cue.flatMap { $0.explicit ? nil : "over_shoulder:" + codes[$0.anchor] }
            sideOptions = ["front", "behind"] + (windows.isEmpty ? [] : ["through_window"])
                + (frame.layoutShotSize == nil ? observer.map { [$0] } ?? [] : [])
        }
        slots += [
            LayoutSlot("camera shot size", sizes.map { Scene3DHelper.sceneShotString(for: $0) }),
            LayoutSlot("camera subject", codes + ["set"] + codes.map { $0 + ".hands" } + spotIDs.map { "spot:" + $0 }),
            LayoutSlot("camera side", sideOptions),
        ]
        let spotContext = spots.map { "\($0.id) (\($0.kind ?? "mark"))" }.joined(separator: ", ")
        let context = """
        \(LayoutPromptContext.blockingRules)
        Period: \(period.rawValue)
        Set: \(set.name)
        Spots: \(spotContext)
        Cast:
        \(castContext.joined(separator: "\n"))
        Action: \(String(action.prefix(1100)))
        """
        let selected = try await choices(context: context, slots: slots, scratchpad: scratchpad,
                                         question: "Block the shot.\nCast positions and intent:\n" + castContext.joined(separator: "\n"))
        var cast: [JSONValue] = []
        var props = pinnedProps
        var held = Set(pinnedCast.flatMap { ($0["hold"]?.objectValue ?? [:]).values.compactMap(\.stringValue) })
        let substitutions = [setSubstitution].compactMap { $0 }
        let all = selected
        func id(for code: String) -> String? { charactersByCode[code]?.id.uuidString.lowercased() }
        func at(_ spot: CatalogSpotInfo) -> JSONValue {
            var value: [String: JSONValue] = ["spot": .string(spot.id)]
            let side = set.interior == true ? "inside" : "outside"
            if spot.sides?.contains(side) == true { value["side"] = .string(side) }
            return .object(value)
        }

        // Reserve the pinned and continuing marks before assigning any new positions.
        let currentIDs = Set(characters.map { $0.id.uuidString.lowercased() })
        let returning = priorCast.filter { !currentIDs.contains($0.key) || locked.contains($0.key) }
        let reservations = pinnedCast + pinnedProps
        var occupied = Set((Array(returning.values) + reservations).compactMap { $0["at"]?["spot"]?.stringValue })
        let pinnedPoints = reservations.compactMap { SceneLayoutBlocking.position($0["at"], in: spots) }
        var reservedPoints = pinnedPoints
        let keepsPins = !reservations.isEmpty
        func isFree(_ placement: JSONValue) -> Bool {
            if let spot = placement["spot"]?.stringValue, occupied.contains(spot) { return false }
            guard let point = SceneLayoutBlocking.position(placement, in: spots) else { return false }
            return reservedPoints.allSatisfy { hypot(point.x - $0.x, point.z - $0.z) >= 0.55 }
        }
        func reserve(_ placement: JSONValue) {
            if let spot = placement["spot"]?.stringValue { occupied.insert(spot) }
            if keepsPins, let point = SceneLayoutBlocking.position(placement, in: spots) { reservedPoints.append(point) }
        }
        func freePosition(index: Int, spacing: Double) -> JSONValue {
            let origin = SceneLayoutBlocking.at(SIMD3(Double(index) * spacing, 0, 0))
            guard keepsPins, !isFree(origin) else { return origin }
            let width = max(0.3, (set.size?.first ?? 8) / 2 - 0.25)
            let depth = max(0.3, (set.size?.last ?? 8) / 2 - 0.25)
            for x in stride(from: -width, through: width, by: 0.6) {
                for z in stride(from: -depth, through: depth, by: 0.6) {
                    let point = SceneLayoutBlocking.at(SIMD3(x, 0, z))
                    if isFree(point) { return point }
                }
            }
            return origin
        }
        for (index, character) in characters.enumerated() {
            let key = character.id.uuidString.lowercased()
            if let pin = pinnedByID[key] {
                cast.append(pin)
                continue
            }
            let values = Array(all[(index * 3)..<(index * 3 + 3)])
            let decision = decisions[index]
            let selectedSpot = spots.first { $0.id == values[0] }
            let needsSeat = decision.posture == .sitting && decision.pose.id != "pose.sit_floor"
            let preferred = needsSeat ? SceneLayoutBlocking.seatSpots(in: spots, for: actorActions[index].lowercased())
                : spots.filter { $0.kind != "seat" && $0.kind != "bed" }
            let fallback = preferred.first { isFree(at($0)) } ?? spots.first { isFree(at($0)) }
            let chosenSpot = selectedSpot.flatMap { isFree(at($0)) ? $0 : fallback } ?? fallback
            let placement: JSONValue
            if values[0] == "keep", let priorAt = priorCast[key]?["at"],
               let priorPoint = SceneLayoutBlocking.position(priorAt, in: spots),
               pinnedPoints.allSatisfy({ hypot(priorPoint.x - $0.x, priorPoint.z - $0.z) >= 0.55 }) {
                placement = priorAt
            }
            else if let spot = chosenSpot {
                locked.remove(key)
                if spot.kind == "window", spot.sides?.contains("outside") == true,
                   (outsideViewers.contains(codes[index]) || SceneLayoutRules.matches(actorOutsidePattern, actorActions[index].lowercased())) {
                    placement = .object(["spot": .string(spot.id), "side": .string("outside")])
                } else if spot.kind == "window", spot.sides?.contains("inside") == true, outsideView {
                    placement = .object(["spot": .string(spot.id), "side": .string("inside")])
                } else {
                    placement = at(spot)
                }
            } else {
                placement = freePosition(index: index, spacing: 0.75)
                locked.remove(key)
            }
            reserve(placement)

            let movement = values[1] == "none" ? nil : values[1]
            let relation = values[2].split(separator: ":", maxSplits: 1)
            let peer = relation.count == 2 ? id(for: String(relation[1])) : nil
            let departure = relation.first == "leaving_from"
            var face = id(for: decision.facing) ?? decision.facing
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
            }
            cast.append(.object(member))
        }

        cast += pinnedCast.filter { member in
            guard let id = member["id"]?.stringValue else { return false }
            return !currentIDs.contains(id)
        }
        let staticStart = characters.count * 3
        for (index, propID) in staticCandidates.enumerated() where !held.contains(propID) {
            let spot = all[staticStart + index]
            guard spot != "omit" else { continue }
            let picked = spots.first { $0.id == spot }.map(at)
            let placement = picked.flatMap { !keepsPins || isFree($0) ? $0 : nil }
                ?? freePosition(index: index, spacing: 0.35)
            if keepsPins && !isFree(placement) { continue }
            if keepsPins { reserve(placement) }
            props.append(.object(["id": .string(propID), "at": placement]))
        }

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
            else if !codes.contains(subject) || subject == codes[anchor] {
                if gaze.hasPrefix("spot:") { subject = gaze }
                else if let target = codes.first(where: { $0 != codes[anchor] && id(for: $0) == gaze }) { subject = target }
                else if codes.count == 2 && (subject == "set" || subject == codes[anchor] || subject == codes[anchor] + ".hands"),
                        let peer = codes.first(where: { $0 != codes[anchor] }) { subject = peer }
            }
            if subject == cast[anchor]["at"]?["spot"]?.stringValue.map({ "spot:" + $0 }) {
                subject = codes[anchor]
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
            }
        }
        SceneLayoutBlocking.resolve(in: &cast, set: set, locked: locked)
        var camera = camera(size: requestedSize, subject: subject, side: side, cast: cast, id: id)
        if !outsideView, frame.layoutShotSize == nil, requestedSize == .wide || requestedSize == .medium,
           let index = codes.firstIndex(of: subject), let anchor = id(for: subject),
           let position = SceneLayoutBlocking.position(cast[index]["at"], in: spots),
           decisions[index].facing.hasPrefix("opening:"),
           let opening = set.openings?.first(where: {
               $0.kind == "window" && "opening:" + $0.id == decisions[index].facing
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
        if existing?["camera"]?["pinned"] == .bool(true) {
            root["camera"] = existing?["camera"]
            root["focus"] = existing?["focus"]
        }
        let scene = Scene3DHelper.canonicalizeCastIDs(.object(root), lowercase: true)
        guard validate(scene, set: set) else { throw SceneLayoutError.invalidScene }
        let size = scene["camera"]?["shot"]?.stringValue.map(Scene3DHelper.cameraShot(from:)) ?? requestedSize
        return (scene, size)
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
