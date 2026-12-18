import Foundation

enum LayoutPosture: String, CaseIterable, Codable, Sendable {
    case standing, sitting, lying, kneeling, crouching
}

struct SceneLayoutCharacter {
    let posture: LayoutPosture
    let pose: CatalogPoseInfo
    let prop: CatalogPropInfo?
    let facing: String
}

extension SceneLayout {
    func characterChoices(
        action: String, characters: [StoryEntity], codes: [String], set: CatalogSetInfo,
        poses: [CatalogPoseInfo], props: [CatalogPropInfo],
        priorCast: [String: JSONValue]
    ) async throws -> (characters: [SceneLayoutCharacter], mentions: [SceneLayoutRules.PropMention]) {
        let mentions = SceneLayoutRules.propCandidates(in: action, catalog: props)
        guard !characters.isEmpty else { return ([], mentions) }
        let spots = set.spots ?? []
        let marks = SceneLayoutRules.rank(spots.map { ($0.id, [$0.kind ?? ""]) }, action: action, limit: 8)
        let facingSpots = (marks + spots.filter { ["window", "door", "doorway"].contains($0.kind ?? "") }.map(\.id))
            .compactMap { id in spots.first { $0.id == id } }
        let facingMarks = facingSpots.map { ($0.kind == "window" ? "window:" : "spot:") + $0.id }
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
            let options = ([fallback.id] + ranked + compatible.prefix(posture == .standing ? 1 : 5).map(\.id))
                .filter { seen.insert($0).inserted }
            return (posture.rawValue, options)
        })
        let poseLabels = Dictionary(uniqueKeysWithValues: poses.map { ($0.id, $0.displayName) })
        let context = """
        Storyboard a single visible moment.  Attribute actions, pronouns, and relative clauses to the person performing them.  Keep each person's previous posture when their posture is unstated.  Use standing for walking and running.  Report objects currently carried, worn as a portable bag, used, or passed during the action.  Choose empty hands for objects nearby, assigned to somebody else, or already set down.  Choose a specific target when someone looks at, addresses, or approaches it.
        Set: \(set.name)
        People: \(characters.map(\.name).joined(separator: ", "))
        Shot: \(String(action.prefix(1600)))
        """
        var groups: [LayoutQuestionGroup] = []
        for (index, character) in characters.enumerated() {
            let label = "\(character.name) [\(codes[index])]"
            let prior = priorCast[character.id.uuidString.lowercased()]
            let previousPose = poses.first { $0.id == prior?["pose"]?.stringValue }
            let previousProps = ["both", "right", "left"].compactMap { prior?["hold"]?[$0]?.stringValue }
                .filter { id in props.contains { $0.id == id && $0.isHoldable } }
            let holding = previousProps.map { Scene3DHelper.humanLabel($0, droppingPrefix: "prop.") }
                .joined(separator: ", ")
            let priorContext = "Only answer about \(character.name).  Previous posture: \(previousPose?.layoutPosture.rawValue ?? "unknown").  Previous prop: \(holding.isEmpty ? "nothing" : holding)."
            let posture = LayoutSlot("How is \(label) positioned?", postures.map(\.rawValue))
            let candidateProps = mentions.map(\.id) + previousProps + rankedProps
            var held = LayoutSlot("What prop is \(label) holding, carrying, or using during this shot?",
                                  Array(candidateProps.prefix(8)) + ["none"])
            held.labels = Dictionary(uniqueKeysWithValues: props.filter { held.options.contains($0.id) }
                .map { ($0.id, $0.displayName) })
            held.labels["none"] = "empty hands"
            var pose = LayoutSlot("What is \(label) doing in that posture?", selector: posture, optionsByAnswer: poseOptions)
            pose.labels = poseLabels
            let others = codes.indices.filter { $0 != index }
            var facing = LayoutSlot("Whom or what does \(label) face?", ["camera", "away_from_camera"] + others.map { codes[$0] } + facingMarks)
            facing.labels = Dictionary(uniqueKeysWithValues: others.map { (codes[$0], characters[$0].name) })
            facing.labels["camera"] = "forward, no specific target"
            facing.labels["away_from_camera"] = "turned away from the camera"
            for (token, spot) in zip(facingMarks, facingSpots) {
                facing.labels[token] = Scene3DHelper.humanLabel(spot.id, droppingPrefix: "")
            }
            groups.append(LayoutQuestionGroup(context: priorContext, slots: [posture, held, pose, facing]))
        }

        let selections = try await model.chooseForCast(scene: context, groups: groups)
        guard selections.count == groups.count else { throw SceneLayoutError.invalidChoices }
        let decisions = try zip(groups, selections).map { group, values in
            let selected = try group.resolving(values)
            guard let posture = LayoutPosture(rawValue: selected[0]),
                  let pose = poses.first(where: { $0.id == selected[2] }) else {
                throw SceneLayoutError.invalidChoices
            }
            let chosen = props.first { $0.id == selected[1] && $0.isHoldable }
            let implied = pose.requiredProp.flatMap {
                SceneLayoutRules.requiredProp($0, catalog: props, preferred: mentions.map(\.id) + rankedProps)
            }
            return SceneLayoutCharacter(posture: posture, pose: pose, prop: chosen ?? implied, facing: selected[3])
        }
        return (decisions, mentions)
    }
}
