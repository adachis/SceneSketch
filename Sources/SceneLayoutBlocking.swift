import Foundation

enum LayoutMovement: String, CaseIterable {
    case staying, arriving, leaving, approaching, withdrawing, following, passing, fleeing

    var departs: Bool { self == .leaving || self == .withdrawing || self == .fleeing }
}

enum SceneLayoutBlocking {
    static func floorRequested(_ action: String) -> Bool {
        SceneLayoutRules.matches(#"(?i)\b(?:on|onto|across|against)\s+(?:(?:the|a|an)\s+)?(?:(?!(?:and|or|to|by|from|with|at|near|while)\b)[\p{L}-]+\s+){0,3}?(?:floor|ground|rug|carpet|grass|sand|dirt|pavement)\b|\bcross-legged\b"#, action)
    }

    static func supports(_ pose: CatalogPoseInfo, at spot: CatalogSpotInfo?, floor: Bool, in set: CatalogSetInfo) -> Bool {
        if pose.id == "pose.sit_floor" { return floor && supportsFloor(at: spot) }
        if pose.id == "pose.climb_ladder" { return spot?.kind == "ladder" || spot?.id.contains("ladder") == true }
        if pose.id == "pose.lean_window" { return spot?.kind == "window" }
        if pose.id == "pose.lean_counter" {
            return spot?.kind == "counter" || spot?.id.contains("desk") == true
        }
        if pose.id == "pose.lean_doorway_peer" {
            return spot?.kind == "door" || spot?.kind == "doorway"
        }
        switch pose.layoutPosture {
        case .sitting:
            guard let spot, spot.kind == "seat" || spot.kind == "bed" || spot.affordances?.contains("sit") == true else { return false }
            if pose.id == "pose.sit_drive" { return spot.id == "driver_seat" }
            if pose.id == "pose.sit_bed_edge" { return spot.kind == "bed" }
            return true
        case .lying:
            return (floor && supportsFloor(at: spot)) || spot.map { support in
                support.kind == "bed" || (support.kind == "seat" &&
                    (support.affordances?.contains("lie") == true || support.id.hasPrefix("couch") ||
                     set.id == "set.hospital_corridor" && support.id.hasPrefix("bench_")))
            } == true
        case .standing, .kneeling, .crouching:
            return supportsFloor(at: spot)
        }
    }

    private static func supportsFloor(at spot: CatalogSpotInfo?) -> Bool {
        guard let spot else { return true }
        return spot.kind != "bed" && (spot.kind != "seat" || spot.affordances?.contains("stand") == true)
    }

    // Offsets are in catalog-mark coordinates. These wide surfaces have more than one usable point.
    static func supportKey(for mark: String, in set: CatalogSetInfo) -> String {
        set.id == "set.hospital_corridor" && mark.hasPrefix("bench_") ? "waiting_bench" : mark
    }

    static func placements(at mark: JSONValue, for pose: CatalogPoseInfo, in set: CatalogSetInfo) -> [JSONValue] {
        guard let spot = mark["spot"]?.stringValue, let fields = mark.objectValue else { return [mark] }
        let offsets: [[Double]]
        if pose.layoutPosture == .lying {
            if spot.hasPrefix("bed_") { offsets = [[0, 0, 0.54]] }
            else if supportKey(for: spot, in: set) == "waiting_bench" {
                offsets = [[spot == "bench_1" ? -0.45 : 0.45, 0, 0]]
            } else { offsets = [[0, 0, 0]] }
        } else if pose.layoutPosture == .sitting {
            switch spot {
            case "couch_1": offsets = [[0, 0, 0], [-0.56, 0, 0], [0.56, 0, 0]]
            case "porch_steps": offsets = [[0, 0, 0.22], [-0.62, 0, 0.22], [0.62, 0, 0.22]]
            default:
                guard set.id == "set.bar", ["table_1", "table_2", "booth_1"].contains(spot) else { return [mark] }
                offsets = sharedSeatOffsets(spot: spot)
            }
        } else { return [mark] }
        return offsets.map { offset in
            var placement = fields
            placement["offset"] = .array(offset.map(JSONValue.double))
            if spot == "porch_steps" { placement["support_y"] = .double(0.12) }
            return .object(placement)
        }
    }

    private static func sharedSeatOffsets(spot: String) -> [[Double]] {
        // The bar marks record one chair per table. The set mesh contains a second one across from it.
        let opposite = spot == "booth_1" ? 1.08 : 1.54
        return [[0, 0, 0], [0, 0, -opposite]]
    }

    static func seatYaw(at placement: JSONValue, spot: CatalogSpotInfo, in set: CatalogSetInfo) -> Double? {
        guard let yaw = spot.yaw else { return nil }
        let opposite = set.id == "set.bar" && ["table_1", "table_2", "booth_1"].contains(spot.id)
            && (placement["offset"]?.arrayValue?.last?.doubleValue ?? 0) < -1
        return opposite ? yaw + 180 : yaw
    }

    static func destination(in action: String, spots: [CatalogSpotInfo], previous: JSONValue? = nil) -> String? {
        let lower = action.lowercased()
        for cue in [#"\b(?:toward(?:s)?|headed for|heads? (?:to|for)|goes? to)\b"#,
                    #"\b(?:into|along|down|out through|through)\b"#] {
            if let range = lower.range(of: cue, options: .regularExpression) {
                let target = String(lower[range.upperBound...].prefix(75))
                if let named = focusSpot(in: target, spots: spots, movement: true, previous: previous) { return named }
            }
        }
        return nil
    }

    static func focusSpot(in action: String, spots: [CatalogSpotInfo], movement: Bool = false,
                          previous: JSONValue? = nil) -> String? {
        let text = action.lowercased()
        let specialized: [(String, (CatalogSpotInfo) -> Bool)] = [
            (#"\b(?:windshield|windscreen)\b"#, { $0.id == "windshield" }),
            (#"\b(?:yard|garden)\b"#, { $0.kind == "yard" }),
            (#"\bfence\b"#, { $0.id.hasPrefix("fence_") }),
            (#"\b(?:exit|entry|entrance|doorway|door)\b"#, { $0.kind == "door" || $0.kind == "doorway" }),
            (#"\b(?:house|home|building)\b(?!\s+(?:door|entry|entrance|window|wall|fence))"#,
             { movement && $0.kind == "door" && $0.sides?.contains("outside") == true }),
            (#"\bdesk\b"#, { movement ? $0.id.hasSuffix("desk_front") : $0.id.contains("desk") }),
            (#"\bladder\b"#, { $0.id.contains("ladder") }),
            (#"\bwindow\b"#, { $0.kind == "window" }),
        ]
        // Choose the first mentioned destination and prefer compound mark names such as "back door."
        let matches = specialized.compactMap { pattern, test -> (Range<String.Index>, [CatalogSpotInfo])? in
            guard let match = text.range(of: pattern, options: .regularExpression) else { return nil }
            let candidates = spots.filter(test)
            return candidates.isEmpty ? nil : (match, candidates)
        }
        if let (_, candidates) = matches.min(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            let ranked = SceneLayoutRules.rank(candidates.map { ($0.id, []) }, action: text, limit: candidates.count)
            let roomDoor = candidates.first { $0.kind == "door" && $0.id.contains("door") }
            return ranked.first ?? roomDoor?.id ?? candidates.first?.id
        }
        if movement && SceneLayoutRules.matches(#"\b(?:trail|path)\b"#, text) {
            let route = spots.filter { $0.id.hasPrefix("trail_") && !$0.id.hasSuffix("_start") }
            return route.last?.id
        }
        return nil
    }

    static func seatSpots(in spots: [CatalogSpotInfo], for action: String) -> [CatalogSpotInfo] {
        let seats = spots.filter { $0.kind == "seat" || $0.kind == "bed" }
        let requested: [(String, [String])] = [
            (#"\b(?:behind the wheel|driver['’]s seat|drives?|steers?)\b"#, ["driver_seat"]),
            (#"\bpassenger seat\b"#, ["passenger_seat"]),
            (#"\b(?:rear|back) seat\b"#, ["rear_"]),
            (#"\barmchair\b"#, ["armchair"]),
            (#"\b(?:couch|sofa)\b"#, ["couch"]),
            (#"\b(?:bed|mattress)\b"#, ["bed_"]),
            (#"\bbench\b"#, ["bench"]),
            (#"\b(?:steps|stairs)\b"#, ["steps"]),
            (#"\b(?:boulder|rock)\b"#, ["boulder"]),
            (#"\b(?:at (?:the )?bar|bar counter|stool)\b"#, ["stool"]),
            (#"\b(?:behind|at|across) (?:the|his|her|their|a) (?:office )?desk\b"#, ["desk_chair"]),
            (#"\b(?:table|booth)\b"#, ["table", "chair", "booth"]),
        ]
        for (pattern, marks) in requested where SceneLayoutRules.matches(pattern, action) {
            let preferred = seats.filter { seat in marks.contains(where: seat.id.contains) }
            if !preferred.isEmpty { return preferred + seats.filter { !preferred.contains($0) } }
        }
        return seats
    }

    static func beside(_ point: SIMD3<Double>, in set: CatalogSetInfo, avoiding supports: [CatalogSpotInfo]) -> [JSONValue] {
        var obstacles: [(point: SIMD3<Double>, clearance: Double)] = []
        for support in supports {
            let mark = JSONValue.object(["spot": .string(support.id)])
            guard let seat = position(mark, in: supports) else { continue }
            obstacles.append((seat, 0.65))
            // A table or desk can sit in front of its catalog seat mark.
            // Keep the approach on its side, outside the tabletop footprint.
            if support.kind == "seat",
               support.id.hasPrefix("table_") || support.id.hasPrefix("booth_") || support.id == "desk_chair",
               let yaw = support.yaw {
                let depth = support.id.hasPrefix("booth_") ? 0.56 : 0.8
                let angle = yaw * .pi / 180
                let furniture = seat + SIMD3(-sin(angle) * depth, 0, -cos(angle) * depth)
                obstacles.append((furniture, 0.78))
                if set.id == "set.bar" {
                    let opposite = sharedSeatOffsets(spot: support.id).last?[2] ?? 0
                    let second = seat + SIMD3(sin(angle) * opposite, 0, cos(angle) * opposite)
                    obstacles.append((second, 0.65))
                }
            }
        }
        let offsets: [(Double, Double)] = [(0, 0.9), (0, -0.9), (-0.9, 0), (0.9, 0),
                                          (-0.75, 0.65), (0.75, 0.65), (-0.75, -0.65), (0.75, -0.65)]
        let width = (set.size?.first ?? 8) / 2 - 0.25
        let depth = (set.size?.last ?? 8) / 2 - 0.25
        return offsets.map { point + SIMD3($0.0, 0, $0.1) }.filter { candidate in
            abs(candidate.x) <= width && abs(candidate.z) <= depth &&
                obstacles.allSatisfy { hypot($0.point.x - candidate.x, $0.point.z - candidate.z) > $0.clearance }
        }.map(at)
    }

    static func position(_ placement: JSONValue?, in spots: [CatalogSpotInfo]) -> SIMD3<Double>? {
        if let point = placement?["position"]?.arrayValue?.compactMap(\.doubleValue), point.count == 3 {
            return SIMD3(point[0], point[1], point[2])
        }
        guard let spot = spots.first(where: { $0.id == placement?["spot"]?.stringValue }) else { return nil }
        let side = placement?["side"]?.stringValue
        let support = side == "inside" ? spot.inside : side == "outside" ? spot.outside : nil
        guard let point = support?.position ?? spot.position, point.count == 3 else { return nil }
        var world = SIMD3(point[0], point[1], point[2])
        if let offset = placement?["offset"]?.arrayValue?.compactMap(\.doubleValue), offset.count == 3 {
            let yaw = (support?.yaw ?? spot.yaw ?? 0) * .pi / 180
            world += SIMD3(offset[0] * cos(yaw) + offset[2] * sin(yaw), offset[1],
                           -offset[0] * sin(yaw) + offset[2] * cos(yaw))
        }
        return world
    }

    static func at(_ point: SIMD3<Double>) -> JSONValue {
        .object(["position": .array([point.x, point.y, point.z].map(JSONValue.double))])
    }

    static func direction(from: SIMD3<Double>, to: SIMD3<Double>) -> SIMD3<Double>? {
        let x = to.x - from.x, z = to.z - from.z
        let length = hypot(x, z)
        return length > 0.05 ? SIMD3(x / length, 0, z / length) : nil
    }

    static func facing(_ direction: SIMD3<Double>) -> JSONValue {
        .object(["yaw": .double(atan2(-direction.x, -direction.z) * 180 / .pi)])
    }

    static func departurePlacement(from source: SIMD3<Double>, actor: SIMD3<Double>, set: CatalogSetInfo) -> (SIMD3<Double>, SIMD3<Double>) {
        let width = max(0.28, (set.size?.first ?? 16) / 2 - 0.28)
        let depth = max(0.28, (set.size?.last ?? 16) / 2 - 0.28)
        let edge = [
            SIMD3(width, actor.y, min(depth, max(-depth, actor.z))),
            SIMD3(-width, actor.y, min(depth, max(-depth, actor.z))),
            SIMD3(min(width, max(-width, actor.x)), actor.y, depth),
            SIMD3(min(width, max(-width, actor.x)), actor.y, -depth),
        ]
        let exits = (set.spots ?? []).filter { ["door", "doorway", "exit"].contains($0.kind ?? "") }
            .compactMap { position(.object(["spot": .string($0.id), "side": .string("inside")]), in: set.spots ?? []) }
        let reference = direction(from: source, to: actor)
        let candidates = (exits + edge).compactMap { goal -> (SIMD3<Double>, SIMD3<Double>, Double)? in
            guard hypot(goal.x - source.x, goal.z - source.z) >= 0.7,
                  let heading = direction(from: source, to: goal) else { return nil }
            let sameSide = reference.map { $0.x * heading.x + $0.z * heading.z } ?? 1
            guard sameSide >= -0.2 || exits.contains(goal) else { return nil }
            let score = (exits.contains(goal) ? 8.0 : 0.0) + sameSide * 2 - hypot(goal.x - actor.x, goal.z - actor.z) * 0.08
            return (goal, heading, score)
        }
        if let choice = candidates.max(by: { $0.2 < $1.2 }) {
            // Keep a departing actor near the action while taking a clear step toward the exit or edge.
            let delta = choice.0 - source
            let separation = hypot(delta.x, delta.z)
            let step = min(separation, max(0.95, hypot(actor.x - source.x, actor.z - source.z) + 0.6, separation * 0.62))
            var position = source + step * choice.1
            position.y = actor.y
            return (position, choice.1)
        }
        return (actor, reference ?? SIMD3(0, 0, -1))
    }

    static func resolve(in cast: inout [JSONValue], set: CatalogSetInfo, locked: Set<String>) {
        let spots = set.spots ?? []
        let width = max(0.28, (set.size?.first ?? 16) / 2 - 0.25)
        let depth = max(0.28, (set.size?.last ?? 16) / 2 - 0.25)
        let indexes = Dictionary(uniqueKeysWithValues: cast.enumerated().compactMap { index, member in
            member["id"]?.stringValue.map { ($0, index) }
        })
        func target(_ member: JSONValue) -> SIMD3<Double>? {
            guard let id = member["moving_toward"]?.stringValue else { return nil }
            return position(.object(["spot": .string(id)]), in: spots)
        }
        func bounded(_ point: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(min(width, max(-width, point.x)), point.y, min(depth, max(-depth, point.z)))
        }
        func canMove(_ member: [String: JSONValue]) -> Bool {
            member["pinned"] != .bool(true) && (member["id"]?.stringValue.map { !locked.contains($0) } ?? false)
        }
        // Treat directed follow choices as a graph so a chain remains ordered when a leader also follows.
        let byFollower = cast.reduce(into: [Int: Int]()) { edges, member in
            guard let id = member["id"]?.stringValue, let follower = indexes[id] else { return }
            if let leader = member["follows"]?.stringValue.flatMap({ indexes[$0] }), leader != follower {
                edges[follower] = leader
            } else if let followerID = member["leads"]?.stringValue,
                      let next = indexes[followerID], follower != next, edges[next] == nil {
                edges[next] = follower
            }
        }
        func depthFor(_ index: Int) -> Int? {
            var stack = Set<Int>()
            var current = index
            while let parent = byFollower[current] {
                guard stack.insert(current).inserted else { return nil }
                current = parent
            }
            return stack.count
        }
        var ordered: [(index: Int, depth: Int)] = []
        for index in byFollower.keys {
            if let depth = depthFor(index) { ordered.append((index, depth)) }
        }
        ordered.sort {
            if $0.depth == $1.depth { return $0.index < $1.index }
            return $0.depth < $1.depth
        }
        for (index, _) in ordered {
            guard let leaderIndex = byFollower[index],
                  var follower = cast[index].objectValue,
                  var leader = cast[leaderIndex].objectValue,
                  let leaderPoint = position(leader["at"], in: spots),
                  let followerPoint = position(follower["at"], in: spots) else { continue }
            let destination = target(cast[leaderIndex]) ?? target(cast[index])
            let priorDirection: Double? = byFollower[leaderIndex] != nil ? leader["facing"]?["yaw"]?.doubleValue : nil
            let sharedDirection: SIMD3<Double>? = priorDirection.map { yaw in
                SIMD3<Double>(-sin(yaw * .pi / 180), 0, -cos(yaw * .pi / 180))
            }
            guard let travel = sharedDirection ?? destination.flatMap({ direction(from: followerPoint, to: $0) })
                ?? direction(from: followerPoint, to: leaderPoint)
                ?? direction(from: leaderPoint, to: .zero) else { continue }
            let preferredLead = canMove(leader) ? bounded(destination ?? leaderPoint) : leaderPoint
            let desiredFollower = preferredLead - travel * 1.25
            let finalFollower = bounded(desiredFollower)
            // Spread followers when a shared destination or room boundary would overlap them.
            let right = SIMD3(-travel.z, 0, travel.x)
            let others = cast.indices.filter { $0 != index && $0 != leaderIndex }
                .compactMap { position(cast[$0]["at"], in: spots) } + [preferredLead]
            func separated(_ point: SIMD3<Double>) -> Bool {
                others.allSatisfy { hypot(point.x - $0.x, point.z - $0.z) >= 0.55 }
            }
            var candidate = finalFollower
            if !separated(candidate) {
                let sideBySide = [0.65, -0.65, 1.30, -1.30, 1.95, -1.95]
                    .map { bounded(desiredFollower + right * $0) }
                let inLine = [0.65, 1.30, 1.95].map { bounded(desiredFollower - travel * $0) }
                candidate = (sideBySide + inLine + [followerPoint]).first(where: separated) ?? followerPoint
            }
            if canMove(leader) { leader["at"] = at(bounded(finalFollower + travel * 1.25)) }
            if canMove(follower) { follower["at"] = at(candidate) }
            if leader["pinned"] != .bool(true) { leader["facing"] = facing(travel) }
            if follower["pinned"] != .bool(true) { follower["facing"] = facing(travel) }
            cast[index] = .object(follower)
            cast[leaderIndex] = .object(leader)
        }
        for index in cast.indices {
            guard var member = cast[index].objectValue, member["pinned"] != .bool(true), let from = position(member["at"], in: spots) else { continue }
            if let peer = member["leaving_from"]?.stringValue.flatMap({ indexes[$0] }),
               let source = position(cast[peer]["at"], in: spots) {
                if byFollower.values.contains(index), let yaw = member["facing"]?["yaw"]?.doubleValue {
                    member["facing"] = .object(["yaw": .double(yaw)])
                } else {
                    let (point, heading) = departurePlacement(from: source, actor: from, set: set)
                    if canMove(member) { member["at"] = at(point) }
                    member["facing"] = facing(heading)
                }
            } else if member["leaving_from"] == .string("set") {
                let (point, heading) = departurePlacement(from: .zero, actor: from, set: set)
                if canMove(member) { member["at"] = at(point) }
                member["facing"] = facing(heading)
            } else if let pursuer = member["flees_from"]?.stringValue, let other = indexes[pursuer],
               let source = position(cast[other]["at"], in: spots),
               let away = direction(from: source, to: from)
                   ?? target(cast[index]).flatMap({ direction(from: source, to: $0) }) ?? direction(from: source, to: .zero) {
                if canMove(member) {
                    let next = bounded(from + away * 1.25)
                    if hypot(next.x - source.x, next.z - source.z) > hypot(from.x - source.x, from.z - source.z) {
                        member["at"] = at(next)
                    }
                }
                if let point = position(member["at"], in: spots),
                   let direction = direction(from: source, to: point) {
                    member["facing"] = facing(direction)
                }
            } else if byFollower[index] == nil, !byFollower.values.contains(index),
                      member["facing"]?["toward"] == .string("camera"),
                      let goal = target(cast[index]), let heading = direction(from: from, to: goal) {
                member["facing"] = facing(heading)
            }
            cast[index] = .object(member)
        }
    }
}
