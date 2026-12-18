import Foundation

enum LayoutMovement: String, CaseIterable {
    case staying, arriving, leaving, approaching, withdrawing, following, fleeing

    var departs: Bool { self == .leaving || self == .withdrawing || self == .fleeing }
}

enum SceneLayoutBlocking {
    static let departure = #"\b(?:exit(?:s|ed|ing)?|depart\w*|leav(?:e[sd]?|ing)|left|(?:walk|run|mov|head|go|push|storm|sprint|rush|stride|strid)\w* (?:back )?(?:off|away|out|through the (?:crowd|throng))|(?:watches?|sees?) [^.]{1,55} (?:go|leave)\b|out of sight|doesn['’]t look back|flees?|fleeing)\b"#
    static let rises = #"\b(?:stand(?:s|ing)? up|stands|ris(?:e[sn]?|ing)|rose|get(?:s|ting)? (?:up|to (?:his|her|their) feet)|got up)\b"#
    static let sitsUp = #"\b(?:sit(?:s|ting)?|sat) up\b"#
    static let sits = #"\b(?:sit(?:s|ting)?|sat|seated)\b"#
    static let watchesDeparture = #"\b(?:watch(?:es|ing)?|(?:eyes?|gaze) follow(?:s|ing)?)\b[^.!?]{0,70}"#

    static let movement = #"\b(?:walk\w*|runs?|running|follow\w*|approach\w*|step\w*|mov(?:es?|ed|ing)|enter\w*|exit\w*|rush\w*|sprint\w*|flee\w*|charge\w*|trudg\w*|leav\w*|pass(?:es|ing)|elbow\w*|march\w*|storm\w*|hik\w*|climb\w*|creep\w*|drag\w*|emerge\w*)\b"#
    static let follows = #"\b(?:follow\w*|chas\w*|trail(?:s|ing)|pursu\w*|lags? behind|(?:runs?|walks?|sprints?|marches?) (?:(?:close |right )?behind|after))\b"#
    static let leads = #"\b(?:into the lead|in the lead|elbows? past|(?:step|walk|run|march)\w* (?:\w+ )?ahead|leads?|leading the way)\b"#
    static let flees = #"\b(?:flee\w*|(?:sprints?|runs?|walks?|moves?|storms?|steps?|running|walking|moving)[, ]+away)\b"#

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
            (#"\b(?:exit|entrance|doorway|door)\b"#, { $0.kind == "door" }),
            (#"\bdesk\b"#, { movement ? $0.id.hasSuffix("desk_front") : $0.id.contains("desk") }),
            (#"\b(?:treehouse|ladder)\b"#, { $0.id.contains("ladder") }),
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
            return ranked.first ?? candidates.first?.id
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
            (#"\b(?:couch|sofa)\b"#, ["couch", "armchair"]),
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
            member["id"]?.stringValue.map { !locked.contains($0) } ?? false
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
            if canMove(leader) { leader["at"] = at(bounded(finalFollower + travel * 1.25)) }
            if canMove(follower) { follower["at"] = at(finalFollower) }
            leader["facing"] = facing(travel)
            follower["facing"] = facing(travel)
            cast[index] = .object(follower)
            cast[leaderIndex] = .object(leader)
        }
        for index in cast.indices {
            guard var member = cast[index].objectValue, let from = position(member["at"], in: spots) else { continue }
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
                      let goal = target(cast[index]), let heading = direction(from: from, to: goal) {
                member["facing"] = facing(heading)
            }
            cast[index] = .object(member)
        }
    }
}
