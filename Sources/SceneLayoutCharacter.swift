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
                                                action: action, limit: 8, threshold: 2)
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
        var decisions: [SceneLayoutCharacter] = []
        for (index, character) in characters.enumerated() {
            let label = "\(character.name) [\(codes[index])]"
            let prior = priorCast[character.id.uuidString.lowercased()]
            let previousPose = poses.first { $0.id == prior?["pose"]?.stringValue }
            let previousProps = ["both", "right", "left"].compactMap { prior?["hold"]?[$0]?.stringValue }
                .filter { id in props.contains { $0.id == id && $0.isHoldable } }
            let holding = previousProps.map { Scene3DHelper.humanLabel($0, droppingPrefix: "prop.") }
                .joined(separator: ", ")
            let context = """
            Storyboard a single moment.  Answer only about \(character.name).  Use the visible actions and resolve pronouns and relative clauses.  If posture is unstated, keep their previous posture or use standing.  Walking and running are standing.  Use the object they actively use, carry, or give in this shot.  If they put it down, select none.  Select a specific target when they look at, address, or approach it.
            Set: \(set.name)
            People: \(characters.map(\.name).joined(separator: ", "))
            Previous for \(character.name): \(previousPose?.layoutPosture.rawValue ?? "unknown"), holding \(holding.isEmpty ? "nothing" : holding).
            Shot: \(String(action.prefix(1600)))
            """
            let posture = LayoutSlot("How is \(label) positioned?", postures.map(\.rawValue))
            let candidateProps = mentions.map(\.id) + previousProps + rankedProps
            var held = LayoutSlot("What is \(label) holding or using?", Array(candidateProps.prefix(12)) + ["none"])
            held.labels = Dictionary(uniqueKeysWithValues: props.filter { held.options.contains($0.id) }
                .map { ($0.id, $0.displayName) })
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
            let selected = try await choices(context: context, slots: [posture, held, pose, facing], scratchpad: false)
            guard let posture = LayoutPosture(rawValue: selected[0]),
                  let pose = poses.first(where: { $0.id == selected[2] }) else {
                throw SceneLayoutError.invalidChoices
            }
            let chosen = props.first { $0.id == selected[1] && $0.isHoldable }
            let implied = pose.requiredProp.flatMap {
                SceneLayoutRules.requiredProp($0, catalog: props, preferred: mentions.map(\.id) + rankedProps)
            }
            decisions.append(SceneLayoutCharacter(posture: posture, pose: pose, prop: chosen ?? implied, facing: selected[3]))
        }
        return (decisions, mentions)
    }
}
