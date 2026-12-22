import Foundation

enum LayoutPosture: String, CaseIterable, Codable, Sendable {
    case standing, sitting, lying, kneeling, crouching
}

struct SceneLayoutCharacter {
    let posture: LayoutPosture
    let pose: CatalogPoseInfo
    let prop: CatalogPropInfo?
    let upperPose: String?
    let facing: String
    let movement: LayoutMovement
}

extension SceneLayout {
    func characterChoices(
        action: String, characters: [StoryEntity], codes: [String], set: CatalogSetInfo,
        poses: [CatalogPoseInfo], props: [CatalogPropInfo],
        priorCast: [String: JSONValue], actorActions: [String], roles: [DescriptionBlocking.Role]? = nil,
        namedVehicleSeats: [String?]? = nil, anchorCues: [ScenePlacementCue?]? = nil
    ) async throws -> [SceneLayoutCharacter] {
        let shotText = String(action.prefix(1100))
        let mentions = SceneLayoutRules.propCandidates(in: shotText, catalog: props)
        guard !characters.isEmpty else { return [] }
        let spots = set.spots ?? []
        let marks = SceneLayoutRules.rank(spots.map { ($0.id, [$0.kind ?? ""]) }, action: shotText, limit: 8)
        let facingSpots = (descriptionDriven ? spots.map(\.id)
            : marks + spots.filter { ["window", "door", "doorway"].contains($0.kind ?? "") }.map(\.id))
            .compactMap { id in spots.first { $0.id == id } }
        let facingMarks = facingSpots.map { ($0.kind == "window" ? "window:" : "spot:") + $0.id }
        let unmarkedOpenings = (set.openings ?? []).filter { opening in
            ["window", "door"].contains(opening.kind ?? "") &&
                !spots.contains { $0.id == opening.id } && opening.position?.count == 3
        }
        let defaultPose: [LayoutPosture: String] = [
            .standing: "pose.stand_neutral", .sitting: "pose.sit_chair", .lying: "pose.lie_floor_back",
            .kneeling: "pose.kneel_one_knee", .crouching: "pose.crouch_hide",
        ]
        let rankedProps = SceneLayoutRules.rank(props.filter(\.isHoldable).map { ($0.id, ($0.aliases ?? []) + ($0.tags ?? [])) },
                                                action: shotText, limit: mentions.isEmpty ? 5 : 3, threshold: mentions.isEmpty ? 2 : 5)
        let poseLabels = Dictionary(uniqueKeysWithValues: poses.map { ($0.id, $0.displayName) })
        let context = """
        Stage the named actor at the visible moment.  Use their own action and resolve pronouns from the whole shot.  Looking, turning, and watching someone leave change facing while the observer stays.  Keep the previous mark unless the actor travels on the set.  Driving inside a moving cabin is staying.  Use following behind a moving person, approaching toward a target, and fleeing from a threat.  A raised or lowered prop stays held.  Show a prop with its giver or explicit receiver during transfer, or in the hand as it leaves during a throw.  Use empty hands after release.  Choose a gesture compatible with posture and activity.
        Set: \(set.name)
        People: \(zip(codes, characters).map { "\($0): \($1.name)" }.joined(separator: ", "))
        Shot: \(shotText)
        """
        let descriptionNote = descriptionDriven ? """
        Stage helpers beside their recipient.  A person tucked into bed lies down.  Sleeping follows the named support.  Seated companions share furniture.  Riding a bicycle is travel.  Make instrument use visible in the hands.  Face a named opening from nearby.  Prefer a visible action over an idle pose.
        """ : ""
        let lowerAction = action.lowercased()
        let cameraCue = descriptionDriven ? SceneLayoutRules.cameraCue(in: action, names: characters.map(\.name)) : nil
        let insideVehicle = spots.contains { $0.id == "driver_seat" }
        let names = characters.map(\.name)
        let roleHints = roles ?? (descriptionDriven ? DescriptionBlocking.roles(in: action, names: names)
            : names.map { _ in DescriptionBlocking.Role() })
        let offeredProps = roleHints.enumerated().map { index, role in
            descriptionDriven && role.gesture == "give" && role.peer != nil
                ? SceneLayoutRules.offeredProp(in: actorActions[index].lowercased(), catalog: props) : nil
        }
        let namesInAction = names.map { SceneLayoutRules.matches(SceneLayoutRules.namePattern($0, among: names), lowerAction) }
        let collective = SceneLayoutRules.matches(#"\b(?:everyone|everybody|both|all (?:of them|three|four)|they|driver|passenger)\b"#, lowerAction)
        var groups: [LayoutQuestionGroup] = []
        var faceProps: [CatalogPropInfo?] = []
        var faceGestures: [String?] = []
        for (index, character) in characters.enumerated() {
            let label = "\(character.name) [\(codes[index])]"
            let prior = priorCast[character.id.uuidString.lowercased()]
            let previousPose = poses.first { $0.id == prior?["pose"]?.stringValue }
            let previousProps = ["both", "right", "left"].compactMap { prior?["hold"]?[$0]?.stringValue }
                .filter { id in props.contains { $0.id == id && $0.isHoldable } }
            let holding = previousProps.map { Scene3DHelper.humanLabel($0, droppingPrefix: "prop.") }.joined(separator: ", ")
            let localAction = String(actorActions[index].prefix(1100)).lowercased()
            let silent = previousPose != nil && !namesInAction[index] && localAction.isEmpty &&
                namesInAction.contains(true) && !collective
            let namedActor = SceneLayoutRules.namePattern(character.name, among: names)
            let observedTravel = lowerAction.range(of: #"\b(?:watch\w*|see\w*)\s+(?:the )?"# + namedActor +
                #"\s+(?:leav\w*|go\w*|walk\w*|run\w*|depart\w*|exit\w*)\b[^.!?;]{0,80}"#, options: .regularExpression)
                .map { String(lowerAction[$0]) } ?? ""
            let activity = localAction.isEmpty ? observedTravel : localAction
            let phoneGesture = "gesture:pose.talk_phone"
            let drinkGesture = "gesture:pose.drink_cup"
            let phoneAtEar = descriptionDriven && poses.contains { $0.id == "pose.talk_phone" } &&
                SceneLayoutRules.phoneAtEar(in: activity)
            let readsPhone = descriptionDriven && !phoneAtEar && SceneLayoutRules.readsPhone(in: activity)
            let drinking = descriptionDriven && poses.contains { $0.id == "pose.drink_cup" } &&
                SceneLayoutRules.drinking(in: activity)
            let eating = descriptionDriven && poses.contains { $0.id == "pose.eat_bite" } &&
                SceneLayoutRules.eating(in: activity)
            let showing = descriptionDriven && poses.contains { $0.id == "pose.hold_out_give" } &&
                SceneLayoutRules.showingHeldObject(in: activity)
            let foodGesture = "gesture:pose.eat_bite"
            let showGesture = "gesture:pose.hold_out_give"
            let faceGesture = phoneAtEar ? "pose.talk_phone" : drinking ? "pose.drink_cup" : eating ? "pose.eat_bite" : nil
            faceGestures.append(faceGesture)
            let role = roleHints[index]
            let offeredProp = offeredProps[index]
            let receivesProp = roleHints.indices.contains { roleHints[$0].peer == index && offeredProps[$0] != nil }
            let anchor = anchorCues?[index]
            let travel = descriptionDriven ? DescriptionBlocking.travelPose(in: activity, insideVehicle: insideVehicle) : nil
            let floor = SceneLayoutBlocking.floorRequested(activity)
            let possiblePoses = descriptionDriven ? poses.filter { pose in
                SceneLayoutBlocking.supports(pose, at: nil, floor: floor, in: set)
                    || spots.contains { SceneLayoutBlocking.supports(pose, at: $0, floor: floor, in: set) }
                    || (pose.id == "pose.lean_counter" && set.geometry?.sideOptions(for: activity, pose: pose).isEmpty == false)
            } : poses
            let byPosture = Dictionary(grouping: possiblePoses, by: \.layoutPosture)
            let postures = LayoutPosture.allCases.filter { byPosture[$0] != nil }
            let previousStance = previousPose?.layoutPosture.rawValue ?? "unknown"
            let previousMark = prior?["at"]?["spot"]?.stringValue ?? (prior == nil ? "unknown" : "same set")
            let instruments = descriptionDriven
                ? SceneLayoutRules.propCandidates(in: activity, catalog: props, asInstruments: true).map(\.id) : []
            let vehicleSeat = descriptionDriven && insideVehicle
                ? (namedVehicleSeats?[index] ?? SceneLayoutRules.vehicleSeat(for: character.name, activity: activity)) : nil
            let driver = vehicleSeat == "driver_seat"
            let phoneReading = readsPhone && !driver && travel == nil
            let passenger = vehicleSeat != nil && !driver || (descriptionDriven && insideVehicle &&
                SceneLayoutRules.matches(#"\b(?:rid(?:es|ing)|rode|sit(?:s|ting)?|sat)\s+(?:beside|next to|alongside)\b"#, activity))
            let seatCue = passenger || SceneLayoutRules.matches(#"\b(?:sit\w*|sat|seated|stool|armchair|driv\w*|steer\w*|bench|couch)\b"#, activity)
            let postureClause = activity.range(
                of: #"\b(?:fac(?:e|es|ing)|beside|next to|near|watch(?:es|ing)?|looking at)\s+(?:a|an|the|his|her|their)\s+"#,
                options: .regularExpression
            ).map { String(activity[..<$0.lowerBound]) } ?? activity
            let seatAfterName = activity.range(of: namedActor, options: .regularExpression).map { subject in
                SceneLayoutRules.matches(#"^\s+(?:(?:is|are)\s+)?(?:sits?|sitting|sat|seated)\b"#, String(activity[subject.upperBound...]))
            } ?? false
            let explicitSeat = descriptionDriven && (seatAfterName || SceneLayoutRules.seatedActivity(in: postureClause))
            let worksAtSurface = descriptionDriven && SceneLayoutRules.matches(
                #"\b(?:chop\w*|stir\w*|wip\w*|spread\w*|smooth\w*|set\w*|put\w*|hand\w*)\b[^.!?]{0,55}\b(?:(?:down|over|across|on|at)\b[^.!?]{0,45}\b(?:beds?|counters?|islands?|tables?|desks?|from)|(?:on|from)\s+(?:the\s+)?(?:other|opposite)\s+side)\b"#,
                postureClause
            )
            let leaningForward = descriptionDriven && SceneLayoutRules.matches(SceneLayoutRules.leansForward, postureClause)
            let upright = descriptionDriven && !explicitSeat && (
                SceneLayoutRules.matches(#"\b(?:stands?|standing|stood)\b"#, activity) ||
                leaningForward || SceneLayoutRules.matches(#"\blean(?:s|ed|ing)?\s+(?:on|over|against)\b"#, postureClause) ||
                (!seatCue && SceneLayoutRules.matches(#"\b(?:waits?|waiting)\b"#, activity)) || worksAtSurface
            )
            let upwardCue = SceneLayoutRules.matches(#"\b(?:standing up|stands up|gets up|got up|rises|rose|to (?:his|her|their) feet)\b"#, activity)
            let seatNote = seatCue || previousStance == "sitting"
                ? "Consider staying seated if \(character.name) keeps using the seat or is still driving." : ""
            let postureNote = upwardCue ? "Consider standing if \(character.name) gets to their feet."
                : passenger ? "Consider a seated passenger posture while this person rides alongside the driver." : seatNote
            let peers = codes.indices.filter { $0 != index }
            let gaze = descriptionDriven ? SceneLayoutRules.gazeToward
                : #"\b(?:looks?|looked|glanc\w*|turns?|stares?|gazes?|faces?|watches|peers?) (?:back |down |up )?(?:(?:at|to|toward)\s+)?"#
            let peerGaze = peers.compactMap { peer -> (String, String.Index)? in
                let name = SceneLayoutRules.namePattern(names[peer], among: names)
                let target = descriptionDriven && peers.count == 1 ? "(?:" + name + #"|\b(?:him|her|them)\b)"# : name
                let relationIsExplicit = descriptionDriven && LayoutRelation.match(
                    in: activity, toward: target
                ) == .facing
                let pattern = gaze + (descriptionDriven ? #"(?:(?:the|a|an|his|her|their)\s+)?"# : "")
                    + target + #"(?!['’]s)"#
                return activity.range(of: pattern, options: [.regularExpression, .backwards])
                    .map { (codes[peer], $0.lowerBound) } ?? (relationIsExplicit ? (codes[peer], activity.startIndex) : nil)
            }.max { $0.1 < $1.1 }?.0
            let possibleAim = facingSpots.enumerated().first { _, spot in
                let mark = spot.id.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "_", with: " ")
                let verbs = descriptionDriven ? #"\b(?:look\w*|peer\w*|gaz\w*|star\w*|watch\w*)[^.!?]{0,115}\b"#
                    : #"\b(?:look\w*|peer\w*|gaz\w*|star\w*)[^.!?]{0,65}\b"#
                return SceneLayoutRules.matches(verbs +
                    NSRegularExpression.escapedPattern(for: mark) + #"\b"#, activity)
            }.map { facingMarks[$0.offset] }
            let namedMarks = descriptionDriven ? SceneLayoutRules.namedSpots(in: activity, spots: facingSpots) : []
            let suggestedMarks = namedMarks.compactMap { id in
                facingSpots.firstIndex { $0.id == id }.map { facingMarks[$0] }
            }
            let shoulderFacing = cameraCue.flatMap { cue -> String? in
                guard cue.size == .shoulder, cue.explicit else { return nil }
                if cue.anchor == index { return cue.target.map { codes[$0] } }
                return cue.target == index || characters.count == 2 ? "camera" : nil
            }
            let facingHint = peerGaze ?? possibleAim ?? role.peer.map { codes[$0] } ?? shoulderFacing ?? suggestedMarks.first
            let backgroundForShoulder = shoulderFacing == "camera" && cameraCue?.anchor != index
            let statedTurn = descriptionDriven && SceneLayoutRules.matches(SceneLayoutRules.turnToSee, activity)
            let bodyTurn = statedTurn || SceneLayoutRules.matches(
                #"\b(?:glanc\w*|looks?|looked|looking|turn\w*|twist\w*)\s+(?:back|around|over (?:his|her|their) (?:own )?shoulder)\b"#,
                activity
            )
            let cameraBehind = descriptionDriven && SceneLayoutRules.matches(
                #"\bfrom behind\s+(?:(?:the|a|an|his|her|their)\s+)?"# + namedActor, lowerAction
            )
            let gazeNote = facingHint.map { "Possible gaze target: \($0). Check whether the actor actually faces that target at the end." } ?? ""
            let priorContext = """
            Actor: \(label).
            Actor's relevant action: \(String(activity.prefix(420))).
            Previous posture: \(previousStance). Previous pose: \(previousPose?.displayName ?? "unknown"). Previous mark: \(previousMark). Previous prop: \(holding.isEmpty ? "nothing" : holding).
            \(postureNote) \(gazeNote)
            """

            var actionPoses: [String] = descriptionDriven
                ? SceneLayoutRules.actionPoses(in: postureClause, insideVehicle: insideVehicle) : []
            if phoneAtEar && !explicitSeat && !insideVehicle && !actionPoses.contains("pose.talk_phone") {
                actionPoses.append("pose.talk_phone")
            }
            let catalogActions = descriptionDriven ? SceneLayoutRules.catalogActions(possiblePoses, in: activity) : [:]
            let firstActionPose = actionPoses.lazy.compactMap { id in possiblePoses.first { $0.id == id } }.first
            let hasInstrumentPose = possiblePoses.contains { pose in
                pose.requiredProp.map { requirement in
                    instruments.contains { $0 == requirement || $0 == "prop." + requirement || $0.hasPrefix("prop." + requirement + "_") }
                } == true
            }
            let sleep = descriptionDriven && SceneLayoutRules.matches(#"\b(?:asleep|sleep\w*|snooz\w*|doz\w*|nap\w*)\b"#, activity)
            let seatSleep = sleep && SceneLayoutRules.matches(#"\b(?:seat|chair|stool)\b"#, activity)
            let describedPosture: LayoutPosture? = if descriptionDriven && SceneLayoutRules.matches(
                #"\b(?:seated|sitting)\s+"# + namedActor, lowerAction
            ) { .sitting } else if descriptionDriven && SceneLayoutRules.matches(
                #"\b(?:standing|upright)\s+"# + namedActor, lowerAction
            ) { .standing } else { nil }
            let observing = activity.isEmpty && cameraCue?.explicit == true && cameraCue?.anchor == index
            let windowObserver = descriptionDriven && !insideVehicle && cameraCue?.size == .pov && cameraCue?.anchor == index &&
                !explicitSeat && SceneLayoutRules.matches(SceneLayoutRules.looksOutWindow, activity)
            let waitingPartner = descriptionDriven && activity.isEmpty && actorActions.indices.contains { actor in
                actor != index && SceneLayoutRules.matches(
                    DescriptionBlocking.verticalGaze + namedActor + #"(?!['’]s)"#, actorActions[actor].lowercased()
                )
            }
            let favored: LayoutPosture? = if let posture = role.posture { posture }
                else if driver || passenger { .sitting }
                else if let describedPosture { describedPosture }
                else if windowObserver { .standing }
                else if observing { previousPose?.layoutPosture ?? .standing }
                else if waitingPartner { previousPose?.layoutPosture ?? .standing }
                else if let firstActionPose, [.kneeling, .crouching].contains(firstActionPose.layoutPosture) { firstActionPose.layoutPosture }
                else if explicitSeat && !upwardCue { .sitting }
                else if let firstActionPose { firstActionPose.layoutPosture }
                else if hasInstrumentPose && !seatCue { .standing }
                else if seatSleep { .sitting }
                else if sleep && SceneLayoutRules.matches(#"\b(?:bed|couch|bench|sofa)\b"#, activity) { .lying }
                else if worksAtSurface && !explicitSeat { .standing }
                else if descriptionDriven && SceneLayoutRules.matches(#"\b(?:kneels?|kneeling|knelt|on (?:his|her|their|both) knees|on one knee)\b"#, postureClause) { .kneeling }
                else if descriptionDriven && SceneLayoutRules.matches(#"\b(?:crouch\w*|squats?|squatting|ducks? down)\b"#, activity) { .crouching }
                else if descriptionDriven && SceneLayoutRules.matches(#"\b(?:lies|lay|lying|lie)\b"#, activity) { .lying }
                else if travel == "pose.sit_drive" || passenger { .sitting }
                else if travel != nil || upright { .standing }
                else if anchor?.favorsGround == true { .standing }
                else if descriptionDriven && (seatCue || anchor?.impliesSeating == true ||
                    (role.furniture != nil && role.peer == nil)) && !upwardCue { .sitting }
                else { nil }
            let orderedPostures = postures.sorted {
                if $0 == favored { return $1 != favored }
                if $1 == favored { return false }
                return postures.firstIndex(of: $0)! < postures.firstIndex(of: $1)!
            }
            let postureOptions = (silent && !descriptionDriven ? previousPose.map { [$0.layoutPosture.rawValue] } : nil)
                ?? orderedPostures.map(\.rawValue)
            var posture = LayoutSlot("How is \(label) positioned at the end of the action?", postureOptions)
            if let favored {
                posture.preferences[favored.rawValue] = role.addressingGroup ? 17
                    : passenger || driver || upright || explicitSeat || firstActionPose != nil || describedPosture != nil ||
                        anchor?.favorsGround == true || windowObserver ? 15
                    : observing || waitingPartner ? 12 : hasInstrumentPose || sleep || role.posture != nil || travel != nil ? 6 : 3
            }
            posture.labels = [
                "standing": "upright on feet, including walking and running",
                "sitting": "seated on a chair, rock, bed edge, floor, or vehicle seat",
                "lying": "reclined or lying down",
                "kneeling": "one or both knees on the ground",
                "crouching": "squatting low on feet",
            ]
            let localProps = SceneLayoutRules.propCandidates(in: localAction, catalog: props).map(\.id)
            let workingProp = descriptionDriven ? SceneLayoutRules.workingProp(in: activity, named: localProps, catalog: props) : nil
            let pageTurn = descriptionDriven && SceneLayoutRules.pageTurn(in: activity)
            let faceProp: CatalogPropInfo? = if phoneAtEar {
                props.first { $0.id == "prop.smartphone" && $0.isHoldable }
            } else if drinking || eating {
                localProps.lazy.compactMap { id in
                    props.first { $0.id == id && $0.category == "food_drink" && $0.holdable == "one_hand" }
                }.first ?? props.first { $0.id == (eating ? "prop.apple" : "prop.cup") && $0.isHoldable }
            } else { nil }
            faceProps.append(faceProp)
            var seenProps = Set<String>()
            let retrieved = descriptionDriven ? SceneLayoutRules.retrievedProp(in: activity, catalog: props) : nil
            let directlyHeld = descriptionDriven && localProps.count > 1 ? SceneLayoutRules.directlyHeldProp(in: localAction, catalog: props) : nil
            let namedProps = [faceProp?.id, workingProp?.id, retrieved, directlyHeld, offeredProp].compactMap { $0 } +
                Array(localProps.reversed()) + mentions.map(\.id)
            let candidates = (namedProps + previousProps + (namedProps.isEmpty ? rankedProps : []))
                .filter { seenProps.insert($0).inserted }
            let heldOptions = silent ? [previousProps.first ?? "none"] : instruments + ["none"] + Array(candidates.prefix(8))
            var held = LayoutSlot("What prop is \(label) holding, carrying, or using in the final visible moment?", heldOptions)
            if descriptionDriven {
                if waitingPartner { held.preferences["none"] = 13 }
                else if (role.posture != nil || passenger) && localProps.isEmpty { held.preferences["none"] = 4 }
                if characters.count > 1 && !activity.isEmpty && localProps.isEmpty && !mentions.isEmpty {
                    held.preferences["none", default: 0] += 7
                }
                if localProps.isEmpty && instruments.isEmpty && previousProps.isEmpty && !activity.isEmpty {
                    held.preferences["none"] = max(12, held.preferences["none", default: 0])
                }
                for instrument in instruments { held.preferences[instrument] = 6 }
                if let faceProp { held.preferences[faceProp.id, default: 0] += 21 }
                if let workingProp { held.preferences[workingProp.id, default: 0] += 22 }
                if let retrieved { held.preferences[retrieved, default: 0] += 16 }
                if let directlyHeld { held.preferences[directlyHeld, default: 0] += 15 }
                if let offeredProp { held.preferences[offeredProp, default: 0] += 23 }
                if SceneLayoutRules.matches(
                    #"\b(?:holds?|holding|carr(?:ies|ying)|clutch\w*|grip\w*|read\w*|text\w*|pressed to|in (?:his|her|their|both) hands?)\b"#,
                    activity
                ) {
                    for local in localProps { held.preferences[local, default: 0] += 7 }
                }
            }
            held.labels = Dictionary(uniqueKeysWithValues: props.filter { held.options.contains($0.id) }.map { ($0.id, $0.displayName) })
            held.labels["none"] = "empty hands"
            var optionsByPosture: [String: [String]] = [:]
            var posePreferences: [String: Float] = [:]
            let unaidedGaze = descriptionDriven && localProps.isEmpty && previousProps.isEmpty && instruments.isEmpty &&
                (leaningForward || SceneLayoutRules.matches(#"\b(?:turn\w*|glanc\w*|look\w*)\s+(?:to (?:look|glance|face)\b|towards?\b|(?:right |straight )?(?:up|down|back|across|at)\b)"#, activity))
            for stance in postures {
                let compatible = byPosture[stance, default: []]
                let ranked = SceneLayoutRules.rank(compatible.map { ($0.id, $0.tags ?? []) },
                    action: localAction.isEmpty ? shotText : localAction, limit: 6, threshold: 2)
                let matched = compatible.filter { catalogActions[$0.id] != nil }.sorted { first, second in
                    let a = catalogActions[first.id, default: 0], b = catalogActions[second.id, default: 0]
                    return a == b ? first.id < second.id : a > b
                }.map(\.id)
                let fallback = compatible.first { $0.id == defaultPose[stance] } ?? compatible[0]
                let earlier = previousPose.flatMap { $0.layoutPosture == stance ? $0.id : nil }
                let usual: [String] = switch stance {
                case .standing: ["pose.walk_casual", "pose.run_sprint"]
                case .sitting: ["pose.sit_bed_edge", "pose.sit_floor", "pose.sit_read"]
                default: []
                }
                var seen = Set<String>()
                let seatedPhone = stance == .sitting && phoneAtEar && compatible.contains { $0.id == "pose.sit_chair" }
                let seatedDrink = stance == .sitting && drinking && !driver && compatible.contains { $0.id == "pose.sit_chair" }
                let seatedFood = stance == .sitting && eating && !driver && compatible.contains { $0.id == "pose.sit_chair" }
                let seatedShow = stance == .sitting && showing && !localProps.isEmpty &&
                    !driver && compatible.contains { $0.id == "pose.sit_chair" }
                let floorMentioned = SceneLayoutRules.matches(#"\b(?:floor|ground|grass|sand|dirt|cross-legged)\b"#, activity)
                let hasSeat = spots.contains { ["seat", "bed"].contains($0.kind ?? "") }
                let instrumentPoses = compatible.filter { pose in
                    guard let requirement = pose.requiredProp else { return false }
                    return instruments.contains {
                        $0 == requirement || $0 == "prop." + requirement || $0.hasPrefix("prop." + requirement + "_")
                    }
                }.map(\.id)
                let valid = Set(compatible.map(\.id).filter {
                    descriptionDriven || $0 != "pose.sit_floor" || floorMentioned || !hasSeat || earlier == "pose.sit_floor"
                })
                let restPose = sleep && stance == .sitting ? ["pose.sit_slumped"] : []
                let exact = actionPoses.filter { id in compatible.contains { $0.id == id } }
                for (index, id) in exact.enumerated() { posePreferences[id] = max(8, 14 - Float(index) * 3) }
                for id in matched {
                    let specificity = catalogActions[id, default: 0]
                    posePreferences[id] = specificity >= 2 ? min(23, 12 + Float(specificity) * 3) : 7
                }
                let workingPose: String? = if pageTurn || phoneReading {
                    stance == .sitting ? "pose.sit_read" : "pose.stand_read"
                } else if workingProp != nil && SceneLayoutRules.paperWork(in: activity) {
                    stance == .sitting ? "pose.sit_write" : "pose.stand_write"
                } else if receivesProp && stance == .sitting { "pose.sit_accept" }
                else if receivesProp && stance == .standing && travel == nil { "pose.reach_lean" }
                else if workingProp?.id == "prop.cloth" { "pose.wipe_surface" }
                else if workingProp?.id == "prop.cooking_knife_chopping" { "pose.stand_hold" }
                else { nil }
                let compatibleWork = workingPose.flatMap { valid.contains($0) ? $0 : nil }
                if let compatibleWork { posePreferences[compatibleWork, default: 0] += phoneReading ? 32 : 18 }
                if exact.contains("pose.talk_phone") { posePreferences["pose.talk_phone", default: 0] += 6 }
                if exact.contains("pose.look_back_shoulder") { posePreferences["pose.look_back_shoulder", default: 0] += 6 }
                if exact.contains("pose.climb_ladder") { posePreferences["pose.climb_ladder", default: 0] += 16 }
                if activity.isEmpty, stance == .standing, actorActions.contains(where: {
                    SceneLayoutRules.matches(SceneLayoutRules.turnToSee, $0.lowercased())
                }) { posePreferences["pose.stand_neutral", default: 0] += 10 }
                for id in instrumentPoses { posePreferences[id, default: 0] += 8 }
                for id in restPose { posePreferences[id] = 13 }
                if let travel { posePreferences[travel, default: 0] += 5 }
                if stance == .sitting {
                    if floor { posePreferences["pose.sit_floor", default: 0] += 25 }
                    else if anchor?.namesBed == true { posePreferences["pose.sit_bed_edge", default: 0] += 19 }
                    else if anchor?.namesSeat == true { posePreferences["pose.sit_bed_edge", default: 0] -= 16 }
                }
                if upright && stance == .standing && exact.isEmpty && instrumentPoses.isEmpty {
                    posePreferences["pose.stand_neutral", default: 0] += 6
                }
                if observing && stance == .standing {
                    posePreferences[earlier ?? "pose.stand_watching", default: 0] += 11
                }
                if waitingPartner && stance == .standing {
                    posePreferences[earlier ?? "pose.stand_neutral", default: 0] += 15
                }
                if driver {
                    posePreferences["pose.sit_drive", default: 0] += phoneAtEar ? 2 : 11
                }
                if passenger {
                    posePreferences["pose.sit_chair", default: 0] += sleep ? 3 : 10
                    posePreferences["pose.sit_drive", default: 0] -= 9
                }
                if insideVehicle, stance == .sitting, characters.count == 2,
                   SceneLayoutRules.matches(#"\b(?:fac(?:e|es|ed|ing)|look\w* at) (?:each other|one another)\b"#, lowerAction),
                   !SceneLayoutRules.matches(#"\b(?:driv(?:es?|ing)|drove|steer\w*)\b"#, activity) {
                    posePreferences["pose.sit_chair", default: 0] += 24
                    posePreferences["pose.sit_turn_look", default: 0] -= 10
                }
                if role.posture != nil && localProps.isEmpty {
                    for propPose in compatible where propPose.requiredProp != nil {
                        posePreferences[propPose.id, default: 0] -= 3
                    }
                }
                if unaidedGaze {
                    for propPose in compatible where propPose.group == "lean_look" && propPose.requiredProp != nil {
                        posePreferences[propPose.id, default: 0] -= 18
                    }
                }
                if (backgroundForShoulder || cameraBehind || peerGaze != nil) && !bodyTurn {
                    // Reserve the camera's shoulder cue for its foreground observer.
                    posePreferences["pose.look_back_shoulder", default: 0] -= 8
                    if backgroundForShoulder && stance == .sitting {
                        posePreferences["pose.sit_turn_look", default: 0] -= 16
                        posePreferences["pose.sit_chair", default: 0] += 6
                    }
                    if SceneLayoutRules.matches(#"\b(?:stands?|standing|waits?|waiting)\b"#, activity) {
                        posePreferences["pose.stand_neutral", default: 0] += 3
                    }
                }
                if stance == .standing && leaningForward && exact.contains("pose.reach_lean") {
                    posePreferences["pose.reach_lean", default: 0] += 14
                }
                if let gesture = role.gesture {
                    for id in SceneLayoutRules.rank(compatible.map { ($0.id, $0.tags ?? []) },
                                                    action: gesture, limit: 3) {
                        posePreferences[id, default: 0] += 3
                    }
                }
                if descriptionDriven, let match = ranked.first { posePreferences[match, default: 0] += 1 }
                let tail = descriptionDriven ? compatible.map(\.id) : compatible.prefix(4).map(\.id)
                let options = ([compatibleWork].compactMap { $0 } + exact + matched + instrumentPoses + restPose + (descriptionDriven ? ranked : []) + [fallback.id]
                               + [earlier].compactMap { $0 } + ranked + usual + tail)
                    .filter { valid.contains($0) && seen.insert($0).inserted }
                if seatedPhone { posePreferences[phoneGesture] = passenger ? 48 : 28 }
                if seatedDrink { posePreferences[drinkGesture] = 21 }
                if seatedFood { posePreferences[foodGesture] = 21 }
                if seatedShow { posePreferences[showGesture] = 22 }
                let seatedGestures = (seatedPhone ? [phoneGesture] : []) + (seatedDrink ? [drinkGesture] : []) +
                    (seatedFood ? [foodGesture] : []) + (seatedShow ? [showGesture] : [])
                optionsByPosture[stance.rawValue] = (silent && !descriptionDriven ? earlier.map { [$0] } : nil)
                    ?? (descriptionDriven ? seatedGestures + options : Array(options.prefix(10)))
            }
            var pose = LayoutSlot("What is \(label) doing in that posture in the final visible moment?", selector: posture, optionsByAnswer: optionsByPosture)
            pose.labels = poseLabels
            pose.labels[phoneGesture] = "sit while holding a phone at the right ear"
            pose.labels[drinkGesture] = "sit while raising a drink to the lips"
            pose.labels[foodGesture] = "sit while taking a bite"
            pose.labels[showGesture] = "sit while holding the object up for someone to see"
            pose.preferences = posePreferences
            let others = codes.indices.filter { $0 != index }
            let namedOpenings = descriptionDriven ? SceneLayoutRules.rank(
                unmarkedOpenings.map { ("opening:" + $0.id, [$0.kind ?? ""]) },
                action: activity, limit: unmarkedOpenings.count
            ) : []
            let besideOpenings = descriptionDriven && peerGaze == nil && possibleAim == nil && role.peer == nil
                ? (set.openings ?? []).filter { opening in
                    guard let kind = opening.kind, ["window", "door"].contains(kind),
                          opening.inside?.yaw != nil else { return false }
                    let feature = kind == "door" ? #"(?:doors?|doorways?)"# : #"windows?"#
                    return LayoutRelation.match(in: activity, toward: #"(?:\w+\s+){0,2}"# + feature + #"\b"#) == .beside
                } : []
            let alongOpening = besideOpenings.map { "along:" + $0.id }
            let surfaceFacing = anchor?.worksOnSurface == true && descriptionDriven ? ScenePlacementCue.workSurfaceFacing : nil
            var facingOptions = [surfaceFacing].compactMap { $0 } + alongOpening + [facingHint].compactMap { $0 } + suggestedMarks + namedOpenings +
                ["camera", "away_from_camera"] + others.map { codes[$0] } + unmarkedOpenings.map { "opening:" + $0.id } + facingMarks
            if silent {
                let target = prior?["facing"]?["toward"]?.stringValue ?? "camera"
                let peer = others.first { characters[$0].id.uuidString.lowercased() == target.lowercased() }
                let opening = target.hasPrefix("spot:") ? "window:" + target.dropFirst(5) : target
                let previous = peer.map { codes[$0] } ?? (facingOptions.contains(opening) ? opening : target)
                facingOptions = [facingOptions.contains(previous) ? previous : "camera"]
            }
            var facing = LayoutSlot("Whom or what does \(label) face?", facingOptions)
            if descriptionDriven, let facingHint {
                let namedView = facingHint.hasPrefix("window:") && SceneLayoutRules.matches(
                    #"\b(?:look\w*|peer\w*|watch\w*|gaz\w*|star\w*)\b"#, activity
                )
                facing.preferences[facingHint] = if facingHint == peerGaze || facingHint == possibleAim { 12 }
                    else if namedView || facingHint == shoulderFacing { 6 }
                    else { 2 }
            }
            if descriptionDriven && names.count == 1 && SceneLayoutRules.cameraHeight(in: lowerAction) != nil,
               peerGaze == nil && possibleAim == nil {
                facing.preferences["camera", default: 0] += 6
            }
            if descriptionDriven && travel != nil {
                if SceneLayoutRules.matches(SceneLayoutRules.towardViewer, activity) { facing.preferences["camera"] = 7 }
                if SceneLayoutRules.readsAsTravelAway(activity) { facing.preferences["away_from_camera"] = 8 }
            }
            facing.labels = Dictionary(uniqueKeysWithValues: others.map { (codes[$0], characters[$0].name) })
            facing.labels["camera"] = "forward with no specific target"
            facing.labels["away_from_camera"] = "turned away from the viewer with no specific target"
            if let surfaceFacing {
                facing.labels[surfaceFacing] = "face the surface this actor is working on"
                facing.preferences[surfaceFacing] = peerGaze == nil ? 22 : 7
            }
            for opening in besideOpenings {
                let token = "along:" + opening.id
                facing.labels[token] = "parallel to the wall beside the \(Scene3DHelper.humanLabel(opening.id))"
                facing.preferences[token] = 7
            }
            for opening in unmarkedOpenings {
                facing.labels["opening:" + opening.id] = Scene3DHelper.humanLabel(opening.id)
            }
            for (token, spot) in zip(facingMarks, facingSpots) {
                facing.labels[token] = Scene3DHelper.humanLabel(spot.id, droppingPrefix: "")
            }
            let movementText = activity.isEmpty && (characters.count == 1 || namesInAction[index]) ? lowerAction : activity
            let exits = SceneLayoutRules.matches(
                #"\b(?:leav\w*|left|exit\w*|depart\w*|offscreen|out of sight|(?:walk|run|sprint|stride|rush|head|go|goes|went|mov|storm|push)\w* (?:straight |back )?(?:out|off|away)|(?:go|leave)\b)\b"#,
                movementText)
            let follows = SceneLayoutRules.matches(
                #"\b(?:follow\w*|pursu\w*|chas\w*|trail(?:s|ed|ing)?\s+(?:close |right )?behind|lag(?:s|ged|ging)?(?: behind)?|(?:walk|run|sprint|march|hurry|stride|dash)\w* (?:(?:close|right|just) )?(?:behind|after))\b"#,
                movementText)
            let passes = SceneLayoutRules.matches(
                #"\b(?:ahead|takes? the lead|in the lead|lead(?:s|ing)?|led|(?:pass|elbow|move|step|run|walk|sidle|push)\w* (?:ahead of|past))\b"#,
                movementText)
            let escapes = SceneLayoutRules.matches(
                #"\b(?:flee\w*|escap\w*|bolts?|(?:run|rush|sprint|break)\w* [^.!?]{0,42}\baway\b|(?:run|rush|sprint)\w* for (?:the |an? )?(?:exit|door))\b"#,
                movementText)
            let enters = SceneLayoutRules.matches(
                #"\b(?:arriv\w*|enter\w*|emerg\w*|bursts? (?:in|out)|comes? in|return\w*|steps? (?:in|into|inside))\b"#, movementText)
            let retreats = travel != nil && SceneLayoutRules.matches(#"\baway from\b"#, movementText)
                && !SceneLayoutRules.matches(SceneLayoutRules.awayFromViewer, movementText)
            var possibleMovement: [LayoutMovement] = [.staying]
            if !silent {
                if follows { possibleMovement.append(.following) }
                if passes { possibleMovement.append(.passing) }
                possibleMovement.append(.approaching)
                if enters { possibleMovement.append(.arriving) }
                if exits || escapes || retreats { possibleMovement += [.withdrawing, .leaving] }
                if escapes { possibleMovement.append(.fleeing) }
            }
            var movement = LayoutSlot("How does \(label) travel in this shot?", possibleMovement.map(\.rawValue))
            movement.labels = [
                "staying": "same location, including sitting, standing up, gestures, turns, and riding or driving",
                "arriving": "physically enters this location",
                "leaving": "physically leaves the scene or is going out of sight",
                "approaching": "physically walks or runs toward a place or another person in the scene",
                "withdrawing": "physically moves away from someone while remaining in the scene",
                "following": "keeps moving behind a person, including trailing or lagging behind them",
                "passing": "moves ahead of another person or leads them in the same direction",
                "fleeing": "runs away from danger or pursuit",
            ]
            if follows { movement.preferences["following"] = 9 }
            if passes { movement.preferences["passing"] = 8 }
            if retreats { movement.preferences["withdrawing"] = 5 }
            else if travel != nil && travel != "pose.sit_drive" { movement.preferences["approaching"] = 2 }
            if role.peer != nil && travel == nil { movement.preferences["staying"] = 4 }
            let motionNote = passes ? "\nConsider passing if this actor moves in front of another person traveling in the same direction." :
                follows ? "\nConsider following if this actor moves behind another person traveling in the same direction." : ""
            groups.append(LayoutQuestionGroup(context: priorContext + motionNote, slots: [movement, posture, held, facing, pose]))
        }

        let selections = try await model.chooseForCast(scene: context + "\n" + descriptionNote, groups: groups)
        guard selections.count == groups.count else { throw SceneLayoutError.invalidChoices }
        var decisions: [SceneLayoutCharacter] = []
        for index in groups.indices {
            let selected = try groups[index].resolving(selections[index])
            groups[index].trace(selected)
            let selectedGesture = selected[4].hasPrefix("gesture:") ? String(selected[4].dropFirst("gesture:".count)) : nil
            let seatedSupport = if let anchor = anchorCues?[index], anchor.onFloor { "pose.sit_floor" }
                else if anchorCues?[index]?.namesBed == true { "pose.sit_bed_edge" } else { "pose.sit_chair" }
            let basePose = selectedGesture == nil ? selected[4] : seatedSupport
            guard let posture = LayoutPosture(rawValue: selected[1]),
                  let pose = poses.first(where: { $0.id == basePose }) else {
                throw SceneLayoutError.invalidChoices
            }
            let travelGesture = descriptionDriven && pose.group == "locomotion"
                ? SceneLayoutRules.actionPoses(in: actorActions[index].lowercased(), insideVehicle: false)
                    .first { ["pose.talk_phone", "pose.look_back_shoulder"].contains($0) }
                : nil
            let chosen = props.first { $0.id == selected[2] && $0.isHoldable }
            let propGesture = pose.layoutPosture != .lying && pose.id != "pose.sit_drive" && faceProps[index] != nil
                ? faceGestures[index] : nil
            let upperPose = selectedGesture ?? propGesture ?? travelGesture
            let implied: CatalogPropInfo?
            if pose.requiredProp == "any", mentions.count == 1, let mention = mentions.first {
                implied = props.first { $0.id == mention.id && $0.isHoldable }
            } else {
                implied = pose.requiredProp.flatMap {
                    SceneLayoutRules.requiredProp($0, catalog: props, preferred: mentions.map(\.id) + rankedProps)
                }
            }
            let usedInstrument = implied.flatMap { prop in
                descriptionDriven && SceneLayoutRules.propCandidates(
                    in: actorActions[index], catalog: props, asInstruments: true
                ).contains(where: { $0.id == prop.id }) ? prop : nil
            }
            let phone = descriptionDriven && (pose.id == "pose.talk_phone" || upperPose == "pose.talk_phone")
                ? props.first { $0.id == "prop.smartphone" && $0.isHoldable } : nil
            let drink = descriptionDriven && (pose.id == "pose.drink_cup" || upperPose == "pose.drink_cup")
                ? props.first { $0.id == "prop.cup" && $0.isHoldable } : nil
            let activity = actorActions[index].lowercased()
            let holding = descriptionDriven && SceneLayoutRules.matches(
                #"\b(?:hold\w*|held|carr(?:y|ies|ying|ied)|rais\w*|clutch\w*|grip\w*|in (?:his|her|their|both) hands?)\b"#, activity
            ) && !SceneLayoutRules.matches(#"\b(?:puts?|sets?|lays?|drops?|releases?)\s+[^.!?;]{0,55}\b(?:down|on|onto)\b"#, activity)
            let handProps = holding ? Set(SceneLayoutRules.propCandidates(in: activity, catalog: props).map(\.id)) : []
            let namedHeld = handProps.count == 1 ? props.first { handProps.contains($0.id) && $0.isHoldable } : nil
            let attached = phone ?? faceProps[index] ?? usedInstrument ?? namedHeld ?? chosen ?? implied ?? drink
            guard let movement = LayoutMovement(rawValue: selected[0]) else { throw SceneLayoutError.invalidChoices }
            decisions.append(SceneLayoutCharacter(posture: posture, pose: pose, prop: attached, upperPose: upperPose, facing: selected[3], movement: movement))
        }
        return decisions
    }
}
