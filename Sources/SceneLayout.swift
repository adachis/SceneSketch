import Foundation
import os

struct LayoutSlot: Sendable {
    let name: String
    let options: [String]
    var labels: [String: String] = [:]
    var preferences: [String: Float] = [:]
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
                resolved.preferences = slot.preferences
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

    func trace(_ values: [String]) {
        guard LayoutDecisionTrace.enabled else { return }
        var answers: [String: String] = [:]
        for (slot, value) in zip(slots, values) {
            let options = slot.options(after: answers).map { option in
                let preference = slot.preferences[option, default: 0]
                return preference == 0 ? option : "\(option) (\(preference))"
            }
            LayoutDecisionTrace.write("\(slot.name) → \(value) | \(options.joined(separator: ", "))")
            answers[slot.name] = value
        }
    }
}

enum LayoutDecisionTrace {
    static let enabled = ProcessInfo.processInfo.environment["SCENESKETCH_LAYOUT_TRACE"] == "1"

    static func write(_ message: String) {
        guard enabled else { return }
        FileHandle.standardError.write(Data("layout: \(message)\n".utf8))
    }
}

protocol SceneLayoutChoosing: Sendable {
    func choose(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String]
    func chooseForCast(scene: String, groups: [LayoutQuestionGroup]) async throws -> [[String]]
    func people(in description: String) async throws -> [DescriptionPerson]
}

extension SceneLayoutChoosing {
    func people(in description: String) async throws -> [DescriptionPerson] { [] }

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

enum SceneLayoutError: Error {
    case unavailableCatalog, invalidChoices, invalidScene

    static func message(_ error: Error) -> String {
        if let modelError = error as? ModelError { return modelError.localizedDescription }
        if case SceneLayoutError.unavailableCatalog = error { return L("The 3D catalog couldn’t be opened.") }
        return L("The shot couldn’t be laid out.  Try Lay out again.")
    }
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
    var failures: [UUID: String] = [:]
}

struct SceneLayout: Sendable {
    let catalog: Scene3DCatalog
    let model: any SceneLayoutChoosing
    var scratchpad = false
    var descriptionDriven = false

    func run(
        _ document: StoryboardDocument,
        ids: Set<UUID>,
        replaceEdited: UUID? = nil,
        castByFrame: [UUID: Set<UUID>] = [:],
        progress: @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async throws -> SceneLayoutResult {
        let cache = scratchpad ? nil : SceneLayoutModel.PromptCache()
        defer { cache?.finish() }
        return try await withTaskCancellationHandler {
            try await SceneLayoutModel.$promptCache.withValue(cache) {
                try await runDocument(document, ids: ids, replaceEdited: replaceEdited,
                                      castByFrame: castByFrame, progress: progress)
            }
        } onCancel: {
            cache?.finish()
        }
    }

    private func runDocument(
        _ document: StoryboardDocument, ids: Set<UUID>, replaceEdited: UUID?,
        castByFrame: [UUID: Set<UUID>], progress: @Sendable (Int, Int) async -> Void
    ) async throws -> SceneLayoutResult {
        guard !catalog.sets.isEmpty, !catalog.poses.isEmpty else { throw SceneLayoutError.unavailableCatalog }
        let frames = document.frames.filter { ids.contains($0.id) && (descriptionDriven || $0.scene3D == nil || $0.scene3DOrigin == .automatic || $0.id == replaceEdited) }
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
        for frame in descriptionDriven ? [] : pinnedFrames + protected {
            let sceneID = frame.sceneID ?? frame.id
            if sets[sceneID] == nil, let setID = frame.scene3D?["set"]?["id"]?.stringValue {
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
        var completed = 0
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

            completed += 1
            await progress(completed, frames.count)
            let keepsSet = descriptionDriven ? Scene3DHelper.requiresPinnedSet(frame.scene3D) : Scene3DHelper.hasPins(frame.scene3D)
            let requiredSet = keepsSet ? frame.scene3D?["set"]?["id"]?.stringValue : nil
            if let requiredSet, catalog.set(for: requiredSet) == nil {
                result.unavailablePinnedSets.insert(requiredSet)
                continue
            }
            let start = ContinuousClock.now
            let metrics = LayoutInferenceMetrics.Counter()
            do {
                try await LayoutInferenceMetrics.$current.withValue(metrics) {
                    let storyScene = frame.sceneID.flatMap { scenes[$0] }
                    let location = storyScene?.locationID.flatMap { entities[$0] }
                    let heading = descriptionDriven ? SceneLayoutRules.sceneHeading(storyScene) : (storyScene?.title ?? "")
                    let action = ShotEnrichmentPolicy.actionText(for: frame, entities: document.entities)
                    let locationName = location?.name ?? ""
                    let description = location?.description ?? ""
                    let outsideLookingIn = SceneLayoutRules.matches(#"\boutside\b[^.!?]{0,120}\b(?:look\w*|view\w*)\s+(?:inside|in)\b"#,
                                                                     description.lowercased())
                    let candidates = SceneLayoutRules.setCandidates(heading: heading, location: locationName, catalog: catalog,
                                                                    includesInteriorView: outsideLookingIn)
                    let hasLocation = !heading.isEmpty || !locationName.isEmpty
                    let set: CatalogSetInfo
                    if let pinned = requiredSet.flatMap(catalog.set(for:)) { set = pinned }
                    else if !descriptionDriven, let prior = sets[group] { set = prior }
                    else if let exact = candidates.exact { set = exact }
                    else {
                        let firstAction = descriptionDriven && !hasLocation ? action
                            : ShotEnrichmentPolicy.actionText(for: firstFrames[group] ?? frame, entities: document.entities)
                        let task = """
                        \(descriptionDriven && !hasLocation ? "Choose the set where the people or main action are physically located. A place they look at from another room is not the set. If the exact location is unavailable, use a set of the same kind: interior or exterior, natural terrain or built-up area. Prefer furniture that can physically support the described action over a similar name without that furniture. A scene at a bed needs a set with a bed." : "Choose a physical stand-in for the screenplay location.")  Match the space's main use before matching a single prop or fixture.  Reserve specialized sets for the activities they are built around.  A domestic kitchen is for preparing meals.  For an unavailable indoor workplace or gathering area, consider a spacious room with a clear floor and usable furniture.  For outdoor settings, use the production period to avoid conspicuously anachronistic roads, vehicles, or fixtures.
                        Period: \(period.rawValue)
                        Heading: \(heading)
                        Location: \(locationName)
                        Description: \(description)
                        First shot: \(String(firstAction.prefix(900)))
                        """ + (outsideLookingIn ? "\nConsider an interior set that shows the action through its exterior opening." : "")
                        // Put catalog matches first and leave the final choice to the model.
                        let options = candidates.options
                        let ranked = SceneLayoutRules.rank(options.map { ($0.id, $0.tags ?? []) },
                                                           action: descriptionDriven && !hasLocation ? action : locationName + " " + (location?.description ?? heading),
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
                        let namedRooms = descriptionDriven && !hasLocation
                            ? SceneLayoutRules.namedRooms(in: action, options: options) : []
                        var slot = LayoutSlot("set", namedRooms + ranked + natural.map(\.id) + bySize.map(\.id))
                        if descriptionDriven && !hasLocation {
                            slot.preferences = SceneLayoutRules.setPreferences(in: action, options: options, namedRooms: namedRooms)
                        }
                        slot.labels = Dictionary(uniqueKeysWithValues: candidates.options.map { set in
                            let marks = (set.spots ?? []).prefix(7).map {
                                Scene3DHelper.humanLabel($0.id.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression))
                            }
                            return (set.id, descriptionDriven ? set.layoutDescription : "\(set.name) (\(marks.joined(separator: ", ")))")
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
                    var characters = document.entities.filter { entity in
                        entity.kind == .character && (explicitCast?.contains(entity.id)
                            ?? ((linked.contains(entity.id) || named.contains(entity.name.normalizedName)) &&
                                (!descriptionDriven || DescriptionCast.presentMention(of: entity.name, in: action) != nil)))
                    }
                    if descriptionDriven && explicitCast == nil && !action.isEmpty {
                        let detected: [DescriptionPerson]
                        do { detected = try await model.people(in: action) }
                        catch SceneLayoutError.invalidChoices { detected = [] }
                        let library = document.entities.filter { $0.kind == .character }
                        for person in detected {
                            let name = DescriptionCast.personName(from: person.mention)
                            if let entity = library.first(where: { $0.name.normalizedName == name.normalizedName }),
                               DescriptionCast.presentMention(of: name, in: action) != nil,
                               !characters.contains(where: { $0.id == entity.id }) {
                                characters.append(entity)
                            }
                        }
                        characters = DescriptionCast.characters(in: action, detected: detected, known: characters, group: group)
                        characters += DescriptionCast.missingPossessors(in: action, placed: characters, group: group)
                    }
                    for character in characters where result.looks[character.id] == nil {
                        let canRefresh = document.automaticCharacterLookIDs.contains(character.id) && !protectedCast.contains(character.id)
                        if canRefresh || document.characterLooks[character.id] == nil {
                            result.looks[character.id] = SceneLayoutRules.look(for: character, period: period)
                        }
                    }
                    let shot = try await layoutShot(
                        frame: frame, set: set, characters: characters, action: action, period: period,
                        previous: previous[group]?["set"]?["id"] == .string(set.id) ? previous[group] : nil,
                        setSubstitution: setSubstitution, looks: document.characterLooks.merging(result.looks) { _, generated in generated },
                        unlisted: Set(characters.map(\.id)).subtracting(entities.keys)
                    )
                    try Task.checkCancellation()
                    let time = start.duration(to: .now).components
                    let seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
                    result.shots[frame.id] = .init(scene: shot.0, size: shot.1, seconds: seconds, inference: metrics.snapshot)
                    if previous[group]?["set"]?["id"] != .string(set.id) { previous[group] = nil }
                    remember(shot.0, in: group)
                }
            } catch {
                if !descriptionDriven || error is CancellationError { throw error }
                result.failures[frame.id] = SceneLayoutError.message(error)
            }
        }
        return result
    }

    func choices(context: String, slots: [LayoutSlot], scratchpad: Bool) async throws -> [String] {
        let group = LayoutQuestionGroup(context: context, slots: slots)
        let active = group.activeSlots
        let values = active.isEmpty ? [] : try await model.choose(context: context, slots: active, scratchpad: scratchpad)
        let resolved = try group.resolving(values)
        group.trace(resolved)
        return resolved
    }

    private func layoutShot(
        frame: StoryboardFrame, set: CatalogSetInfo, characters: [StoryEntity],
        action: String, period: ProductionPeriod, previous: JSONValue?, setSubstitution: JSONValue?,
        looks: [UUID: JSONValue], unlisted: Set<UUID>
    ) async throws -> (JSONValue, CameraShot) {
        LayoutDecisionTrace.write("shot \(action)")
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
        let oldSet = existing?["set"]?["id"]?.stringValue.flatMap(catalog.set(for:))
        let pinnedCast = Scene3DHelper.pinnedMembers(in: existing, list: "cast").map { member in
            guard descriptionDriven, let oldSet, oldSet.id != set.id,
                  var fields = member.objectValue,
                  let origin = SceneLayoutBlocking.position(member["at"], in: oldSet.spots ?? []),
                  let facing = member["facing"]?["toward"]?.stringValue, facing.hasPrefix("spot:") else { return member }
            let mark = String(facing.dropFirst("spot:".count))
            let target = SceneLayoutBlocking.position(.object(["spot": .string(mark)]), in: oldSet.spots ?? [])
            let direction = target.flatMap { SceneLayoutBlocking.direction(from: origin, to: $0) }
            // A free placement can move between sets. Keep its world-space heading.
            fields["facing"] = direction.map(SceneLayoutBlocking.facing) ?? .object(["yaw": .double(0)])
            return .object(fields)
        }
        let pinnedProps = Scene3DHelper.pinnedMembers(in: existing, list: "props")
        let pinnedIDs = Set(pinnedCast.compactMap { $0["id"]?.stringValue })
        let pinnedByID = Dictionary(pinnedCast.compactMap { actor in actor["id"]?.stringValue.map { ($0, actor) } },
                                    uniquingKeysWith: { first, _ in first })
        let pinnedPropIDs = Set(pinnedProps.compactMap { $0["id"]?.stringValue })
        let names = characters.map(\.name)
        let cue = SceneLayoutRules.cameraCue(in: action, names: names)
        let sexes = characters.map { looks[$0.id]?["sex"]?.stringValue }
        let actorActions = SceneLayoutRules.actorActions(names, in: action, sexes: sexes, descriptionDriven: descriptionDriven)
        let anchorCues = actorActions.map { local -> ScenePlacementCue? in
            guard descriptionDriven else { return nil }
            if let cue = ScenePlacementCue.find(in: local, set: set) { return cue }
            if SceneLayoutRules.matches(#"(?i)\b(?:steps?|stairs|treads?|stairway)\b"#, action),
               let cue = local.range(of: #"(?i)\bat the (?:top|bottom)(?!\s+of\b)(?=\s*(?:[.!?;,]|$))"#,
                                     options: .regularExpression) {
                return ScenePlacementCue.find(in: local.replacingCharacters(in: cue, with: String(local[cue]) + " of the steps"),
                                              set: set)
            }
            let pronoun = #"\b(on|in|at|beside|next to|near|behind|in front of)\s+(?:it|that|the same one)\b"#
            guard let range = local.range(of: pronoun, options: [.caseInsensitive, .regularExpression]) else { return nil }
            let references = Set((set.geometry?.features ?? []).filter {
                LayoutGeometry.mentions($0.label, in: action)
            }.map(\.label))
            guard references.count == 1, let reference = references.first,
                  let connector = local[range].range(of: #"\s+(?:it|that|the same one)$"#, options: .regularExpression) else { return nil }
            let explicit = local.replacingCharacters(in: connector, with: " the " + reference)
            return ScenePlacementCue.find(in: explicit, set: set)
        }
        let groupTargets = descriptionDriven ? actorActions.enumerated().map {
            DescriptionBlocking.groupTarget(for: $0.offset, names: names, activity: $0.element)
        } : names.map { _ in [Int]() }
        var roles = descriptionDriven ? DescriptionBlocking.roles(in: action, names: names)
            : names.map { _ in DescriptionBlocking.Role() }
        if descriptionDriven, characters.count == 2 {
            let holders = actorActions.indices.filter {
                SceneLayoutRules.matches(SceneLayoutRules.liftingAbove + SceneLayoutRules.overheadGroup, actorActions[$0].lowercased())
            }
            if holders.count == 1, let holder = holders.first {
                roles[holder].peer = 1 - holder
                roles[holder].reachesPeer = true
            }
        }
        if descriptionDriven, characters.count == 2, actorActions.allSatisfy({
            SceneLayoutRules.matches(#"\b(?:hug|hugs|hugging|hugged|embrac(?:e|es|ed|ing))\b"#, $0)
        }) {
            for index in roles.indices where roles[index].peer == nil {
                roles[index].peer = 1 - index
                roles[index].gesture = "hug"
            }
        }
        for index in roles.indices where roles[index].posture == nil && !groupTargets[index].isEmpty {
            let local = actorActions[index].lowercased()
            if !SceneLayoutRules.seatedActivity(in: local) &&
               !SceneLayoutRules.matches(#"\b(?:crouch\w*|kneel\w*|lying|lies|lay|reclin\w*)\b"#, local) {
                roles[index].posture = .standing
                roles[index].addressingGroup = true
            }
        }
        var vehicleSeats: [String?]? = nil
        if descriptionDriven && spotIDs.contains("driver_seat") {
            var seats = SceneLayoutRules.vehicleSeats(names: names, activities: actorActions, action: action)
            if seats.count == 2, seats.allSatisfy({ $0 == nil }),
               let child = characters.indices.first(where: { (looks[characters[$0].id]?["age"]?.intValue ?? 35) < 13 }),
               (looks[characters[1 - child].id]?["age"]?.intValue ?? 35) >= 18 {
                seats[child] = "passenger_seat"
                seats[1 - child] = "driver_seat"
            }
            vehicleSeats = seats
        }
        if LayoutDecisionTrace.enabled {
            for (name, activity) in zip(names, actorActions) {
                LayoutDecisionTrace.write("actor \(name) clause: \(activity)")
            }
        }
        let decisions = try await characterChoices(action: action, characters: characters, codes: codes, set: set,
                                                   poses: validPoses, props: validProps, priorCast: priorCast.merging(pinnedByID) { _, pin in pin },
                                                   actorActions: actorActions, roles: roles, namedVehicleSeats: vehicleSeats,
                                                   anchorCues: anchorCues)
        let namePatterns = names.map { SceneLayoutRules.namePattern($0, among: names) }
        let verticalPartners: [Int?] = actorActions.enumerated().map { actor, local in
            guard descriptionDriven else { return nil }
            return names.indices.first { peer in
                actor != peer && SceneLayoutRules.matches(
                    DescriptionBlocking.verticalGaze + namePatterns[peer] + #"(?!['’]s)"#, local.lowercased()
                )
            }
        }
        let lowerAction = action.lowercased()
        let cameraDepth = descriptionDriven ? SceneLayoutRules.cameraDepth(in: action, names: names) : nil
        let propMentions = descriptionDriven
            ? SceneLayoutRules.propCandidates(in: action, catalog: validProps, includingFixtures: true) : []
        let namedProps = propMentions.map(\.id)
        var namedPropOwners: [String: Int] = [:]
        var sharedProps: [(id: String, holders: [Int])] = []
        if descriptionDriven && characters.count > 1 {
            let selectedProps = Dictionary(grouping: decisions.indices, by: { decisions[$0].prop?.id ?? "" })
            for mention in propMentions {
                let propID = mention.id
                guard let holders = selectedProps[propID], holders.count > 1 else { continue }
                if mention.shared {
                    sharedProps.append((propID, holders))
                    continue
                }
                let namedHolders = holders.filter { index in
                    SceneLayoutRules.propCandidates(in: actorActions[index], catalog: validProps).contains { $0.id == propID }
                }
                if namedHolders.count == 1, let owner = namedHolders.first,
                   roles[owner].gesture != "give" {
                    namedPropOwners[propID] = owner
                }
            }
        }
        let geometry = descriptionDriven ? set.geometry : nil
        let extraStools = anchorCues.contains { $0?.namesStool == true }
            ? geometry?.extraStoolPlacements(in: spots) ?? [] : []
        let namedSurfaces = geometry?.features.filter {
            ($0.label.contains("table") || $0.label.contains("counter") || ["desk", "bar", "island"].contains($0.label)) &&
                LayoutGeometry.mentions($0.label, in: lowerAction)
        } ?? []
        let setProps = Set(namedProps.filter { id in
            let label = LayoutGeometry.featureName(String(id.dropFirst("prop.".count)))
            return geometry?.features.contains { feature in
                feature.label == label || (id.hasPrefix("prop.chair_") && feature.label.hasSuffix(" chair"))
            } == true
        })
        let staticAction = descriptionDriven && SceneLayoutRules.matches(
            #"\b(?:sets? down|set(?:s|ting)? [^.!?]{0,40} down|puts? [^.!?]{0,40} down|on (?:its|the) top|rests? on|sits? on the (?:table|desk|counter))\b"#,
            lowerAction
        )
        let paperOnSurface = descriptionDriven && !namedSurfaces.isEmpty &&
            actorActions.contains(where: { SceneLayoutRules.paperWork(in: $0.lowercased()) }) &&
            !pinnedPropIDs.contains("prop.paper_sheet") && validProps.contains(where: { $0.id == "prop.paper_sheet" })
        let explicitStatic = namedProps.filter { id in
            !setProps.contains(id) && !pinnedPropIDs.contains(id) &&
                (staticAction || validProps.first(where: { $0.id == id })?.isHoldable == false)
        } + (paperOnSurface ? ["prop.paper_sheet"] : [])
        let rankedStatic = SceneLayoutRules.rank(
            validProps.filter { prop in
                let name = prop.id.dropFirst(5).split(separator: "_").first.map(String.init) ?? ""
                return !pinnedPropIDs.contains(prop.id) && !setProps.contains(prop.id) &&
                    !spots.contains { $0.id.hasPrefix(name + "_") && ["seat", "bed", "table", "counter", "ladder"].contains($0.kind ?? "") }
            }.map { ($0.id, $0.layoutTags) }, action: action, limit: 4, threshold: 13
        )
        var seenStatic = Set<String>()
        let staticCandidates = (explicitStatic + rankedStatic).filter { seenStatic.insert($0).inserted }
        let lookOutPattern = #"\b(?:look\w*|peer\w*|watch\w*|gaz\w*|lean\w*)[^.]{0,130}\b(?:window|yard)\b"#
        let actorOutsidePattern = #"\b(?:stand\w*|press\w*|wait\w*|lean\w*)[^.]{0,40} outside (?:of )?(?:the |a )?window\b"#
        let outsideView = SceneLayoutRules.matches(#"\b(?:from|viewed from) outside\b"#, lowerAction)
            && SceneLayoutRules.matches(#"\bwindow\b"#, lowerAction)
        let lookingOut = actorActions.indices.map { index in
            let facing = decisions[index].facing
            let matchesOpening = descriptionDriven && set.openings?.contains {
                $0.kind == "window" && facing == "opening:" + $0.id
            } == true
            return (facing.hasPrefix("window:") || matchesOpening) &&
                SceneLayoutRules.matches(lookOutPattern, actorActions[index].lowercased())
        }
        let namedFollowers = descriptionDriven ? DescriptionBlocking.namedFollowers(in: action, names: names) : [:]
        let movements = decisions.indices.map { index -> LayoutMovement in
            if namedFollowers[index] != nil { return .following }
            let selected = decisions[index].movement
            if selected == .following, names.count == 2, namedFollowers.values.contains(index) { return .approaching }
            return selected
        }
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
        var actorSpots: [[String]] = []
        var anchorPreferences: [[String: Float]] = []
        var spatialRelations: [Int: Int] = [:]
        var jointRelations: [SceneLayoutJointStaging.Relation] = []
        let supportKinds = Set(["seat", "bed", "table", "counter"])
        let supportMarks = spots.filter { supportKinds.contains($0.kind ?? "") || $0.id.contains("desk") }
        func furnitureMarks(_ furniture: String?) -> [CatalogSpotInfo] {
            guard let furniture else { return [] }
            return supportMarks.filter { $0.id.contains(furniture) || $0.kind == furniture }
        }
        let pairedAcross = characters.count == 2 && SceneLayoutRules.matches(
            #"\b(?:(?:across from|opposite) (?:one another|each other)|opposite ends)\b"#, lowerAction
        )
        let separationCue = #"\b(?:across|over|opposite sides of|other side of)\s+[^.!?;,]{1,55}"#
        let separationText = lowerAction.range(of: separationCue, options: .regularExpression).map { match in
            let phrase = lowerAction[match]
            let end = phrase.range(of: #"\s+(?:from|and|facing|while|with|toward)\b"#, options: .regularExpression)
            return end.map { String(phrase[..<$0.lowerBound]) } ?? String(phrase)
        }
        let furniture = geometry?.features.filter { feature in
            LayoutGeometry.mentions(feature.label, in: lowerAction) &&
                geometry?.marks.contains(where: { $0.id.hasPrefix("side:" + feature.node + ":") }) == true
        } ?? []
        let mentionedDividers = furniture.filter { feature in
            separationText.map { LayoutGeometry.mentions(feature.label, in: $0) } == true
        }
        let impliedDivider = pairedAcross || SceneLayoutRules.matches(
            #"\b(?:across from|opposite|(?:on |from )?(?:the )?other side|between them)\b"#, lowerAction
        )
        let marker = lowerAction.range(of: #"\bbetween (?:them|the two)\b"#, options: .regularExpression)
        let between = marker.map { String(lowerAction[..<$0.lowerBound].suffix(65)) }
        let betweenDividers = furniture.filter { feature in
            between.map { LayoutGeometry.mentions(feature.label, in: $0) } == true
        }
        let inferredDividers = !namedSurfaces.isEmpty ? namedSurfaces : furniture.count == 1 ? furniture : []
        let dividers = !betweenDividers.isEmpty ? betweenDividers
            : mentionedDividers.isEmpty && impliedDivider ? inferredDividers : mentionedDividers
        let dividingSurfaces = dividers.map(\.bounds)
        let sideBySide = characters.count > 1 && SceneLayoutRules.matches(
            #"\b(?:side by side|walk\w* together|run\w* together|stand\w* together)\b"#, lowerAction
        )
        let exchangeOverSurface = characters.count == 2 && SceneLayoutRules.matches(
            #"\b(?:giv\w*|gave|hand\w*|pass\w*|slid\w*|serv\w*)\b[^.!?]{0,85}\b(?:across|down|over|along) (?:the |a |an )?(?:bar|counter|desk|table)\b"#,
            lowerAction
        )
        let giver = exchangeOverSurface ? roles.firstIndex { $0.gesture == "give" && $0.peer != nil } : nil
        let handoffSurface = exchangeOverSurface ? lowerAction.range(
            of: #"\b(?:across|down|over|along) (?:the |a |an )?(?:bar|counter|desk|table)\b"#,
            options: .regularExpression
        ).flatMap { lowerAction[$0].split(separator: " ").last }.map(String.init) : nil
        let groupNames = names.map { $0.replacingOccurrences(of: #" #[0-9]+$"#, with: "", options: .regularExpression) }
        let travelers = Set(characters.indices.filter { decisions[$0].pose.group == "locomotion" })
        let sharedRoute = anchorCues.filter { $0?.namesRoute == true }.count > 1
        var formationActors = Set<Int>()
        let tightPortrait = descriptionDriven &&
            SceneLayoutRules.shotSize(in: action.lowercased()).map { [.close, .extremeClose, .mediumClose].contains($0) } == true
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
            let mentionsWindow = SceneLayoutRules.matches(#"\b(?:windows?|windscreen|windshield)\b"#, lowerAction)
            let seated = decision.posture == .sitting && decision.pose.id != "pose.sit_floor"
            let bed = spots.first { $0.kind == "bed" }
            let referencesSupport = descriptionDriven && SceneLayoutRules.matches(
                #"\b(?:sits?|sat|sitting|seated|lies|lying)\s+(?:on|in|at)\s+(?:it|that|the same one)\b"#, lowerAction
            )
            let furniture = roles[index].furniture ?? DescriptionBlocking.furnitureMention(in: lowerAction)
                ?? (referencesSupport ? DescriptionBlocking.furnitureMention(in: action.lowercased()) : nil)
            let namedFurniture = descriptionDriven ? furnitureMarks(furniture) : []
            let grounded = [.standing, .kneeling, .crouching].contains(decision.posture)
            let sideRequest: String
            if SceneLayoutRules.matches(
                #"\b(?:beside|behind|near|next to|in front of|across from) (?:it|that|the same one)\b|\b(?:on|to) (?:the )?(?:left|right)\b"#,
                lowerAction
            ), let geometry {
                let references = Set(geometry.features.filter { LayoutGeometry.mentions($0.label, in: action) }.map(\.label))
                sideRequest = references.count == 1 ? lowerAction + " " + (references.first ?? "") : lowerAction
            } else { sideRequest = lowerAction }
            let travelingAlongFeature = decision.pose.group == "locomotion" &&
                SceneLayoutRules.matches(#"\b(?:past|along|down|through|across)\b"#, lowerAction)
            let exchangeSide = giver.map { $0 == index ? "service" : "customer" }
            let roleSide: String? = if dividingSurfaces.isEmpty { nil }
                else if SceneLayoutRules.matches(#"\b(?:bartender|clerk|cashier|receptionist|nurse|attendant|server)\b"#, character.name.lowercased()) { "service" }
                else if SceneLayoutRules.matches(#"\b(?:visitor|customer|guest|patron)\b"#, character.name.lowercased()) { "customer" }
                else { nil }
            let markRequest = if let exchangeSide, let handoffSurface { sideRequest + " \(exchangeSide) side of the \(handoffSurface)" }
                else { sideRequest }
            let visiblePortrait = tightPortrait &&
                !SceneLayoutRules.matches(#"\b(?:hides?|hiding|hidden|peeks?|peeking|conceal\w*)\b"#, markRequest)
            let sideMarks = geometry?.sideOptions(for: markRequest, pose: decision.pose,
                                                   preferCameraRoom: visiblePortrait) ?? []
            var explicitMarks = anchorCues[index]?.preferences(
                spots: spots, sideMarks: sideMarks.map { $0.mark }, pose: decision.pose
            ) ?? [:]
            let meshSeats = seated && anchorCues[index]?.namesStool == true ? extraStools.map { $0.token } : []
            for token in meshSeats { explicitMarks[token] = 43 }
            anchorPreferences.append(explicitMarks)
            let oppositeSideMarks = if !dividers.isEmpty && characters.count == 2 {
                geometry?.sideOptions(for: dividers.map(\.label).joined(separator: " "), pose: decision.pose) ?? []
            } else { [(mark: LayoutGeometry.Mark, preference: Float)]() }
            let explicitRelations = names.indices.filter { $0 != index }.compactMap { peer -> (LayoutRelation, Int)? in
                let target = names.count == 2 ? "(?:" + namePatterns[peer] + #"|\b(?:him|her|them)\b)"# : namePatterns[peer]
                let relation = LayoutRelation.match(in: lowerAction, toward: target) ??
                    (verticalPartners[index] == peer ? .facing : nil)
                return relation.map { ($0, peer) }
            }
            let sameGroup = travelers.contains(index) ? names.indices[..<index].first {
                travelers.contains($0) && groupNames[$0] == groupNames[index]
            } : nil
            let relationToPair: (LayoutRelation, Int)? = if let giver, roles[giver].peer == index { (.across, giver) }
                else if pairedAcross && index == 1 { (.across, 0) }
                else if sideBySide && index > 0 { (.beside, index - 1) }
                else if let group = groupTargets[index].first { (.beside, group) }
                else if index > 0 && names.count == 2 && SceneLayoutRules.matches(#"\b(?:stands?|kneels?|crouches?) nearby\b|\b(?:arm|hands?) (?:on|around) (?:his|her|their) (?:shoulder|waist|back|arm)\b"#, lowerAction) {
                    (.beside, 0)
                } else if let sameGroup { (.beside, sameGroup) }
                else { nil }
            let relative = explicitRelations.first ?? relationToPair ?? (giver == index ? nil : roles[index].peer.map {
                (LayoutRelation.beside, $0)
            })
            if descriptionDriven {
                for (relation, peer) in explicitRelations {
                    let verticalPair = relation == .facing && verticalPartners[index] == peer
                    jointRelations.append(.init(actor: index, peer: peer, kind: relation,
                                                surfaces: relation == .across ? dividingSurfaces : [],
                                                weight: verticalPair ? 4 : 1))
                }
                if explicitRelations.isEmpty, let (relation, peer) = relative {
                    let reachesPeer = roles[index].peer == peer && roles[index].reachesPeer && relation == .beside
                    let handContact = roles[index].handPeer == peer || roles[peer].handPeer == index
                    jointRelations.append(.init(actor: index, peer: peer, kind: relation,
                                                surfaces: relation == .across ? dividingSurfaces : [],
                                                weight: reachesPeer || relationToPair != nil ? 1 : 0.65,
                                                withinReach: reachesPeer, handContact: handContact))
                }
                for peer in groupTargets[index].dropFirst() {
                    jointRelations.append(.init(actor: index, peer: peer, kind: .beside, weight: 0.65))
                }
            }
            let helper: String? = if let (relation, peer) = relative,
                                    grounded || (seated && [.across, .behind, .front].contains(relation)) {
                "relative:" + relation.rawValue + ":" + codes[peer]
            } else { nil }
            if helper != nil, let (relation, peer) = relative {
                spatialRelations[index] = peer
                if relation == .beside && (sideBySide || sameGroup != nil) && travelers.contains(peer) && travelers.contains(index) {
                    formationActors.insert(peer)
                    formationActors.insert(index)
                }
            }
            let nearFurniture = helper == nil ? [] : namedFurniture.map { "near:" + $0.id }
            let onBed = (decision.posture == .lying && !SceneLayoutRules.matches(#"\b(?:floor|ground)\b"#, lowerAction)) ||
                (seated && (decision.pose.id == "pose.sit_bed_edge" || previousSpot?.kind == "bed"))
            let vehicleSeat = seated ? vehicleSeats?[index] : nil
            let specificSpot = (onBed ? bed?.id : nil)
                ?? vehicleSeat
                ?? (seated ? SceneLayoutRules.specificSpot(localAction: localAction, in: spots) : nil)
                ?? (lookingOut[index] || (mentionsWindow && (actorOutside || (outsideView && names.count == 1))) ? windowMark : nil)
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
            if pinnedIDs.contains(key) { spotOptions = ["keep"] }
            else if descriptionDriven {
                let named = SceneLayoutRules.namedSpots(in: localAction, spots: spots)
                let selectedTarget = decision.facing.split(separator: ":", maxSplits: 1)
                let facedSpot = selectedTarget.count == 2 && spotIDs.contains(String(selectedTarget[1]))
                    ? [String(selectedTarget[1])] : []
                let anchorMarks = explicitMarks.keys.sorted {
                    explicitMarks[$0] == explicitMarks[$1] ? $0 < $1 : explicitMarks[$0, default: 0] > explicitMarks[$1, default: 0]
                }
                let preferred = anchorMarks + [specificSpot].compactMap { $0 } + named + facedSpot
                let suitable = seated ? availableSeats.map(\.id) : actionMarks.map(\.id)
                let floor = SceneLayoutBlocking.floorRequested(localAction)
                let allowed = Set(spots.filter { SceneLayoutBlocking.supports(decision.pose, at: $0, floor: floor, in: set) }.map(\.id))
                let canUseCenter = SceneLayoutBlocking.supports(decision.pose, at: nil, floor: floor, in: set)
                let keep = canStay && SceneLayoutBlocking.supports(decision.pose, at: previousSpot, floor: floor, in: set)
                spotOptions = (keep ? ["keep"] : []) + [helper].compactMap { $0 } + sideMarks.map { $0.mark.id } + nearFurniture + meshSeats
                    + oppositeSideMarks.map { $0.mark.id }
                    + (preferred + suitable + spotIDs).filter(allowed.contains)
                    + (canUseCenter ? ["center"] : [])
            } else if canStay { spotOptions = ["keep"] }
            else if let specificSpot { spotOptions = [specificSpot] }
            else if seated && !availableSeats.isEmpty {
                let primarySeats = Array(availableSeats.prefix(min(2, availableSeats.count))).map(\.id)
                spotOptions = primarySeats
            } else { spotOptions = actionMarks.isEmpty ? (spotIDs.isEmpty ? ["center"] : spotIDs) : actionMarks.map(\.id) }
            actorSpots.append(spotOptions)

            let otherIndices = names.indices.filter { $0 != index }
            let onSupport = descriptionDriven && [.sitting, .lying].contains(decision.posture)
            let moves = movements[index] != .staying && !pinnedIDs.contains(key) && !onSupport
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
                let observers = otherIndices.filter { decisions[$0].facing == code && namedFollowers[$0] != index }
                relation = targets(observers, prefix: "leaving_from") + (observers.isEmpty ? ["leaving_from:set"] : [])
            } else if moves && movements[index] == .following {
                relation = targets([namedFollowers[index]].compactMap { $0 }, prefix: "follows")
            } else if moves && movements[index] == .passing {
                relation = targets([], prefix: "leads")
            } else {
                relation = ["none"]
            }
            let label = "\(code) (\(character.name))"
            castContext.append("\(label): \(String(character.description.prefix(90))); \(decision.posture.rawValue), \(movements[index].rawValue), faces \(decision.facing)" +
                (canKeep ? "; previous spot: " + (priorAt?["spot"]?.stringValue ?? "on set") : "") +
                (localAction == action ? "" : "; relevant action: " + String(localAction.prefix(170))))
            var destinationSlot = LayoutSlot("\(label) moving toward", motionOptions)
            if let destination {
                destinationSlot.labels[destination] = Scene3DHelper.humanLabel(destination) + " (matches a direction stated for this actor)"
            }
            var spotSlot = LayoutSlot("\(label) spot (keep when unchanged)", spotOptions)
            if descriptionDriven {
                if let specificSpot { spotSlot.preferences[specificSpot] = vehicleSeat == nil ? 4 : 24 }
                if vehicleSeat?.hasPrefix("rear_") == true {
                    for mark in spotIDs where mark.hasPrefix("rear_") && mark != vehicleSeat {
                        spotSlot.preferences[mark, default: 0] += 15
                    }
                }
                if let helper, let (relation, peer) = relative {
                    spotSlot.labels[helper] = relation.phrase + " " + names[peer]
                    let handContact = relation == .beside && roles[index].peer == peer && roles[index].gesture != nil
                    let verticalPair = relation == .facing && verticalPartners[index] == peer
                    spotSlot.preferences[helper] = handContact || verticalPair ? 16 : explicitRelations.isEmpty && relationToPair == nil ? 9 : 12
                }
                if pairedAcross, index == 0, seated, let geometry {
                    for seat in availableSeats {
                        guard let point = LayoutGeometry.vector(seat.position),
                              !geometry.oppositeSeats(from: point, pose: decision.pose, activity: lowerAction, in: set).isEmpty else { continue }
                        spotSlot.preferences[seat.id, default: 0] += 7
                    }
                }
                for (mark, score) in sideMarks {
                    spotSlot.labels[mark.id] = mark.label
                    let alternateLane = mark.uses.contains("lane") && !sharedRoute && !travelers.contains(index)
                    spotSlot.preferences[mark.id] = score - (travelingAlongFeature ? 8 : 0) - (alternateLane ? 22 : 0)
                    if let exchangeSide, mark.uses.contains(exchangeSide) {
                        spotSlot.preferences[mark.id, default: 0] += 14
                    }
                }
                for (mark, _) in oppositeSideMarks where spotSlot.labels[mark.id] == nil {
                    spotSlot.labels[mark.id] = mark.label
                    spotSlot.preferences[mark.id] = 3
                }
                if let roleSide {
                    for (mark, _) in oppositeSideMarks where mark.uses.contains(roleSide) {
                        spotSlot.preferences[mark.id, default: 0] += 12
                    }
                }
                if travelingAlongFeature {
                    for mark in actionMarks where mark.kind == "path" || mark.id.contains("sidewalk") {
                        spotSlot.preferences[mark.id, default: 0] += 5
                    }
                }
                for mark in nearFurniture {
                    spotSlot.labels[mark] = "standing beside " + Scene3DHelper.humanLabel(String(mark.dropFirst(5)))
                    spotSlot.preferences[mark] = 6
                }
                if seated || decision.posture == .lying {
                    for mark in namedFurniture {
                        spotSlot.preferences[mark.id, default: 0] += 4
                        if set.id == "set.bar", furniture == "table", mark.id.hasPrefix("table_") {
                            spotSlot.labels[mark.id] = "shared " + Scene3DHelper.humanLabel(mark.id) + ", two chairs"
                        }
                    }
                    if furniture == "table" || furniture == "desk" {
                        for seat in availableSeats where seat.id.contains("chair") {
                            spotSlot.preferences[seat.id, default: 0] += 4
                        }
                    }
                }
                if let mark = windowMark, lookingOut[index] {
                    let windowPOV = cue?.size == .pov && cue?.anchor == index && !seated &&
                        SceneLayoutRules.matches(SceneLayoutRules.looksOutWindow, localAction.lowercased())
                    spotSlot.preferences[mark] = windowPOV ? 22 : 6
                }
                for mark in SceneLayoutRules.namedSpots(in: localAction, spots: spots).prefix(2) {
                    spotSlot.preferences[mark, default: 0] += 1.5
                }
                let requestedDoor = lowerAction.range(
                    of: #"\b(?:at|in|by|inside|beside)\s+(?:the\s+|a\s+|an\s+)?(?:(?:front|back|rear|side|main|nearest|far)\s+)?(?:doorway|door|entry|entrance|exit)\b"#,
                    options: .regularExpression
                )
                let doors = spots.filter { $0.kind == "door" || $0.kind == "doorway" }
                if let requestedDoor,
                   let door = SceneLayoutBlocking.focusSpot(in: String(lowerAction[requestedDoor]), spots: doors) {
                    spotSlot.preferences[door, default: 0] += 7
                }
                if let door = SceneLayoutBlocking.focusSpot(in: "doorway", spots: spots),
                   movements[index] == .arriving ||
                   SceneLayoutRules.matches(#"\b(?:steps?|walks?|comes?) (?:into|inside)\b"#, lowerAction) {
                    spotSlot.preferences[door, default: 0] += 7
                }
                if seated, let mark = availableSeats.first?.id, mark != "table_1" {
                    spotSlot.preferences[mark, default: 0] += 1
                }
                for mark in spotSlot.options {
                    let anchorScore = mark == "keep" ? previousSpot.flatMap { explicitMarks[$0.id] } : explicitMarks[mark]
                    if let anchorScore { spotSlot.preferences[mark, default: 0] += anchorScore }
                }
                for token in meshSeats { spotSlot.labels[token] = "another seat at the bar on a distinct stool" }
            }
            var relationSlot = LayoutSlot("\(label) movement relation", relation.isEmpty ? ["none"] : relation)
            if let leader = namedFollowers[index] {
                relationSlot.preferences["follows:" + codes[leader]] = 18
            }
            slots += [
                spotSlot,
                destinationSlot,
                relationSlot,
            ]
        }
        if characters.count == 2, !dividingSurfaces.isEmpty,
           !jointRelations.contains(where: { $0.kind == .across }) {
            jointRelations.append(.init(actor: 0, peer: 1, kind: .across, surfaces: dividingSurfaces))
        }
        for propID in staticCandidates {
            let surfaces = namedSurfaces.map { "surface:" + $0.node }
            var slot = LayoutSlot("place \(propID) on set (omit if held, absent, or incidental)",
                                  ["omit", "center"] + surfaces + spotIDs)
            for surface in namedSurfaces {
                let option = "surface:" + surface.node
                slot.labels[option] = "on top of the " + surface.label
                if explicitStatic.contains(propID) { slot.preferences[option] = 17 }
            }
            slots.append(slot)
        }
        let sharedPropSlots = sharedProps.map { shared in
            let label = validProps.first { $0.id == shared.id }?.displayName ?? shared.id
            var slot = LayoutSlot("Who holds the shared \(label) for the group?", shared.holders.map { codes[$0] })
            slot.labels = Dictionary(uniqueKeysWithValues: shared.holders.map { (codes[$0], characters[$0].name) })
            let index = slots.count
            slots.append(slot)
            return (id: shared.id, index: index)
        }

        // A shared support is one composition decision. Individual spots remain
        // available when the model chooses separate seating or the support fills up.
        let seatGroups = descriptionDriven ? Dictionary(grouping: characters.indices.filter {
            decisions[$0].posture == .sitting && decisions[$0].pose.id != "pose.sit_floor"
        }, by: { index in
            roles[index].furniture ?? DescriptionBlocking.furnitureMention(in: actorActions[index].lowercased()) ?? ""
        }) : [:]
        var sharedSlots: [(members: [Int], slot: Int)] = []
        for furniture in seatGroups.keys.sorted() where !furniture.isEmpty {
            guard let members = seatGroups[furniture], members.count > 1 else { continue }
            let support = furnitureMarks(furniture).filter { spot in
                let seat = JSONValue.object(["spot": .string(spot.id)])
                return members.allSatisfy {
                    SceneLayoutBlocking.supports(decisions[$0].pose, at: spot, floor: false, in: set)
                } && SceneLayoutBlocking.placements(at: seat, for: decisions[members[0]].pose, in: set).count >= members.count
            }
            guard !support.isEmpty else { continue }
            let labels = members.map { names[$0] }.joined(separator: ", ")
            var slot = LayoutSlot("shared \(furniture) for \(labels)", support.map(\.id) + ["separate"])
            for mark in support { slot.preferences[mark.id] = 4 }
            slot.labels["separate"] = "independent positions"
            sharedSlots.append((members, slots.count))
            slots.append(slot)
        }

        let lowered = action.lowercased()
        let windshield = #"(?:the |a )?(?:front )?(?:windshield|windscreen)\b"#
        let lookingOutWindshield = SceneLayoutRules.matches(
            #"\b(?:look\w*|gaz\w*|peer\w*|stare\w*)\s+(?:[\p{L}-]+\s+){0,5}through\s+"# + windshield, lowered
        )
        let windshieldPhrase = #"\b(?:through|outside)\s+"# + windshield
        let frontOfVehicle = #"\b(?:from|seen from|viewed from) in front of (?:a |the )?(?:car|vehicle|truck)\b"#
        let exteriorWindshield = set.id == "set.car_interior" &&
            cue?.size != .pov && !lookingOutWindshield &&
            (SceneLayoutRules.matches(windshieldPhrase, lowered) ||
             descriptionDriven && SceneLayoutRules.matches(frontOfVehicle, lowered))
        let followView = descriptionDriven ? SceneLayoutRules.readsAsTravelAway(lowered)
            : SceneLayoutRules.matches(SceneLayoutRules.awayFromViewer, lowered)
        let towardView = descriptionDriven && SceneLayoutRules.matches(SceneLayoutRules.towardViewer, lowered)
        let angle = descriptionDriven ? SceneLayoutRules.cameraHeight(in: lowered) : nil
        let closeFace = descriptionDriven &&
            SceneLayoutRules.shotSize(in: lowered).map { [.close, .extremeClose, .mediumClose].contains($0) } == true &&
            !SceneLayoutRules.matches(#"\b(?:insert|(?:close[- ]up|tight(?: shot)?) (?:on|of) (?:[a-z]+['’]s |(?:the|a|his|her) )?hands?)\b"#, lowered)
        let closeGroup = closeFace && SceneLayoutRules.closeGroup(in: lowered, names: names)
        let explicitRear = SceneLayoutRules.matches(
            #"\b(?:from (?:directly )?behind|from the rear|seen from behind|backs? to (?:us|the camera))\b"#, lowered
        )
        let cameraOutside = SceneLayoutRules.matches(#"\b(?:(?:from|viewed from) outside|outside (?:the house|the car).{0,100}looking inside)\b"#, lowered)
        let namedShoulder = cue?.size == .shoulder ? cue?.anchor : nil
        let namedEyes = cue?.size == .pov ? cue?.anchor : nil
        if descriptionDriven, let anchor = namedShoulder, cue?.explicit == true, let geometry,
           let target = cue?.target ?? characters.indices.first(where: { $0 != anchor }) {
            jointRelations.append(.init(actor: anchor, peer: target, kind: .facing, viewpointRoom: geometry))
        }
        let pronounViewer: Int? = {
            let sex: String
            if SceneLayoutRules.matches(#"^\s*her (?:pov|point of view)\s*(?:--|—|:)"#, lowered) { sex = "female" }
            else if SceneLayoutRules.matches(#"^\s*his (?:pov|point of view)\s*(?:--|—|:)"#, lowered) { sex = "male" }
            else { return nil }
            let matches = characters.indices.filter { looks[characters[$0].id]?["sex"] == .string(sex) }
            return matches.count == 1 ? matches.first : nil
        }()
        let statedSize: CameraShot? = cue?.explicit == true ? cue?.size : nil
        let defaultSizes: [CameraShot] = characters.isEmpty
            ? [.wide, .close, .medium, .extremeWide]
            : characters.count > 1 ? [.medium, .wide, .extremeWide]
                : !descriptionDriven && lookingOut.first == true && !windows.isEmpty && !outsideView
                    ? [.medium, .wide]
                    : [.medium, .wide, .mediumClose, .close, .extremeClose, .extremeWide]
        let describedSize = statedSize ?? SceneLayoutRules.shotSize(in: lowered)
        let handContactActor = roles.firstIndex { $0.handPeer != nil }
        let transferActor = roles.indices.first { index in
            guard descriptionDriven, roles[index].gesture == "give", roles[index].peer != nil,
                  let prop = decisions[index].prop else { return false }
            return SceneLayoutRules.offeredProp(in: actorActions[index].lowercased(), catalog: validProps) == prop.id
        }
        let turningActor = actorActions.indices.first { index in
            let activity = actorActions[index].lowercased()
            guard let turn = activity.range(of: SceneLayoutRules.turnToSee, options: .regularExpression) else { return false }
            let destination = String(activity[turn.upperBound...])
            let introduction = #"^\s+(?:(?:at|to|towards?)\s+)?(?:(?:the|a|an)\s+)?"#
            return namePatterns.indices.contains { peer in
                let target = names.count == 2 ? "(?:" + namePatterns[peer] + #"|\b(?:him|her|them)\b)"# : namePatterns[peer]
                return peer != index && SceneLayoutRules.matches(introduction + target + #"(?!['’]s)"#, destination)
            }
        }
        let readableGestureActor = describedSize == nil && frame.layoutShotSize == nil && !explicitRear &&
            !cameraOutside && !lookingOut.contains(true)
            ? verticalPartners.firstIndex { $0 != nil } ?? handContactActor ?? transferActor ?? turningActor : nil
        let sizes = if let explicit = frame.layoutShotSize { [explicit] }
            else if descriptionDriven { [describedSize].compactMap { $0 } + defaultSizes }
            else { statedSize.map { [$0] } ?? defaultSizes }
        let vantages = descriptionDriven ? LayoutVantage.options(in: set, description: lowered, names: names, codes: codes) : []
        let sideOptions: [String]
        if !descriptionDriven && outsideView && !codes.isEmpty && sizes != [.pov] { sideOptions = ["front"] }
        else if sizes == [.shoulder], !codes.isEmpty {
            sideOptions = namedShoulder.map { ["over_shoulder:" + codes[$0]] } ?? codes.map { "over_shoulder:" + $0 }
        } else if sizes == [.pov], !codes.isEmpty {
            sideOptions = (namedEyes ?? pronounViewer).map { ["pov:" + codes[$0]] } ?? codes.map { "pov:" + $0 }
        } else if !descriptionDriven && characters.count == 1 && lookingOut.first == true && !windows.isEmpty {
            sideOptions = ["through_window"]
        } else {
            let observer = cue.flatMap { $0.explicit ? nil : "over_shoulder:" + codes[$0.anchor] }
            let preferWindow = descriptionDriven && lookingOut.contains(true) && !windows.isEmpty
            let openToExterior = outsideView || exteriorWindshield || vantages.contains { $0.outsideOpening != nil }
            let outside = descriptionDriven && openToExterior ? windows.map { "outside_window:" + $0 } : []
            let named = SceneLayoutRules.namedSpots(in: action, spots: spots.filter { $0.kind == "window" })
                .map { "outside_window:" + $0 }
            let requestedPOV = (namedEyes ?? pronounViewer).map { ["pov:" + codes[$0]] }
                ?? (describedSize == .pov ? codes.map { "pov:" + $0 } : [])
            let requestedShoulder = namedShoulder.map { ["over_shoulder:" + codes[$0]] }
                ?? (describedSize == .shoulder ? codes.map { "over_shoulder:" + $0 } : [])
            let directed = (exteriorWindshield ? ["outside_window:windshield"] : [])
                + (followView ? ["follow_behind"] : []) + requestedPOV + requestedShoulder
            let namedVantages = vantages.filter { $0.preference > 0 }.map(\.id)
            sideOptions = namedVantages + directed + (outsideView ? named + outside : []) + (preferWindow ? ["through_window"] : [])
                + ["front", "behind"] + (descriptionDriven ? ["left", "right"] : [])
                + (windows.isEmpty ? [] : ["through_window"]) + outside
                + (frame.layoutShotSize == nil ? observer.map { [$0] } ?? [] : [])
                + vantages.filter { $0.preference <= 0 }.map(\.id)
        }
        let timeCues: [(String, String)] = [
            (#"\b(?:dawn|daybreak|sunrise|first light|(?:the )?sun (?:comes? up|rises?|rising))\b"#, "dawn"),
            (#"\b(?:dusk|sunset|sundown|twilight)\b"#, "dusk"),
            (#"\b(?:night|nighttime|midnight|after dark|moonlight)\b"#, "night"),
            (#"\bevening\b"#, "evening"),
            (#"\bin the morning\b"#, "day"),
        ]
        let timeCue = descriptionDriven ? timeCues.first { SceneLayoutRules.matches($0.0, lowered) }?.1 : nil
        let heightIndex = slots.count
        if let angle {
            var height = LayoutSlot("camera height", ["low", "eye", "high"])
            height.preferences[angle] = 26
            slots.append(height)
        }
        if let timeCue {
            var lighting = LayoutSlot("lighting time of day", [timeCue] + ["day", "dawn", "evening", "dusk", "night"].filter { $0 != timeCue })
            lighting.preferences[timeCue] = 18
            slots.append(lighting)
        }
        let subjectOptions = codes + (closeGroup ? ["cast"] : []) + ["set"] + codes.map { $0 + ".hands" } +
            spotIDs.map { "spot:" + $0 }
        slots += [
            LayoutSlot("camera shot size", sizes.map { Scene3DHelper.sceneShotString(for: $0) }),
            LayoutSlot("camera subject", subjectOptions),
            LayoutSlot("camera side", sideOptions),
        ]
        if descriptionDriven {
            var sizeSlot = slots[slots.count - 3]
            sizeSlot.preferences = ["medium": 1.5, "wide": 1.25]
            if readableGestureActor != nil { sizeSlot.preferences["medium"] = 12 }
            if let describedSize { sizeSlot.preferences[Scene3DHelper.sceneShotString(for: describedSize)] = closeFace ? 38 : 10 }
            slots[slots.count - 3] = sizeSlot
            var subjectSlot = slots[slots.count - 2]
            if closeFace {
                for code in codes {
                    subjectSlot.preferences[code] = 16
                    subjectSlot.preferences[code + ".hands"] = -12
                }
                if closeGroup {
                    subjectSlot.preferences["cast"] = 38
                    subjectSlot.labels["cast"] = "the people named together for the close shot"
                }
                for (index, name) in namePatterns.enumerated() where SceneLayoutRules.matches(
                    #"\b(?:close[- ]up|close|tight|head[- ]and[- ]shoulders)\s+(?:shot\s+)?(?:on|of)\s+(?:(?:the|a|an)\s+)?"# + name,
                    lowered
                ) {
                    subjectSlot.preferences[codes[index], default: 0] += 12
                }
            } else if describedSize == nil || !SceneLayoutRules.matches(#"\b(?:hands?|insert)\b"#, lowered) {
                subjectSlot.preferences = Dictionary(uniqueKeysWithValues: codes.map { ($0, Float(1.5)) })
            }
            if let readableGestureActor {
                let handContact = readableGestureActor == handContactActor
                let showHands = handContact || readableGestureActor == transferActor
                subjectSlot.preferences[codes[readableGestureActor] + (handContact ? ".hands" : ""), default: 0] += 10
                slots[slots.count - 1].preferences["left"] = showHands ? 16 : 11
                slots[slots.count - 1].preferences["right"] = showHands ? 16 : 11
            }
            slots[slots.count - 2] = subjectSlot
            if exteriorWindshield { slots[slots.count - 1].preferences["outside_window:windshield"] = 8 }
            if followView { slots[slots.count - 1].preferences["follow_behind"] = 13 }
            if !exteriorWindshield && !outsideView {
                for window in windows { slots[slots.count - 1].preferences["outside_window:" + window] = -3 }
                let namedCamera = vantages.contains { $0.preference >= 15 }
                slots[slots.count - 1].preferences["front"] = closeFace && !explicitRear
                    ? namedCamera ? 14 : 25 : towardView || angle != nil ? 6 : 1.5
            }
            if explicitRear && closeFace { slots[slots.count - 1].preferences["behind"] = 33 }
            if let viewer = namedEyes ?? (describedSize == .pov ? pronounViewer : nil) {
                let throughRoomWindow = set.id != "set.car_interior" && lookingOut[viewer] && !windows.isEmpty
                slots[slots.count - 1].preferences["pov:" + codes[viewer]] = cue?.explicit == true && !throughRoomWindow ? 28 : 8
            } else if describedSize == .pov {
                for code in codes { slots[slots.count - 1].preferences["pov:" + code] = 5 }
            }
            if let namedShoulder {
                slots[slots.count - 1].preferences["over_shoulder:" + codes[namedShoulder]] = cue?.explicit == true ? 34 : 22
            }
            if lookingOut.contains(true), !outsideView {
                let namedCameraView = vantages.contains { $0.preference > 0 }
                slots[slots.count - 1].preferences["through_window"] = namedCameraView || closeFace || towardView ? 5 : 15
            }
            if outsideView, let best = sideOptions.first { slots[slots.count - 1].preferences[best] = 5 }
            slots[slots.count - 1].labels = [
                "front": "from in front of the main performer",
                "behind": "from behind the main performer",
                "follow_behind": "camera follows the moving subject from behind with their back to us",
                "through_window": "behind the performer inside the room, showing their view through the window",
            ]
            for (code, name) in zip(codes, names) {
                slots[slots.count - 1].labels["over_shoulder:" + code] = "behind \(name), with their shoulder in the foreground"
                slots[slots.count - 1].labels["pov:" + code] = "from \(name)'s eyes, without \(name)'s body in frame"
            }
            for vantage in vantages {
                slots[slots.count - 1].labels[vantage.id] = vantage.label
                slots[slots.count - 1].preferences[vantage.id] = vantage.preference
            }
            for window in windows {
                slots[slots.count - 1].labels["outside_window:" + window] =
                    "from outside, looking in through " + Scene3DHelper.humanLabel(window)
            }
        }
        let spotContext = spots.map { "\($0.id) (\($0.kind ?? "mark"))" }.joined(separator: ", ")
        let placementNote = descriptionDriven
            ? " Put each person at the spot where their action happens. Use a nearby action mark when the prose places them beside a named feature. Keep visible people on the part of the set used in the shot. For people seated together, select the same couch or table when it offers multiple seats, and place the standing person next to their group. Honor camera directions stated in the shot. A windshield view looks in through the front glass. A tight face shot is framed on the head and shoulders. Otherwise prefer medium or wide." : ""
        let context = """
        Block the visible action.  Choose keep for an actor with a continuing pose and position.  Frame everybody involved in the action unless the screenplay names a tight insert or a viewpoint.  An over-the-shoulder shot foregrounds one specific observer.  An explicit POV is from the eyes of the viewer, who is off camera while the other actors and objects are visible.  A pronoun in the POV heading identifies the viewer.  Choose the performer or object visible to that viewer as the camera subject.  Use an interior view for indoor action.\(placementNote)
        Period: \(period.rawValue)
        Set: \(set.name)
        Spots: \(spotContext)
        Cast:
        \(castContext.joined(separator: "\n"))
        Action: \(String(action.prefix(1100)))
        """
        let selected = try await choices(context: context, slots: slots, scratchpad: scratchpad)
        var positioned: [Int: JSONValue] = [:]
        var props = pinnedProps
        var held = Set(pinnedCast.flatMap { ($0["hold"]?.objectValue ?? [:]).values.compactMap(\.stringValue) })
        let substitutions = [setSubstitution].compactMap { $0 }
        let all = selected
        for shared in sharedPropSlots {
            namedPropOwners[shared.id] = codes.firstIndex(of: all[shared.index])
        }
        var sharedMarks: [Int: String] = [:]
        for group in sharedSlots where all[group.slot] != "separate" {
            for member in group.members { sharedMarks[member] = all[group.slot] }
        }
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
        var occupiedPlacements = reservations.compactMap { $0["at"] }
        var supportUsers: [String: [LayoutPosture]] = [:]
        for member in pinnedCast {
            guard let mark = member["at"]?["spot"]?.stringValue,
                  let pose = validPoses.first(where: { $0.id == member["pose"]?.stringValue }) else { continue }
            supportUsers[SceneLayoutBlocking.supportKey(for: mark, in: set), default: []].append(pose.layoutPosture)
        }
        let keepsPins = !reservations.isEmpty
        func isFree(_ placement: JSONValue) -> Bool {
            if descriptionDriven {
                if occupiedPlacements.contains(placement) { return false }
            } else if let spot = placement["spot"]?.stringValue, occupied.contains(spot) { return false }
            guard let point = SceneLayoutBlocking.position(placement, in: spots) else { return false }
            return reservedPoints.allSatisfy { hypot(point.x - $0.x, point.z - $0.z) >= 0.55 }
        }
        func supportIsFree(_ placement: JSONValue, for posture: LayoutPosture) -> Bool {
            guard let mark = placement["spot"]?.stringValue,
                  let users = supportUsers[SceneLayoutBlocking.supportKey(for: mark, in: set)] else { return true }
            if posture == .lying { return !users.contains(.lying) && !users.contains(.sitting) }
            if posture == .sitting { return !users.contains(.lying) }
            return true
        }
        func reserve(_ placement: JSONValue, posture: LayoutPosture? = nil) {
            if let spot = placement["spot"]?.stringValue { occupied.insert(spot) }
            if let spot = placement["spot"]?.stringValue, let posture {
                supportUsers[SceneLayoutBlocking.supportKey(for: spot, in: set), default: []].append(posture)
            }
            occupiedPlacements.append(placement)
            if keepsPins || descriptionDriven, let point = SceneLayoutBlocking.position(placement, in: spots) { reservedPoints.append(point) }
        }
        func floorIsClear(_ placement: JSONValue, for pose: CatalogPoseInfo) -> Bool {
            guard let geometry, let point = SceneLayoutBlocking.position(placement, in: spots) else { return true }
            let support = spots.first { $0.id == placement["spot"]?.stringValue }
            if pose.id == "pose.climb_ladder" {
                return SceneLayoutBlocking.supports(pose, at: support, floor: false, in: set)
            }
            if placement["side"] == .string("outside") { return true }
            if pose.id == "pose.lean_window" || pose.id == "pose.lean_doorway_peer" ||
                (pose.id == "pose.lean_counter" && support != nil) { return true }
            if [.sitting, .lying].contains(pose.layoutPosture),
               support.map({ $0.kind == "seat" || $0.kind == "bed" || $0.affordances?.contains("sit") == true }) == true {
                return true
            }
            return geometry.isFree(point, radius: 0.19)
        }
        func freePosition(index: Int, spacing: Double, for pose: CatalogPoseInfo? = nil) -> JSONValue {
            let width = max(0.3, (set.size?.first ?? 8) / 2 - 0.25)
            let depth = max(0.3, (set.size?.last ?? 8) / 2 - 0.25)
            let x = Double(index) * spacing
            let origin = SceneLayoutBlocking.at(SIMD3(descriptionDriven ? min(width, x) : x, 0, 0))
            func usable(_ mark: JSONValue) -> Bool {
                isFree(mark) && (pose.map { floorIsClear(mark, for: $0) } ?? true)
            }
            guard keepsPins || descriptionDriven, !usable(origin) else { return origin }
            var candidates: [SIMD3<Double>] = []
            for x in stride(from: -width, through: width, by: 0.6) {
                for z in stride(from: -depth, through: depth, by: 0.6) {
                    candidates.append(SIMD3(x, 0, z))
                }
            }
            if descriptionDriven, let center = SceneLayoutBlocking.position(origin, in: spots) {
                candidates.sort { hypot($0.x - center.x, $0.z) < hypot($1.x - center.x, $1.z) }
            }
            return candidates.lazy.map(SceneLayoutBlocking.at).first(where: usable) ?? origin
        }
        func placementCandidates(_ token: String, for pose: CatalogPoseInfo,
                                 relativeTo peers: [Int: JSONValue]? = nil, actor: Int? = nil) -> [JSONValue] {
            if let extra = extraStools.first(where: { $0.token == token }) { return [extra.placement] }
            if token.hasPrefix("relative:") {
                let pieces = token.split(separator: ":")
                guard pieces.count == 3, let relation = LayoutRelation(rawValue: String(pieces[1])),
                      let peer = codes.firstIndex(of: String(pieces[2])),
                      let member = (peers ?? positioned)[peer] else { return [] }
                if pose.layoutPosture == .sitting, relation == .across, let geometry,
                   let point = SceneLayoutBlocking.position(member["at"], in: spots) {
                    return geometry.oppositeSeats(from: point, pose: pose, activity: lowerAction, in: set)
                }
                if pose.layoutPosture == .sitting { return relation.seats(relativeTo: member, pose: pose, in: set) }
                let relative = relation.placements(relativeTo: member, in: set, activity: lowerAction)
                if relation == .beside,
                   let point = SceneLayoutBlocking.position(member["at"], in: spots) {
                    let standard = relative.isEmpty ? SceneLayoutBlocking.beside(point, in: set, avoiding: supportMarks) : relative
                    if let actor, roles[actor].handPeer == peer || roles[peer].handPeer == actor {
                        var seenDirections = Set<[Int]>()
                        let closer = standard.compactMap { placement -> JSONValue? in
                            guard let destination = SceneLayoutBlocking.position(placement, in: spots),
                                  let direction = SceneLayoutBlocking.direction(from: point, to: destination),
                                  seenDirections.insert([direction.x, direction.z].map { Int(($0 * 1000).rounded()) }).inserted else { return nil }
                            return SceneLayoutBlocking.at(point + direction * 0.64)
                        }
                        return closer + standard
                    }
                    return standard
                }
                return relative
            }
            if let mark = geometry?.marks.first(where: { $0.id == token }) {
                return [SceneLayoutBlocking.at(mark.position)]
            }
            if token.hasPrefix("near:"), let support = supportMarks.first(where: { $0.id == String(token.dropFirst(5)) }),
               let point = SceneLayoutBlocking.position(at(support), in: spots) {
                return SceneLayoutBlocking.beside(point, in: set, avoiding: supportMarks)
            }
            guard let spot = spots.first(where: { $0.id == token }) else { return [] }
            let mark = at(spot)
            let placements = SceneLayoutBlocking.placements(at: mark, for: pose, in: set)
            guard [.standing, .kneeling, .crouching].contains(pose.layoutPosture),
                  ["door", "doorway", "window"].contains(spot.kind ?? ""), let geometry,
                  let point = SceneLayoutBlocking.position(mark, in: spots) else { return placements }
            let yaw = (spot.inside?.yaw ?? spot.yaw ?? 0) * .pi / 180
            let forward = SIMD3(-sin(yaw), 0, -cos(yaw))
            let right = SIMD3(-forward.z, 0, forward.x)
            let offsets = [right * 0.65, right * -0.65, forward * -0.65,
                           right * 0.62 - forward * 0.3, right * -0.62 - forward * 0.3]
            return placements + offsets.map { point + $0 }.filter { geometry.isFree($0) }.map(SceneLayoutBlocking.at)
        }
        func actorCandidates(_ token: String, index: Int,
                             relativeTo peers: [Int: JSONValue]? = nil) -> [JSONValue] {
            let pose = decisions[index].pose
            if let spot = spots.first(where: { $0.id == token }), spot.sides?.contains("outside") == true,
               outsideViewers.contains(codes[index]) || SceneLayoutRules.matches(actorOutsidePattern, motionActions[index]) {
                return SceneLayoutBlocking.placements(at: .object(["spot": .string(token), "side": .string("outside")]),
                                                      for: pose, in: set)
            }
            return placementCandidates(token, for: pose, relativeTo: peers, actor: index)
        }
        func markChoices(for index: Int) -> [String] {
            let selected = all[index * 3]
            let shared = [sharedMarks[index]].compactMap { $0 }
            let explicit = selected.hasPrefix("relative:") ? [selected] + shared : shared + [selected]
            return LayoutSlot("mark", explicit + actorSpots[index]).options
        }
        let joint: [Int: SceneLayoutJointStaging.Mark]
        if descriptionDriven && (characters.count > 1 || anchorCues.contains { $0 != nil }) {
            let relativeTokens = characters.indices.map { index in markChoices(for: index).filter { $0.hasPrefix("relative:") } }
            let cameraOrigin = vantages.first(where: { $0.id == all.last })?.point
            if let cameraOrigin, angle == "low" {
                let lowPostures: Set<LayoutPosture> = [.kneeling, .crouching, .lying]
                for actor in characters.indices {
                    for peer in characters.indices.dropFirst(actor + 1) where
                        lowPostures.contains(decisions[actor].posture) || lowPostures.contains(decisions[peer].posture) {
                        jointRelations.append(.init(actor: actor, peer: peer, kind: .beside, cameraOrigin: cameraOrigin))
                    }
                }
            }
            let furnitureCues = motionActions.map { local in
                geometry.map { SceneLayoutJointStaging.furnitureCues(for: local, geometry: $0) } ?? []
            }
            let anchorPoints = anchorCues.map { $0?.targets(in: set) ?? [] }
            let corridorScores = actorActions.enumerated().map { index, local in
                let activity = index == cameraDepth?.anchor ? "in the foreground"
                    : index == cameraDepth?.target ? "at the far end of the corridor" : local.lowercased()
                return Dictionary(uniqueKeysWithValues: spots.map {
                    ($0.id, SceneLayoutJointStaging.corridorPreference(for: $0, action: activity, in: set,
                                                                     viewOrigin: cameraOrigin))
                })
            }
            func candidate(_ placement: JSONValue, token: String, index: Int, score: Double,
                           pinned: Bool = false, poseOverride: CatalogPoseInfo? = nil) -> SceneLayoutJointStaging.Mark? {
                let pose = poseOverride ?? decisions[index].pose
                let spot = spots.first { $0.id == placement["spot"]?.stringValue }
                guard let point = SceneLayoutBlocking.position(placement, in: spots),
                      pinned || (isFree(placement) && supportIsFree(placement, for: pose.layoutPosture)
                          && floorIsClear(placement, for: pose)) else { return nil }
                let markYaw = geometry?.marks.first(where: { $0.id == token })?.yaw
                let spotYaw = spot.flatMap { SceneLayoutBlocking.seatYaw(at: placement, spot: $0, in: set) }
                let key = characters[index].id.uuidString.lowercased()
                let yaw = pinnedByID[key]?["facing"]?["yaw"]?.doubleValue ?? markYaw ?? spotYaw ?? 0
                let support = spot.map { SceneLayoutBlocking.supportKey(for: $0.id, in: set) }
                let mark = SceneLayoutJointStaging.Mark(token: token, placement: placement, point: point,
                    yaw: yaw, support: support, posture: pose.layoutPosture, score: score)
                let affinity = furnitureCues[index].reduce(0.0) { $0 + $1.score(at: mark) }
                let namedMark = anchorPreferences[index][token] != nil ||
                    (token == "keep" && spot.map { anchorPreferences[index][$0.id] != nil } == true)
                let distance = anchorPoints[index].map { hypot($0.x - point.x, $0.z - point.z) }.min()
                let proximity = namedMark ? 0 : distance.map { 19 - 9 * $0 } ?? 0
                let clearance: Double
                if let cameraOrigin, index != cameraDepth?.anchor, angle != "high" {
                    let needsFloorRoom = angle == "low" && [LayoutPosture.kneeling, .crouching, .lying].contains(pose.layoutPosture)
                    let distance = hypot(cameraOrigin.x - point.x, cameraOrigin.z - point.z)
                    clearance = max(0, (needsFloorRoom ? 1.25 : 0.65) - distance) * 18
                } else { clearance = 0 }
                return .init(token: token, placement: placement, point: point, yaw: yaw,
                             support: support, posture: pose.layoutPosture, score: score + affinity + proximity - clearance,
                             poseOverride: poseOverride)
            }
            let base = characters.indices.map { index -> [SceneLayoutJointStaging.Mark] in
                let key = characters[index].id.uuidString.lowercased()
                if let at = pinnedByID[key]?["at"] {
                    return [candidate(at, token: "keep", index: index, score: 0, pinned: true)].compactMap { $0 }
                }
                let selected = all[index * 3]
                let pose = decisions[index].pose
                return markChoices(for: index).enumerated().flatMap { rank, token -> [SceneLayoutJointStaging.Mark] in
                    let placements: [JSONValue]
                    if token == "keep" { placements = [priorCast[key]?["at"]].compactMap { $0 } }
                    else if token == "center" {
                        placements = [SIMD3<Double>.zero, SIMD3(-0.8, 0, 0), SIMD3(0.8, 0, 0),
                                      SIMD3(0, 0, -0.8), SIMD3(0, 0, 0.8)].map(SceneLayoutBlocking.at)
                    }
                    else if token.hasPrefix("relative:") { placements = [] }
                    else { placements = actorCandidates(token, index: index) }
                    let preference = Double(slots[index * 3].preferences[token, default: 0])
                    let chosen = token == selected ? (token == "keep" ? 18.0 : 8.0) : 0
                    let shared = token == sharedMarks[index] ? 10.0 : 0
                    let weight = index == cameraDepth?.anchor || index == cameraDepth?.target ? 1.6 : 1.0
                    let corridor = corridorScores[index][token, default: 0] * weight
                    return placements.enumerated().compactMap { offset, at in
                        let support = spots.first { $0.id == at["spot"]?.stringValue }
                        let explicitFloor = SceneLayoutBlocking.floorRequested(motionActions[index])
                        let leanMark = pose.id == "pose.lean_counter" && token.hasPrefix("side:")
                        guard leanMark || SceneLayoutBlocking.supports(pose, at: support, floor: explicitFloor, in: set) else { return nil }
                        let rankCost = Double(rank) * 0.15 + Double(offset) * 0.32
                        return candidate(at, token: token, index: index,
                                         score: preference + chosen + shared + corridor - rankCost)
                    }
                }.sorted { $0.score > $1.score }
            }
            let domains = characters.indices.map { index -> [SceneLayoutJointStaging.Mark] in
                if pinnedIDs.contains(characters[index].id.uuidString.lowercased()) { return base[index] }
                let related = relativeTokens[index].flatMap { token -> [SceneLayoutJointStaging.Mark] in
                    guard let peerCode = token.split(separator: ":").last,
                          let peer = codes.firstIndex(of: String(peerCode)) else { return [] }
                    return base[peer].prefix(6).flatMap { mark in
                        let target: JSONValue = .object(["at": mark.placement, "facing": .object(["yaw": .double(mark.yaw)])])
                        return actorCandidates(token, index: index, relativeTo: [peer: target]).prefix(5).enumerated()
                            .compactMap { rank, at in
                                let preference = Double(slots[index * 3].preferences[token, default: 0])
                                let chosen = token == all[index * 3] ? 5.0 : 0
                                return candidate(at, token: token, index: index,
                                                 score: preference + chosen - 5 - Double(rank) * 0.3)
                            }
                    }
                }
                let observerMarks = jointRelations.filter { $0.actor == index && $0.viewpointRoom != nil }
                    .flatMap { relation in
                        let groundPose = decisions[index].pose
                        let floor = SceneLayoutBlocking.floorRequested(motionActions[index])
                        guard SceneLayoutBlocking.supports(groundPose, at: nil, floor: floor, in: set) else {
                            return [SceneLayoutJointStaging.Mark]()
                        }
                        return base[relation.peer].prefix(3).flatMap { target in
                            [0.95, 1.4].flatMap { distance in
                                [SIMD3(-distance, 0, 0), SIMD3(distance, 0, 0),
                                 SIMD3(0, 0, -distance), SIMD3(0, 0, distance)].compactMap {
                                    let point = SIMD3(target.point.x, 0, target.point.z) + $0
                                    return candidate(SceneLayoutBlocking.at(point), token: "observer", index: index, score: 4)
                                }
                            }
                        }
                    }
                let floorAlternatives: [SceneLayoutJointStaging.Mark]
                if set.interior == false, decisions[index].posture == .sitting,
                   !SceneLayoutRules.matches(#"\b(?:bed|mattress|boulder|rock|bench|chair|seat|steps|stair|couch|sofa|stool|table)\b"#,
                                             motionActions[index]),
                   let floorPose = validPoses.first(where: { $0.id == "pose.sit_floor" }) {
                    let peers = jointRelations.filter { $0.cameraOrigin == nil }.compactMap { relation in
                        relation.actor == index ? relation.peer : relation.peer == index ? relation.actor : nil
                    }
                    let seatPoints = peers.flatMap { base[$0].prefix(3).map(\.point) }
                    let nearby = seatPoints.flatMap { SceneLayoutBlocking.beside($0, in: set, avoiding: supportMarks) }
                    let open = spots.filter { SceneLayoutBlocking.supports(floorPose, at: $0, floor: true, in: set) }.map(at)
                    floorAlternatives = (nearby + open).enumerated().compactMap { rank, at in
                        candidate(at, token: "floor", index: index, score: -5 - Double(rank) * 0.2, poseOverride: floorPose)
                    }
                } else { floorAlternatives = [] }
                var unique: [JSONValue] = []
                return (Array(base[index].prefix(20)) + related + observerMarks + floorAlternatives).filter { value in
                    guard !unique.contains(value.placement) else { return false }
                    unique.append(value.placement)
                    return true
                }
            }
            if let assignment = SceneLayoutJointStaging.solve(domains, relations: jointRelations) {
                joint = assignment
            } else {
                // Keep the feasible selected marks when one performer's pose has no free support.
                // Other poses are considered only after the selected poses cannot coexist.
                let relaxed = domains.enumerated().map { index, domain -> [SceneLayoutJointStaging.Mark] in
                    let key = characters[index].id.uuidString.lowercased()
                    guard !pinnedIDs.contains(key) else { return domain }
                    let floor = SceneLayoutBlocking.floorRequested(motionActions[index])
                    let original = decisions[index].pose
                    let standing = validPoses.first { $0.id == "pose.stand_neutral" }
                    let genericSeat = validPoses.first { $0.id == (floor ? "pose.sit_floor" : "pose.sit_chair") }
                    let alternate = (original.layoutPosture == .sitting ? [genericSeat, standing] : [standing])
                        .compactMap { $0 }.filter { $0.id != original.id }
                    let additional = alternate.flatMap { pose -> [SceneLayoutJointStaging.Mark] in
                        let sides = geometry?.sideOptions(for: motionActions[index], pose: pose) ?? []
                        let preferences = anchorCues[index]?.preferences(
                            spots: spots, sideMarks: sides.map { $0.mark }, pose: pose
                        ) ?? [:]
                        let options = spots.filter { SceneLayoutBlocking.supports(pose, at: $0, floor: floor, in: set) }.map(\.id) +
                            sides.map { $0.mark.id }
                        let changesPosture = pose.layoutPosture != original.layoutPosture
                        return options.flatMap { token in
                            placementCandidates(token, for: pose, actor: index).compactMap { at in
                                candidate(at, token: token, index: index,
                                          score: Double(preferences[token, default: 0]) - (changesPosture ? 28 : 12),
                                          poseOverride: pose)
                            }
                        }.sorted { $0.score > $1.score }.prefix(12).map { $0 }
                    }
                    return domain + additional
                }
                joint = SceneLayoutJointStaging.solve(relaxed, relations: jointRelations) ?? [:]
            }
            if LayoutDecisionTrace.enabled {
                for (index, domain) in domains.enumerated() {
                    let scores = domain.map { "\($0.token) (\($0.score)) at \($0.point)" }
                    LayoutDecisionTrace.write("joint \(codes[index]) → \(joint[index]?.token ?? "none") | \(scores.joined(separator: ", "))")
                }
            }
        } else {
            joint = [:]
        }

        let preferredOrder = characters.indices.sorted { left, right in
            guard descriptionDriven else { return left < right }
            let leftLying = decisions[left].posture == .lying
            let rightLying = decisions[right].posture == .lying
            if leftLying != rightLying { return leftLying }
            let leftHelper = spatialRelations[left] != nil
            let rightHelper = spatialRelations[right] != nil
            if leftHelper != rightHelper { return rightHelper }
            let leftSlot = slots[left * 3]
            let rightSlot = slots[right * 3]
            let leftScore = leftSlot.preferences[all[left * 3], default: 0]
            let rightScore = rightSlot.preferences[all[right * 3], default: 0]
            return leftScore == rightScore ? left < right : leftScore > rightScore
        }
        var placementOrder: [Int] = []
        var visiting = Set<Int>()
        func addToPlacementOrder(_ index: Int) {
            guard visiting.insert(index).inserted else { return }
            if let peer = spatialRelations[index] { addToPlacementOrder(peer) }
            placementOrder.append(index)
        }
        for index in preferredOrder { addToPlacementOrder(index) }
        for index in placementOrder {
            let character = characters[index]
            let key = character.id.uuidString.lowercased()
            if let pin = pinnedByID[key] {
                positioned[index] = pin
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
            var physicalPose = decision.pose
            let placement: JSONValue
            let markToken = joint[index]?.token ?? values[0]
            if let mark = joint[index] {
                placement = mark.placement
                if let pose = mark.poseOverride { physicalPose = pose }
                if mark.token != "keep" { locked.remove(key) }
            } else if values[0] == "keep", let priorAt = priorCast[key]?["at"],
               let priorPoint = SceneLayoutBlocking.position(priorAt, in: spots),
               !descriptionDriven || (isFree(priorAt) && supportIsFree(priorAt, for: physicalPose.layoutPosture) &&
                   floorIsClear(priorAt, for: physicalPose)),
               pinnedPoints.allSatisfy({ hypot(priorPoint.x - $0.x, priorPoint.z - $0.z) >= 0.55 }) {
                placement = priorAt
            }
            else if descriptionDriven {
                locked.remove(key)
                func candidates(for token: String, pose: CatalogPoseInfo) -> [JSONValue] {
                    guard let spot = spots.first(where: { $0.id == token }) else {
                        return placementCandidates(token, for: pose, actor: index)
                    }
                    if spot.sides?.contains("outside") == true &&
                       (outsideViewers.contains(codes[index]) || SceneLayoutRules.matches(actorOutsidePattern, actorActions[index].lowercased())) {
                        return SceneLayoutBlocking.placements(at: .object(["spot": .string(spot.id), "side": .string("outside")]),
                                                             for: pose, in: set)
                    }
                    return placementCandidates(token, for: pose, actor: index)
                }
                let shared = [sharedMarks[index]].compactMap { $0 }
                let choices = (values[0].hasPrefix("relative:") ? [values[0]] + shared : shared + [values[0]]) + actorSpots[index]
                if let match = choices.flatMap({ candidates(for: $0, pose: decision.pose) })
                    .first(where: { isFree($0) && supportIsFree($0, for: physicalPose.layoutPosture) &&
                        floorIsClear($0, for: physicalPose) }) {
                    placement = match
                } else if needsSeat, let ordinarySeat = validPoses.first(where: { $0.id == "pose.sit_chair" }),
                          let freeSeat = preferred.filter({ SceneLayoutBlocking.supports(ordinarySeat, at: $0, floor: false, in: set) })
                            .flatMap({ candidates(for: $0.id, pose: ordinarySeat) })
                            .first(where: { isFree($0) && supportIsFree($0, for: .sitting) }) {
                    physicalPose = ordinarySeat
                    placement = freeSeat
                } else {
                    let floor = SceneLayoutBlocking.floorRequested(actorActions[index])
                    if !SceneLayoutBlocking.supports(decision.pose, at: nil, floor: floor, in: set),
                       let upright = validPoses.first(where: { $0.id == "pose.stand_neutral" }) {
                        physicalPose = upright
                    }
                    placement = freePosition(index: index, spacing: 0.75, for: physicalPose)
                }
            } else if let spot = chosenSpot {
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
            reserve(placement, posture: physicalPose.layoutPosture)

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
                through = placement["spot"]?.stringValue == window && (!descriptionDriven || lookingOut[index])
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
            if face == ScenePlacementCue.workSurfaceFacing {
                let surface = anchorCues[index]
                let origin = SceneLayoutBlocking.position(placement, in: spots)
                if let origin, let direction = surface?.surfaceHeading(from: origin, in: set) {
                    facing = SceneLayoutBlocking.facing(direction).objectValue ?? ["toward": .string("camera")]
                } else {
                    facing = ["toward": .string("camera")]
                }
            }
            if descriptionDriven,
               let mark = spots.first(where: { $0.id == placement["spot"]?.stringValue }),
               let yaw = mark.yaw,
               physicalPose.id == "pose.climb_ladder" ||
               (openingYaw == nil && !through && mark.layoutFeature != nil &&
                face == "spot:" + mark.id && placement["offset"] == nil) {
                facing = ["yaw": .double(yaw)]
            }
            if face.hasPrefix("along:") {
                let openingID = String(face.dropFirst("along:".count))
                if let yaw = set.openings?.first(where: { $0.id == openingID })?.inside?.yaw {
                    facing = ["yaw": .double(yaw + 90)]
                }
            }
            if let mark = geometry?.marks.first(where: { $0.id == markToken && SceneLayoutBlocking.at($0.position) == placement }),
               physicalPose.id == "pose.lean_counter" || face == "camera" || face.hasPrefix("spot:") {
                facing = ["yaw": .double(mark.yaw)]
            }
            if let (relation, peer) = {
                let parts = markToken.split(separator: ":")
                guard parts.count == 3, parts[0] == "relative", let relation = LayoutRelation(rawValue: String(parts[1])),
                      let peer = id(for: String(parts[2])) else { return nil as (LayoutRelation, String)? }
                return (relation, peer)
            }(), relation == .facing || relation == .across || (relation == .beside && roles[index].gesture != nil) {
                facing = ["toward": .string(peer)]
            }
            if through { facing["through"] = .bool(true) }
            let explicitPeerGaze = names.indices.contains { peer in
                guard peer != index else { return false }
                let target = names.count == 2 ? "(?:" + namePatterns[peer] + #"|\b(?:him|her|them)\b)"# : namePatterns[peer]
                return SceneLayoutRules.matches(
                    SceneLayoutRules.gazeToward + #"(?:(?:the|a|an|his|her|their)\s+)?"# + target + #"(?!['’]s)"#,
                    actorActions[index].lowercased()
                )
            }
            let explicitPlaceGaze = (face.hasPrefix("spot:") || face.hasPrefix("opening:")) &&
                SceneLayoutRules.matches(
                    SceneLayoutRules.gazeToward + #"(?:[\p{L}-]+\s+){0,3}(?:windows?|doors?|doorways?|entrances?|exits?)\b"#,
                    motionActions[index]
                )
            if descriptionDriven, !explicitPeerGaze, !explicitPlaceGaze,
               let support = spots.first(where: { $0.id == placement["spot"]?.stringValue }),
               let yaw = SceneLayoutBlocking.seatYaw(at: placement, spot: support, in: set) {
                if physicalPose.layoutPosture == .lying && ["bed", "seat"].contains(support.kind ?? "") {
                    let axis = support.kind == "bed" ? yaw : yaw - 90
                    facing = ["yaw": .double(axis)]
                } else if physicalPose.layoutPosture == .sitting && !support.id.hasPrefix("stool") {
                    facing = ["yaw": .double(yaw)]
                }
            }
            let walking = validPoses.first { $0.id == "pose.walk_casual" }
            let travelPose = movements[index] == .fleeing ? validPoses.first { $0.id == "pose.run_sprint" } ?? walking : walking
            let pose: CatalogPoseInfo
            if (peer != nil || departure) && !locked.contains(key) && decision.pose.group != "locomotion" {
                pose = travelPose ?? decision.pose
            } else if !descriptionDriven, decision.posture == .sitting, values[0] == "keep",
                      let spot = spots.first(where: { $0.id == placement["spot"]?.stringValue }),
                      !["seat", "bed"].contains(spot.kind ?? ""), let floor = validPoses.first(where: { $0.id == "pose.sit_floor" }) {
                pose = floor
            } else {
                pose = physicalPose
            }
            var member: [String: JSONValue] = [
                "id": .string(key), "at": placement, "pose": .string(pose.id), "facing": .object(facing),
                "layout_lock": .bool(true),
            ]
            if descriptionDriven, let contact = roles[index].handPeer, characters.indices.contains(contact) {
                member["hand_contact"] = .string(characters[contact].id.uuidString.lowercased())
            }
            if let upperPose = decision.upperPose, pose.id != upperPose {
                let validTravelGesture = pose.group == "locomotion" && upperPose == "pose.look_back_shoulder"
                let faceGesture = ["pose.talk_phone", "pose.drink_cup", "pose.eat_bite"].contains(upperPose) &&
                    physicalPose.layoutPosture != .lying && decision.prop?.holdable == "one_hand"
                let displayGesture = upperPose == "pose.hold_out_give" && decision.prop?.holdable == "one_hand"
                if (validTravelGesture || faceGesture || displayGesture) &&
                    (upperPose != "pose.talk_phone" || decision.prop?.id == "prop.smartphone") {
                    member["upper_pose"] = .string(upperPose)
                }
            }
            if let look = looks[character.id] { member["look"] = look }
            if unlisted.contains(character.id) { member["name"] = .string(character.name) }
            if let movement { member["moving_toward"] = .string(movement) }
            if departure, !locked.contains(key) { member["leaving_from"] = .string(peer ?? "set") }
            else if let peer, !departure { member[String(relation[0])] = .string(peer) }
            if let prop = decision.prop, namedPropOwners[prop.id].map({ $0 == index }) ?? true,
               !(descriptionDriven && pose.id == "pose.climb_ladder" && prop.id == "prop.ladder" && setProps.contains(prop.id)) {
                let fromUnavailablePose = descriptionDriven && physicalPose.id != decision.pose.id &&
                    decision.pose.requiredProp.flatMap {
                        SceneLayoutRules.requiredProp($0, catalog: validProps, preferred: [prop.id])?.id
                    } == prop.id
                let namedLocally = fromUnavailablePose && SceneLayoutRules.propCandidates(in: actorActions[index], catalog: validProps)
                    .contains(where: { $0.id == prop.id })
                if !fromUnavailablePose || namedLocally {
                    let explicitLeft = descriptionDriven && SceneLayoutRules.matches(
                        #"\b(?:in|with) (?:his |her |their |the )?left hand\b"#, motionActions[index]
                    )
                    let explicitRight = descriptionDriven && SceneLayoutRules.matches(
                        #"\b(?:in|with) (?:his |her |their |the )?right hand\b"#, motionActions[index]
                    )
                    let phoneByDriverWindow = descriptionDriven && !explicitRight && prop.id == "prop.smartphone"
                        && (pose.id == "pose.talk_phone" || decision.upperPose == "pose.talk_phone")
                        && all.last == "vantage:outside:driver_window"
                        && placement["spot"] == .string("driver_seat")
                    let explicitBoth = descriptionDriven && decision.upperPose == nil && SceneLayoutRules.matches(
                        #"\b(?:in|with) (?:his |her |their |the )?(?:both|two) hands\b"#, motionActions[index]
                    )
                    let hand = prop.holdable == "two_hands" || explicitBoth ? "both" : explicitLeft || phoneByDriverWindow ? "left" : "right"
                    member["hold"] = .object([hand: .string(prop.id)])
                    if descriptionDriven && hand == "right" && prop.id == "prop.flashlight",
                       [.sitting, .kneeling, .crouching].contains(pose.layoutPosture),
                       member["upper_pose"] == nil, validPoses.contains(where: { $0.id == "pose.hold_flashlight" }) {
                        member["upper_pose"] = .string("pose.hold_flashlight")
                    }
                    if descriptionDriven && hand == "both", prop.category == "containers_boxes",
                       pose.group == "locomotion", member["upper_pose"] == nil,
                       validPoses.contains(where: { $0.id == "pose.carry_box" }) {
                        member["upper_pose"] = .string("pose.carry_box")
                    }
                    held.insert(prop.id)
                }
            }
            positioned[index] = .object(member)
        }

        let placed = characters.indices.compactMap { positioned[$0] }
        guard placed.count == characters.count else { throw SceneLayoutError.invalidScene }
        var cast = placed
        cast += pinnedCast.filter { member in
            guard let id = member["id"]?.stringValue else { return false }
            return !currentIDs.contains(id)
        }
        let staticStart = characters.count * 3
        for (index, propID) in staticCandidates.enumerated() where !held.contains(propID) {
            let spot = all[staticStart + index]
            guard spot != "omit" else { continue }
            let surface = namedSurfaces.first { "surface:" + $0.node == spot }
            let picked = surface.map {
                let occupants = (cast + props).compactMap { SceneLayoutBlocking.position($0["at"], in: spots) }
                let center = geometry?.topPosition(on: $0, avoiding: occupants) ?? $0.bounds.center
                return SceneLayoutBlocking.at(SIMD3(center.x, $0.bounds.max.y + 0.018, center.z))
            } ?? spots.first { $0.id == spot }.map(at)
            let placement = picked.flatMap { !keepsPins || isFree($0) ? $0 : nil }
                ?? freePosition(index: index, spacing: 0.35)
            if keepsPins && !isFree(placement) { continue }
            if keepsPins { reserve(placement) }
            var prop: [String: JSONValue] = ["id": .string(propID), "at": placement]
            if let surface, picked == placement { prop["support"] = .string(surface.node) }
            props.append(.object(prop))
        }

        let side = all[all.count - 1]
        let requestedSize: CameraShot = if side.hasPrefix("over_shoulder:") { .shoulder }
            else if side.hasPrefix("pov:") { .pov }
            else { Scene3DHelper.cameraShot(from: all[all.count - 3]) }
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
        let insideWindowPOV = descriptionDriven && requestedSize == .pov && side.hasPrefix("vantage:inside:")
            ? windows.first { side == "vantage:inside:" + $0 } : nil
        let chosenAnchor = side.split(separator: ":", maxSplits: 1).last.flatMap { codes.firstIndex(of: String($0)) }
            ?? (insideWindowPOV == nil ? nil : namedEyes)
        if side.hasPrefix("behind_person:"), let anchor = chosenAnchor, characters.count > 1 {
            let target = cameraDepth?.target ?? codes.firstIndex(of: subject).flatMap { $0 == anchor ? nil : $0 }
                ?? characters.indices.first { $0 != anchor }
            if let target {
                subject = codes[target]
                if var fields = cast[anchor].objectValue, fields["pinned"] != .bool(true),
                   let id = cast[target]["id"] {
                    fields["facing"] = .object(["toward": id])
                    cast[anchor] = .object(fields)
                }
                let local = motionActions[target]
                let ownAction = local.range(of: namePatterns[target], options: .regularExpression)
                    .map { String(local[$0.upperBound...]) } ?? local
                if cameraDepth?.target == target, var fields = cast[target].objectValue, fields["pinned"] != .bool(true),
                   fields["hold"] != nil, !travelers.contains(target),
                   !SceneLayoutRules.matches(#"\b(?:look\w*|gaz\w*|fac(?:e|es|ing))\b"#, ownAction),
                   let id = cast[anchor]["id"] {
                    fields["facing"] = .object(["toward": id])
                    cast[target] = .object(fields)
                }
            }
        }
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
        let originalCast = cast
        let supported = descriptionDriven ? Set(cast.compactMap { actor -> String? in
            guard let id = actor["id"]?.stringValue,
                  let pose = validPoses.first(where: { $0.id == actor["pose"]?.stringValue }),
                  pose.layoutPosture == .sitting || pose.layoutPosture == .lying else { return nil }
            return id
        }) : []
        let keptFormation = descriptionDriven ? Set(formationActors.compactMap { index in
            all[index * 3].hasPrefix("relative:") ||
                formationActors.contains(where: { spatialRelations[$0] == index && all[$0 * 3].hasPrefix("relative:") })
                ? cast[index]["id"]?.stringValue : nil
        }) : []
        let fixedMarks = Set(joint.keys.compactMap { index in
            movements[index] == .staying || formationActors.contains(index) ? cast[index]["id"]?.stringValue : nil
        })
        SceneLayoutBlocking.resolve(in: &cast, set: set, locked: locked.union(supported).union(keptFormation).union(fixedMarks))
        if descriptionDriven {
            var restored = Set<Int>()
            for index in cast.indices {
                guard let id = cast[index]["id"]?.stringValue, supported.contains(id),
                      var member = cast[index].objectValue else { continue }
                member["facing"] = originalCast[index]["facing"]
                cast[index] = .object(member)
            }
            for index in cast.indices where cast[index]["at"] != originalCast[index]["at"] {
                guard let placement = cast[index]["at"], let pose = validPoses.first(where: { $0.id == cast[index]["pose"]?.stringValue }),
                      !floorIsClear(placement, for: pose), var member = cast[index].objectValue else { continue }
                member["at"] = originalCast[index]["at"]
                cast[index] = .object(member)
                restored.insert(index)
            }
            let points = cast.compactMap { SceneLayoutBlocking.position($0["at"], in: spots) }
            let overlaps = points.indices.contains { index in
                points[..<index].contains { hypot(points[index].x - $0.x, points[index].z - $0.z) < 0.55 }
            }
            if overlaps {
                for index in cast.indices where cast[index]["at"] != originalCast[index]["at"] {
                    guard var member = cast[index].objectValue else { continue }
                    member["at"] = originalCast[index]["at"]
                    cast[index] = .object(member)
                    restored.insert(index)
                }
            }
            for index in restored {
                guard var member = cast[index].objectValue, member["pinned"] != .bool(true),
                      let sourceID = member["leaving_from"] ?? member["flees_from"],
                      let source = cast.first(where: { $0["id"] == sourceID }),
                      let sourcePoint = SceneLayoutBlocking.position(source["at"], in: spots),
                      let point = SceneLayoutBlocking.position(member["at"], in: spots),
                      let away = SceneLayoutBlocking.direction(from: sourcePoint, to: point) else { continue }
                member["facing"] = SceneLayoutBlocking.facing(away)
                cast[index] = .object(member)
            }
        }
        let observed = codes.firstIndex(of: subject) ?? (cast.isEmpty ? nil : 0)
        if closeFace && explicitRear && side == "behind", let observed,
           var fields = cast[observed].objectValue, fields["pinned"] != .bool(true),
           fields["facing"]?["toward"] == .string("camera") {
            fields["facing"] = .object(["toward": .string("away_from_camera")])
            cast[observed] = .object(fields)
        }
        if side == "follow_behind" || descriptionDriven && (followView || towardView) {
            let directed: Set<Int> = descriptionDriven && !travelers.isEmpty ? travelers : Set([observed].compactMap { $0 })
            let orientation = side == "follow_behind" || followView ? "away_from_camera" : "camera"
            for index in directed {
                guard var fields = cast[index].objectValue, fields["pinned"] != .bool(true) else { continue }
                if descriptionDriven && orientation == "away_from_camera", motionActions.indices.contains(index),
                    !SceneLayoutRules.matches(SceneLayoutRules.awayFromViewer, motionActions[index]),
                   let source = fields["leaving_from"]?.stringValue, source != "set" { continue }
                fields["facing"] = .object(["toward": .string(orientation)])
                cast[index] = .object(fields)
            }
        }
        if descriptionDriven, let anchor = chosenAnchor, let observed, anchor != observed,
           [.pov, .shoulder].contains(requestedSize), var fields = cast[anchor].objectValue,
           fields["pinned"] != .bool(true), let target = cast[observed]["id"],
           !(requestedSize == .shoulder && fields["at"]?["spot"] == .string("driver_seat")),
           cue?.explicit == true || ["camera", "away_from_camera"].contains(fields["facing"]?["toward"]?.stringValue ?? "") {
            fields["facing"] = .object(["toward": target])
            cast[anchor] = .object(fields)
        }
        if descriptionDriven, requestedSize == .pov, let anchor = chosenAnchor, subject.hasPrefix("spot:"),
           var fields = cast[anchor].objectValue, fields["pinned"] != .bool(true) {
            var aim = fields["facing"]?.objectValue ?? [:]
            aim["yaw"] = nil
            aim["toward"] = .string(subject)
            fields["facing"] = .object(aim)
            cast[anchor] = .object(fields)
        }
        if descriptionDriven {
            let partners = DescriptionBlocking.interactionPartners(in: action, names: names, activities: actorActions, roles: roles)
            for relation in jointRelations where relation.kind == .behind || relation.kind == .front {
                let index = relation.peer
                guard partners[index] == nil, movements[index] == .staying, decisions[index].posture == .standing,
                      !SceneLayoutRules.matches(#"\b(?:look\w*|gaz\w*|peer\w*|watch\w*|fac(?:e|es|ing))\b"#, motionActions[index]),
                      var fields = cast[index].objectValue, fields["pinned"] != .bool(true),
                      let peer = SceneLayoutBlocking.position(fields["at"], in: spots),
                      let actor = SceneLayoutBlocking.position(cast[relation.actor]["at"], in: spots),
                      let direction = SceneLayoutBlocking.direction(from: peer, to: actor) else { continue }
                fields["facing"] = SceneLayoutBlocking.facing(relation.kind == .behind ? -direction : direction)
                cast[index] = .object(fields)
            }
            let sharedTarget = DescriptionBlocking.sharedFacingSpot(in: action, activities: motionActions, spots: spots)
            let acrossRoad = SceneLayoutRules.matches(
                #"\b(?:look\w*|gaz\w*|watch\w*|fac(?:e|es|ing))\s+(?:straight\s+)?across (?:the |a )?(?:road|street)\b"#, lowered
            ) ? geometry?.acrossRoad(in: set) : nil
            let forwardCue = #"\b(?:back(?:s)? to|fac(?:e|es|ing)|look\w*|gaz\w*|star(?:e|es|ing))\s+(?:straight\s+)?(?:ahead|forward|away|(?:out|through) (?:the |a )?(?:window|windshield)|at (?:the )?(?:road|camera|screen|television))\b"#
            for index in characters.indices {
                guard var fields = cast[index].objectValue, fields["pinned"] != .bool(true),
                      !(index == chosenAnchor && [.pov, .shoulder].contains(requestedSize)),
                      decisions[index].facing != ScenePlacementCue.workSurfaceFacing,
                      !SceneLayoutRules.matches(forwardCue, motionActions[index]),
                      fields["leaving_from"] == nil else { continue }
                if let peer = partners[index], let target = cast[peer]["id"] {
                    fields["facing"] = .object(["toward": target])
                } else if let peer = groupTargets[index].first, let target = cast[peer]["id"] {
                    fields["facing"] = .object(["toward": target])
                } else if let acrossRoad, let point = SceneLayoutBlocking.position(fields["at"], in: spots),
                          let direction = SceneLayoutBlocking.direction(from: point, to: acrossRoad) {
                    fields["facing"] = SceneLayoutBlocking.facing(direction)
                } else if let sharedTarget, !followView, !towardView,
                          (partners.isEmpty && travelers.contains(index)) ||
                          SceneLayoutRules.matches(#"\b(?:watch\w*|look\w* at)\b"#, motionActions[index]) {
                    fields["facing"] = .object(["toward": .string("spot:" + sharedTarget)])
                }
                cast[index] = .object(fields)
            }
        }
        if closeFace && !explicitRear && side == "front", let observed, var fields = cast[observed].objectValue,
           fields["pinned"] != .bool(true), observed < motionActions.count,
           !cast.contains(where: { $0["id"] == fields["facing"]?["toward"] }),
           !SceneLayoutRules.matches(#"\b(?:look\w*|gaz\w*|peer\w*|watch\w*|fac(?:e|es|ing))\s+(?:[a-z]+\s+){0,2}(?:at|out|away|toward|through)\b"#,
                                     motionActions[observed]) {
            fields["facing"] = .object(["toward": .string("camera")])
            cast[observed] = .object(fields)
        }
        var camera = camera(size: requestedSize, subject: subject, side: side, cast: cast, id: id)
        if angle != nil, var from = camera["from"]?.objectValue {
            from["height"] = .string(all[heightIndex])
            camera["from"] = .object(from)
        }
        if !outsideView, angle == nil, frame.layoutShotSize == nil, requestedSize == .wide || requestedSize == .medium,
           let index = codes.firstIndex(of: subject), !descriptionDriven || lookingOut[index], let anchor = id(for: subject),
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
        if descriptionDriven {
            camera["readable_cast"] = .bool(true)
            camera["verify_visibility"] = .bool(true)
            let requestedRear = followView || lookingOut.contains(true) || explicitRear
            if !requestedRear && ([.medium, .mediumClose].contains(requestedSize) || closeFace) {
                camera["prefer_visible_faces"] = .bool(true)
            }
            if subject == "cast", [.close, .extremeClose, .mediumClose].contains(requestedSize) {
                let headPoints = characters.indices.compactMap { index -> SIMD3<Double>? in
                    guard let root = SceneLayoutBlocking.position(cast[index]["at"], in: spots) else { return nil }
                    let height: Double = switch decisions[index].posture {
                    case .standing: 1.53
                    case .sitting: 1.08
                    case .kneeling, .crouching: 0.95
                    case .lying: 0.30
                    }
                    let young = (cast[index]["look"]?["age"]?.intValue ?? 35) < 13
                    return root + SIMD3(0, young ? height * 0.82 : height, 0)
                }
                if !headPoints.isEmpty {
                    let center = headPoints.reduce(.zero, +) / Double(headPoints.count)
                    camera["look_at"] = .array([center.x, center.y, center.z].map(JSONValue.double))
                    camera["lens_mm"] = .double(requestedSize == .mediumClose ? 50 : 57)
                    camera["frame_action"] = .bool(false)
                }
            } else if closeFace && [.close, .extremeClose, .mediumClose].contains(requestedSize),
                      let observed, !closeGroup, let focus = cast[observed]["id"] {
                let facialFraming = SceneLayoutRules.matches(
                    #"\bhead[- ]and[- ]shoulders\b|\b(?:close(?:[- ]up)?|tight)(?: (?:shot|view))? (?:of|on) (?:[\p{L}'’-]+\s+){0,3}(?:face|head|eyes)\b"#, lowered
                )
                let closeAction = motionActions.indices.contains(observed) ? motionActions[observed] : lowered
                let lowHeldAction = SceneLayoutRules.matches(
                    #"\b(?:in|on|across) (?:his|her|their|the) (?:lap|knees)\b|\b(?:at|below) (?:his|her|their|the) waist\b"#, closeAction
                ) && cast[observed]["hold"]?.objectValue?.isEmpty == false
                camera["tight_subject"] = focus
                camera["frame_action"] = .bool(lowHeldAction && !facialFraming)
            }
            if set.interior == false && [.wide, .extremeWide].contains(requestedSize),
               describedSize == .wide || describedSize == .extremeWide {
                camera["show_environment"] = .bool(true)
            }
            let actorPoints = cast.compactMap { SceneLayoutBlocking.position($0["at"], in: spots) }
            let namedNodes = geometry?.requiredFurniture(in: lowered, near: actorPoints) ?? []
            camera["required_furniture"] = .array(namedNodes.map(JSONValue.string))
            let heldProps = cast.flatMap { member -> [String] in
                if let tight = camera["tight_subject"], member["id"] != tight { return [] }
                return member["hold"]?.objectValue?.values.compactMap(\.stringValue) ?? []
            }
            let actionProps = paperOnSurface ? heldProps + ["prop.paper_sheet"] : heldProps
            camera["required_props"] = .array(Set(namedProps + actionProps).subtracting(setProps).sorted().map(JSONValue.string))
            if let routes = geometry?.routeNodes, !routes.isEmpty,
               SceneLayoutRules.matches(#"\b(?:the|a|along|down|on)\s+(?:[\p{L}-]+\s+){0,4}?(?:paths?|trails?)\b"#, lowered) {
                camera["required_route"] = .array(routes.map(JSONValue.string))
            }
            if let vantage = vantages.first(where: { $0.id == side }) {
                vantage.configure(&camera, set: set, height: angle == nil ? "eye" : all[heightIndex],
                                  anchor: chosenAnchor.flatMap { id(for: codes[$0]) })
            }
        }
        if side.hasPrefix("outside_window:") {
            camera["outside_opening"] = .string(String(side.dropFirst("outside_window:".count)))
        } else if !descriptionDriven && outsideView, let window = windows.first {
            camera["outside_opening"] = .string(window)
        } else if set.id == "set.car_interior" && camera["vantage_opening"] == nil {
            if !descriptionDriven && cameraOutside { camera["outside_opening"] = .string("driver_window") }
            else { camera["inside_vehicle"] = .bool(true) }
        }
        if let anchor = chosenAnchor, requestedSize == .pov {
            if let mark = insideWindowPOV ?? cast[anchor]["at"]?["spot"]?.stringValue,
               windows.contains(mark), subject != "spot:" + mark {
                camera["through_opening"] = .string(mark)
            }
            if let window = insideWindowPOV, var origin = camera["from"]?.objectValue,
               let point = LayoutGeometry.vector(origin["position"]?.arrayValue?.compactMap(\.doubleValue)) {
                origin["behind"] = cast[anchor]["id"]
                if cast[anchor]["at"]?["spot"] == .string(window),
                   let opening = set.openings?.first(where: { $0.id == window }),
                   let center = LayoutGeometry.vector(opening.position),
                   let ahead = SceneLayoutBlocking.direction(from: point, to: center) {
                    // Start just ahead of the observer's face while keeping the near plane inside the room.
                    let distance = min(0.22, max(0, hypot(center.x - point.x, center.z - point.z) - 0.04))
                    let eye = point + ahead * distance
                    origin["position"] = .array([.double(eye.x), .double(eye.y), .double(eye.z)])
                }
                camera["from"] = .object(origin)
            }
        }
        let cameraFocus = camera.removeValue(forKey: "focus")
        var root: [String: JSONValue] = [
            "format": .string("scenesketch.scene/1"), "set": .object(["id": .string(set.id)]),
            "cast": .array(cast), "props": .array(props), "camera": .object(camera),
        ]
        if descriptionDriven {
            let time = timeCue == nil ? "day" : all[all.count - 4]
            root["set"] = .object(["id": .string(set.id), "time": .string(time)])
        }
        if descriptionDriven, existing?["set"]?["pinned"] == .bool(true) { root["set"] = existing?["set"] }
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
        let fromFront = side == "front" || side.hasPrefix("outside_window:") || (side == "through_window" && windowID == nil)
        let fromSide = ["left", "right"].contains(side) ? side : (fromFront ? "front" : "behind")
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
