import Foundation

/// A place stated in one performer's action clause.
struct ScenePlacementCue {
    private enum Relation: String {
        case at, on, inObject = "in", along, near, edge, behind, front, left, right, end, bottom, top, service, customer
    }

    private let phrase: String
    private let relation: Relation
    private let hasBarStools: Bool
    let onFloor: Bool
    let worksOnSurface: Bool

    static let workSurfaceFacing = "work_surface"

    static func find(in activity: String, set: CatalogSetInfo) -> Self? {
        let text = activity.lowercased().replacingOccurrences(
            of: #"^\s*(?:from (?!behind\b)|through |behind |across |beside )[^,.;!?]{1,85}(?:,|\b(?:we see|frame|see|shows?)\b)\s*"#,
            with: "", options: .regularExpression
        ).replacingOccurrences(
            of: #"\b(?:on|at) the (top|bottom) (?:step|stair|tread)s?\b"#, with: "at the $1 of the steps",
            options: .regularExpression
        )
        let floor = SceneLayoutBlocking.floorRequested(text)
        let hasBarStools = (set.spots ?? []).contains { $0.kind == "seat" && $0.id.hasPrefix("stool_") }
        let surface = #"\b(?:wip(?:e|es|ed|ing)|scrub\w*|clean\w*|polish\w*)\s+(?:[^.!?,;]{0,42}?\s+(?:off|from)\s+)?"#
        if let action = text.range(of: surface + #"(?=(?:the|a|an|his|her|their)\s+)"#, options: .regularExpression) {
            let tail = String(text[action.upperBound...].prefix(80).prefix { !".!?;,".contains($0) })
            let modifier = tail.range(of: #"\s+(?:at|by|beside|behind|near|next to|while|as|and|with)\b"#,
                                      options: .regularExpression)
            let noun = modifier.map { String(tail[..<$0.lowerBound]) } ?? tail
            let cue = Self(phrase: noun, relation: .near, hasBarStools: hasBarStools, onFloor: floor, worksOnSurface: true)
            if set.geometry?.features.contains(where: { cue.matches($0.label) }) == true { return cue }
        }
        let pattern = #"(?<!from )\b((?:on|at) the (?:left|right|front|back|staff|service|public|customer) (?:side|edge) of|to the (?:left|right) of|at the (?:head|foot|edge|end|top|bottom) of|in front of|at the back of|next to|by|beside|near|behind|against|alongside|along|at|on|in)\s+(?=([^.!?;,:]{1,85}))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let lead = Range(match.range(at: 1), in: text),
                  let tail = Range(match.range(at: 2), in: text) else { continue }
            if SceneLayoutRules.matches(
                #"\b(?:look\w*|gaz\w*|glanc\w*|star\w*|peer\w*|point\w*|aim\w*)\s*(?:(?:up|down|back|over)\s+)?$"#,
                String(text[..<lead.lowerBound].suffix(40))
            ) { continue }

            let target = text[tail].split(separator: " ").prefix(7).joined(separator: " ")
            let boundary = target.range(
                of: #"\s+(?:as|while|and|but|where|who|with|then|facing|looking|watching|holding|stands?|sits?|walks?|beside|near|next to|behind|by|at)\b"#,
                options: .regularExpression
            )
            let noun = boundary.map { String(target[..<$0.lowerBound]) } ?? target
            let namedSide = noun.range(of: #"\b(?:front|back|left|right)(?=\s+(?:edge|side)\s+of\b)"#,
                                       options: .regularExpression).flatMap { range -> Relation? in
                noun[range] == "back" ? .behind : Relation(rawValue: String(noun[range]))
            }
            let relation: Relation = switch text[lead] {
            case "on": Relation.on
            case "at the edge of": Relation.edge
            case "in": Relation.inObject
            case "along", "alongside": namedSide ?? .along
            case "behind", "at the back of", "on the back side of", "on the back edge of": Relation.behind
            case "in front of", "on the front side of", "on the front edge of": Relation.front
            case "on the staff side of", "at the staff side of", "on the service side of", "at the service side of": Relation.service
            case "on the public side of", "at the public side of", "on the customer side of", "at the customer side of": Relation.customer
            case "on the left side of", "on the left edge of", "to the left of": Relation.left
            case "on the right side of", "on the right edge of", "to the right of": Relation.right
            case "at the top of", "at the head of": Relation.top
            case "at the bottom of", "at the foot of": Relation.bottom
            case "at the end of": Relation.end
            case "at", "by": namedSide ?? .at
            default: namedSide ?? .near
            }
            let cue = Self(phrase: noun, relation: relation, hasBarStools: hasBarStools, onFloor: floor, worksOnSurface: false)
            if (set.spots ?? []).contains(where: cue.matches) ||
                set.geometry?.features.contains(where: { cue.matches($0.label) }) == true {
                return cue
            }
        }
        return nil
    }

    private func matches(_ label: String) -> Bool {
        if label == "door" || label == "doorway" || label.hasSuffix(" door") {
            let qualified = label != "door" && label != "doorway"
            return LayoutGeometry.mentions(label, in: phrase) ||
                (!qualified && SceneLayoutRules.matches(#"\b(?:doorways?|entrances?|exits?)\b"#, phrase))
        }
        if label.hasSuffix(" window") { return LayoutGeometry.mentions("window", in: phrase) }
        if label.hasPrefix("trail") || label == "path" {
            return SceneLayoutRules.matches(#"\b(?:trail|path)\b"#, phrase)
        }
        if label == "stool" {
            return LayoutGeometry.mentions(label, in: phrase) ||
                SceneLayoutRules.matches(#"\bbar[- ]?stools?\b"#, phrase) ||
                hasBarStools && SceneLayoutRules.matches(#"\b(?:bar(?: counter)?|counter)$"#, phrase)
        }
        return LayoutGeometry.mentions(label, in: phrase)
    }

    private func matches(_ spot: CatalogSpotInfo) -> Bool {
        let label = spot.layoutFeature ?? LayoutGeometry.featureName(spot.id)
        if label == "desk chair" || label == "desk front" {
            return matches("desk") || matches(label)
        }
        if label.hasPrefix("visitor chair") {
            return !matches("far chair") && (matches("visitor chair") || (!phrase.contains("desk") && matches("chair")))
        }
        return matches(label)
    }

    var namesSeat: Bool {
        ["armchair", "chair", "bench", "stool", "booth", "couch", "bed", "desk", "table", "porch steps"]
            .contains(where: matches)
    }

    var namesBed: Bool { matches("bed") && [.on, .inObject, .at, .edge].contains(relation) }

    var namesStool: Bool { matches("stool") }

    var namesRoute: Bool { matches("path") }

    var impliesSeating: Bool { namesSeat && [.on, .inObject, .edge].contains(relation) }

    var favorsGround: Bool {
        onFloor || !namesSeat || [.along, .near, .behind, .front, .left, .right, .end, .bottom, .top].contains(relation)
    }

    func preferences(spots: [CatalogSpotInfo], sideMarks: [LayoutGeometry.Mark], pose: CatalogPoseInfo) -> [String: Float] {
        let seated = pose.layoutPosture == .sitting && pose.id != "pose.sit_floor"
        let supported = seated || pose.layoutPosture == .lying && !onFloor
        let routeEdge = namesRoute && [.near, .edge].contains(relation)
        var result: [String: Float] = [:]
        for spot in spots where matches(spot) {
            let support = spot.kind == "seat" || spot.kind == "bed"
            if supported && !support { continue }
            if !supported && support && spot.affordances?.contains("stand") != true { continue }
            if let side = spot.layoutSide {
                let requested = relation == .behind ? "back" : relation == .front ? "front" : relation.rawValue
                if side == requested {
                    result[spot.id] = 53
                    continue
                }
                if [.top, .bottom, .behind, .front, .left, .right, .service, .customer].contains(relation) { continue }
            }
            result[spot.id] = routeEdge ? 28 : [.at, .on, .inObject].contains(relation) || supported ? 44 : 38
        }
        guard !supported else { return result }

        let side: [String] = switch relation {
        case .behind: ["service", "back"]
        case .front: ["customer", "front"]
        case .left: ["left"]
        case .right: ["right"]
        case .end: ["end"]
        case .service: ["service"]
        case .customer: ["customer"]
        case .bottom: ["foot", "front"]
        case .top: ["head", "back"]
        default: []
        }
        for mark in sideMarks where matches(mark.feature) {
            if mark.uses.contains("route") {
                if mark.uses.contains("edge") == routeEdge { result[mark.id] = 47 }
                continue
            }
            if side.isEmpty {
                result[mark.id] = [.near, .inObject].contains(relation) || onFloor ? 45 : 42
            } else if let rank = side.firstIndex(where: mark.uses.contains) {
                result[mark.id] = 49 - Float(rank) * 2
            }
        }
        return result
    }

    func targets(in set: CatalogSetInfo) -> [SIMD3<Double>] {
        let features = set.geometry?.features.filter { matches($0.label) } ?? []
        let targets = features.map { feature -> SIMD3<Double> in
            let box = feature.bounds
            let spot = set.spots?.first { $0.id == feature.spot }
            let yaw = (spot?.yaw ?? 0) * .pi / 180
            let front = SIMD3(-sin(yaw), 0, -cos(yaw))
            let right = SIMD3(-front.z, 0, front.x)
            let direction: SIMD3<Double> = switch relation {
            case .behind, .top: -front
            case .front, .bottom: front
            case .left: -right
            case .right: right
            default: .zero
            }
            let half = (box.max - box.min) / 2
            let extent = abs(direction.x) * half.x + abs(direction.z) * half.z
            return box.center + direction * (extent + 0.28)
        }
        if !targets.isEmpty { return targets }
        return (set.spots ?? []).filter(matches).compactMap { LayoutGeometry.vector($0.position) }
    }

    func surfaceHeading(from position: SIMD3<Double>, in set: CatalogSetInfo) -> SIMD3<Double>? {
        let offsets = targets(in: set).map { $0 - position }
        guard let nearest = offsets.min(by: { hypot($0.x, $0.z) < hypot($1.x, $1.z) }) else { return nil }
        return SceneLayoutBlocking.direction(from: position, to: position + nearest)
    }
}
