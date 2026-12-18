import Foundation

enum LayoutPosture: String, CaseIterable, Codable, Sendable {
    case standing, sitting, lying, kneeling, crouching
}

struct SceneLayoutCharacter {
    let posture: LayoutPosture
    let pose: CatalogPoseInfo
    let prop: CatalogPropInfo?
    let facing: String
    let movement: LayoutMovement
}

extension SceneLayout {
    func characterChoices(
        action: String, characters: [StoryEntity], codes: [String], set: CatalogSetInfo,
        poses: [CatalogPoseInfo], props: [CatalogPropInfo],
        priorCast: [String: JSONValue], actorActions: [String]
    ) async throws -> (characters: [SceneLayoutCharacter], mentions: [SceneLayoutRules.PropMention]) {
        let mentions = SceneLayoutRules.propCandidates(in: action, catalog: props)
        guard !characters.isEmpty else { return ([], mentions) }
        let spots = set.spots ?? []
        let marks = SceneLayoutRules.rank(spots.map { ($0.id, [$0.kind ?? ""]) }, action: action, limit: 8)
        let facingSpots = (marks + spots.filter { ["window", "door", "doorway"].contains($0.kind ?? "") }.map(\.id))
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
        let byPosture = Dictionary(grouping: poses, by: \.layoutPosture)
        let postures = LayoutPosture.allCases.filter { byPosture[$0] != nil }
        let rankedProps = SceneLayoutRules.rank(props.filter(\.isHoldable).map { ($0.id, ($0.aliases ?? []) + ($0.tags ?? [])) },
                                                action: action, limit: mentions.isEmpty ? 5 : 3, threshold: mentions.isEmpty ? 2 : 5)
        let poseOptions = Dictionary(uniqueKeysWithValues: postures.map { posture in
            let compatible = byPosture[posture, default: []]
            let ranked = SceneLayoutRules.rank(compatible.map { ($0.id, $0.tags ?? []) }, action: action, limit: 6, threshold: 2)
            let fallback = compatible.first { $0.id == defaultPose[posture] } ?? compatible[0]
            var seen = Set<String>()
            let commonMotion = posture == .standing ? ["pose.walk_casual", "pose.run_sprint"] : []
            let options = ([fallback.id] + ranked + commonMotion + compatible.prefix(5).map(\.id))
                .filter { id in compatible.contains { $0.id == id } && seen.insert(id).inserted }
                .prefix(10)
            return (posture.rawValue, Array(options))
        })
        let poseLabels = Dictionary(uniqueKeysWithValues: poses.map { ($0.id, $0.displayName) })
        let context = """
        Storyboard a single visible moment.  Attribute actions, pronouns, and relative clauses to the person performing them.  Keep each person's previous posture when their posture is unstated.  Use standing for walking and running.  Report what is in the character's hands at the end of the visible action, or what they are carrying or actively passing in that moment.  When they set one object down and take another, choose the object they take.  Objects nearby, set down, or carried by somebody else do not count.  Choose a specific target when someone looks at, addresses, or approaches it.
        Set: \(set.name)
        People: \(characters.map(\.name).joined(separator: ", "))
        Shot: \(String(action.prefix(1100)))
        """
        let lowerAction = action.lowercased()
        let hasDeparture = SceneLayoutRules.matches(SceneLayoutBlocking.departure, lowerAction)
        let hasMotion = hasDeparture || SceneLayoutRules.matches(SceneLayoutBlocking.movement, lowerAction)
        let names = characters.map(\.name)
        let namesInAction = names.map { SceneLayoutRules.matches(SceneLayoutRules.namePattern($0, among: names), lowerAction) }
        var groups: [LayoutQuestionGroup] = []
        for (index, character) in characters.enumerated() {
            let label = "\(character.name) [\(codes[index])]"
            let prior = priorCast[character.id.uuidString.lowercased()]
            let previousPose = poses.first { $0.id == prior?["pose"]?.stringValue }
            let previousProps = ["both", "right", "left"].compactMap { prior?["hold"]?[$0]?.stringValue }
                .filter { id in props.contains { $0.id == id && $0.isHoldable } }
            let holding = previousProps.map { Scene3DHelper.humanLabel($0, droppingPrefix: "prop.") }
                .joined(separator: ", ")
            let localAction = actorActions[index].lowercased()
            let silent = prior != nil && characters.count > 1 && !namesInAction[index] &&
                localAction.isEmpty && namesInAction.contains(true) &&
                !SceneLayoutRules.matches(#"\b(?:he|she|they|his|her|their|everyone|both|woman|man|driver|passenger)\b"#, lowerAction)
            let sitsUp = SceneLayoutRules.matches(SceneLayoutBlocking.sitsUp, localAction)
            let rises = SceneLayoutRules.matches(SceneLayoutBlocking.rises, localAction)
            let staysSeated = previousPose?.layoutPosture == .sitting && !rises
            let tablePeer = SceneLayoutRules.matches(
                #"\b(?:sits?|seated|sat)\b[^.!?]{0,90}\bacross (?:the table )?from\s+"# + SceneLayoutRules.namePattern(character.name, among: names),
                lowerAction)
            let namedSeat = tablePeer || SceneLayoutRules.matches(SceneLayoutBlocking.sits, localAction) &&
                !SceneLayoutRules.matches(#"\b(?:beside|near|above) [^.]{0,40} who (?:sits?|sat)\b"#, localAction)
            let quietSeat = (namedSeat || staysSeated) && !SceneLayoutRules.matches(
                #"\b(?:lean\w*|slump\w*|bed|floor|ground|wheel|driv\w*|read\w*|whittl\w*|sprawl\w*|slouch\w*)\b"#, localAction)
            let wakesFacingUp = spots.contains { $0.kind == "bed" } && SceneLayoutRules.matches(
                #"\b(?:opens? (?:his|her|their) eyes|wakes? up|awakens?)\b[^.!?]*\b(?:ceiling|on (?:his|her|their) back)\b"#, localAction)
            let fixedPosture: LayoutPosture? = sitsUp || staysSeated || (namedSeat && !rises) ? .sitting
                : rises && previousPose?.layoutPosture == .sitting ? .standing
                : wakesFacingUp ? .lying
                : silent ? previousPose?.layoutPosture : nil
            let priorContext = "Only answer about \(character.name).  Previous posture: \(previousPose?.layoutPosture.rawValue ?? "unknown").  Previous prop: \(holding.isEmpty ? "nothing" : holding)."
            let posture = LayoutSlot("How is \(label) positioned at the end of the action?", fixedPosture.map { [$0.rawValue] } ?? postures.map(\.rawValue))
            let candidateProps = mentions.map(\.id) + previousProps + rankedProps
            let ownProps = SceneLayoutRules.propCandidates(in: localAction, catalog: props)
            let handAction = SceneLayoutRules.matches(
                #"\b(?:hold\w*|carry\w*|carries|take\w*|grab\w*|grip\w*|giv\w*|offering|pass\w*|put\w*|lift\w*|rais\w*|lower\w*|drink\w*|us(?:e[sd]?|ing)|bring\w*|draw\w*|read\w*|play\w*|aim\w*|wield\w*|fight\w*|pick\w* up)\b"#, localAction)
            let uninvolved = characters.count >= 4 && !localAction.isEmpty &&
                ownProps.isEmpty && !handAction && previousProps.isEmpty
            let graspCue = #"\b(?:clasp\w*|clutch\w*|grasp\w*|grab\w*|grip\w*|seiz\w*|hold(?:s|ing)?|carr(?:y|ies|ying)) (?:both hands (?:tightly )?on )?(?:the |a |an |his |her |their )?"#
            let explicitHold = localAction.range(of: graspCue, options: .regularExpression).flatMap { cue -> String? in
                let objectPhrase = String(localAction[cue.upperBound...].prefix { !".;,!?".contains($0) })
                let boundary = objectPhrase.range(of: #"\b(?:beside|near|next to|while|during)\b"#, options: .regularExpression)
                let handAction = boundary.map { String(objectPhrase[..<$0.lowerBound]) } ?? objectPhrase
                guard !SceneLayoutRules.matches(#"\b(?:lets? go|releas\w*|drops?|sets? [^.]* down)\b"#, localAction[cue.upperBound...].description)
                else { return nil }
                let grips = SceneLayoutRules.propCandidates(in: handAction, catalog: props)
                return grips.count == 1 ? grips[0].id : nil
            }
            let gearCue = SceneLayoutRules.namePattern(character.name, among: names) + #"\s*\(([^()]*)\)"#
            let gear = lowerAction.range(of: gearCue, options: .regularExpression).flatMap { range -> String? in
                guard let details = lowerAction[range].split(separator: "(", maxSplits: 1).last else { return nil }
                let items = SceneLayoutRules.propCandidates(in: String(details), catalog: props)
                guard items.count == 1, mentions.count == 1 else { return nil }
                let prop = props.first { $0.id == items[0].id }
                return prop?.layoutTags.contains(where: { ["weapon", "sword", "dagger", "shield"].contains($0) }) == true
                    ? prop?.id : nil
            }
            let holdOptions = (explicitHold ?? gear).map { [$0] } ??
                (silent || uninvolved ? [previousProps.first ?? "none"] : Array(candidateProps.prefix(8)) + ["none"])
            var held = LayoutSlot("What prop is \(label) holding, carrying, or using in the final visible moment?",
                                  holdOptions)
            held.labels = Dictionary(uniqueKeysWithValues: props.filter { held.options.contains($0.id) }
                .map { ($0.id, $0.displayName) })
            held.labels["none"] = "empty hands"
            var optionsByPosture = poseOptions
            let explicitFloor = SceneLayoutRules.matches(#"\b(?:floor|ground|grass)\b"#, localAction)
            if silent, let previousPose { optionsByPosture[previousPose.layoutPosture.rawValue] = [previousPose.id] }
            else if staysSeated, !explicitFloor, prior?["at"]?["spot"]?.stringValue != nil,
                    previousPose?.id != "pose.sit_floor" {
                optionsByPosture[LayoutPosture.sitting.rawValue]?.removeAll { $0 == "pose.sit_floor" }
            }
            if !silent, quietSeat, !rises, characters.count >= 3,
                    let neutralSeat = poseOptions[LayoutPosture.sitting.rawValue]?.first {
                optionsByPosture[LayoutPosture.sitting.rawValue] = [neutralSeat]
            }
            if sitsUp, previousPose?.layoutPosture == .lying || set.spots?.contains(where: { $0.kind == "bed" }) == true,
               poses.contains(where: { $0.id == "pose.sit_bed_edge" }) {
                optionsByPosture[LayoutPosture.sitting.rawValue] = ["pose.sit_bed_edge"]
            }
            var pose = LayoutSlot("What is \(label) doing in that posture in the final visible moment?", selector: posture, optionsByAnswer: optionsByPosture)
            pose.labels = poseLabels
            let others = codes.indices.filter { $0 != index }
            var facing = LayoutSlot("Whom or what does \(label) face?", ["camera", "away_from_camera"] + others.map { codes[$0] }
                                    + unmarkedOpenings.map { "opening:" + $0.id } + facingMarks)
            facing.labels = Dictionary(uniqueKeysWithValues: others.map { (codes[$0], characters[$0].name) })
            facing.labels["camera"] = "forward, no specific target"
            facing.labels["away_from_camera"] = "turned away from the camera"
            for opening in unmarkedOpenings {
                facing.labels["opening:" + opening.id] = Scene3DHelper.humanLabel(opening.id)
            }
            for (token, spot) in zip(facingMarks, facingSpots) {
                facing.labels[token] = Scene3DHelper.humanLabel(spot.id, droppingPrefix: "")
            }
            let watching = others.first { peer in
                let pattern = SceneLayoutBlocking.watchesDeparture + SceneLayoutRules.namePattern(names[peer], among: names)
                return SceneLayoutRules.matches(pattern, localAction)
            }
            let gazeCue = #"\b(?:eyes?\s+|(?:look(?:s|ed|ing)?|glanc(?:e[sd]?|ing)|gazes?|stares?|turns?|scowls?|glares?|frowns?|glowers?|smiles?) (?:back |out )?(?:at|to|toward)\s+)"#
            let explicitGaze = others.compactMap { peer -> (peer: Int, index: String.Index)? in
                let pattern = gazeCue + SceneLayoutRules.namePattern(names[peer], among: names)
                return localAction.range(of: pattern, options: [.regularExpression, .backwards])
                    .map { (peer, $0.lowerBound) }
            }.max { $0.index < $1.index }?.peer
            let throughWindshield = spots.contains { $0.id == "windshield" } && SceneLayoutRules.matches(
                #"\b(?:look\w*|glanc\w*|star\w*|gaze\w*) (?:forward )?through (?:the )?(?:windshield|windscreen)\b"#, localAction)
            if throughWindshield {
                facing = LayoutSlot(facing.name, ["window:windshield"])
            } else if let watching, hasDeparture {
                facing = LayoutSlot(facing.name, [codes[watching]])
            } else if let explicitGaze {
                facing = LayoutSlot(facing.name, [codes[explicitGaze]])
            } else if silent || (uninvolved && !SceneLayoutRules.matches(
                #"\b(?:look\w*|face[sd]?|facing|gaze\w*|stare\w*|eye[sd]?|watch\w*|glanc\w*|peer\w*|speak\w*|talk\w*|toward|approach\w*|follow\w*|wait\w* for)\b"#, localAction)) {
                let target = prior?["facing"]?["toward"]?.stringValue ?? "camera"
                let peer = others.first { characters[$0].id.uuidString.lowercased() == target }
                let priorFacing = peer.map { codes[$0] } ?? target
                facing = LayoutSlot(facing.name, [facing.options.contains(priorFacing) ? priorFacing : "camera"])
            }
            let movementOptions: [LayoutMovement]
            let directlyArrives = SceneLayoutRules.matches(
                #"\b(?:enter(?:s|ed|ing)?|arriv(?:es?|ed|ing)|return(?:s|ed|ing)? home)\b"#, localAction)
            let directlyWithdraws = SceneLayoutRules.matches(
                #"\b(?:run\w*|walk\w*|sprint\w*|step\w*|mov\w*)[ ,]+away\b"#, localAction)
            let directlyFollows = SceneLayoutRules.matches(SceneLayoutBlocking.follows, localAction)
            let travels = SceneLayoutRules.matches(SceneLayoutBlocking.movement, localAction)
            if silent || !hasMotion || (fixedPosture == .sitting && !rises) { movementOptions = [.staying] }
            else if directlyWithdraws { movementOptions = [.withdrawing] }
            else if directlyFollows && !SceneLayoutRules.matches(SceneLayoutBlocking.watchesDeparture, localAction) {
                movementOptions = [.following]
            } else if directlyArrives && !SceneLayoutRules.matches(SceneLayoutBlocking.departure, localAction) {
                movementOptions = [.arriving]
            } else if hasDeparture { movementOptions = [.staying, .leaving, .withdrawing, .fleeing, .following, .approaching, .arriving] }
            else if travels || localAction.isEmpty { movementOptions = [.staying, .approaching, .following, .arriving] }
            else { movementOptions = [.staying] }
            var movement = LayoutSlot("How does \(label) travel in this shot?", movementOptions.map(\.rawValue))
            movement.labels = [
                "staying": "stays in place (including turns and gestures)",
                "leaving": "leaves the scene or goes out of sight",
                "withdrawing": "moves away from another person",
                "fleeing": "runs away or escapes pursuit",
                "following": "follows or pursues another person",
                "approaching": "moves toward a person, object, or place",
                "arriving": "comes into the scene",
            ]
            groups.append(LayoutQuestionGroup(context: priorContext, slots: [posture, held, pose, facing, movement]))
        }

        let selections = try await model.chooseForCast(scene: context, groups: groups)
        guard selections.count == groups.count else { throw SceneLayoutError.invalidChoices }
        var decisions: [SceneLayoutCharacter] = []
        for index in groups.indices {
            let selected = try groups[index].resolving(selections[index])
            guard let posture = LayoutPosture(rawValue: selected[0]),
                  let pose = poses.first(where: { $0.id == selected[2] }) else {
                throw SceneLayoutError.invalidChoices
            }
            let chosen = props.first { $0.id == selected[1] && $0.isHoldable }
            let implied: CatalogPropInfo?
            if pose.requiredProp == "any", mentions.count == 1, let mention = mentions.first {
                implied = props.first { $0.id == mention.id && $0.isHoldable }
            } else {
                implied = pose.requiredProp.flatMap {
                    SceneLayoutRules.requiredProp($0, catalog: props, preferred: mentions.map(\.id) + rankedProps)
                }
            }
            var attached = chosen ?? implied
            if attached == nil, pose.group == "locomotion", mentions.count == 1, let mention = mentions.first,
               let prop = props.first(where: { $0.id == mention.id && $0.isHoldable }) {
                let name = characters[index].name
                let task = """
                Read the movement in the screenplay.  Carrying or lowering an object keeps it in hand.  Dropping or setting it down ends the hold.  Use only the actions of \(name).
                Shot: \(String(action.prefix(1100)))
                """
                let object = mention.missing ?? prop.displayName
                let answer = try await choices(context: task, slots: [
                    LayoutSlot("Is \(name) still holding the \(object) while moving?", ["yes", "no"]),
                ], scratchpad: false)
                if answer.first == "yes" { attached = prop }
            }
            guard let movement = LayoutMovement(rawValue: selected[4]) else { throw SceneLayoutError.invalidChoices }
            decisions.append(SceneLayoutCharacter(posture: posture, pose: pose, prop: attached, facing: selected[3], movement: movement))
        }
        return (decisions, mentions)
    }
}
