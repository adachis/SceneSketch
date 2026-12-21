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
    }

    struct Relation {
        let actor: Int
        let peer: Int
        let kind: LayoutRelation
        var surfaces: [LayoutBounds] = []
        var weight = 1.0

        func score(_ first: Mark, _ second: Mark) -> Double {
            let gap = hypot(first.point.x - second.point.x, first.point.z - second.point.z)
            let direction = SceneLayoutBlocking.direction(from: second.point, to: first.point) ?? .zero
            let yaw = second.yaw * .pi / 180
            let forward = simd_dot(direction, SIMD3(-sin(yaw), 0, -cos(yaw)))
            let proximity = max(-8, 6 - abs(gap - 0.85) * 6)
            let value: Double
            switch kind {
            case .beside:
                value = proximity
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
        var search = [Assignment()]
        // Keep the exact search for small casts. Bound the frontier for ensemble shots.
        let limit = domains.count <= 2 ? Int.max : 72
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

    private static func compatible(_ a: Mark, _ b: Mark) -> Bool {
        guard hypot(a.point.x - b.point.x, a.point.z - b.point.z) >= 0.55 else { return false }
        if let support = a.support, support == b.support {
            if a.posture == .lying && [.lying, .sitting].contains(b.posture) { return false }
            if b.posture == .lying && a.posture == .sitting { return false }
        }
        return a.placement != b.placement
    }

    static func corridorPreference(for spot: CatalogSpotInfo, action: String, in set: CatalogSetInfo) -> Double {
        let axis = #"(?:(?:the|a|an)\s+)?(?:[\p{L}-]+\s+){0,2}?(?:hallway|corridor|hall|path|trail|road|sidewalk|street)\b"#
        let distant = SceneLayoutRules.matches(#"\b(?:down|(?:at\s+)?(?:the\s+)?(?:far|other|opposite) end(?:\s+of)?)\s+"# + axis, action)
        let foreground = SceneLayoutRules.matches(#"\b(?:in|at) (?:the )?foreground\b"#, action)
        guard distant || foreground, let point = LayoutGeometry.vector(spot.position) else { return 0 }
        let entries = (set.spots ?? []).filter { $0.kind == "door" || $0.kind == "doorway" || $0.id.hasSuffix("_start") }
        let entry = entries.first { $0.id.hasSuffix("_start") || $0.id.contains("entrance") } ?? entries.first
        guard let origin = LayoutGeometry.vector(entry?.position) else { return 0 }
        let distance = hypot(point.x - origin.x, point.z - origin.z)
        let onRoute = spot.kind == "path" || spot.id.contains("hall") || spot.id.contains("sidewalk") || spot.id.contains("corridor")
        if foreground { return max(-4, 8 - distance * 3) }
        return min(8, distance * 1.2) + (onRoute ? 5 : 0)
    }
}
