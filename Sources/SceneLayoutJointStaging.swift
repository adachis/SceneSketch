import Foundation
import simd

enum SceneLayoutJointStaging {
    struct Mark {
        let token: String
        let placement: JSONValue
        let point: SIMD3<Double>
        let yaw: Double
        let support: String?
        let posture: LayoutPosture
        let score: Double
        var poseOverride: CatalogPoseInfo? = nil
    }

    struct Relation {
        let actor: Int
        let peer: Int
        let kind: LayoutRelation
        var surfaces: [LayoutBounds] = []
        var weight = 1.0
        var viewpointRoom: LayoutGeometry? = nil
        var cameraOrigin: SIMD3<Double>? = nil
        var withinReach = false
        var handContact = false

        func score(_ first: Mark, _ second: Mark) -> Double {
            let gap = hypot(first.point.x - second.point.x, first.point.z - second.point.z)
            if let cameraOrigin {
                let a = first.point - cameraOrigin
                let b = second.point - cameraOrigin
                let farthest = max(0.01, hypot(a.x, a.z), hypot(b.x, b.z))
                let lateral = abs(a.x * b.z - a.z * b.x) / farthest
                return -max(0, 0.55 - lateral) * 24
            }
            if let viewpointRoom {
                guard let eyeline = SceneLayoutBlocking.direction(from: first.point, to: second.point) else { return -20 }
                let right = SIMD3(-eyeline.z, 0, eyeline.x)
                let shoulder = SIMD3(first.point.x, first.point.y + 1.45, first.point.z)
                let roomBehind = [0.85, 1.15].contains { distance in
                    [-0.38, 0.38].contains { slide in
                        viewpointRoom.isFree(shoulder - eyeline * distance + right * slide, radius: 0.16)
                    }
                }
                return (roomBehind ? 17 : -12) - abs(gap - 1.5) * 2
            }
            let direction = SceneLayoutBlocking.direction(from: second.point, to: first.point) ?? .zero
            let yaw = second.yaw * .pi / 180
            let forward = simd_dot(direction, SIMD3(-sin(yaw), 0, -cos(yaw)))
            let proximity = max(-8, 6 - abs(gap - 0.85) * 6)
            let value: Double
            switch kind {
            case .beside:
                // Favor an approach that lets the actors make contact on their selected marks.
                if handContact {
                    value = 12 - min(80, abs(gap - 0.64) * 62)
                } else {
                    value = withinReach ? proximity - min(80, max(0, gap - 0.92) * 62) : proximity
                }
            case .facing:
                value = proximity * 0.5
            case .behind, .front:
                value = (kind == .behind ? -forward : forward) * 9 + proximity * 0.35
            case .across:
                if surfaces.isEmpty {
                    value = 2 - abs(gap - 1.65) * 2
                } else {
                    value = surfaces.map { surface in
                        let separation = Self.separates(surface, first.point, second.point) ? 22.0 : -12.0
                        return separation - (surface.distance(to: first.point) + surface.distance(to: second.point)) * 4
                            - max(0, gap - 2.15) * 3
                    }.max() ?? 0
                }
            }
            return value * weight
        }

        private static func separates(_ bounds: LayoutBounds, _ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Bool {
            let center = bounds.center
            let oppositeX = (a.x <= bounds.min.x && b.x >= bounds.max.x) || (b.x <= bounds.min.x && a.x >= bounds.max.x)
            let oppositeZ = (a.z <= bounds.min.z && b.z >= bounds.max.z) || (b.z <= bounds.min.z && a.z >= bounds.max.z)
            if oppositeX {
                let z = a.z + (b.z - a.z) * (center.x - a.x) / (b.x - a.x)
                if z >= bounds.min.z && z <= bounds.max.z { return true }
            }
            if oppositeZ {
                let x = a.x + (b.x - a.x) * (center.z - a.z) / (b.z - a.z)
                if x >= bounds.min.x && x <= bounds.max.x { return true }
            }
            return false
        }
    }

    private struct Assignment {
        var marks: [Int: Mark] = [:]
        var score = 0.0
        var order = 0
    }

    static func solve(_ domains: [[Mark]], relations: [Relation]) -> [Int: Mark]? {
        guard domains.allSatisfy({ !$0.isEmpty }) else { return nil }
        let order = domains.indices.sorted {
            domains[$0].count == domains[$1].count ? $0 < $1 : domains[$0].count < domains[$1].count
        }
        if domains.count <= 4 { return bestAssignment(domains, relations: relations, order: order) }

        var search = [Assignment()]
        // Bound the frontier for ensemble shots.
        let limit = 72
        var serial = 0
        for actor in order {
            let edges = relations.filter { $0.actor == actor || $0.peer == actor }
            var expanded: [Assignment] = []
            for partial in search {
                for mark in domains[actor] where partial.marks.values.allSatisfy({ compatible($0, mark) }) {
                    var next = partial
                    next.marks[actor] = mark
                    next.score += mark.score
                    for relation in edges {
                        guard let first = next.marks[relation.actor], let second = next.marks[relation.peer] else { continue }
                        next.score += relation.score(first, second)
                    }
                    serial += 1
                    next.order = serial
                    expanded.append(next)
                }
            }
            if expanded.isEmpty { return nil }
            search = Array(expanded.sorted {
                $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score
            }.prefix(limit))
        }
        return search.first?.marks
    }

    private static func bestAssignment(_ domains: [[Mark]], relations: [Relation], order: [Int]) -> [Int: Mark]? {
        let ranks = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let maximumMarks = domains.map { $0.map(\.score).max() ?? 0 }
        let maximumRelations = relations.map { relation in
            domains[relation.actor].flatMap { actor in
                domains[relation.peer].map { relation.score(actor, $0) }
            }.max() ?? 0
        }
        let bounds = (0...order.count).map { depth in
            order[depth...].reduce(0.0) { $0 + maximumMarks[$1] } +
                relations.indices.filter { index in
                    let relation = relations[index]
                    return max(ranks[relation.actor, default: 0], ranks[relation.peer, default: 0]) >= depth
                }.reduce(0.0) { $0 + maximumRelations[$1] }
        }
        var best: Assignment?
        var marks: [Int: Mark] = [:]
        func search(depth: Int, score: Double) {
            if let best, score + bounds[depth] <= best.score { return }
            guard depth < order.count else {
                best = Assignment(marks: marks, score: score)
                return
            }
            let actor = order[depth]
            let edges = relations.filter { $0.actor == actor || $0.peer == actor }
            for mark in domains[actor].sorted(by: { $0.score > $1.score })
                where marks.values.allSatisfy({ compatible($0, mark) }) {
                marks[actor] = mark
                let score = edges.reduce(score + mark.score) { value, edge in
                    guard let first = marks[edge.actor], let second = marks[edge.peer] else { return value }
                    return value + edge.score(first, second)
                }
                search(depth: depth + 1, score: score)
                marks[actor] = nil
            }
        }
        search(depth: 0, score: 0)
        return best?.marks
    }

    private static func compatible(_ a: Mark, _ b: Mark) -> Bool {
        guard hypot(a.point.x - b.point.x, a.point.z - b.point.z) >= 0.55 else { return false }
        if let support = a.support, support == b.support {
            if a.posture == .lying && [.lying, .sitting].contains(b.posture) { return false }
            if b.posture == .lying && a.posture == .sitting { return false }
        }
        return a.placement != b.placement
    }

    struct FurnitureCue {
        let relation: String
        let features: [LayoutGeometry.Feature]

        func score(at candidate: Mark) -> Double {
            features.map { feature in
                let distance = feature.bounds.distance(to: candidate.point)
                if candidate.placement["spot"]?.stringValue == feature.spot, feature.spot != nil { return 7 }
                let reach = relation == "on" ? 0.3 : 0.72
                return max(-5, 6 - max(0, distance - reach) * 8)
            }.max() ?? 0
        }
    }

    static func furnitureCues(for action: String, geometry: LayoutGeometry) -> [FurnitureCue] {
        let pattern = #"(?<!from )\b(beside|near|next to|against|behind|in front of|at|on|onto)\s+([^.!?;,:]{1,100})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: action, range: NSRange(action.startIndex..., in: action)).compactMap { match in
            guard let relation = Range(match.range(at: 1), in: action),
                  let target = Range(match.range(at: 2), in: action) else { return nil }
            let lead = String(action[..<relation.lowerBound].suffix(32))
            if SceneLayoutRules.matches(#"\b(?:look\w*|gaz\w*|glanc\w*|star\w*|peer\w*)\s+(?:[a-z]+\s+){0,2}$"#, lead) {
                return nil
            }
            let noun = String(action[target].split(separator: " ").prefix(5).joined(separator: " "))
            let features = geometry.features.filter { LayoutGeometry.mentions($0.label, in: noun) }
            return features.isEmpty ? nil : FurnitureCue(relation: String(action[relation]), features: features)
        }
    }

    static func corridorPreference(for spot: CatalogSpotInfo, action: String, in set: CatalogSetInfo,
                                   viewOrigin: SIMD3<Double>? = nil) -> Double {
        let axis = #"(?:(?:the|a|an)\s+)?(?:[\p{L}-]+\s+){0,2}?(?:hallway|corridor|hall|path|trail|road|sidewalk|street)\b"#
        let farDoor = SceneLayoutRules.matches(#"\b(?:far|farther|furthest|farthest)\s+(?:[\p{L}-]+\s+){0,2}?(?:door|doorway|threshold)\b"#, action)
        let distant = farDoor || SceneLayoutRules.matches(#"\b(?:down|(?:at\s+)?(?:the\s+)?(?:far|other|opposite) end(?:\s+of)?)\s+"# + axis, action)
        let foreground = SceneLayoutRules.matches(#"\b(?:in|at) (?:the )?foreground\b"#, action)
        guard distant || foreground, let point = LayoutGeometry.vector(spot.position) else { return 0 }
        let entries = (set.spots ?? []).filter { $0.kind == "door" || $0.kind == "doorway" || $0.id.hasSuffix("_start") }
        let entry = entries.first { $0.id.hasSuffix("_start") || $0.id.contains("entrance") }
        let far = (set.spots ?? []).first { $0.id.hasSuffix("_far") }
        let farPoint = LayoutGeometry.vector(far?.position)
        guard let origin = viewOrigin ?? LayoutGeometry.vector(entry?.position) ?? farPoint.map({ -$0 }) ??
                LayoutGeometry.vector(entries.first?.position) else { return 0 }
        let distance = hypot(point.x - origin.x, point.z - origin.z)
        let onRoute = spot.kind == "path" || spot.id.contains("hall") || spot.id.contains("sidewalk") || spot.id.contains("corridor")
        if foreground { return max(-8, 15 - distance * 5) }
        let doorRequested = farDoor || SceneLayoutRules.matches(#"\b(?:door|doorway|threshold)\b"#, action)
        let isDoor = spot.kind == "door" || spot.kind == "doorway"
        let nearFarEnd = farPoint.map { hypot(point.x - $0.x, point.z - $0.z) < 1.75 } ?? false
        return min(13, distance * 2.5) + (onRoute ? 6 : 0) + (doorRequested && isDoor && nearFarEnd ? 14 : 0)
    }
}
