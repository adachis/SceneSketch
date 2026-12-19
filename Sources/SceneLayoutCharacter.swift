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
    ) async throws -> [SceneLayoutCharacter] {
        let shotText = String(action.prefix(1100))
        let mentions = SceneLayoutRules.propCandidates(in: shotText, catalog: props)
        guard !characters.isEmpty else { return [] }
        let spots = set.spots ?? []
        let marks = SceneLayoutRules.rank(spots.map { ($0.id, [$0.kind ?? ""]) }, action: shotText, limit: 8)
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
                                                action: shotText, limit: mentions.isEmpty ? 5 : 3, threshold: mentions.isEmpty ? 2 : 5)
        let poseLabels = Dictionary(uniqueKeysWithValues: poses.map { ($0.id, $0.displayName) })
        let context = """
        Stage the actor named in the question.  The whole shot identifies actors and resolves pronouns.  The actor's own action takes priority.  In "one person watches another leave," only the person leaving changes location.  Someone who trails a moving companion follows even if they move slowly.  A look or turn changes facing without moving the actor to another mark.  Keep the previous seat or standing mark unless the actor physically changes location.  Relative motion is measured on the set: someone driving a moving vehicle stays seated in the cabin.  A person watching someone leave can stay and face the person leaving.  Use following when the actor travels behind a person.  Use approaching when the actor travels toward a person or place in the shot.  Use fleeing for escape from a threat.  For an object transfer, show the prop with the person reaching out to pass it and with anyone explicitly shown accepting it.  If someone handles several objects, choose the one still in their hands or in the middle of being passed.  Someone who lowers or raises a prop still holds it.  A released object is absent from the hands after it has been put down or passed.  When depicting the decisive moment of a throw, include the object as it leaves the hands.  For pose, choose the body action that best fits both the selected posture and the actor's activity.
        Set: \(set.name)
        People: \(zip(codes, characters).map { "\($0): \($1.name)" }.joined(separator: ", "))
        Shot: \(shotText)
        """
        let lowerAction = action.lowercased()
        let names = characters.map(\.name)
        let namesInAction = names.map { SceneLayoutRules.matches(SceneLayoutRules.namePattern($0, among: names), lowerAction) }
        let collective = SceneLayoutRules.matches(#"\b(?:everyone|everybody|both|all (?:of them|three|four)|they|driver|passenger)\b"#, lowerAction)
        var groups: [LayoutQuestionGroup] = []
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
            let previousStance = previousPose?.layoutPosture.rawValue ?? "unknown"
            let previousMark = prior?["at"]?["spot"]?.stringValue ?? (prior == nil ? "unknown" : "same set")
            let opticalWindow = descriptionDriven ? facingSpots.first { $0.kind == "window" && ($0.sides ?? []).contains("inside") } : nil
            let viewingThroughBinoculars = SceneLayoutRules.matches(
                #"\b(?:watch\w*|look\w*|peer\w*|gaz\w*|star\w*)[^.!?;]{0,105}\bthrough (?:a pair of |the |his |her |their )?binoculars\b"#,
                activity
            )
            let watchesFromWindow = viewingThroughBinoculars && opticalWindow != nil &&
                SceneLayoutRules.matches(#"\bwindow\b"#, activity)
            let seatCue = SceneLayoutRules.matches(#"\b(?:sit\w*|sat|seated|stool|armchair|driv\w*|steer\w*|bench|couch)\b"#, activity)
            let upwardCue = SceneLayoutRules.matches(#"\b(?:standing up|stands up|gets up|got up|rises|rose|to (?:his|her|their) feet)\b"#, activity)
            let seatNote = seatCue || previousStance == "sitting"
                ? "Consider staying seated if \(character.name) keeps using the seat or is still driving." : ""
            let postureNote = upwardCue ? "Consider standing if \(character.name) gets to their feet." : seatNote
            let peers = codes.indices.filter { $0 != index }
            let gaze = #"\b(?:looks?|looked|glanc\w*|turns?|stares?|gazes?|faces?|watches|peers?) (?:back |down |up )?(?:(?:at|to|toward)\s+)?"#
            let peerGaze = peers.compactMap { peer -> (String, String.Index)? in
                let pattern = gaze + SceneLayoutRules.namePattern(names[peer], among: names) + #"(?!['’]s)"#
                return activity.range(of: pattern, options: [.regularExpression, .backwards])
                    .map { (codes[peer], $0.lowerBound) }
            }.max { $0.1 < $1.1 }?.0
            let possibleAim = facingSpots.enumerated().first { _, spot in
                let mark = spot.id.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "_", with: " ")
                return SceneLayoutRules.matches(#"\b(?:look\w*|peer\w*|gaz\w*|star\w*)[^.!?]{0,65}\b"# +
                    NSRegularExpression.escapedPattern(for: mark) + #"\b"#, activity)
            }.map { facingMarks[$0.offset] }
            let facingHint = peerGaze ?? possibleAim
            let gazeNote = facingHint.map { "Possible gaze target: \($0). Check whether the actor actually faces that target at the end." } ?? ""
            let priorContext = """
            Actor: \(label).
            Actor's relevant action: \(String(activity.prefix(420))).
            Previous posture: \(previousStance). Previous pose: \(previousPose?.displayName ?? "unknown"). Previous mark: \(previousMark). Previous prop: \(holding.isEmpty ? "nothing" : holding).
            \(postureNote) \(gazeNote)
            """

            let uprightWindow = watchesFromWindow && postures.contains(.standing) && !seatCue &&
                !SceneLayoutRules.matches(#"\b(?:lie\w*|lying|kneel\w*|crouch\w*)\b"#, activity)
            let postureOptions = if uprightWindow { [LayoutPosture.standing.rawValue] }
                else { (silent ? previousPose.map { [$0.layoutPosture.rawValue] } : nil) ?? postures.map(\.rawValue) }
            var posture = LayoutSlot("How is \(label) positioned at the end of the action?", postureOptions)
            posture.labels = [
                "standing": "upright on feet, including walking and running",
                "sitting": "seated on a chair, rock, bed edge, floor, or vehicle seat",
                "lying": "reclined or lying down",
                "kneeling": "one or both knees on the ground",
                "crouching": "squatting low on feet",
            ]
            let localProps = SceneLayoutRules.propCandidates(in: localAction, catalog: props).map(\.id)
            var seenProps = Set<String>()
            let namedProps = Array(localProps.reversed()) + mentions.map(\.id)
            let candidates = (namedProps + previousProps + (namedProps.isEmpty ? rankedProps : []))
                .filter { seenProps.insert($0).inserted }
            let binoculars = props.first { $0.id == "prop.binoculars" && $0.isHoldable }
            let heldOptions = if watchesFromWindow, let binoculars { [binoculars.id] }
                else if silent { [previousProps.first ?? "none"] }
                else { ["none"] + Array(candidates.prefix(8)) }
            var held = LayoutSlot("What prop is \(label) holding, carrying, or using in the final visible moment?", heldOptions)
            held.labels = Dictionary(uniqueKeysWithValues: props.filter { held.options.contains($0.id) }.map { ($0.id, $0.displayName) })
            held.labels["none"] = "empty hands"
            var optionsByPosture: [String: [String]] = [:]
            for stance in postures {
                let compatible = byPosture[stance, default: []]
                let ranked = SceneLayoutRules.rank(compatible.map { ($0.id, $0.tags ?? []) },
                    action: localAction.isEmpty ? shotText : localAction, limit: 6, threshold: 2)
                let fallback = compatible.first { $0.id == defaultPose[stance] } ?? compatible[0]
                let earlier = previousPose.flatMap { $0.layoutPosture == stance ? $0.id : nil }
                let usual: [String] = switch stance {
                case .standing: ["pose.walk_casual", "pose.run_sprint"]
                case .sitting: ["pose.sit_bed_edge", "pose.sit_floor", "pose.sit_read"]
                default: []
                }
                var seen = Set<String>()
                let floorMentioned = SceneLayoutRules.matches(#"\b(?:floor|ground|grass|sand|dirt|cross-legged)\b"#, activity)
                let hasSeat = spots.contains { ["seat", "bed"].contains($0.kind ?? "") }
                if watchesFromWindow && stance == .standing,
                   let opticalPose = compatible.first(where: { $0.id == "pose.look_binoculars" }) {
                    optionsByPosture[stance.rawValue] = [opticalPose.id]
                    continue
                }
                let valid = Set(compatible.map(\.id).filter {
                    $0 != "pose.sit_floor" || floorMentioned || !hasSeat || earlier == "pose.sit_floor"
                })
                let options = ([fallback.id] + [earlier].compactMap { $0 } + ranked + usual + compatible.prefix(4).map(\.id))
                    .filter { valid.contains($0) && seen.insert($0).inserted }
                optionsByPosture[stance.rawValue] = (silent ? earlier.map { [$0] } : nil) ?? Array(options.prefix(10))
            }
            var pose = LayoutSlot("What is \(label) doing in that posture in the final visible moment?", selector: posture, optionsByAnswer: optionsByPosture)
            pose.labels = poseLabels
            let others = codes.indices.filter { $0 != index }
            var facingOptions = [facingHint].compactMap { $0 } + ["camera", "away_from_camera"] + others.map { codes[$0] } +
                unmarkedOpenings.map { "opening:" + $0.id } + facingMarks
            if watchesFromWindow, let opticalWindow {
                facingOptions = ["window:" + opticalWindow.id]
            } else if silent {
                let target = prior?["facing"]?["toward"]?.stringValue ?? "camera"
                let peer = others.first { characters[$0].id.uuidString.lowercased() == target.lowercased() }
                let opening = target.hasPrefix("spot:") ? "window:" + target.dropFirst(5) : target
                let previous = peer.map { codes[$0] } ?? (facingOptions.contains(opening) ? opening : target)
                facingOptions = [facingOptions.contains(previous) ? previous : "camera"]
            }
            var facing = LayoutSlot("Whom or what does \(label) face?", facingOptions)
            facing.labels = Dictionary(uniqueKeysWithValues: others.map { (codes[$0], characters[$0].name) })
            facing.labels["camera"] = "forward with no specific target"
            facing.labels["away_from_camera"] = "turned away from the viewer with no specific target"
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
            var possibleMovement: [LayoutMovement] = [.staying]
            if !silent {
                if follows { possibleMovement.append(.following) }
                if passes { possibleMovement.append(.passing) }
                possibleMovement.append(.approaching)
                if enters { possibleMovement.append(.arriving) }
                if exits || escapes { possibleMovement += [.withdrawing, .leaving] }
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
            let motionNote = passes ? "\nConsider passing if this actor moves in front of another person traveling in the same direction." :
                follows ? "\nConsider following if this actor moves behind another person traveling in the same direction." : ""
            groups.append(LayoutQuestionGroup(context: priorContext + motionNote, slots: [movement, posture, held, facing, pose]))
        }

        let selections = try await model.chooseForCast(scene: context, groups: groups)
        guard selections.count == groups.count else { throw SceneLayoutError.invalidChoices }
        var decisions: [SceneLayoutCharacter] = []
        for index in groups.indices {
            let selected = try groups[index].resolving(selections[index])
            guard let posture = LayoutPosture(rawValue: selected[1]),
                  let pose = poses.first(where: { $0.id == selected[4] }) else {
                throw SceneLayoutError.invalidChoices
            }
            let chosen = props.first { $0.id == selected[2] && $0.isHoldable }
            let implied: CatalogPropInfo?
            if pose.requiredProp == "any", mentions.count == 1, let mention = mentions.first {
                implied = props.first { $0.id == mention.id && $0.isHoldable }
            } else {
                implied = pose.requiredProp.flatMap {
                    SceneLayoutRules.requiredProp($0, catalog: props, preferred: mentions.map(\.id) + rankedProps)
                }
            }
            let attached = chosen ?? implied
            guard let movement = LayoutMovement(rawValue: selected[0]) else { throw SceneLayoutError.invalidChoices }
            decisions.append(SceneLayoutCharacter(posture: posture, pose: pose, prop: attached, facing: selected[3], movement: movement))
        }
        return decisions
    }
}
