import Foundation
import simd

// MARK: - JSON Repair & Normalization

enum TrainedLayoutJSON {
    static func parseObject(from text: String) -> [String: JSONValue]? {
        let stripped = text.components(separatedBy: "</think>").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? text
        guard let i = stripped.firstIndex(of: "{"),
              let j = stripped.lastIndex(of: "}"),
              i < j else { return nil }
        let slice = String(stripped[i...j])
        guard let data = slice.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let obj) = value else { return nil }
        return obj
    }

    static func repairObject(from text: String) -> [String: JSONValue]? {
        if let direct = parseObject(from: text) {
            return direct
        }
        var t = text.components(separatedBy: "</think>").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? text
        if let range = t.range(of: #"^```(?:json)?\s*"#, options: .regularExpression) {
            t.removeSubrange(range)
        }
        if let range = t.range(of: #"\s*```$"#, options: .regularExpression) {
            t.removeSubrange(range)
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let braceIdx = t.firstIndex(of: "{") else { return nil }
        let s = String(t[braceIdx...])

        let cleaned = stripTrailingCommas(s)
        if let j = cleaned.lastIndex(of: "}"), j > cleaned.startIndex {
            let candidate = String(cleaned[...j])
            if let data = candidate.data(using: .utf8),
               let value = try? JSONDecoder().decode(JSONValue.self, from: data),
               case .object(let obj) = value {
                return obj
            }
        }

        let chars = Array(cleaned.unicodeScalars)
        var stack: [UnicodeScalar] = []
        var inStr = false
        var esc = false
        var lastSafeEnd = 0
        let safeLiterals = Set("0123456789tfnle".unicodeScalars)

        for idx in chars.indices {
            let ch = chars[idx]
            if inStr {
                if esc { esc = false }
                else if ch == "\\" { esc = true }
                else if ch == "\"" { inStr = false; lastSafeEnd = idx + 1 }
                continue
            }
            if ch == "\"" {
                inStr = true
            } else if ch == "{" || ch == "[" {
                stack.append(ch == "{" ? "}" : "]")
            } else if ch == "}" || ch == "]" {
                guard let top = stack.last, top == ch else { break }
                stack.removeLast()
                lastSafeEnd = idx + 1
                if stack.isEmpty {
                    let prefix = String(String.UnicodeScalarView(chars[...idx]))
                    if let data = prefix.data(using: .utf8),
                       let value = try? JSONDecoder().decode(JSONValue.self, from: data),
                       case .object(let obj) = value {
                        return obj
                    }
                    break
                }
            } else if safeLiterals.contains(ch) {
                lastSafeEnd = idx + 1
            }
        }

        let trimmedRight = cleaned.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        let candidate: String
        if inStr || trimmedRight.hasSuffix(":") || trimmedRight.hasSuffix(",") {
            var sStack: [UnicodeScalar] = []
            var sIn = false
            var sEsc = false
            var cut = 0
            for idx in chars.indices {
                let ch = chars[idx]
                if sIn {
                    if sEsc { sEsc = false }
                    else if ch == "\\" { sEsc = true }
                    else if ch == "\"" { sIn = false }
                    continue
                }
                if ch == "\"" {
                    sIn = true
                } else if ch == "{" || ch == "[" {
                    sStack.append(ch == "{" ? "}" : "]")
                    cut = idx + 1
                } else if ch == "}" || ch == "]" {
                    if let top = sStack.last, top == ch {
                        sStack.removeLast()
                        cut = idx + 1
                    }
                } else if ch == "," {
                    cut = idx
                }
            }
            candidate = trimTrailingCommaAndWhitespace(String(String.UnicodeScalarView(chars[..<cut])))
        } else {
            let endIdx = max(lastSafeEnd, chars.count)
            let prefix = String(String.UnicodeScalarView(chars[..<min(endIdx, chars.count)]))
            candidate = trimTrailingCommaAndWhitespace(prefix)
        }

        var cStack: [UnicodeScalar] = []
        var cIn = false
        var cEsc = false
        for ch in candidate.unicodeScalars {
            if cIn {
                if cEsc { cEsc = false }
                else if ch == "\\" { cEsc = true }
                else if ch == "\"" { cIn = false }
                continue
            }
            if ch == "\"" {
                cIn = true
            } else if ch == "{" || ch == "[" {
                cStack.append(ch == "{" ? "}" : "]")
            } else if (ch == "}" || ch == "]"), let top = cStack.last, top == ch {
                cStack.removeLast()
            }
        }
        if cIn { return nil }
        let suffix = String(String.UnicodeScalarView(cStack.reversed()))
        let closed = stripTrailingCommas(candidate + suffix)
        if let data = closed.data(using: .utf8),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data),
           case .object(let obj) = value,
           obj["set"] != nil, obj["cast"] != nil {
            return obj
        }
        return nil
    }

    private static func stripTrailingCommas(_ s: String) -> String {
        s.replacingOccurrences(of: #",\s*([}\]])"#, with: "$1", options: .regularExpression)
    }

    private static func trimTrailingCommaAndWhitespace(_ s: String) -> String {
        var result = s.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        while result.hasSuffix(",") {
            result.removeLast()
        }
        return result
    }
}

// MARK: - Python difflib.SequenceMatcher port

enum PythonSequenceMatcher {
    /// Exact Ratcliff/Obershelp longest-contiguous-matching-block ratio without autojunk (strings < 200 chars).
    static func ratio(_ aStr: String, _ bStr: String) -> Double {
        let a = Array(aStr.unicodeScalars)
        let b = Array(bStr.unicodeScalars)
        let total = a.count + b.count
        if total == 0 { return 1.0 }
        if a.isEmpty || b.isEmpty { return 0.0 }
        // Build b2j without autojunk (since b.count < 200 for all catalog identifiers)
        var b2j: [UnicodeScalar: [Int]] = [:]
        for (j, ch) in b.enumerated() {
            b2j[ch, default: []].append(j)
        }
        var queue: [(Int, Int, Int, Int)] = [(0, a.count, 0, b.count)]
        var matches = 0
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let (i, j, k) = findLongestMatch(a, b, b2j, alo: alo, ahi: ahi, blo: blo, bhi: bhi)
            if k > 0 {
                matches += k
                if alo < i && blo < j {
                    queue.append((alo, i, blo, j))
                }
                if i + k < ahi && j + k < bhi {
                    queue.append((i + k, ahi, j + k, bhi))
                }
            }
        }
        return 2.0 * Double(matches) / Double(total)
    }

    private static func findLongestMatch(
        _ a: [UnicodeScalar], _ b: [UnicodeScalar], _ b2j: [UnicodeScalar: [Int]],
        alo: Int, ahi: Int, blo: Int, bhi: Int
    ) -> (Int, Int, Int) {
        var bestI = alo
        var bestJ = blo
        var bestSize = 0
        var j2len: [Int: Int] = [:]
        for i in alo..<ahi {
            var newJ2len: [Int: Int] = [:]
            for j in b2j[a[i], default: []] {
                if j < blo { continue }
                if j >= bhi { break }
                let k = (j2len[j - 1] ?? 0) + 1
                newJ2len[j] = k
                if k > bestSize {
                    bestI = i - k + 1
                    bestJ = j - k + 1
                    bestSize = k
                }
            }
            j2len = newJ2len
        }
        return (bestI, bestJ, bestSize)
    }

    static func quickRatio(_ aStr: String, _ bStr: String) -> Double {
        let a = Array(aStr.unicodeScalars)
        let b = Array(bStr.unicodeScalars)
        let total = a.count + b.count
        if total == 0 { return 1.0 }
        var fullBCount: [UnicodeScalar: Int] = [:]
        for ch in b { fullBCount[ch, default: 0] += 1 }
        var avail: [UnicodeScalar: Int] = [:]
        var matches = 0
        for ch in a {
            let numb = avail[ch] ?? fullBCount[ch, default: 0]
            avail[ch] = numb - 1
            if numb > 0 { matches += 1 }
        }
        return 2.0 * Double(matches) / Double(total)
    }

    static func realQuickRatio(_ aCount: Int, _ bCount: Int) -> Double {
        let total = aCount + bCount
        if total == 0 { return 1.0 }
        return 2.0 * Double(min(aCount, bCount)) / Double(total)
    }

    static func closeMatches(_ word: String, possibilities: [String], n: Int = 1, cutoff: Double = 0.84) -> [String] {
        guard n > 0 else { return [] }
        let wordCount = word.unicodeScalars.count
        var scored: [(Double, Int, String)] = []
        for (idx, x) in possibilities.enumerated() {
            if realQuickRatio(wordCount, x.unicodeScalars.count) >= cutoff &&
               quickRatio(word, x) >= cutoff {
                let r = ratio(word, x)
                if r >= cutoff {
                    scored.append((r, idx, x))
                }
            }
        }
        // Python heapq.nlargest(n, result) sorts by score descending, and on tie keeps larger element (or string lexicographic? Wait: Python compares tuples (score, x)!).
        scored.sort {
            if $0.0 != $1.0 { return $0.0 > $1.0 }
            return $0.2 > $1.2
        }
        return scored.prefix(n).map(\.2)
    }
}

// MARK: - Scene Helpers & Snapper (run_short.make_helpers + snap.Snap)

final class SceneSnapper: @unchecked Sendable {
    let validSets: Set<String>
    let validPoses: Set<String>
    let validProps: Set<String>

    private let poseOrder: [String]
    private let poseWords: [String: [String]]
    private let setSpots: [String: [String]]
    private let propOrder: [String]
    private let propWords: [String: [String]]
    private let propNames: [String: String]
    private let propNameKeys: [String]

    init(catalogRoot: URL) throws {
        struct SetMan: Decodable {
            struct Spot: Decodable { let id: String }
            let id: String
            let spots: [Spot]?
        }
        struct PoseMan: Decodable { let id: String }
        struct PropMan: Decodable {
            let id: String
            let name: String?
            let aliases: [String]?
            let synonyms: [String]?
            let tags: [String]?
        }
        let decoder = JSONDecoder()
        let setsMan = try decoder.decode([SetMan].self, from: Data(contentsOf: catalogRoot.appendingPathComponent("sets/manifest.json")))
        let posesMan = try decoder.decode([PoseMan].self, from: Data(contentsOf: catalogRoot.appendingPathComponent("poses/manifest.json")))
        let propsMan = try decoder.decode([PropMan].self, from: Data(contentsOf: catalogRoot.appendingPathComponent("props/manifest.json")))

        self.validSets = Set(setsMan.map(\.id))
        var setSpots: [String: [String]] = [:]
        for s in setsMan {
            setSpots[s.id] = (s.spots ?? []).map(\.id)
        }
        self.setSpots = setSpots

        self.validPoses = Set(posesMan.map(\.id))
        self.poseOrder = posesMan.map(\.id)
        var poseWords: [String: [String]] = [:]
        for p in posesMan { poseWords[p.id] = Self.words(p.id) }
        self.poseWords = poseWords

        self.validProps = Set(propsMan.map(\.id))
        self.propOrder = propsMan.map(\.id)
        var propWords: [String: [String]] = [:]
        var names: [String: String] = [:]
        var nameKeys: [String] = []
        for p in propsMan {
            propWords[p.id] = Self.words(p.id)
            let tail = p.id.split(separator: ".", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            var candidates = [tail, p.name ?? ""]
            candidates.append(contentsOf: p.aliases ?? [])
            candidates.append(contentsOf: p.synonyms ?? [])
            candidates.append(contentsOf: p.tags ?? [])
            for a in candidates where !a.isEmpty {
                let k = Self.words(a).joined(separator: "_")
                if names[k] == nil {
                    names[k] = p.id
                    nameKeys.append(k)
                }
            }
        }
        self.propWords = propWords
        self.propNames = names
        self.propNameKeys = nameKeys
    }

    static func words(_ s: String) -> [String] {
        let stop: Set<String> = ["pose", "prop", "set", "a", "1", "2"]
        let norm = s.lowercased()
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return norm.split(separator: "_", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !stop.contains($0) }
    }

    func prop(_ v: String) -> String? {
        if validProps.contains(v) { return v }
        let w = Self.words(v)
        if w.isEmpty { return nil }
        let key = w.joined(separator: "_")
        if let mapped = propNames[key] { return mapped }

        var kinds = Set<String>()
        for q in propWords.values {
            if let first = q.first { kinds.insert(first) }
        }
        let kind: String? = w.first(where: { $0 == "lamp" }) ?? (kinds.contains(w[0]) ? w[0] : nil)
        let pool: [String]
        if let kind {
            let filtered = propOrder.filter { propWords[$0]?.first == kind }
            pool = filtered.isEmpty ? propOrder : filtered
        } else {
            pool = propOrder
        }
        let wSet = Set(w)
        var best = pool[0]
        var bestScore = (-1, Int.min)
        for p in pool {
            let pw = propWords[p] ?? []
            let score = (wSet.intersection(pw).count, -pw.count)
            if score.0 > bestScore.0 || (score.0 == bestScore.0 && score.1 > bestScore.1) {
                bestScore = score
                best = p
            }
        }
        let bestWords = Set(propWords[best] ?? [])
        let both = wSet.intersection(bestWords)
        if !both.isEmpty && (wSet.isSubset(of: bestWords) || bestWords.isSubset(of: wSet) || (kind != nil && w.count > 1)) {
            return best
        }
        let near = PythonSequenceMatcher.closeMatches(key, possibilities: propNameKeys, n: 1, cutoff: 0.84)
        return near.first.flatMap { propNames[$0] }
    }

    func pose(_ v: String?) -> String {
        if let v, validPoses.contains(v) { return v }
        let w = Self.words(v ?? "")
        if w.isEmpty { return "pose.stand_neutral" }
        let wSet = Set(w)
        let wJoined = w.joined(separator: "_")
        var best = poseOrder[0]
        var bestScore = -Double.infinity
        for p in poseOrder {
            let pw = poseWords[p] ?? []
            let firstBonus = (pw.first == w[0]) ? 2.0 : 0.0
            let overlap = Double(wSet.intersection(pw).count)
            let ratio = PythonSequenceMatcher.ratio(wJoined, pw.joined(separator: "_"))
            let score = firstBonus + overlap + ratio
            if score > bestScore {
                bestScore = score
                best = p
            }
        }
        return best
    }

    func spot(setID: String, value: String) -> String? {
        guard let valid = setSpots[setID], !valid.isEmpty else { return value }
        if valid.contains(value) { return value }
        let syn = ["sofa": "couch", "settee": "couch", "arm": "armchair", "countertop": "counter"]
        let w = Set(Self.words(value).map { syn[$0] ?? $0 })
        if !w.isEmpty {
            let vLower = value.lowercased()
            var best = valid[0]
            var bestScore = (-1, -1.0)
            for sp in valid {
                let overlap = w.intersection(Self.words(sp)).count
                let ratio = PythonSequenceMatcher.ratio(vLower, sp.lowercased())
                if overlap > bestScore.0 || (overlap == bestScore.0 && ratio > bestScore.1) {
                    bestScore = (overlap, ratio)
                    best = sp
                }
            }
            if !w.intersection(Self.words(best)).isEmpty ||
               PythonSequenceMatcher.ratio(vLower, best.lowercased()) >= 0.65 {
                return best
            }
        }
        return nil
    }

    /// Mirrors `run_short.make_helpers` `problems(s)` (mutating normalization + repair + validation).
    func problems(_ root: inout [String: JSONValue]) -> [String] {
        func flat(_ value: JSONValue?, key: String = "id") -> String {
            guard let value else { return "" }
            if case .object(let obj) = value {
                for k in [key, "pose", "prop", "name"] {
                    if let s = obj[k]?.stringValue, !s.isEmpty { return s }
                }
                return ""
            }
            return value.stringValue ?? ""
        }

        func fix(_ value: String, valid: Set<String>, prefix: String) -> String {
            if !valid.contains(value) && valid.contains(prefix + value) {
                return prefix + value
            }
            return value
        }

        if let castVal = root["cast"] {
            guard case .array = castVal else { return ["cast must be a list"] }
        }
        let castRaw = root["cast"]?.arrayValue ?? []
        var castList = castRaw.compactMap { $0.objectValue }
        let propsRaw = root["props"]?.arrayValue ?? []
        var propsList: [[String: JSONValue]] = propsRaw.compactMap { item in
            if case .object(let obj) = item { return obj }
            if case .string(let s) = item { return ["id": .string(s)] }
            return nil
        }
        if case .string(let s) = root["set"] {
            root["set"] = .object(["id": .string(s)])
        }

        for idx in castList.indices {
            castList[idx]["pose"] = .string(flat(castList[idx]["pose"]))
            if case .string(let hStr) = castList[idx]["hold"] {
                castList[idx]["hold"] = .object(["right": .string(hStr)])
            }
            if case .object(let hObj) = castList[idx]["hold"] {
                var cleanHold: [String: JSONValue] = [:]
                for (k, v) in hObj {
                    let s = flat(v)
                    if !s.isEmpty { cleanHold[k] = .string(s) }
                }
                castList[idx]["hold"] = .object(cleanHold)
            }
        }
        for idx in propsList.indices {
            propsList[idx]["id"] = .string(flat(propsList[idx]["id"]))
        }

        // repair(s)
        if case .object(var setObj) = root["set"] {
            if let sid = setObj["id"]?.stringValue {
                setObj["id"] = .string(fix(sid, valid: validSets, prefix: "set."))
            }
            root["set"] = .object(setObj)
        }
        for idx in castList.indices {
            if let p = castList[idx]["pose"]?.stringValue {
                castList[idx]["pose"] = .string(fix(p, valid: validPoses, prefix: "pose."))
            }
            if case .object(let hObj) = castList[idx]["hold"] {
                var repaired: [String: JSONValue] = [:]
                for (k, v) in hObj {
                    if let s = v.stringValue, !s.isEmpty {
                        repaired[k] = .string(fix(s, valid: validProps, prefix: "prop."))
                    }
                }
                castList[idx]["hold"] = .object(repaired)
            }
            if case .object(var lookObj) = castList[idx]["look"],
               let outfit = lookObj["outfit"]?.stringValue, outfit.hasPrefix("outfit.") {
                lookObj["outfit"] = .string(String(outfit.dropFirst("outfit.".count)))
                castList[idx]["look"] = .object(lookObj)
            }
        }
        for idx in propsList.indices {
            if let pid = propsList[idx]["id"]?.stringValue {
                propsList[idx]["id"] = .string(fix(pid, valid: validProps, prefix: "prop."))
            }
        }

        root["cast"] = .array(castList.map(JSONValue.object))
        root["props"] = .array(propsList.map(JSONValue.object))

        var out: [String] = []
        let setID = root["set"]?["id"]?.stringValue
        if setID == nil || !validSets.contains(setID!) {
            out.append("unknown set \(String(describing: root["set"]))")
        }
        for c in castList {
            let p = c["pose"]?.stringValue ?? ""
            if !validPoses.contains(p) {
                out.append("unknown pose \(p)")
            }
            if case .object(let hObj) = c["hold"] {
                for v in hObj.values {
                    if let h = v.stringValue, !validProps.contains(h) {
                        out.append("unknown held prop \(h)")
                    }
                }
            }
        }
        for x in propsList {
            let pid = x["id"]?.stringValue ?? ""
            if !validProps.contains(pid) {
                out.append("unknown prop \(pid)")
            }
        }
        return out
    }

    func snap(_ root: inout [String: JSONValue]) -> [String] {
        var notes: [String] = []
        let sid = root["set"]?["id"]?.stringValue
        var castList = (root["cast"]?.arrayValue ?? []).compactMap { $0.objectValue }
        for idx in castList.indices {
            if case .object(var atObj) = castList[idx]["at"],
               let spRaw = atObj["spot"]?.stringValue,
               let sid, setSpots[sid] != nil {
                let sp = spot(setID: sid, value: spRaw)
                if sp != spRaw {
                    notes.append("spot \(spRaw) -> \(sp ?? "nil")")
                    if let sp {
                        atObj["spot"] = .string(sp)
                    } else {
                        atObj.removeValue(forKey: "spot")
                        if atObj["position"] == nil {
                            atObj["position"] = .array([.int(0), .int(0), .int(0)])
                        }
                    }
                    castList[idx]["at"] = .object(atObj)
                }
            }
            let rawPose = castList[idx]["pose"]?.stringValue
            let p = pose(rawPose)
            if p != rawPose {
                notes.append("\(rawPose ?? "nil") -> \(p)")
                castList[idx]["pose"] = .string(p)
            }
            if case .object(var holdObj) = castList[idx]["hold"] {
                for (k, v) in holdObj {
                    if let rawProp = v.stringValue {
                        let n = prop(rawProp)
                        if n != rawProp {
                            notes.append("held \(rawProp) -> \(n ?? "nil")")
                        }
                        if let n {
                            holdObj[k] = .string(n)
                        } else {
                            holdObj.removeValue(forKey: k)
                        }
                    }
                }
                if holdObj.isEmpty {
                    castList[idx].removeValue(forKey: "hold")
                } else {
                    castList[idx]["hold"] = .object(holdObj)
                }
            }
        }
        root["cast"] = .array(castList.map(JSONValue.object))

        var keptProps: [JSONValue] = []
        for item in root["props"]?.arrayValue ?? [] {
            guard var obj = item.objectValue else { continue }
            let rawID = obj["id"]?.stringValue ?? ""
            let n = obj["id"]?.stringValue.flatMap(prop)
            if n != rawID {
                notes.append("\(rawID) -> \(n ?? "nil")")
            }
            if let n {
                obj["id"] = .string(n)
                keptProps.append(.object(obj))
            }
        }
        root["props"] = .array(keptProps)
        return notes
    }

    /// Runs `problems -> snap -> problems`, returning `nil` if any unrepairable problem remains.
    func decodeAndSnap(rawText: String) -> (scene: [String: JSONValue], problems: [String]) {
        guard var obj = TrainedLayoutJSON.repairObject(from: rawText) else {
            return ([:], ["not json"])
        }
        let first = problems(&obj)
        if first == ["cast must be a list"] {
            return ([:], first)
        }
        _ = snap(&obj)
        let finalProblems = problems(&obj)
        return (obj, finalProblems)
    }
}

// MARK: - Geometric Postprocessor (postprocess.py + eval_mlx.score_summary)

final class ScenePostprocessor: @unchecked Sendable {
    private struct BoxItem {
        let name: String
        let lo: [Double]
        let hi: [Double]
    }

    private struct WallPart {
        let wallID: String
        let name: String
        let lo: [Double]
        let hi: [Double]
        let kind: String
        let hideable: Bool
    }

    private struct SpotMeta {
        struct Side {
            let position: [Double]
            let yaw: Double
        }
        let id: String
        let kind: String?
        let position: [Double]
        let yaw: Double
        let seatY: Double?
        let inside: Side?
        let outside: Side?
    }

    private struct OpeningMeta {
        let id: String
        let kind: String
        let position: [Double]
    }

    private struct WallMeta {
        let id: String
        let center: [Double]
        let normal: [Double]
    }

    private struct SetInfo {
        let id: String
        let interior: Bool
        let spots: [String: SpotMeta]
        let openings: [OpeningMeta]
        let walls: [WallMeta]
        let boxes: [BoxItem]
        let floorBoxes: [BoxItem]
        let wallParts: [WallPart]
    }

    private struct PropMeta {
        let id: String
        let size: [Double]
        let holdable: String
        let placeOn: String
    }

    private struct PoseMeta {
        let id: String
        let hipsContact: String?
    }

    private static let surfaceY: [String: Double] = [
        "bed_single": 0.48,
        "couch": 0.46,
        "armchair": 0.44,
        "kitchen_table": 0.74,
        "booth_north": 0.75,
        "booth_south": 0.75,
        "stove": 0.90,
        "sink": 0.86,
        "nightstand": 0.62,
    ]

    private static let nonSolidPrefixes = [
        "floor_", "ground", "exterior_ground", "wall_", "living_rug", "rug_",
        "trail_path_", "sidewalk", "opposite_sidewalk", "road_", "street_base",
        "forest_ground", "store_interior_floor", "house_interior_floor",
        "pendant_cord_", "yard_grass", "cabin_floor", "street_ground", "asphalt_road",
        "bar_wood_floor", "plank_",
    ]

    private static let tableKeywords = [
        "table", "desk", "counter", "island", "nightstand", "bar_top",
        "booth_", "cabinet", "crate", "tv_cabinet", "bench", "bed_single", "couch",
    ]

    private static let groundSurfacePrefixes: [(String, Double)] = [
        ("porch_deck", 0.49),
        ("porch_step_upper", 0.49),
        ("porch_step_middle", 0.32),
        ("porch_step_lower", 0.16),
        ("sidewalk", 0.12),
        ("opposite_sidewalk", 0.12),
        ("store_interior_floor", 0.12),
        ("living_rug", 0.02),
        ("rug_", 0.02),
    ]

    private static let seatFurnitureBoxes = [
        "bed_single", "couch", "armchair", "waiting_bench", "street_bench",
        "boulder_overlook_mesh", "booth_north", "booth_south",
        "chair_", "desk_chair", "visitor_chair", "far_chair",
        "garden_chair", "bar_stool", "table_1_chair", "table_2_chair",
    ]

    private static let blockingFurnitureForStand = [
        "bed_single", "couch", "armchair", "kitchen_table", "coffee_table_mesh",
        "office_desk", "bar_table_", "booth_north", "booth_south", "fridge",
        "stove", "sink", "tv_cabinet", "bookcase", "reception_desk",
        "bar_front_apron", "kitchen_island", "boulder_overlook_mesh",
        "waiting_bench", "street_bench",
    ]

    private static let seatPropHints = ["chair", "stool", "bench", "couch", "sofa", "wheelchair", "armchair", "crate"]
    private static let carSeatSpots: Set<String> = ["driver_seat", "passenger_seat", "rear_left", "rear_right"]
    private static let ageHeight: [Int: Double] = [4: 1.0, 7: 1.2, 9: 1.3, 11: 1.42, 13: 1.55, 15: 1.65]

    private let sets: [String: SetInfo]
    private let propsMeta: [String: PropMeta]
    private let posesMeta: [String: PoseMeta]
    private let seatSpotKinds: [String: [String: String]]

    init(catalogRoot: URL) throws {
        struct RawSet: Decodable {
            struct Wall: Decodable { let id: String; let center: [Double]; let normal: [Double] }
            struct Opening: Decodable { let id: String; let kind: String; let position: [Double] }
            struct Side: Decodable { let position: [Double]; let yaw: Double }
            struct Spot: Decodable {
                let id: String; let kind: String?; let position: [Double]; let yaw: Double; let seatY: Double?
                let inside: Side?; let outside: Side?
            }
            let id: String; let interior: Bool; let file: String
            let walls: [Wall]?; let openings: [Opening]; let spots: [Spot]
        }
        struct RawProp: Decodable {
            let id: String; let size: [Double]; let holdable: String; let placeOn: String
            enum CodingKeys: String, CodingKey {
                case id, size, holdable
                case placeOn = "place_on"
            }
        }
        struct RawPose: Decodable {
            let id: String; let contact: [String: JSONValue]
        }

        let decoder = JSONDecoder()
        let rawSets = try decoder.decode([RawSet].self, from: Data(contentsOf: catalogRoot.appendingPathComponent("sets/manifest.json")))
        var setsMap: [String: SetInfo] = [:]
        var seatKinds: [String: [String: String]] = [:]

        for s in rawSets {
            let glbURL = catalogRoot.appendingPathComponent("sets").appendingPathComponent(s.file)
            let groups: Set<String> = s.interior ? ["furniture", "lamps"] : ["furniture", "lamps", "floor_and_exterior", "walls"]
            let rawBoxes = try TrainedLayoutPrompt.glbBoxes(from: glbURL, groups: groups).map { BoxItem(name: $0.name, lo: $0.min, hi: $0.max) }
            let floorBoxes: [BoxItem]
            if s.interior {
                floorBoxes = try TrainedLayoutPrompt.glbBoxes(from: glbURL, groups: ["floor_and_exterior"]).map { BoxItem(name: $0.name, lo: $0.min, hi: $0.max) }
            } else {
                floorBoxes = rawBoxes
            }
            let hideable = Set((s.walls ?? []).map(\.id))
            let wallParts = try Self.extractWallParts(from: glbURL, hideableIDs: hideable)
            var spotsMap: [String: SpotMeta] = [:]
            var kinds: [String: String] = [:]
            for sp in s.spots {
                spotsMap[sp.id] = SpotMeta(
                    id: sp.id, kind: sp.kind, position: sp.position, yaw: sp.yaw, seatY: sp.seatY,
                    inside: sp.inside.map { .init(position: $0.position, yaw: $0.yaw) },
                    outside: sp.outside.map { .init(position: $0.position, yaw: $0.yaw) }
                )
                if let k = sp.kind { kinds[sp.id] = k }
            }
            seatKinds[s.id] = kinds
            setsMap[s.id] = SetInfo(
                id: s.id,
                interior: s.interior,
                spots: spotsMap,
                openings: s.openings.map { .init(id: $0.id, kind: $0.kind, position: $0.position) },
                walls: (s.walls ?? []).map { .init(id: $0.id, center: $0.center, normal: $0.normal) },
                boxes: rawBoxes,
                floorBoxes: floorBoxes,
                wallParts: wallParts
            )
        }
        self.sets = setsMap
        self.seatSpotKinds = seatKinds

        let rawProps = try decoder.decode([RawProp].self, from: Data(contentsOf: catalogRoot.appendingPathComponent("props/manifest.json")))
        self.propsMeta = Dictionary(uniqueKeysWithValues: rawProps.map { ($0.id, PropMeta(id: $0.id, size: $0.size, holdable: $0.holdable, placeOn: $0.placeOn)) })

        let rawPoses = try decoder.decode([RawPose].self, from: Data(contentsOf: catalogRoot.appendingPathComponent("poses/manifest.json")))
        self.posesMeta = Dictionary(uniqueKeysWithValues: rawPoses.map { ($0.id, PoseMeta(id: $0.id, hipsContact: $0.contact["hips"]?.stringValue)) })
    }

    func postprocess(_ scene: [String: JSONValue], respectPins: Bool = false) -> [String: JSONValue] {
        var out = scene
        guard let sid = out["set"]?["id"]?.stringValue, let setInfo = sets[sid] else {
            return out
        }
        fixCast(&out, setInfo: setInfo, respectPins: respectPins)
        fixProps(&out, setInfo: setInfo, respectPins: respectPins)
        fixCamera(&out, setInfo: setInfo, respectPins: respectPins)
        return out
    }

    // MARK: - Wall Parts Extraction

    private static func extractWallParts(from glbURL: URL, hideableIDs: Set<String>) throws -> [WallPart] {
        struct GLTF: Decodable {
            struct Scene: Decodable { let nodes: [Int] }
            struct Node: Decodable {
                let name: String?; let mesh: Int?; let children: [Int]?
                let matrix: [Double]?; let translation: [Double]?; let rotation: [Double]?; let scale: [Double]?
                var matrix4x4: simd_double4x4 {
                    if let m = matrix, m.count == 16 {
                        return simd_double4x4(columns: (
                            SIMD4(m[0], m[1], m[2], m[3]),
                            SIMD4(m[4], m[5], m[6], m[7]),
                            SIMD4(m[8], m[9], m[10], m[11]),
                            SIMD4(m[12], m[13], m[14], m[15])
                        ))
                    }
                    let q = rotation ?? [0, 0, 0, 1]
                    let x = q[0], y = q[1], z = q[2], w = q[3]
                    let s = scale ?? [1, 1, 1]
                    let t = translation ?? [0, 0, 0]
                    return simd_double4x4(columns: (
                        SIMD4((1 - 2 * (y * y + z * z)) * s[0], (2 * (x * y + z * w)) * s[0], (2 * (x * z - y * w)) * s[0], 0),
                        SIMD4((2 * (x * y - z * w)) * s[1], (1 - 2 * (x * x + z * z)) * s[1], (2 * (y * z + x * w)) * s[1], 0),
                        SIMD4((2 * (x * z + y * w)) * s[2], (2 * (y * z - x * w)) * s[2], (1 - 2 * (x * x + y * y)) * s[2], 0),
                        SIMD4(t[0], t[1], t[2], 1)
                    ))
                }
            }
            struct Mesh: Decodable {
                struct Prim: Decodable { let attributes: [String: Int] }
                let primitives: [Prim]
            }
            struct Acc: Decodable { let min: [Double]?; let max: [Double]? }
            let scenes: [Scene]; let nodes: [Node]; let meshes: [Mesh]; let accessors: [Acc]
        }

        let data = try Data(contentsOf: glbURL)
        let length = Int(data[12..<16].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) })
        let g = try JSONDecoder().decode(GLTF.self, from: data[20..<(20 + length)])

        var parts: [WallPart] = []
        let buildingPrefixes = ["building_", "house_interior_back", "house_interior_side", "house_roof", "store_interior_back", "store_roof"]

        func walkLeaf(_ nodeIdx: Int, _ matAcc: simd_double4x4, _ topWall: String, _ topGroup: String) {
            let n = g.nodes[nodeIdx]
            let m = matAcc * n.matrix4x4
            let nname = n.name ?? ""
            if let meshIdx = n.mesh {
                var pts: [SIMD3<Double>] = []
                for p in g.meshes[meshIdx].primitives {
                    guard let posIdx = p.attributes["POSITION"] else { continue }
                    let acc = g.accessors[posIdx]
                    guard let lo = acc.min, let hi = acc.max, lo.count == 3, hi.count == 3 else { continue }
                    for x in [lo[0], hi[0]] {
                        for y in [lo[1], hi[1]] {
                            for z in [lo[2], hi[2]] {
                                let v = m * SIMD4<Double>(x, y, z, 1.0)
                                pts.append(SIMD3(v.x, v.y, v.z))
                            }
                        }
                    }
                }
                if !pts.isEmpty {
                    var loV = pts[0], hiV = pts[0]
                    for pt in pts.dropFirst() { loV = simd_min(loV, pt); hiV = simd_max(hiV, pt) }
                    let low = nname.lowercased()
                    let twLow = topWall.lowercased()
                    let kind: String
                    if topGroup == "floor_and_exterior" {
                        guard buildingPrefixes.contains(where: { twLow.hasPrefix($0) }) else { return }
                        kind = "building"
                    } else if topWall == "wall_ceiling" || topWall == "wall_roof" || low.contains("ceiling") || low.contains("headliner") {
                        kind = "ceiling"
                    } else if low.contains("glass") || low.contains("sash") || low.contains("muntin") || low.contains("wiper") {
                        kind = "glass"
                    } else if low == "door" || low.contains("_leaf") || low == "handle" {
                        kind = "door"
                    } else if low.contains("pillar") || low.contains("column") || low.contains("header") || low.contains("mirror") {
                        kind = "pillar"
                    } else {
                        kind = "wall_slab"
                    }
                    parts.append(WallPart(
                        wallID: topWall,
                        name: nname,
                        lo: [loV.x, loV.y, loV.z],
                        hi: [hiV.x, hiV.y, hiV.z],
                        kind: kind,
                        hideable: hideableIDs.contains(topWall)
                    ))
                }
            }
            for c in n.children ?? [] {
                walkLeaf(c, m, topWall, topGroup)
            }
        }

        for r in g.scenes.first?.nodes ?? [] {
            let rn = g.nodes[r]
            let gname = rn.name ?? ""
            guard gname == "walls" || gname == "floor_and_exterior" else { continue }
            let rm = rn.matrix4x4
            for c in rn.children ?? [] {
                let cname = g.nodes[c].name ?? "?"
                walkLeaf(c, rm, cname, gname)
            }
        }
        return parts
    }

    // MARK: - Math & Geometry Helpers

    private static func pyRound(_ x: Double, _ digits: Int) -> Double {
        guard x.isFinite, abs(x) < 1e15 else { return x }
        let formatted = String(format: "%.\(digits)f", x)
        let val = Double(formatted) ?? x
        return val == 0 ? 0.0 : val
    }

    private static func insideXZ(_ x: Double, _ z: Double, _ lo: [Double], _ hi: [Double], margin: Double = 0.0) -> Bool {
        (lo[0] - margin) <= x && x <= (hi[0] + margin) && (lo[2] - margin) <= z && z <= (hi[2] + margin)
    }

    private static func insideBox(_ pt: [Double], _ lo: [Double], _ hi: [Double], margin: Double = 0.0) -> Bool {
        (lo[0] - margin) <= pt[0] && pt[0] <= (hi[0] + margin) &&
        (lo[1] - margin) <= pt[1] && pt[1] <= (hi[1] + margin) &&
        (lo[2] - margin) <= pt[2] && pt[2] <= (hi[2] + margin)
    }

    private static func dist(_ a: [Double], _ b: [Double]) -> Double {
        let dx = a[0] - b[0], dy = a[1] - b[1], dz = a[2] - b[2]
        let m = max(abs(dx), max(abs(dy), abs(dz)))
        if m == 0 { return 0.0 }
        let expScale = -Int(ilogb(m))
        let x = scalbn(dx, expScale)
        let y = scalbn(dy, expScale)
        let z = scalbn(dz, expScale)
        let p1 = x * x, e1 = fma(x, x, -p1)
        let p2 = y * y, e2 = fma(y, y, -p2)
        let p3 = z * z, e3 = fma(z, z, -p3)
        let s12 = p1 + p2, v12 = s12 - p1, c12 = (p1 - (s12 - v12)) + (p2 - v12)
        let s = s12 + p3, v = s - s12, c123 = (s12 - (s - v)) + (p3 - v)
        let err = ((e1 + e2) + e3) + (c12 + c123)
        let r0 = sqrt(s)
        let r2h = r0 * r0, r2l = fma(r0, r0, -r2h)
        let corr = ((s - r2h) + (err - r2l)) / (2.0 * r0)
        return scalbn(r0 + corr, -expScale)
    }

    private static func hypot2(_ a: Double, _ b: Double) -> Double {
        dist([a, b, 0.0], [0.0, 0.0, 0.0])
    }

    private static func pySum(_ xs: [Double]) -> Double {
        var s = 0.0
        var c = 0.0
        for x in xs {
            let t = s + x
            if abs(s) >= abs(x) {
                c += (s - t) + x
            } else {
                c += (x - t) + s
            }
            s = t
        }
        return s + c
    }

    private static func rotateOffset(_ off: [Double], _ yawDeg: Double) -> [Double] {
        let ox = off[0], oy = off[1], oz = off[2]
        let r = yawDeg * (.pi / 180.0)
        let c = cos(r), s = sin(r)
        return [ox * c + oz * s, oy, -ox * s + oz * c]
    }

    private static func groundYAt(_ x: Double, _ z: Double, _ boxes: [BoxItem]) -> Double {
        for (prefix, gy) in groundSurfacePrefixes {
            for b in boxes where b.name.hasPrefix(prefix) && insideXZ(x, z, b.lo, b.hi, margin: 0.02) {
                return gy
            }
        }
        return 0.0
    }

    private static func jsonNumber(_ v: Double) -> JSONValue {
        .double(v == 0 ? 0.0 : v)
    }

    private static func jsonVec(_ arr: [Double]) -> JSONValue {
        .array(arr.map(jsonNumber))
    }

    private static func vec3(_ val: JSONValue?) -> [Double]? {
        guard let arr = val?.arrayValue, arr.count == 3 else { return nil }
        let nums = arr.compactMap(\.doubleValue)
        return nums.count == 3 ? nums : nil
    }

    // MARK: - Cast & Prop Repair

    private func fixCast(_ scene: inout [String: JSONValue], setInfo: SetInfo, respectPins: Bool) {
        let boxes = setInfo.boxes
        let floorBoxes = setInfo.floorBoxes
        let spots = setInfo.spots
        let sid = setInfo.id
        let bedCouch = boxes.filter { ["bed_single", "couch", "armchair"].contains($0.name) }
        let seatBoxes = boxes.filter { b in Self.seatFurnitureBoxes.contains(where: { b.name.contains($0) }) }
        let standBlockers = boxes.filter { b in Self.blockingFurnitureForStand.contains(where: { b.name.contains($0) }) }

        var propSeatBoxes: [(String, [Double], [Double], Double)] = []
        for item in scene["props"]?.arrayValue ?? [] {
            guard let p = item.objectValue,
                  let pid = p["id"]?.stringValue,
                  Self.seatPropHints.contains(where: { pid.contains($0) }),
                  let meta = propsMeta[pid],
                  let pos = Self.vec3(p["at"]?["position"]) else { continue }
            let sx = meta.size[0], sy = meta.size[1], sz = meta.size[2]
            let px = pos[0], py = pos[1], pz = pos[2]
            propSeatBoxes.append((pid, [px - sx / 2, py, pz - sz / 2], [px + sx / 2, py + sy, pz + sz / 2], py + min(0.45, sy * 0.55)))
        }

        var castList = (scene["cast"]?.arrayValue ?? []).compactMap { $0.objectValue }
        for idx in castList.indices {
            if respectPins && castList[idx]["pinned"] == .bool(true) {
                continue
            }
            guard case .object(var at) = castList[idx]["at"] else { continue }
            var pose = castList[idx]["pose"]?.stringValue ?? ""
            let hipsContact = posesMeta[pose]?.hipsContact
            let isLie = pose.contains("lie")
            var isSit = pose.contains("sit") || hipsContact == "seat"
            let isSitFloor = pose == "pose.sit_floor"

            if let sp = at["spot"]?.stringValue {
                let spMeta = spots[sp]
                if let spMeta, spMeta.kind == "seat", !isSit, !isLie {
                    let off = (at["offset"]?.arrayValue ?? []).compactMap(\.doubleValue)
                    let offXZ = off.count >= 3 ? Self.hypot2(off[0], off[2]) : 0.0
                    let inCarSeat = sid == "set.car_interior" && Self.carSeatSpots.contains(sp)
                    let onStoolOrBoulder = ["stool_1", "stool_2", "stool_3", "stool_4", "boulder_overlook", "boulder_overlook_side"].contains(sp) && offXZ < 0.2
                    if inCarSeat || onStoolOrBoulder {
                        let heldVals = (castList[idx]["hold"]?.objectValue ?? [:]).values.compactMap(\.stringValue)
                        let needs2H = heldVals.contains { propsMeta[$0]?.holdable == "two_hands" }
                        pose = needs2H ? "pose.sit_read" : "pose.sit_chair"
                        castList[idx]["pose"] = .string(pose)
                        isSit = true
                    }
                }

                let sy = at["support_y"]?.doubleValue
                if sp == "bed_1" && (isLie || isSit) {
                    if sy == nil || sy! < 0.46 || sy! > 0.52 {
                        at["support_y"] = .double(0.48)
                    }
                    if var off = at["offset"]?.arrayValue?.compactMap(\.doubleValue), off.count >= 2, abs(off[1]) > 0.02 {
                        off[1] = 0.0
                        at["offset"] = Self.jsonVec(off)
                    }
                } else if sp == "couch_1" && (isLie || isSit) {
                    if sy == nil || sy! < 0.46 || sy! > 0.52 {
                        at["support_y"] = .double(0.48)
                    }
                    if isSit {
                        var off = (at["offset"]?.arrayValue ?? []).compactMap(\.doubleValue)
                        while off.count < 3 { off.append(0.0) }
                        if off.count > 3 { off = Array(off.prefix(3)) }
                        if off[2] > -0.24 { off[2] = -0.24 }
                        if abs(off[1]) > 0.02 { off[1] = 0.0 }
                        at["offset"] = Self.jsonVec(off)
                    }
                } else if sp == "armchair_1" && (isLie || isSit) {
                    if sy == nil || sy! < 0.44 || sy! > 0.50 {
                        at["support_y"] = .double(0.46)
                    }
                    if isSit {
                        var off = (at["offset"]?.arrayValue ?? []).compactMap(\.doubleValue)
                        while off.count < 3 { off.append(0.0) }
                        if off.count > 3 { off = Array(off.prefix(3)) }
                        if off[2] > -0.20 { off[2] = -0.20 }
                        if abs(off[1]) > 0.02 { off[1] = 0.0 }
                        at["offset"] = Self.jsonVec(off)
                    }
                } else if ["stool_1", "stool_2", "stool_3", "stool_4"].contains(sp) && isSit {
                    if sy == nil || sy! < 0.64 || sy! > 0.72 {
                        at["support_y"] = .double(0.66)
                    }
                } else if ["porch_steps_bottom_left", "porch_steps_bottom_right"].contains(sp) && isSit {
                    at["spot"] = .string("porch_steps")
                    let offX = sp.hasSuffix("left") ? -0.32 : 0.32
                    at["offset"] = .array([.double(offX), .double(0.0), .double(0.0)])
                }
            } else if var pos = Self.vec3(at["position"]) {
                var x = pos[0], y = pos[1], z = pos[2]
                var onBedCouch = false
                for b in bedCouch {
                    if Self.insideXZ(x, z, b.lo, b.hi, margin: 0.05) {
                        onBedCouch = true
                        if isLie || (isSit && !isSitFloor) {
                            let req = (b.name == "bed_single" || isLie) ? 0.48 : (Self.surfaceY[b.name] ?? 0.48)
                            if y < req - 0.02 || y > req + 0.04 {
                                pos[1] = req
                                at["position"] = Self.jsonVec(pos)
                            }
                        } else if y < 0.2 && Self.insideXZ(x, z, b.lo, b.hi, margin: -0.05) {
                            let cands: [(Double, [Double], Int)] = [
                                (abs(x - (b.lo[0] - 0.2)), [Self.pyRound(b.lo[0] - 0.2, 3), y, z], 0),
                                (abs(x - (b.hi[0] + 0.2)), [Self.pyRound(b.hi[0] + 0.2, 3), y, z], 1),
                                (abs(z - (b.lo[2] - 0.2)), [x, y, Self.pyRound(b.lo[2] - 0.2, 3)], 2),
                                (abs(z - (b.hi[2] + 0.2)), [x, y, Self.pyRound(b.hi[2] + 0.2, 3)], 3),
                            ]
                            let chosen = cands.min { a, b in a.0 == b.0 ? a.2 < b.2 : a.0 < b.0 }!
                            pos = chosen.1
                            at["position"] = Self.jsonVec(pos)
                            x = pos[0]; y = pos[1]; z = pos[2]
                            onBedCouch = false
                        }
                        break
                    }
                }

                if !onBedCouch {
                    if isSit && !isSitFloor && pose != "pose.sit_bed_edge" {
                        let seatHit = seatBoxes.first { Self.insideXZ(x, z, $0.lo, $0.hi, margin: 0.25) }
                        let propHit = propSeatBoxes.first { Self.insideXZ(x, z, $0.1, $0.2, margin: 0.35) }
                        if let propHit {
                            pos[1] = Self.pyRound(propHit.3, 3)
                            at["position"] = Self.jsonVec(pos)
                        } else if seatHit == nil {
                            castList[idx]["pose"] = .string("pose.sit_floor")
                            pos[1] = Self.groundYAt(x, z, floorBoxes)
                            at["position"] = Self.jsonVec(pos)
                        }
                    } else if !isSit || isSitFloor || isLie {
                        for b in standBlockers {
                            if y < b.hi[1] - 0.15 && Self.insideXZ(x, z, b.lo, b.hi, margin: -0.04) {
                                let cands: [(Double, [Double], Int)] = [
                                    (abs(x - (b.lo[0] - 0.22)), [Self.pyRound(b.lo[0] - 0.22, 3), y, z], 0),
                                    (abs(x - (b.hi[0] + 0.22)), [Self.pyRound(b.hi[0] + 0.22, 3), y, z], 1),
                                    (abs(z - (b.lo[2] - 0.22)), [x, y, Self.pyRound(b.lo[2] - 0.22, 3)], 2),
                                    (abs(z - (b.hi[2] + 0.22)), [x, y, Self.pyRound(b.hi[2] + 0.22, 3)], 3),
                                ]
                                let chosen = cands.min { a, b in a.0 == b.0 ? a.2 < b.2 : a.0 < b.0 }!
                                pos = chosen.1
                                at["position"] = Self.jsonVec(pos)
                                x = pos[0]; y = pos[1]; z = pos[2]
                            }
                        }
                        let gy = Self.groundYAt(x, z, floorBoxes)
                        if abs(y - gy) > 0.03 {
                            pos[1] = gy
                            at["position"] = Self.jsonVec(pos)
                        }
                    }
                }
            }
            castList[idx]["at"] = .object(at)
        }
        scene["cast"] = .array(castList.map(JSONValue.object))
    }

    private func fixProps(_ scene: inout [String: JSONValue], setInfo: SetInfo, respectPins: Bool) {
        let boxes = setInfo.boxes
        let floorBoxes = setInfo.floorBoxes
        var surfaces: [(String, [Double], [Double], Double)] = boxes
            .filter { b in Self.tableKeywords.contains(where: { b.name.contains($0) }) }
            .map { ($0.name, $0.lo, $0.hi, Self.surfaceY[$0.name] ?? $0.hi[1]) }

        var propList = (scene["props"]?.arrayValue ?? []).compactMap { $0.objectValue }
        for p in propList {
            guard let pid = p["id"]?.stringValue,
                  let meta = propsMeta[pid],
                  let pos = Self.vec3(p["at"]?["position"]),
                  ["table", "desk", "crate", "counter", "bench", "barrel", "chest"].contains(where: { pid.contains($0) }) else { continue }
            let sx = meta.size[0], sy = meta.size[1], sz = meta.size[2]
            let x = pos[0], y = pos[1], z = pos[2]
            surfaces.append((pid, [x - sx / 2, y, z - sz / 2], [x + sx / 2, y + sy, z + sz / 2], y + sy))
        }

        for idx in propList.indices {
            if respectPins && propList[idx]["pinned"] == .bool(true) {
                continue
            }
            let pid = propList[idx]["id"]?.stringValue ?? ""
            let placeOn = propsMeta[pid]?.placeOn ?? "table"
            if placeOn == "wall" { continue }
            guard case .object(var at) = propList[idx]["at"],
                  var pos = Self.vec3(at["position"]) else { continue }
            let x = pos[0], y = pos[1], z = pos[2]
            let hits = surfaces.filter { $0.0 != pid && Self.insideXZ(x, z, $0.1, $0.2, margin: 0.04) }
            if !hits.isEmpty {
                let best = hits.min { abs(y - $0.3) < abs(y - $1.3) }!
                let topY = best.3
                if placeOn == "floor" && y < 0.05 && topY > 0.3 { continue }
                if abs(y - topY) > 0.03 {
                    pos[1] = Self.pyRound(topY, 3)
                    at["position"] = Self.jsonVec(pos)
                    propList[idx]["at"] = .object(at)
                }
            } else if placeOn == "floor" {
                let gy = Self.groundYAt(x, z, floorBoxes)
                if abs(y - gy) > 0.04 {
                    pos[1] = gy
                    at["position"] = Self.jsonVec(pos)
                    propList[idx]["at"] = .object(at)
                }
            }
        }
        scene["props"] = .array(propList.map(JSONValue.object))
    }

    // MARK: - Cast Geometry & Camera Evaluation

    private struct ResolvedCast {
        let id: String
        let pos: [Double]
        let headPt: [Double]
        let headTop: [Double]
        let torsoPt: [Double]
        let bodyLo: [Double]
        let bodyHi: [Double]
        var yaw: Double
        let facing: [String: JSONValue]?
        let hold: [String: String]
        let spotID: String?
        var heldBoxes: [(String, [Double], [Double])]
    }

    private func resolveCastGeometry(_ scene: [String: JSONValue], setInfo: SetInfo) -> [ResolvedCast] {
        let spots = setInfo.spots
        let cast = (scene["cast"]?.arrayValue ?? []).compactMap { $0.objectValue }
        let camPos = Self.vec3(scene["camera"]?["from"]?["position"]) ?? [0.0, 1.5, 2.0]

        var resolved: [ResolvedCast] = []
        var posByID: [String: [Double]] = [:]

        for c in cast {
            let at = c["at"]?.objectValue ?? [:]
            let pose = c["pose"]?.stringValue ?? ""
            let age = c["look"]?["age"]?.intValue ?? 35
            let h = Self.ageHeight[age] ?? (age >= 18 ? 1.70 : 1.55)
            let isLie = pose.contains("lie")
            let isSit = pose.contains("sit") || posesMeta[pose]?.hipsContact == "seat"
            let isSitFloor = pose == "pose.sit_floor"
            let isCrouch = pose.contains("crouch") || pose.contains("kneel")

            var x = 0.0, y = 0.0, z = 0.0, yaw = 0.0
            var seatY: Double? = nil

            if let spotName = at["spot"]?.stringValue, let sp = spots[spotName] {
                let bx: Double, by: Double, bz: Double
                if let side = at["side"]?.stringValue,
                   (side == "inside" || side == "outside"),
                   let sideData = (side == "inside" ? sp.inside : sp.outside) {
                    bx = sideData.position[0]; by = sideData.position[1]; bz = sideData.position[2]
                    yaw = sideData.yaw
                } else {
                    bx = sp.position[0]; by = sp.position[1]; bz = sp.position[2]
                    yaw = sp.yaw
                }
                var off = (at["offset"]?.arrayValue ?? []).compactMap(\.doubleValue)
                while off.count < 3 { off.append(0.0) }
                if off.count > 3 { off = Array(off.prefix(3)) }
                let d = Self.rotateOffset(off, yaw)
                x = bx + d[0]; y = by + d[1]; z = bz + d[2]
                seatY = at["support_y"]?.doubleValue ?? sp.seatY
            } else if let pos = Self.vec3(at["position"]) {
                x = pos[0]; y = pos[1]; z = pos[2]
                if isSit && !isSitFloor { seatY = y }
            }

            let torsoY: Double, headY: Double, topY: Double, baseY: Double
            if isLie {
                let by = at["support_y"]?.doubleValue ?? y
                baseY = by
                torsoY = by + 0.14
                headY = by + 0.22
                topY = by + 0.35
            } else if isSit && !isSitFloor {
                let syVal = seatY ?? (y + 0.44)
                torsoY = syVal + 0.28 * (h / 1.70)
                headY = syVal + 0.65 * (h / 1.70)
                topY = headY + 0.14
                baseY = min(y, syVal)
            } else if isSitFloor {
                torsoY = y + 0.28 * (h / 1.70)
                headY = y + 0.62 * (h / 1.70)
                topY = headY + 0.14
                baseY = y
            } else if isCrouch {
                torsoY = y + 0.42 * h
                headY = y + 0.65 * h
                topY = headY + 0.14
                baseY = y
            } else {
                torsoY = y + 0.62 * h
                headY = y + 0.88 * h
                topY = y + h
                baseY = y
            }

            let cid = c["id"]?.stringValue ?? ""
            if !cid.isEmpty { posByID[cid] = [x, y, z] }
            var holdDict: [String: String] = [:]
            if case .object(let hObj) = c["hold"] {
                for (k, v) in hObj {
                    if let s = v.stringValue { holdDict[k] = s }
                }
            }
            resolved.append(ResolvedCast(
                id: cid,
                pos: [x, y, z],
                headPt: [x, headY, z],
                headTop: [x, topY, z],
                torsoPt: [x, torsoY, z],
                bodyLo: [x - 0.22, baseY, z - 0.22],
                bodyHi: [x + 0.22, topY, z + 0.22],
                yaw: yaw,
                facing: c["facing"]?.objectValue,
                hold: holdDict,
                spotID: at["spot"]?.stringValue,
                heldBoxes: []
            ))
        }

        for idx in resolved.indices {
            if let f = resolved[idx].facing {
                if let fy = f["yaw"]?.doubleValue {
                    resolved[idx].yaw = fy
                } else if let tw = f["toward"]?.stringValue {
                    var target: [Double]? = nil
                    if tw == "camera" {
                        target = camPos
                    } else if tw.hasPrefix("spot:"), let sp = spots[String(tw.dropFirst("spot:".count))] {
                        target = sp.position
                    } else if let p = posByID[tw] {
                        target = p
                    }
                    if let target {
                        let dx = target[0] - resolved[idx].pos[0]
                        let dz = target[2] - resolved[idx].pos[2]
                        if abs(dx) > 1e-4 || abs(dz) > 1e-4 {
                            resolved[idx].yaw = atan2(-dx, -dz) * (180.0 / .pi)
                        }
                    }
                }
            }
            let yr = resolved[idx].yaw * (.pi / 180.0)
            let fwd = [-sin(yr), 0.0, -cos(yr)]
            var heldBoxes: [(String, [Double], [Double])] = []
            for pid in resolved[idx].hold.values {
                guard let pm = propsMeta[pid] else { continue }
                let sx = pm.size[0], sy = pm.size[1], sz = pm.size[2]
                if max(sx, max(sy, sz)) < 0.22 { continue }
                let cx = resolved[idx].pos[0] + fwd[0] * 0.34
                let cy = resolved[idx].torsoPt[1] + 0.12
                let cz = resolved[idx].pos[2] + fwd[2] * 0.34
                heldBoxes.append((pid, [cx - sx / 2, cy - sy / 2, cz - sz / 2], [cx + sx / 2, cy + sy / 2, cz + sz / 2]))
            }
            resolved[idx].heldBoxes = heldBoxes
        }
        return resolved
    }

    private static func rayHitsAABB(_ p0: [Double], _ p1: [Double], _ lo: [Double], _ hi: [Double], tMin: Double = 0.02, tMax: Double = 0.98) -> Bool {
        let d = [p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2]]
        var tmin = tMin
        var tmax = tMax
        for i in 0..<3 {
            if abs(d[i]) < 1e-8 {
                if p0[i] < lo[i] || p0[i] > hi[i] { return false }
            } else {
                let inv = 1.0 / d[i]
                var t1 = (lo[i] - p0[i]) * inv
                var t2 = (hi[i] - p0[i]) * inv
                if t1 > t2 { swap(&t1, &t2) }
                tmin = max(tmin, t1)
                tmax = min(tmax, t2)
                if tmin > tmax { return false }
            }
        }
        return tmin <= tmax
    }

    private static func projectPt(_ pt: [Double], _ camPos: [Double], _ lookAt: [Double], _ lensMM: Double) -> (Double, Double, Double) {
        var fx = lookAt[0] - camPos[0], fy = lookAt[1] - camPos[1], fz = lookAt[2] - camPos[2]
        let flen = sqrt(fx * fx + fy * fy + fz * fz)
        if flen < 1e-5 { return (0.0, 99.0, 99.0) }
        fx /= flen; fy /= flen; fz /= flen
        var rx = -fz
        let ry = 0.0
        var rz = fx
        let rlen = hypot2(rx, rz)
        if rlen < 1e-5 {
            rx = 1.0; rz = 0.0
        } else {
            rx /= rlen; rz /= rlen
        }
        let ux = ry * fz - rz * fy
        let uy = rz * fx - rx * fz
        let uz = rx * fy - ry * fx

        let vx = pt[0] - camPos[0], vy = pt[1] - camPos[1], vz = pt[2] - camPos[2]
        let depth = vx * fx + vy * fy + vz * fz
        if depth <= 0.05 { return (depth, 99.0, 99.0) }
        let tanV = 12.0 / max(10.0, lensMM)
        let tanH = tanV * (16.0 / 9.0)
        let nx = (vx * rx + vy * ry + vz * rz) / (depth * tanH)
        let ny = (vx * ux + vy * uy + vz * uz) / (depth * tanV)
        return (depth, nx, ny)
    }

    private func activeObstacles(camPos: [Double], lookAt: [Double], setInfo: SetInfo, scene: [String: JSONValue]) -> ([(String, [Double], [Double], Double)], [(String, [Double], [Double], String)]) {
        let sid = setInfo.id
        var hiddenWalls = Set<String>()
        for w in setInfo.walls {
            let dot = (camPos[0] - w.center[0]) * w.normal[0] + (camPos[1] - w.center[1]) * w.normal[1] + (camPos[2] - w.center[2]) * w.normal[2]
            if dot < -0.05 { hiddenWalls.insert(w.id) }
        }
        let carOutsideWindow = sid == "set.car_interior" && (
            (camPos[2] < -0.7 && lookAt[2] > -0.5) ||
            (camPos[0] < -0.8 && lookAt[0] > -0.7) ||
            (camPos[0] > 0.8 && lookAt[0] < 0.7)
        )

        var insideBoxes: [(String, [Double], [Double], Double)] = []
        var rayBoxes: [(String, [Double], [Double], String)] = []

        for b in setInfo.boxes {
            if Self.nonSolidPrefixes.contains(where: { b.name.hasPrefix($0) }) { continue }
            let isSeatB = Self.seatFurnitureBoxes.contains(where: { b.name.contains($0) })
            insideBoxes.append((b.name, b.lo, b.hi, isSeatB ? 0.04 : 0.12))
            if sid == "set.car_interior" && (b.name == "driver_bucket" || b.name == "passenger_bucket") {
                rayBoxes.append((b.name + "_backrest", [b.lo[0], max(b.lo[1], 0.35), max(b.lo[2], 0.08)], b.hi, "furniture"))
            } else if sid == "set.car_interior" && b.name == "rear_bench" {
                rayBoxes.append((b.name + "_backrest", [b.lo[0], max(b.lo[1], 0.35), max(b.lo[2], 0.95)], b.hi, "furniture"))
            } else if sid == "set.car_interior" && ["steering_wheel", "gauge_hood", "gauge_panel"].contains(b.name) {
                continue
            } else {
                rayBoxes.append((b.name, b.lo, b.hi, "furniture"))
            }
        }

        for wp in setInfo.wallParts {
            if hiddenWalls.contains(wp.wallID) { continue }
            if sid == "set.car_interior" {
                if wp.kind == "glass" { continue }
                if carOutsideWindow && ["wall_front", "wall_left", "wall_right"].contains(wp.wallID) { continue }
            }
            if wp.kind == "ceiling" {
                insideBoxes.append((wp.name, wp.lo, wp.hi, 0.08))
                rayBoxes.append((wp.name, wp.lo, wp.hi, "ceiling"))
                continue
            }
            if wp.kind == "glass" { continue }
            insideBoxes.append((wp.name, wp.lo, wp.hi, 0.08))
            let nearWindow = setInfo.openings.contains { op in
                op.kind == "window" &&
                abs((wp.lo[0] + wp.hi[0]) / 2 - op.position[0]) < 1.0 &&
                abs((wp.lo[2] + wp.hi[2]) / 2 - op.position[2]) < 1.0
            }
            if !(nearWindow && wp.kind == "wall_slab" && wp.name.lowercased().contains("window")) {
                rayBoxes.append((wp.name, wp.lo, wp.hi, wp.kind))
            }
        }

        for item in scene["props"]?.arrayValue ?? [] {
            guard let p = item.objectValue,
                  let pid = p["id"]?.stringValue,
                  let meta = propsMeta[pid],
                  let pos = Self.vec3(p["at"]?["position"]) else { continue }
            let sx = meta.size[0], sy = meta.size[1], sz = meta.size[2]
            let lo = [pos[0] - sx / 2, pos[1], pos[2] - sz / 2]
            let hi = [pos[0] + sx / 2, pos[1] + sy, pos[2] + sz / 2]
            insideBoxes.append((pid, lo, hi, 0.10))
            if max(sx, max(sy, sz)) >= 0.65 {
                rayBoxes.append((pid, lo, hi, "prop"))
            }
        }
        return (insideBoxes, rayBoxes)
    }

    private struct CamEval {
        let insideHits: Int
        let blockedCast: Double
        let oobCast: Double
        let minDepthViol: Double
        let otsViol: Int

        var isClean: Bool {
            insideHits == 0 && blockedCast == 0.0 && oobCast == 0.0 && minDepthViol == 0.0 && otsViol == 0
        }

        var badTuple: (Int, Double, Double) {
            (insideHits, ScenePostprocessor.pyRound(blockedCast + oobCast + Double(otsViol), 3), ScenePostprocessor.pyRound(minDepthViol, 3))
        }
    }

    private func evalCamera(
        camPos: [Double], lookAt: [Double], lensMM: Double, shotType: String,
        setInfo: SetInfo, scene: [String: JSONValue], castGeo: [ResolvedCast]
    ) -> CamEval {
        let (insideBoxes, rayBoxes) = activeObstacles(camPos: camPos, lookAt: lookAt, setInfo: setInfo, scene: scene)
        let sid = setInfo.id
        let isPOV = shotType.lowercased().contains("pov")
        let isOTS = shotType.lowercased().contains("over the shoulder")

        var insideHits = 0
        for (bname, lo, hi, margin) in insideBoxes {
            if isPOV && Self.seatFurnitureBoxes.contains(where: { bname.contains($0) }) && camPos[1] > hi[1] - 0.02 {
                continue
            }
            if Self.insideBox(camPos, lo, hi, margin: margin) { insideHits += 1 }
        }
        for cg in castGeo {
            if isPOV && Self.dist(camPos, cg.headPt) < 0.45 { continue }
            if Self.insideBox(camPos, cg.bodyLo, cg.bodyHi, margin: 0.05) { insideHits += 1 }
        }

        var otsIdx: Int? = nil
        if isOTS && castGeo.count >= 2 {
            var bestI = 0
            var bestD = Double.infinity
            for i in castGeo.indices {
                let d = Self.dist(camPos, castGeo[i].headPt)
                if d < bestD { bestD = d; bestI = i }
            }
            otsIdx = bestI
        }

        if Self.dist(camPos, lookAt) < 0.25 {
            return CamEval(insideHits: insideHits + 1, blockedCast: Double(castGeo.count), oobCast: Double(castGeo.count), minDepthViol: 1.0, otsViol: 0)
        }

        var blockedCast = 0.0
        var oobCast = 0.0
        var minDepthViol = 0.0
        var otsViol = 0

        for idx in castGeo.indices {
            let cg = castGeo[idx]
            if isPOV && Self.dist(camPos, cg.headPt) < 0.45 { continue }
            let (dH, nxh, nyh) = Self.projectPt(cg.headPt, camPos, lookAt, lensMM)
            let (_, _, nyt) = Self.projectPt(cg.headTop, camPos, lookAt, lensMM)
            let (_, nxtr, nytr) = Self.projectPt(cg.torsoPt, camPos, lookAt, lensMM)

            if dH <= 0.20 {
                oobCast += 1.0
                continue
            }
            if isOTS && idx == otsIdx {
                if abs(nxh) > 1.05 || abs(nyh) > 1.05 { oobCast += 0.5 }
            } else {
                if abs(nxh) > 0.92 || abs(nyh) > 0.92 || abs(nyt) > 0.98 {
                    oobCast += 1.0
                } else if abs(nxtr) > 1.05 || abs(nytr) > 1.05 {
                    oobCast += 0.5
                }
            }
            if !isPOV && dH < 0.48 && !(isOTS && idx == otsIdx) {
                minDepthViol += (0.48 - dH)
            }
            if isOTS && idx == otsIdx { continue }

            var headBlocked = false
            var torsoBlocked = false
            for (bname, lo, hi, _) in rayBoxes {
                let isSeatB = Self.seatFurnitureBoxes.contains(where: { bname.contains($0) }) &&
                    !bname.hasPrefix("driver_bucket") && !bname.hasPrefix("passenger_bucket")
                if Self.rayHitsAABB(camPos, cg.headPt, lo, hi) { headBlocked = true }
                if !isSeatB && Self.rayHitsAABB(camPos, cg.torsoPt, lo, hi) { torsoBlocked = true }
            }
            for (_, hlo, hhi) in cg.heldBoxes {
                if Self.rayHitsAABB(camPos, cg.headPt, hlo, hhi) { headBlocked = true }
            }
            for jdx in castGeo.indices where jdx != idx {
                if Self.rayHitsAABB(camPos, cg.headPt, castGeo[jdx].bodyLo, castGeo[jdx].bodyHi) {
                    headBlocked = true
                }
            }
            if headBlocked { blockedCast += 1.0 }
            else if torsoBlocked { blockedCast += 0.5 }
        }

        if isOTS, castGeo.count >= 2, let otsIdx {
            let otherPts = castGeo.indices.filter { $0 != otsIdx }.map { castGeo[$0].headPt }
            let oc = (0..<3).map { k in otherPts.reduce(0.0) { $0 + $1[k] } / Double(otherPts.count) }
            if Self.dist(camPos, oc) < Self.dist(castGeo[otsIdx].headPt, oc) { otsViol = 1 }
        }

        if sid == "set.back_yard" || sid == "set.street" {
            for (_, lo, hi, bkind) in rayBoxes where bkind == "building" {
                if Self.rayHitsAABB(camPos, lookAt, lo, hi) { blockedCast += 1.0 }
            }
        }
        return CamEval(insideHits: insideHits, blockedCast: blockedCast, oobCast: oobCast, minDepthViol: minDepthViol, otsViol: otsViol)
    }

    private func fixCamera(_ scene: inout [String: JSONValue], setInfo: SetInfo, respectPins: Bool) {
        guard case .object(var cam) = scene["camera"] else { return }
        if respectPins && cam["pinned"] == .bool(true) { return }
        guard case .object(var frm) = cam["from"],
              let origPos = Self.vec3(frm["position"]),
              let origLook = Self.vec3(cam["look_at"]) else { return }

        let lensMM = cam["lens_mm"]?.doubleValue ?? 35.0
        let shotType = cam["shot"]?.stringValue ?? "medium"
        let castGeo = resolveCastGeometry(scene, setInfo: setInfo)
        guard !castGeo.isEmpty else { return }

        let origEv = evalCamera(camPos: origPos, lookAt: origLook, lensMM: lensMM, shotType: shotType, setInfo: setInfo, scene: scene, castGeo: castGeo)
        if origEv.isClean { return }

        let nCast = Double(castGeo.count)
        let cx = Self.pySum(castGeo.map { $0.headPt[0] }) / nCast
        let cy = Self.pySum(castGeo.map { ($0.headPt[1] + $0.torsoPt[1]) * 0.5 }) / nCast
        let cz = Self.pySum(castGeo.map { $0.headPt[2] }) / nCast
        let centroid = [cx, cy, cz]

        var vx = origPos[0] - origLook[0], vy = origPos[1] - origLook[1], vz = origPos[2] - origLook[2]
        var vlen = sqrt(vx * vx + vy * vy + vz * vz)
        if vlen < 0.25 {
            vx = 0.2; vy = 0.4; vz = 1.5
            vlen = sqrt(vx * vx + vy * vy + vz * vz)
        }
        let ux = vx / vlen, uy = vy / vlen, uz = vz / vlen

        var lookCands = [origLook]
        if origEv.oobCast > 0 || Self.dist(origPos, origLook) < 0.25 {
            lookCands.append([origLook[0], Self.pyRound(origLook[1] + 0.25, 3), origLook[2]])
            lookCands.append([Self.pyRound(centroid[0], 3), Self.pyRound(centroid[1], 3), Self.pyRound(centroid[2], 3)])
            lookCands.append([
                Self.pyRound(0.5 * origLook[0] + 0.5 * centroid[0], 3),
                Self.pyRound(0.5 * origLook[1] + 0.5 * centroid[1], 3),
                Self.pyRound(0.5 * origLook[2] + 0.5 * centroid[2], 3),
            ])
        }

        var cands: [([Double], [Double], Double)] = []
        for d in [0.25, -0.25, 0.45, -0.45, 0.75, -0.75, 1.15, -1.15, 1.75, 2.5] {
            cands.append(([origPos[0] + ux * d, max(0.25, origPos[1] + uy * d), origPos[2] + uz * d], origLook, 0.0))
        }
        for dy in [0.20, -0.20, 0.40, -0.35, 0.65] {
            cands.append(([origPos[0], max(0.25, origPos[1] + dy), origPos[2]], origLook, 0.05))
        }
        let horizR = Self.hypot2(origPos[0] - origLook[0], origPos[2] - origLook[2])
        let baseAng = atan2(origPos[2] - origLook[2], origPos[0] - origLook[0])
        for deg in [7.0, -7.0, 14.0, -14.0, 24.0, -24.0, 38.0, -38.0, 55.0, -55.0] {
            let ang = baseAng + deg * (.pi / 180.0)
            for dr in [0.0, 0.45, -0.35, 0.95, 1.40] {
                let r = max(0.6, horizR + dr)
                for dy in [0.0, 0.25] {
                    let px = origLook[0] + r * cos(ang)
                    let pz = origLook[2] + r * sin(ang)
                    let py = max(0.25, origPos[1] + dy)
                    cands.append(([px, py, pz], origLook, 0.15))
                }
            }
        }
        if origEv.oobCast > 0 || Self.dist(origPos, origLook) < 0.25 {
            for lk in lookCands.dropFirst() {
                cands.append((origPos, lk, 0.20))
                var dv = (0..<3).map { origPos[$0] - lk[$0] }
                var dl = sqrt(dv.reduce(0.0) { $0 + $1 * $1 })
                if dl < 0.4 {
                    dv = [0.2, 0.35, 1.5]
                    dl = sqrt(dv.reduce(0.0) { $0 + $1 * $1 })
                }
                let du = dv.map { $0 / dl }
                for d in [0.5, 1.0, 1.6, 2.2, -0.5, -1.0] {
                    cands.append(([origPos[0] + du[0] * d, max(0.25, origPos[1] + du[1] * d), origPos[2] + du[2] * d], lk, 0.25))
                }
                if shotType.lowercased().contains("over the shoulder") && castGeo.count >= 2 {
                    let fg = castGeo[0].headPt
                    let bg = castGeo[1].headPt
                    let dirFB = (0..<3).map { fg[$0] - bg[$0] }
                    let fl = Self.hypot2(dirFB[0], dirFB[2])
                    if fl > 0.2 {
                        let nxf = dirFB[0] / fl, nzf = dirFB[2] / fl
                        for side in [0.35, -0.35] {
                            let p = [fg[0] + nxf * 0.75 - nzf * side, max(0.4, fg[1] + 0.1), fg[2] + nzf * 0.75 + nxf * side]
                            cands.append((p, bg, 0.30))
                        }
                    }
                }
            }
        }
        if respectPins && (scene["cast"]?.arrayValue ?? []).contains(where: { $0["pinned"] == .bool(true) }) {
            let pinnedGeo = zip(scene["cast"]?.arrayValue ?? [], castGeo).compactMap { member, geo in
                member["pinned"] == .bool(true) ? geo : nil
            }
            if !pinnedGeo.isEmpty {
                let pcx = Self.pyRound(pinnedGeo.map { $0.headPt[0] }.reduce(0, +) / Double(pinnedGeo.count), 3)
                let pcy = Self.pyRound(pinnedGeo.map { ($0.headPt[1] + $0.torsoPt[1]) * 0.5 }.reduce(0, +) / Double(pinnedGeo.count), 3)
                let pcz = Self.pyRound(pinnedGeo.map { $0.headPt[2] }.reduce(0, +) / Double(pinnedGeo.count), 3)
                let pLook = [pcx, pcy, pcz]
                for deg in stride(from: 0.0, to: 360.0, by: 30.0) {
                    let ang = deg * (.pi / 180.0)
                    for dist in [1.6, 2.3, 3.1] {
                        for py in [1.25, 1.6] {
                            let pos = [pcx + dist * cos(ang), py, pcz + dist * sin(ang)]
                            cands.append((pos, pLook, 0.5))
                        }
                    }
                }
            }
        }
        if setInfo.id == "set.car_interior" {
            for yC in [1.08, 1.16] {
                for zC in [-0.35, -0.50, -0.15] {
                    cands.append(([0.0, yC, zC], origLook, 0.10))
                }
            }
        }

        func lessKey(_ lhs: (Int, Double, Double, Double), _ rhs: (Int, Double, Double, Double)) -> Bool {
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            if lhs.2 != rhs.2 { return lhs.2 < rhs.2 }
            return lhs.3 < rhs.3
        }

        var bestItem = cands[0]
        var bestEv = evalCamera(camPos: bestItem.0, lookAt: bestItem.1, lensMM: lensMM, shotType: shotType, setInfo: setInfo, scene: scene, castGeo: castGeo)
        var bestKey = (bestEv.badTuple.0, bestEv.badTuple.1, bestEv.badTuple.2,
                       Self.dist(bestItem.0, origPos) + 0.6 * Self.dist(bestItem.1, origLook) + bestItem.2)

        for item in cands.dropFirst() {
            let ev = evalCamera(camPos: item.0, lookAt: item.1, lensMM: lensMM, shotType: shotType, setInfo: setInfo, scene: scene, castGeo: castGeo)
            let disp = Self.dist(item.0, origPos) + 0.6 * Self.dist(item.1, origLook) + item.2
            let key = (ev.badTuple.0, ev.badTuple.1, ev.badTuple.2, disp)
            if lessKey(key, bestKey) {
                bestKey = key
                bestItem = item
                bestEv = ev
            }
        }

        let ob = origEv.badTuple
        let bb = bestEv.badTuple
        let improved = bb.0 < ob.0 || (bb.0 == ob.0 && (bb.1 < ob.1 || (bb.1 == ob.1 && bb.2 < ob.2)))
        if improved {
            frm["position"] = Self.jsonVec(bestItem.0.map { Self.pyRound($0, 3) })
            cam["from"] = .object(frm)
            cam["look_at"] = Self.jsonVec(bestItem.1.map { Self.pyRound($0, 3) })
            scene["camera"] = .object(cam)
        }
    }

    // MARK: - Camera Render Confirmation & Diagnostic Scoring (postprocess.py + eval_mlx.py)

    static func summaryVisibilityScore(_ summaryText: String) -> (inFrame: Int, head: Double, torso: Double, count: Int) {
        let regex = try! NSRegularExpression(pattern: #"in frame (true|false), head ([0-9.]+), torso ([0-9.]+)"#)
        let ns = summaryText as NSString
        let matches = regex.matches(in: summaryText, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (0, 0.0, 0.0, 0) }
        var inf = 0
        var hd = 0.0
        var tr = 0.0
        for m in matches {
            if ns.substring(with: m.range(at: 1)) == "true" { inf += 1 }
            hd += Double(ns.substring(with: m.range(at: 2))) ?? 0
            tr += Double(ns.substring(with: m.range(at: 3))) ?? 0
        }
        return (inf, pyRound(hd, 4), pyRound(tr, 4), matches.count)
    }

    func shouldRevertRepairedCamera(
        rawScene: [String: JSONValue],
        fixedScene: [String: JSONValue],
        origSummary: String,
        origMeanLum: Double?,
        newSummary: String,
        newMeanLum: Double?
    ) -> Bool {
        let oSc = Self.summaryVisibilityScore(origSummary)
        let nSc = Self.summaryVisibilityScore(newSummary)
        let oKey = (oSc.inFrame, oSc.head + 0.5 * oSc.torso)
        let nKey = (nSc.inFrame, nSc.head + 0.5 * nSc.torso)
        var useOrig = nKey.0 < oKey.0 || (nKey.0 == oKey.0 && nKey.1 < oKey.1 - 1e-4)

        if useOrig,
           let sid = fixedScene["set"]?["id"]?.stringValue,
           let setInfo = sets[sid] {
            var scOrigCam = fixedScene
            scOrigCam["camera"] = rawScene["camera"]
            let cg = resolveCastGeometry(scOrigCam, setInfo: setInfo)
            if let cam = scOrigCam["camera"],
               let camPos = Self.vec3(cam["from"]?["position"]),
               let lookAt = Self.vec3(cam["look_at"]) {
                let evO = evalCamera(
                    camPos: camPos,
                    lookAt: lookAt,
                    lensMM: cam["lens_mm"]?.doubleValue ?? 35.0,
                    shotType: cam["shot"]?.stringValue ?? "medium",
                    setInfo: setInfo,
                    scene: scOrigCam,
                    castGeo: cg
                )
                let oLum = origMeanLum ?? 100.0
                let nLum = newMeanLum ?? 100.0
                if (evO.insideHits > 0 || sid == "set.back_yard" || sid == "set.street") &&
                   nLum > oLum + 20.0 && nSc.inFrame >= 1 {
                    useOrig = false
                }
            }
        }
        return useOrig
    }

    /// Generates well-spaced clear camera candidates around pinned cast members for WebGL visibility fallback.
    func pinnedCameraFallbacks(in scene: [String: JSONValue], pinnedCastIDs: Set<String>) -> [([Double], [Double])] {
        guard !pinnedCastIDs.isEmpty,
              let sid = scene["set"]?["id"]?.stringValue,
              let setInfo = sets[sid] else { return [] }
        let castGeo = resolveCastGeometry(scene, setInfo: setInfo)
        let targetGeo = castGeo.filter { pinnedCastIDs.contains($0.id.lowercased()) }
        let focusGeo = targetGeo.isEmpty ? castGeo : targetGeo
        guard !focusGeo.isEmpty else { return [] }

        let lensMM = scene["camera"]?["lens_mm"]?.doubleValue ?? 35.0
        let shotType = scene["camera"]?["shot"]?.stringValue ?? "wide"
        let origPos = Self.vec3(scene["camera"]?["from"]?["position"]) ?? [0.0, 1.5, 2.5]

        let n = Double(focusGeo.count)
        let cx = Self.pyRound(focusGeo.map { $0.headPt[0] }.reduce(0, +) / n, 3)
        let cy = Self.pyRound(focusGeo.map { ($0.headPt[1] + $0.torsoPt[1]) * 0.5 }.reduce(0, +) / n, 3)
        let cz = Self.pyRound(focusGeo.map { $0.headPt[2] }.reduce(0, +) / n, 3)
        let lookAt = [cx, cy, cz]

        var buckets: [Int: (pos: [Double], score: Double)] = [:]
        for bucket in 0..<8 {
            let baseDeg = Double(bucket) * 45.0
            for offset in [0.0, 18.0, -18.0] {
                let rad = (baseDeg + offset) * (.pi / 180.0)
                for dist in [1.5, 2.1, 2.9, 3.7] {
                    for py in [1.4, 1.15, 1.75] {
                        let pos = [
                            Self.pyRound(cx + dist * cos(rad), 3),
                            Self.pyRound(py, 3),
                            Self.pyRound(cz + dist * sin(rad), 3),
                        ]
                        let ev = evalCamera(
                            camPos: pos, lookAt: lookAt, lensMM: lensMM, shotType: shotType,
                            setInfo: setInfo, scene: scene, castGeo: focusGeo
                        )
                        guard ev.insideHits == 0, ev.blockedCast == 0.0, ev.oobCast == 0.0 else { continue }
                        let score = Self.dist(pos, origPos) + abs(dist - 2.2) * 0.4
                        if buckets[bucket] == nil || score < buckets[bucket]!.score {
                            buckets[bucket] = (pos, score)
                        }
                    }
                }
            }
        }
        return buckets.values.sorted { $0.score < $1.score }.map { ($0.pos, lookAt) }
    }

    static func expectedPeopleCount(in sentence: String) -> Int {
        let s = sentence.lowercased()
        var total = 0
        for (word, val) in [("four", 4), ("three", 3), ("two", 2), ("couple", 2)] {
            let regex = try! NSRegularExpression(pattern: "\\b\(word)\\b")
            total += regex.numberOfMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) * val
        }
        let sRem = s.replacingOccurrences(of: #"\b(four|three|two)\s+[a-z-]+\b"#, with: " ", options: .regularExpression)
        let rolePat = #"\b(?:a|an|the|one|another|his|her|their)\s+(?:(?:young|old|older|elderly|tall|small|little|middle-aged|nervous|tired|sick|smiling)\s+)*(?:man|woman|boy|girl|child|kid|teen|teenager|person|doctor|nurse|bartender|clerk|mother|father|mom|dad|driver|passenger|brother|sister|grandmother|grandfather|grandma|grandpa|patient|visitor|customer|patron|officer|ranger|hiker|jogger|worker|mailman|professor|boyfriend|girlfriend|husband|wife|silhouette|figure|someone)\b"#
        let roleRegex = try! NSRegularExpression(pattern: rolePat)
        total += roleRegex.numberOfMatches(in: sRem, range: NSRange(location: 0, length: (sRem as NSString).length))
        if total == 0 && s.range(of: #"\b(sisters|brothers|parents|friends|coworkers|twins)\b"#, options: .regularExpression) != nil {
            total = 2
        }
        return max(1, min(4, total))
    }

    func scoreSummary(_ summaryText: String, imageStats: (meanLum: Double, fracDark: Double)? = nil) -> Double {
        let lines = summaryText.components(separatedBy: .newlines)
        let sent = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var setID = ""
        if let setRegex = try? NSRegularExpression(pattern: #"\((set\.\w+)\)"#),
           let m = setRegex.firstMatch(in: summaryText, range: NSRange(location: 0, length: (summaryText as NSString).length)),
           let r = Range(m.range(at: 1), in: summaryText) {
            setID = String(summaryText[r])
        }

        var score = 1000.0
        let castPat = try! NSRegularExpression(
            pattern: #"^.+?:\s+(?:male|female),\s+\d+,\s+(pose\.\S+),\s+(.+?),\s+held\s+(.+?)\s+in frame\s+(true|false),\s+head\s+([0-9.]+),\s+torso\s+([0-9.]+)"#
        )
        var parsed: [(pose: String, loc: String, held: String, infr: String, head: String, torso: String)] = []
        for ln in lines {
            let trimmed = ln.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = trimmed as NSString
            if let m = castPat.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
                parsed.append((
                    ns.substring(with: m.range(at: 1)),
                    ns.substring(with: m.range(at: 2)),
                    ns.substring(with: m.range(at: 3)),
                    ns.substring(with: m.range(at: 4)),
                    ns.substring(with: m.range(at: 5)),
                    ns.substring(with: m.range(at: 6))
                ))
            }
        }

        if parsed.isEmpty {
            let fallbackRegex = try! NSRegularExpression(pattern: #"in frame (true|false), head ([0-9.]+), torso ([0-9.]+)"#)
            let ns = summaryText as NSString
            let matches = fallbackRegex.matches(in: summaryText, range: NSRange(location: 0, length: ns.length))
            if matches.isEmpty { return score - 400.0 }
            for m in matches {
                let infr = ns.substring(with: m.range(at: 1))
                let h = Double(ns.substring(with: m.range(at: 2))) ?? 0
                let t = Double(ns.substring(with: m.range(at: 3))) ?? 0
                score += (infr == "true" ? 100.0 : -160.0) + 60.0 * h + 40.0 * t
                if h == 0.0 && t == 0.0 { score -= 180.0 }
            }
            return score
        }

        let expN = Self.expectedPeopleCount(in: sent)
        if parsed.count < expN {
            score -= 250.0 * Double(expN - parsed.count)
        }

        let spotKinds = seatSpotKinds[setID] ?? [:]
        var anyHeld = false
        let xyzRegex = try! NSRegularExpression(pattern: #"at\s+(-?[0-9.]+),\s*(-?[0-9.]+),\s*(-?[0-9.]+)"#)

        for row in parsed {
            if row.held.trimmingCharacters(in: .whitespacesAndNewlines) != "none" { anyHeld = true }
            let h = Double(row.head) ?? 0
            let t = Double(row.torso) ?? 0
            score += (row.infr == "true" ? 100.0 : -160.0)
            score += 60.0 * h + 40.0 * t
            if h == 0.0 && t == 0.0 { score -= 180.0 }
            else if h < 0.5 { score -= 120.0 * (0.5 - h) }
            else if t < 0.3 { score -= 70.0 * (0.3 - t) }

            if row.loc.contains("at unknown") { score -= 220.0 }
            let locNS = row.loc as NSString
            if let xm = xyzRegex.firstMatch(in: row.loc, range: NSRange(location: 0, length: locNS.length)) {
                let x = Double(locNS.substring(with: xm.range(at: 1))) ?? 0
                let y = Double(locNS.substring(with: xm.range(at: 2))) ?? 0
                let z = Double(locNS.substring(with: xm.range(at: 3))) ?? 0
                let isWorld = row.loc.contains("world position")
                if row.pose.hasPrefix("pose.sit_") && row.pose != "pose.sit_floor" && row.pose != "pose.sit_bed_edge" {
                    if isWorld {
                        score -= 160.0
                    } else if let spName = row.loc.components(separatedBy: " at ").first?.trimmingCharacters(in: .whitespaces),
                              let kind = spotKinds[spName], kind != "seat" && kind != "bed" {
                        score -= 160.0
                    }
                }
                if isWorld && setID == "set.street" {
                    let onSW = (-5.3 <= x && x <= -1.1) || (4.79 <= x && x <= 7.21)
                    if onSW && abs(y - 0.12) > 0.03 { score -= 120.0 }
                    else if !onSW && abs(y) > 0.03 { score -= 120.0 }
                }
                if isWorld && setID == "set.back_yard" && abs(x) <= 2.9 && (3.0 <= z && z <= 4.2) && abs(y - 0.49) > 0.04 {
                    score -= 120.0
                }
                if setID == "set.car_interior" {
                    if !(row.pose.contains("sit") || row.pose.contains("lie")) { score -= 180.0 }
                    if abs(x) > 0.72 || z > 1.25 || z < -0.55 { score -= 150.0 }
                }
            }
        }

        if !anyHeld && sent.lowercased().range(of: #"\b(holding|carrying|clutching|drinking|eating|reading|shining|wiping)\b"#, options: .regularExpression) != nil {
            score -= 45.0
        }

        if let stats = imageStats {
            if stats.meanLum < 15.0 {
                score -= 350.0
            } else if stats.fracDark > 0.65 && sent.lowercased().range(of: #"\b(night|dark|dusk|evening)\b"#, options: .regularExpression) == nil {
                score -= 250.0
            }
        }
        return score
    }
}
