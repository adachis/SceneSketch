import Foundation
import simd

struct LayoutBounds: Equatable, Sendable {
    var min: SIMD3<Double>
    var max: SIMD3<Double>

    var center: SIMD3<Double> { (min + max) / 2 }

    func union(_ other: Self) -> Self {
        Self(min: simd_min(min, other.min), max: simd_max(max, other.max))
    }

    func distance(to point: SIMD3<Double>) -> Double {
        let delta = simd_max(simd_max(min - point, point - max), .zero)
        return hypot(delta.x, delta.z)
    }

    func overlapsBody(at point: SIMD3<Double>, radius: Double) -> Bool {
        max.y > point.y + 0.12 && min.y < point.y + 1.65 && distance(to: point) < radius
    }
}

struct LayoutGeometry: Equatable, Sendable {
    struct Feature: Equatable, Sendable {
        let node: String
        let label: String
        let bounds: LayoutBounds
        let spot: String?
    }

    struct Mark: Equatable, Sendable {
        let id: String
        let feature: String
        let direction: String
        let uses: Set<String>
        let position: SIMD3<Double>
        let yaw: Double

        var label: String {
            switch direction {
            case "head", "foot": "at the \(direction) of the \(feature)"
            case "service": "behind the \(feature), service side"
            case "customer": "across the \(feature), customer side"
            case "path": "on the path, offset from the center"
            default: "beside the \(feature), \(direction) side"
            }
        }
    }

    let features: [Feature]
    let marks: [Mark]
    let walls: [LayoutBounds]
    let road: LayoutBounds?
    let limits: SIMD2<Double>
    var routeNodes: [String] = []

    func isFree(_ point: SIMD3<Double>, radius: Double = 0.22) -> Bool {
        Self.isFree(point, radius: radius, limits: limits, features: features, walls: walls)
    }

    private static func isFree(_ point: SIMD3<Double>, radius: Double, limits: SIMD2<Double>,
                               features: [Feature], walls: [LayoutBounds]) -> Bool {
        abs(point.x) + radius <= limits.x && abs(point.z) + radius <= limits.y &&
            !features.contains { $0.bounds.overlapsBody(at: point, radius: radius) } &&
            !walls.contains { $0.overlapsBody(at: point, radius: radius) }
    }

    static func load(set: CatalogSetInfo, from url: URL) -> Self? {
        guard let size = set.size, size.count == 3, let data = try? Data(contentsOf: url),
              data.count >= 20, data.prefix(4) == Data([0x67, 0x6c, 0x54, 0x46]),
              data[16..<20] == Data([0x4a, 0x53, 0x4f, 0x4e]) else { return nil }
        let length = Int(data[12..<16].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) })
        guard data.count >= 20 + length,
              let scene = try? JSONDecoder().decode(LayoutGLTF.self, from: data[20..<(20 + length)]) else { return nil }

        let spots = set.spots ?? []
        let limits = SIMD2(size[0], size[2]) / 2 - SIMD2(repeating: set.interior == true ? 0.10 : 0)
        let exterior = scene.bounds(in: "floor_and_exterior")
        let exteriorFeatures = exterior.filter {
            let label = featureName($0.0)
            return label.contains("porch") || label.contains("fence")
        }
        let wallNodes = scene.bounds(in: "walls")
        let facade = set.interior == true ? [] : wallNodes.filter { !$0.0.contains("roof") }
        let furniture = scene.bounds(in: "furniture") + exteriorFeatures + facade
        let road = exterior.filter { $0.0.hasPrefix("road_") }.map(\.1).reduce(nil as LayoutBounds?) { extent, segment in
            extent.map { $0.union(segment) } ?? segment
        }
        let walls = scene.collisionBounds(in: "walls")
        let features: [Feature] = furniture.map { node, bounds in
            let label = featureName(node)
            let matching = spots.filter { spot in
                (spot.layoutFeature ?? featureName(spot.id)) == label || featureName(spot.id) == featureName(node, keepNumber: true) ||
                (spot.kind == "counter" && label == "desk" && spot.id.contains("reception"))
            }
            let spot = matching.min {
                bounds.distance(to: vector($0.position) ?? .zero) < bounds.distance(to: vector($1.position) ?? .zero)
            }
            return Feature(node: node, label: label, bounds: bounds, spot: spot?.id)
        }
        let seats = spots.filter { $0.kind == "seat" }.compactMap { vector($0.position) }
        var marks: [Mark] = []
        for feature in features {
            let box = feature.bounds
            let reachableSurface = feature.spot != nil && box.min.y < 1.25
            guard (box.min.y < 0.25 || reachableSurface), box.max.y > 0.26,
                  feature.spot != nil || matchesFurniture(feature.label) else { continue }
            let spot = spots.first { $0.id == feature.spot }
            let wall = set.walls?.first { ($0.node ?? $0.id) == feature.node }
            let wallFacing = wall.flatMap { vector($0.normal) }
            let wallYaw = wallFacing.map { atan2(-$0.x, -$0.z) * 180 / .pi }
            let yaw = (spot?.yaw ?? wallYaw ?? 0) * .pi / 180
            let front = SIMD3(-sin(yaw), 0, -cos(yaw))
            let right = SIMD3(-front.z, 0, front.x)
            let directions = [("front", front), ("back", -front), ("left", -right), ("right", right)]
            let isBed = feature.label == "bed"
            let isCounter = feature.label.contains("counter") || ["desk", "bar", "island"].contains(feature.label)
            let isWorkSurface = isCounter || feature.label.contains("table")
            let span = box.max - box.min
            let alongX = span.x >= span.z
            let customer = (alongX ? SIMD3<Double>(0, 0, 1) : SIMD3<Double>(1, 0, 0))
            let nearbySeats = seats.filter { box.distance(to: $0) < 1.65 }
            let roomSide = nearbySeats.isEmpty ? -box.center :
                nearbySeats.reduce(.zero, +) / Double(nearbySeats.count) - box.center
            let catalogSide = spots.first { ($0.layoutFeature ?? Self.featureName($0.id)) == feature.label &&
                $0.layoutSide == "customer" }.flatMap { Self.vector($0.position) }
            let customerDirection = simd_dot(customer, catalogSide.map { $0 - box.center } ?? roomSide) >= 0
                ? customer : -customer
            for (direction, normal) in directions {
                if let wallFacing, simd_dot(wallFacing, normal) < 0.85 { continue }
                var uses: Set<String> = [direction]
                if isWorkSurface { uses.insert("lean") }
                if abs(alongX ? normal.x : normal.z) > 0.85 { uses.insert("end") }
                if isBed && abs(simd_dot(front, normal)) > 0.9 {
                    uses.insert(direction == "front" ? "foot" : "head")
                }
                if isCounter && abs(simd_dot(customerDirection, normal)) > 0.9 {
                    uses.insert(simd_dot(customerDirection, normal) > 0 ? "customer" : "service")
                }
                let edge = abs(normal.x) * span.x / 2 + abs(normal.z) * span.z / 2
                let tangent = SIMD3(-normal.z, 0, normal.x)
                let reach = abs(tangent.x) * span.x / 2 + abs(tangent.z) * span.z / 2
                let center = SIMD3(box.center.x, 0, box.center.z)
                let offsets = [0, -reach * 0.55, reach * 0.55, -reach - 0.20, reach + 0.20]
                let label = ["service", "customer", "head", "foot"].first { uses.contains($0) } ?? direction
                let face = atan2(normal.x, normal.z) * 180 / .pi
                for (index, offset) in offsets.enumerated() {
                    if index > 0 && reach < 0.48 { break }
                    let approach = center + tangent * offset
                    let point = [0.28, 0.42, 0.64, 0.88].lazy.map { approach + normal * (edge + $0) }
                        .first { isFree($0, radius: 0.22, limits: limits, features: features, walls: walls) }
                    guard let point else { continue }
                    marks.append(Mark(id: "side:\(feature.node):\(direction):\(index)", feature: feature.label,
                                      direction: label, uses: uses, position: point, yaw: face))
                    if index == 0 { break }
                }
            }
        }
        let routes = exterior.filter {
            SceneLayoutRules.matches(#"(?:^|_)(?:path|trail)(?:_|$)"#, $0.0)
        }
        for (node, box) in routes {
            let span = box.max - box.min
            let alongX = span.x > span.z
            let along = alongX ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 0, 1)
            let across = alongX ? SIMD3<Double>(0, 0, 1) : SIMD3<Double>(1, 0, 0)
            let width = alongX ? span.z : span.x
            let length = alongX ? span.x : span.z
            let center = SIMD3(box.center.x, 0, box.center.z)
            for sign in [-1.0, 1.0] {
                for (index, offset) in [-0.23, 0, 0.23].enumerated() {
                    let edge = center + along * (length * offset) + across * (sign * (width / 2 + 0.12))
                    guard isFree(edge, radius: 0.22, limits: limits, features: features, walls: walls) else { continue }
                    marks.append(.init(id: "route:\(node):edge:\(sign):\(index)", feature: "path",
                                       direction: sign < 0 ? "left" : "right", uses: ["route", "edge"],
                                       position: edge, yaw: 0))
                }
                let lane = center + across * (sign * width * 0.23)
                if isFree(lane, radius: 0.22, limits: limits, features: features, walls: walls) {
                    marks.append(.init(id: "route:\(node):lane:\(sign)", feature: "path", direction: "path",
                                       uses: ["route", "lane"], position: lane, yaw: 0))
                }
            }
        }
        return Self(features: features, marks: marks, walls: walls, road: road, limits: limits, routeNodes: routes.map(\.0))
    }

    func acrossRoad(in set: CatalogSetInfo) -> SIMD3<Double>? {
        guard let road else { return nil }
        let fronts = (set.walls ?? []).compactMap { wall -> (SIMD3<Double>, SIMD3<Double>)? in
            guard let center = Self.vector(wall.center), let normal = Self.vector(wall.normal),
                  abs(normal.y) < 0.1 && simd_length(normal) > 0.9 else { return nil }
            return (center, simd_normalize(normal))
        }.filter { simd_dot(road.center - $0.0, $0.1) > 0.5 }
        guard let (facade, facing) = fronts.min(by: {
            simd_distance($0.0, road.center) < simd_distance($1.0, road.center)
        }) else { return nil }
        let rim = SIMD3(facing.x >= 0 ? road.max.x : road.min.x, 0, facing.z >= 0 ? road.max.z : road.min.z)
        let distance = simd_dot(rim - facade, facing) - 0.30
        guard distance > 1 else { return nil }
        let point = facade + facing * distance
        return SIMD3(min(limits.x - 0.1, max(-limits.x + 0.1, point.x)), 0,
                     min(limits.y - 0.1, max(-limits.y + 0.1, point.z)))
    }

    func extraStoolPlacements(in spots: [CatalogSpotInfo]) -> [(token: String, placement: JSONValue)] {
        let stools = spots.filter { $0.kind == "seat" && Self.featureName($0.id) == "stool" }
        let reference = stools.compactMap { spot in Self.vector(spot.position).map { (spot, $0) } }
        return features.compactMap { feature in
            guard feature.label == "stool",
                  let (spot, point) = reference.min(by: {
                      feature.bounds.distance(to: $0.1) < feature.bounds.distance(to: $1.1)
                  }),
                  feature.bounds.distance(to: point) > 0.25 else { return nil }
            let center = feature.bounds.center
            let yaw = (spot.yaw ?? 0) * .pi / 180
            let delta = center - point
            let offset = [delta.x * cos(yaw) - delta.z * sin(yaw), 0, delta.x * sin(yaw) + delta.z * cos(yaw)]
            let placement: JSONValue = .object([
                "spot": .string(spot.id), "offset": .array(offset.map(JSONValue.double)),
            ])
            return ("support:" + feature.node, placement)
        }
    }

    static func vector(_ values: [Double]?) -> SIMD3<Double>? {
        guard let values, values.count == 3, values.allSatisfy(\.isFinite) else { return nil }
        return SIMD3(values[0], values[1], values[2])
    }

    static func featureName(_ name: String, keepNumber: Bool = false) -> String {
        var words = name.lowercased().split(separator: "_").map(String.init)
        words.removeAll { ["mesh", "body", "main", "single", "office", "kitchen", "front", "apron", "wall"].contains($0) }
        if !keepNumber { words.removeAll { Int($0) != nil } }
        let joined = words.joined(separator: " ")
        if name.hasPrefix("booth_") && name.hasSuffix("_top") { return "booth table" }
        if joined.hasPrefix("porch railing") { return "porch railing" }
        if joined.hasPrefix("porch steps") { return "porch steps" }
        if joined == "house back" { return "house exterior" }
        if joined == "porch step" { return "porch steps" }
        if joined.hasPrefix("fence ") { return "fence" }
        if joined.hasPrefix("bar top") { return "bar counter" }
        if joined.hasPrefix("reception") && (joined.contains("desk") || joined.contains("counter")) { return "reception counter" }
        if joined == "desk chair" && name != "desk_chair_mesh" && name != "desk_chair" { return "desk" }
        if joined.hasPrefix("counter") { return "counter" }
        if joined.hasPrefix("chair ") { return "chair" }
        if joined == "fridge" { return "refrigerator" }
        if joined.hasPrefix("bar stool") { return "stool" }
        if joined.hasPrefix("bar table") { return "table" }
        if joined.hasPrefix("booth") && !joined.contains("mug") { return "booth" }
        if joined == "waiting bench" || joined == "street bench" { return "bench" }
        return joined
    }

    private static func matchesFurniture(_ label: String) -> Bool {
        SceneLayoutRules.matches(#"\b(?:bed|desk|table|counter|chair|couch|bench|stove|sink|stool|booth|car|cabinet|dresser|refrigerator|boulder|porch|fence|island|log|storefront|exterior)\b"#, label)
    }

    static func mentions(_ feature: String, in text: String) -> Bool {
        let words: String
        switch feature {
        case "bed": words = "bed|mattress"
        case "couch": words = "couch|sofa"
        case "stove": words = "stove|oven|range"
        case "refrigerator": words = "fridge|refrigerator"
        case "chair": words = "chair|chairs"
        case "desk": words = "desk|workstation"
        case "tv cabinet": words = "(?:tv|television) cabinet|dresser|bureau|chest of drawers"
        case "reception counter": words = "reception (?:counter|desk)|counter"
        case "bar counter": words = #"bar counter|counter|bar(?!\s+(?:table|stool|chair|booth)\b)"#
        case "porch steps": words = "porch|steps|stairs"
        case "path": words = "path|trail"
        case "boulder overlook": words = "boulder|rock"
        case "storefront": words = "storefront|store front|shop front"
        case "house exterior": words = "house exterior|outside (?:the |a )?(?:house|home)|facade"
        case "counter": words = "counter|countertop"
        case "island": words = "(?:kitchen )?island"
        case "far chair": words = #"far (?:office )?chair|(?:office )?chair\s+(?:across (?:the )?room|away from (?:the )?desk)"#
        case "opposite sidewalk": words = #"(?:far|other|opposite) (?:sidewalk|pavement)|sidewalk across (?:the )?(?:street|road)"#
        case "porch railing": words = "(?:porch )?(?:railing|rail|banister)"
        default: words = NSRegularExpression.escapedPattern(for: feature)
        }
        return !feature.isEmpty && SceneLayoutRules.matches("\\b(?:" + words + ")s?\\b", text.lowercased())
    }

    func requiredFurniture(in activity: String, near points: [SIMD3<Double>]) -> [String] {
        let mentions = features.filter { feature in
            if feature.label == "bar" || feature.label == "bar counter" {
                return SceneLayoutRules.matches(
                    #"\b(?:bar counter|behind (?:the )?bar|end of (?:the )?bar|lean\w* (?:on|over|against) (?:the )?bar)\b"#,
                    activity
                )
            }
            return Self.mentions(feature.label, in: activity)
        }
        let groups = Dictionary(grouping: mentions) { $0.label == "bar" ? "bar counter" : $0.label }
        return groups.keys.sorted().compactMap { label in
            guard let options = groups[label] else { return nil }
            func score(_ feature: Feature) -> Double {
                let closest = points.map { feature.bounds.distance(to: $0) }.min() ?? 0
                let size = feature.bounds.max - feature.bounds.min
                return closest - min(0.7, size.x * size.z * 0.28)
            }
            return options.min { score($0) < score($1) }?.node
        }
    }

    func topPosition(on surface: Feature, avoiding occupants: [SIMD3<Double>]) -> SIMD3<Double> {
        let center = surface.bounds.center
        let width = surface.bounds.max.x - surface.bounds.min.x
        let depth = surface.bounds.max.z - surface.bounds.min.z
        let y = surface.bounds.max.y + 0.018
        let positions = [0.0, -0.3, 0.3].flatMap { x in
            [0.0, -0.25, 0.25].map { z in SIMD3(center.x + x * width, y, center.z + z * depth) }
        }
        return positions.first { point in
            occupants.allSatisfy { hypot(point.x - $0.x, point.z - $0.z) > 0.5 } &&
                !features.contains { feature in
                    feature.node != surface.node && feature.bounds.min.y <= y + 0.2 &&
                        feature.bounds.max.y >= y - 0.035 && feature.bounds.distance(to: point) < 0.19
                }
        } ?? SIMD3(center.x, y, center.z)
    }

    func oppositeSeats(from point: SIMD3<Double>, pose: CatalogPoseInfo, activity: String,
                       in set: CatalogSetInfo) -> [JSONValue] {
        let spots = set.spots ?? []
        let supports = features.filter {
            ($0.label.contains("table") || $0.label == "desk" || $0.label.contains("counter")) &&
                Self.mentions($0.label, in: activity) && $0.bounds.distance(to: point) < 0.78
        }
        let seats = spots.filter { SceneLayoutBlocking.supports(pose, at: $0, floor: false, in: set) }
        return seats.flatMap { spot in
            SceneLayoutBlocking.placements(at: .object(["spot": .string(spot.id)]), for: pose, in: set)
        }.compactMap { option -> (JSONValue, Double)? in
            guard let seat = SceneLayoutBlocking.position(option, in: spots) else { return nil }
            let best = supports.compactMap { feature -> Double? in
                guard feature.bounds.distance(to: seat) < 0.82 else { return nil }
                let center = feature.bounds.center
                let left = SIMD2(point.x - center.x, point.z - center.z)
                let right = SIMD2(seat.x - center.x, seat.z - center.z)
                guard simd_length(left) > 0.14, simd_length(right) > 0.14 else { return nil }
                let cosine = simd_dot(simd_normalize(left), simd_normalize(right))
                return cosine < -0.56 ? cosine : nil
            }.min()
            return best.map { (option, $0) }
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    func sideOptions(for activity: String, pose: CatalogPoseInfo,
                     preferCameraRoom: Bool = false) -> [(mark: Mark, preference: Float)] {
        guard [.standing, .kneeling, .crouching].contains(pose.layoutPosture) else { return [] }
        let text = activity.lowercased()
        var directions: [(String, String)] = []
        directions.append((#"\b(?:behind|back of|service side)\b"#, "service"))
        directions.append((#"\b(?:across|in front of|customer side|front of)\b"#, "customer"))
        directions.append((#"\b(?:behind|back of)\b"#, "back"))
        directions.append((#"\b(?:in front of|front side|front of)\b"#, "front"))
        directions.append((#"\bends?(?: of|$)\b"#, "end"))
        for side in ["left", "right", "head", "foot"] { directions.append(("\\b" + side + "\\b", side)) }
        let requested = directions.filter { SceneLayoutRules.matches($0.0, text) }.map(\.1)
        let near = SceneLayoutRules.matches(#"\b(?:beside|next to|near|by|at|along|lean\w*|against|opposite|side of|end of)\b"#, text)
        let hits = marks.filter { mark in
            if pose.id == "pose.lean_counter" && !mark.uses.contains("lean") { return false }
            return Self.mentions(mark.feature, in: text)
        }
        return hits.map { mark in
            let match = requested.firstIndex { mark.uses.contains($0) }
            var score: Float = near ? 5 : 1
            if let match { score += max(3, 10 - Float(match) * 2) }
            if pose.id == "pose.lean_counter" { score += 5 }
            if mark.id.hasSuffix(":0") { score += 1 }
            if preferCameraRoom && requested.isEmpty && near && pose.layoutPosture != .standing {
                let angle = mark.yaw * .pi / 180
                let outward = SIMD3(sin(angle), 0, cos(angle))
                let room = [0.60, 0.95, 1.30].prefix { distance in
                    isFree(mark.position + outward * distance, radius: 0.12)
                }.count
                score += Float(room) * 5
            }
            return (mark, score)
        }.sorted { $0.1 > $1.1 }
    }
}

private struct LayoutGLTF: Decodable {
    struct Node: Decodable {
        let name: String?
        let matrix: [Double]?
        let translation: [Double]?
        let rotation: [Double]?
        let scale: [Double]?
        let children: [Int]?
        let mesh: Int?

        var transform: simd_double4x4 {
            if let m = matrix, m.count == 16 {
                return simd_double4x4(columns: (SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                                                SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
            }
            let q = rotation.flatMap { $0.count == 4 ? simd_quatd(ix: $0[0], iy: $0[1], iz: $0[2], r: $0[3]) : nil }
            var m = q.map { simd_double4x4($0) } ?? matrix_identity_double4x4
            let s = LayoutGeometry.vector(scale) ?? SIMD3(repeating: 1)
            m.columns.0 *= s.x
            m.columns.1 *= s.y
            m.columns.2 *= s.z
            let t = LayoutGeometry.vector(translation) ?? .zero
            m.columns.3 = SIMD4(t.x, t.y, t.z, 1)
            return m
        }
    }

    struct Mesh: Decodable {
        struct Primitive: Decodable { let attributes: [String: Int] }
        let primitives: [Primitive]
    }

    struct Accessor: Decodable {
        let min: [Double]?
        let max: [Double]?
    }

    let nodes: [Node]
    let meshes: [Mesh]
    let accessors: [Accessor]

    func bounds(in groupName: String) -> [(String, LayoutBounds)] {
        guard let group = nodes.first(where: { $0.name == groupName }) else { return [] }
        return (group.children ?? []).compactMap { index in
            guard nodes.indices.contains(index), let name = nodes[index].name else { return nil }
            let pieces = parts(of: index, parent: group.transform, depth: 0)
            guard let first = pieces.first else { return nil }
            let bounds = pieces.dropFirst().reduce(first) { $0.union($1) }
            return (name, bounds)
        }
    }

    func collisionBounds(in groupName: String) -> [LayoutBounds] {
        guard let group = nodes.first(where: { $0.name == groupName }) else { return [] }
        return (group.children ?? []).flatMap { parts(of: $0, parent: group.transform, depth: 0) }
    }

    private func parts(of index: Int, parent: simd_double4x4, depth: Int) -> [LayoutBounds] {
        guard nodes.indices.contains(index), depth < 64 else { return [] }
        let node = nodes[index]
        let transform = parent * node.transform
        var result: [LayoutBounds] = []
        if let index = node.mesh, meshes.indices.contains(index) {
            for primitive in meshes[index].primitives {
                guard let position = primitive.attributes["POSITION"], accessors.indices.contains(position),
                      let min = LayoutGeometry.vector(accessors[position].min),
                      let max = LayoutGeometry.vector(accessors[position].max) else { continue }
                var bounds = LayoutBounds(min: SIMD3(repeating: .infinity), max: SIMD3(repeating: -.infinity))
                for x in [min.x, max.x] {
                    for y in [min.y, max.y] {
                        for z in [min.z, max.z] {
                            let world = transform * SIMD4(x, y, z, 1)
                            let corner = SIMD3(world.x, world.y, world.z)
                            bounds.min = simd_min(bounds.min, corner)
                            bounds.max = simd_max(bounds.max, corner)
                        }
                    }
                }
                result.append(bounds)
            }
        }
        for child in node.children ?? [] {
            result += parts(of: child, parent: transform, depth: depth + 1)
        }
        return result
    }
}

enum LayoutRelation: String, CaseIterable {
    case across, beside, behind, front, facing

    var phrase: String {
        switch self {
        case .across: "across from"
        case .beside: "beside"
        case .behind: "behind"
        case .front: "in front of"
        case .facing: "facing"
        }
    }

    static func match(in text: String, toward peer: String) -> Self? {
        let reference = #"(?:(?:the|a|an|his|her|their|this|that)\s+)?(?:(?:seated|standing|kneeling|reclining)\s+)?"# + peer
        let prefixes: [(Self, String)] = [
            (.across, #"\b(?:across from|opposite)\s+"#),
            (.beside, #"\b(?:beside|next to|near|alongside|side by side with|close to|(?:arm|hand|hands) (?:on|around))\s+"#),
            (.behind, #"\bbehind\s+"#),
            (.front, #"\bin front of\s+"#),
            (.facing, #"\b(?:fac(?:e|es|ing)|turned toward)\s+"#),
        ]
        let direct = prefixes.first {
            SceneLayoutRules.matches($0.1 + reference + #"(?!['’]s)"#, text.lowercased())
        }?.0
        return direct ?? (SceneLayoutRules.matches(
            #"\b(?:arm|hand|hands) (?:on|around) "# + reference + #"(?:['’]s\b|\s+(?:shoulder|waist|back|arm)\b)"#,
            text.lowercased()
        ) ? .beside : nil)
    }

    func seats(relativeTo peer: JSONValue, pose: CatalogPoseInfo, in set: CatalogSetInfo) -> [JSONValue] {
        guard self == .behind || self == .front, let spots = set.spots,
              let source = SceneLayoutBlocking.position(peer["at"], in: spots) else { return [] }
        let support = spots.first { $0.id == peer["at"]?["spot"]?.stringValue }
        let yaw = (peer["facing"]?["yaw"]?.doubleValue ?? support?.yaw ?? 0) * .pi / 180
        let forward = SIMD3(-sin(yaw), 0, -cos(yaw))
        let heading = self == .behind ? -forward : forward
        return spots.filter { SceneLayoutBlocking.supports(pose, at: $0, floor: false, in: set) }
            .compactMap { spot -> (mark: JSONValue, score: Double)? in
                guard let point = LayoutGeometry.vector(spot.position),
                      let direction = SceneLayoutBlocking.direction(from: source, to: point) else { return nil }
                let alignment = simd_dot(heading, direction)
                guard alignment > 0.45 else { return nil }
                let mark: JSONValue = .object(["spot": .string(spot.id)])
                return (mark, alignment - simd_distance(source, point) * 0.2)
            }.sorted { $0.score > $1.score }
            .flatMap { SceneLayoutBlocking.placements(at: $0.mark, for: pose, in: set) }
    }

    func placements(relativeTo peer: JSONValue, in set: CatalogSetInfo, activity: String) -> [JSONValue] {
        guard let geometry = set.geometry,
              let point = SceneLayoutBlocking.position(peer["at"], in: set.spots ?? []) else { return [] }
        let support = (set.spots ?? []).first { $0.id == peer["at"]?["spot"]?.stringValue }
        let yaw = (peer["facing"]?["yaw"]?.doubleValue ?? support?.yaw ?? 0) * .pi / 180
        let destination = peer["moving_toward"]?.stringValue.flatMap {
            SceneLayoutBlocking.position(.object(["spot": .string($0)]), in: set.spots ?? [])
        }
        let forward = destination.flatMap { SceneLayoutBlocking.direction(from: point, to: $0) } ??
            SIMD3(-sin(yaw), 0, -cos(yaw))
        let right = SIMD3(-forward.z, 0, forward.x)
        let nearbySurface = geometry.features
            .filter { ($0.label.contains("table") || $0.label == "desk" || $0.label.contains("counter")) &&
                $0.bounds.distance(to: point) < 0.85 &&
                (Self.across == self || LayoutGeometry.mentions($0.label, in: activity)) }
            .min { $0.bounds.distance(to: point) < $1.bounds.distance(to: point) }
        if self == .across, let surface = nearbySurface {
            let fromCenter = point - surface.bounds.center
            let marks = geometry.marks.filter {
                $0.id.hasPrefix("side:" + surface.node + ":") &&
                    simd_dot($0.position - surface.bounds.center, SIMD3(fromCenter.x, 0, fromCenter.z)) < -0.1
            }
            if !marks.isEmpty {
                let atEnds = SceneLayoutRules.matches(#"\bopposite ends\b"#, activity)
                return marks.sorted {
                    if atEnds && $0.uses.contains("end") != $1.uses.contains("end") { return $0.uses.contains("end") }
                    return simd_dot($0.position - surface.bounds.center, fromCenter) <
                        simd_dot($1.position - surface.bounds.center, fromCenter)
                }.map { SceneLayoutBlocking.at($0.position) }
            }
        }
        let directions: [SIMD3<Double>] = switch self {
        case .across, .front, .facing: [forward, (forward + right) / 1.414, (forward - right) / 1.414]
        case .behind: [-forward, (-forward + right) / 1.414, (-forward - right) / 1.414]
        case .beside: [right, -right, forward, -forward]
        }
        return directions.flatMap { direction in
            [0.78, 1.08, 1.38].compactMap { distance in
                let candidate = SIMD3(point.x, 0, point.z) + direction * distance
                return geometry.isFree(candidate) ? SceneLayoutBlocking.at(candidate) : nil
            }
        }
    }
}

struct LayoutVantage {
    let id: String
    let label: String
    let preference: Float
    var point: SIMD3<Double>? = nil
    var outsideOpening: String? = nil

    static func options(in set: CatalogSetInfo, description: String, names: [String], codes: [String]) -> [Self] {
        let text = description.lowercased()
        let cue = #"(?:(?:^|[.!?;])\s*|\b(?:camera|shot|view|angle|seen|viewed|framed|close[- ]up)\s+(?:[\p{L}-]+\s+){0,5}?)(?:from|through|looking past|looking along)\s+[^,.;!?]+"#
        let source = text.range(of: cue, options: .regularExpression)
            .flatMap { range in text[range].range(of: #"\b(?:from|through|looking past|looking along)\s+[^,.;!?]+"#, options: .regularExpression) }
            .map { String(text[$0]) }
            ?? text.range(of: #"^\s*(?:behind|across|beside)\s+[^,.;!?]{1,65}(?=,)"#, options: .regularExpression)
                .map { String(text[$0]) } ?? ""
        let vehicle = set.id == "set.car_interior"
        let windshieldPortrait = vehicle && SceneLayoutRules.matches(
            #"^from (?:the |a )?(?:front )?(?:windshield|windscreen)\b"#, source
        ) && SceneLayoutRules.closeGroup(in: text, names: names)
        let through = windshieldPortrait || SceneLayoutRules.matches(#"^(?:through|from outside|from the hood)\b"#, source)
        let sidePhrase = #"\b(?:driver|passenger)(?:['’]s)?[- ](?:side|window)\b"#
        let vehicleSide: String? = if vehicle,
            let match = source.range(of: sidePhrase, options: .regularExpression) {
            source[match].hasPrefix("driver") ? "driver" : "passenger"
        } else if vehicle, let match = text.range(of: sidePhrase + #"\s+(?:view|shot|close[- ]up)\b"#, options: .regularExpression) {
            text[match].hasPrefix("driver") ? "driver" : "passenger"
        } else { nil }
        var result: [Self] = []
        if let vehicleSide, let driver = set.openings?.first(where: { $0.id == "driver_window" }),
           let driverPoint = LayoutGeometry.vector(driver.outside?.position) {
            let openingID = vehicleSide + "_window"
            let sidePoint = LayoutGeometry.vector(set.openings?.first { $0.id == openingID }?.outside?.position)
                ?? SIMD3(-driverPoint.x, driverPoint.y, driverPoint.z)
            result.append(Self(id: "vantage:outside:" + openingID, label: "outside the \(vehicleSide) side of the cabin",
                               preference: 27, point: sidePoint, outsideOpening: openingID))
        }
        for opening in set.openings ?? [] {
            let noun = Scene3DHelper.humanLabel(opening.id.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression)).lowercased()
            let named = LayoutGeometry.mentions(noun, in: source)
                || (opening.kind == "door" && SceneLayoutRules.matches(#"\b(?:doorway|entrance|threshold)\b"#, source))
                || (vehicleSide == nil && opening.kind == "window" && SceneLayoutRules.matches(#"\bwindow\b"#, source))
                || (opening.id == "windshield" && SceneLayoutRules.matches(#"\b(?:hood|windscreen)\b"#, source))
            let position = LayoutGeometry.vector(opening.position)
            let spot = set.spots?.first { $0.id == opening.id }
            for (side, anchor) in [("inside", opening.inside ?? spot?.inside), ("outside", opening.outside ?? spot?.outside)] {
                let outside = side == "outside"
                if outside && !through { continue }
                guard let point = LayoutGeometry.vector(anchor?.position) ?? (outside ? nil : position) else { continue }
                let id = "vantage:\(side):\(opening.id)"
                guard !result.contains(where: { $0.id == id }) else { continue }
                let preference: Float = named ? (outside == through ? 15 : 5) : -2
                result.append(Self(id: id,
                                   label: "from \(side) the \(noun), looking in",
                                   preference: windshieldPortrait && opening.id == "windshield" && outside ? 27 : preference,
                                   point: point, outsideOpening: outside ? opening.id : nil))
            }
        }

        let acrossStreet = SceneLayoutRules.matches(
            #"\b(?:across (?:the |a )?(?:road|street)|(?:far|other|opposite) (?:sidewalk|side of (?:the )?(?:road|street)))\b"#,
            source
        )
        let oppositeSidewalk = set.spots?.first { $0.layoutFeature == "opposite sidewalk" }
        if let point = oppositeSidewalk.flatMap({ LayoutGeometry.vector($0.position) }) ?? set.geometry?.acrossRoad(in: set),
           acrossStreet || oppositeSidewalk != nil {
            result.append(Self(id: "vantage:across_road", label: "from the opposite sidewalk across the street",
                               preference: acrossStreet ? 23 : -4, point: point))
        }
        if let geometry = set.geometry, set.interior == true, !vehicle {
            let acrossRoom = SceneLayoutRules.matches(
                #"\bacross (?:the )?room\b|\bopposite (?:end|side) of (?:the )?room\b"#, source
            )
            let corners = [-1.0, 1.0].flatMap { x in
                [-1.0, 1.0].map { z in
                    SIMD3(x * max(0.2, geometry.limits.x - 0.55), 0, z * max(0.2, geometry.limits.y - 0.55))
                }
            }
            for (index, point) in corners.enumerated() where geometry.isFree(point) {
                result.append(Self(id: "vantage:room_corner:\(index)", label: "from across the room at corner \(index + 1)",
                                   preference: acrossRoom ? 14 : -7, point: point))
            }
        }
        let alongRoute = SceneLayoutRules.matches(
            #"\b(?:shot|view|(?<!toward the )(?<!towards the )camera|look\w*)\s+(?:straight\s+)?(?:along|down)\s+(?:[\p{L}-]+\s+){0,4}?(?:hallway|corridor|hall|trail|path)\b"#, text
        )
        let depthOnRoute = SceneLayoutRules.matches(#"\b(?:far|other|opposite) end of (?:the |a )?(?:[\p{L}-]+\s+){0,3}(?:path|trail|hallway|corridor)\b"#, text)
            && SceneLayoutRules.matches(#"\bforeground\b"#, text)
        if (alongRoute || depthOnRoute), !SceneLayoutRules.matches(#"\bfrom (?:directly )?behind\b"#, source) {
            var point = set.spots?.first(where: { $0.id.hasSuffix("_start") || $0.id.contains("entrance") })
                .flatMap { LayoutGeometry.vector($0.position) }
            if point == nil, let geometry = set.geometry,
               let far = set.spots?.first(where: { $0.id.hasSuffix("_far") }).flatMap({ LayoutGeometry.vector($0.position) }) {
                let axis = abs(far.x) > abs(far.z) ? 0 : 2
                let cross = axis == 0 ? 2 : 0
                let length = geometry.limits[axis == 0 ? 0 : 1] - 0.6
                let direction = far[axis] < 0 ? 1.0 : -1.0
                point = [0.0, 0.55, -0.55].lazy.compactMap { offset -> SIMD3<Double>? in
                    var start = SIMD3<Double>.zero
                    start[axis] = direction * length
                    start[cross] = offset
                    return geometry.isFree(start) ? start : nil
                }.first
            }
            if let point {
                var nearEndViews: [Self] = []
                if depthOnRoute, let geometry = set.geometry {
                    let axis = abs(point.x) > abs(point.z) ? 0 : 2
                    let cross = axis == 0 ? 2 : 0
                    let outward = point[axis] < 0 ? -1.0 : 1.0
                    for (side, lateral) in [("left", -0.95), ("right", 0.95)] {
                        var offset = point
                        offset[axis] += outward * 1.55
                        offset[cross] += lateral * outward * (axis == 0 ? -1 : 1)
                        if geometry.isFree(offset) {
                            nearEndViews.append(Self(id: "vantage:route_start_" + side,
                                                     label: "looking down the route from the " + side + " of its near end",
                                                     preference: 34, point: offset))
                        }
                    }
                }
                result += nearEndViews
                result.append(Self(id: "vantage:route_start", label: "looking down the route from its near end",
                                   preference: depthOnRoute ? (nearEndViews.isEmpty ? 32 : 28) : 23, point: point))
            }
        }

        for spot in set.spots ?? [] {
            guard let point = LayoutGeometry.vector(spot.position) else { continue }
            let feature = spot.layoutFeature ?? LayoutGeometry.featureName(spot.id)
            let named = LayoutGeometry.mentions(feature, in: source)
                || (spot.id.contains("porch") && source.contains("porch"))
                || (spot.id.hasPrefix("rear_") && SceneLayoutRules.matches(#"\b(?:rear|back) seat\b"#, source))
                || (spot.id == "passenger_seat" && source.contains("passenger"))
            result.append(Self(id: "vantage:spot:" + spot.id,
                               label: "from beside the " + Scene3DHelper.humanLabel(spot.id).lowercased(),
                               preference: named ? 10 : -3, point: point))
        }
        var usedMarks = Set<String>()
        for mark in set.geometry?.marks ?? [] where usedMarks.insert(mark.feature + ":" + mark.direction).inserted {
            let named = !source.isEmpty && LayoutGeometry.mentions(mark.feature, in: source)
            let matchesSide = mark.uses.contains { source.contains($0) } ||
                (mark.uses.contains("service") && source.contains("behind")) ||
                (mark.uses.contains("customer") && source.contains("across"))
            result.append(Self(id: "vantage:" + mark.id, label: "from " + mark.label,
                               preference: named ? (matchesSide ? 16 : 7) : -5, point: mark.position))
        }
        for (name, code) in zip(names, codes) {
            let named = SceneLayoutRules.matches(
                SceneLayoutRules.rearActor + SceneLayoutRules.namePattern(name, among: names),
                source
            )
            result.append(Self(id: "behind_person:" + code, label: "from behind " + name,
                               preference: named ? 26 : -2))
        }
        return result.sorted { $0.preference == $1.preference ? $0.id < $1.id : $0.preference > $1.preference }
    }

    func configure(_ camera: inout [String: JSONValue], set: CatalogSetInfo, height: String, anchor: String?) {
        if let point {
            let ceiling = set.size.flatMap { $0.count == 3 ? $0[1] : nil } ?? 3
            let fullHeight = height == "high" ? (set.interior == true ? ceiling - 0.25 : 3.3)
                : height == "low" ? 0.55 : 1.5
            let y: Double
            if set.id == "set.car_interior", outsideOpening != nil {
                y = height == "low" ? ceiling * 0.51 : height == "high" ? ceiling * 0.97 : ceiling * 0.72
            } else {
                y = set.interior == true && outsideOpening == nil ? min(ceiling - 0.15, fullHeight) : fullHeight
            }
            camera["from"] = .object(["position": .array([.double(point.x), .double(y), .double(point.z)]),
                                      "height": .string(height)])
            camera["vantage"] = .string(id)
            if let outsideOpening { camera["vantage_opening"] = .string(outsideOpening) }
        } else if let anchor {
            camera["from"] = .object(["behind": .string(anchor), "distance": .double(2.4), "height": .string(height)])
            camera["vantage"] = .string(id)
        }
    }
}
