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
        period: ProductionPeriod, poses: [CatalogPoseInfo], props: [CatalogPropInfo],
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
                                                action: action, limit: 8, threshold: 2)
        let story = """
        Read the shot as screenplay data. For each named character, answer only for that character. Attribute actions in relative clauses, shared actions, and pronouns to the person performing them. Select the visible moment described at the end of the shot. Keep the previous posture and held object when the action continues and does not change them. Use standing for walking or running. A figure slumped on a seat is sitting. Select a held prop when the person carries, wears as a carried item, picks up, reads, smokes, or actively uses it. Ignore objects used by others or simply nearby. After the object has been put down, choose none. Choose a specific face target when the person looks at, addresses, or confronts it.
        Set: \(set.name)
        Cast: \(characters.map(\.name).joined(separator: ", "))
        Shot: \(String(action.prefix(1600)))
        """
        var slots: [LayoutSlot] = []
        var continuity: [String] = []
        for (index, character) in characters.enumerated() {
            let label = "\(character.name) [\(codes[index])]"
            let prior = priorCast[character.id.uuidString.lowercased()]
            let previousPose = poses.first { $0.id == prior?["pose"]?.stringValue }
            let previousProps = ["both", "right", "left"].compactMap { prior?["hold"]?[$0]?.stringValue }
                .filter { id in props.contains { $0.id == id && $0.isHoldable } }
            if let previousPose {
                let holding = previousProps.map { Scene3DHelper.humanLabel($0, droppingPrefix: "prop.") }.joined(separator: ", ")
                continuity.append("\(character.name) was \(previousPose.layoutPosture.rawValue), holding \(holding.isEmpty ? "nothing" : holding).")
            }
            let posture = LayoutSlot("How is \(label) positioned?", postures.map(\.rawValue))
            let candidateProps = mentions.map(\.id) + previousProps + rankedProps
            var held = LayoutSlot("What is \(label) holding or using?", ["none"] + Array(candidateProps.prefix(14)))
            held.labels = Dictionary(uniqueKeysWithValues: props.filter { held.options.contains($0.id) }
                .map { ($0.id, $0.displayName) })
            let poseOptions = Dictionary(uniqueKeysWithValues: postures.map { posture in
                let compatible = byPosture[posture, default: []]
                let ranked = SceneLayoutRules.rank(compatible.map { ($0.id, $0.tags ?? []) }, action: action, limit: 7)
                var seen = Set<String>()
                let fallback = compatible.first { $0.id == defaultPose[posture] } ?? compatible[0]
                let options = ([fallback.id] + ranked + compatible.prefix(7).map(\.id)).filter { seen.insert($0).inserted }
                return (posture.rawValue, Array(options.prefix(10)))
            })
            var pose = LayoutSlot("What is \(label) doing in that posture?", selector: posture, optionsByAnswer: poseOptions)
            pose.labels = Dictionary(uniqueKeysWithValues: poses.map { ($0.id, $0.displayName) })
            let others = codes.indices.filter { $0 != index }
            var facing = LayoutSlot("Whom or what does \(label) face?", ["camera", "away_from_camera"] + others.map { codes[$0] } + facingMarks)
            facing.labels = Dictionary(uniqueKeysWithValues: others.map { (codes[$0], characters[$0].name) })
            facing.labels["camera"] = "forward, no specific target"
            facing.labels["away_from_camera"] = "turned away from the camera"
            for (token, spot) in zip(facingMarks, facingSpots) {
                facing.labels[token] = Scene3DHelper.humanLabel(spot.id, droppingPrefix: "")
            }
            slots += [posture, held, pose, facing]
        }
        let selected = try await choices(context: story + "\nPrevious shot: " + continuity.joined(separator: " "),
                                         slots: slots, scratchpad: false)
        let decisions = try characters.indices.map { index in
            let base = index * 4
            guard let posture = LayoutPosture(rawValue: selected[base]),
                  let pose = poses.first(where: { $0.id == selected[base + 2] }) else {
                throw SceneLayoutError.invalidChoices
            }
            let chosen = props.first { $0.id == selected[base + 1] && $0.isHoldable }
            let implied = pose.requiredProp.flatMap {
                SceneLayoutRules.requiredProp($0, catalog: props, preferred: mentions.map(\.id) + rankedProps)
            }
            return SceneLayoutCharacter(posture: posture, pose: pose, prop: chosen ?? implied, facing: selected[base + 3])
        }
        return (decisions, mentions)
    }
}
