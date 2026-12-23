import Foundation
import simd

enum TrainedLayoutPrompt {
    static let setSummaries: [(id: String, description: String)] = [
        ("set.bedroom_small", "Small Bedroom (interior): single bed, nightstand, desk and chair, TV, dresser/shelves, window, door."),
        ("set.kitchen", "Home Kitchen (interior): stove, oven, refrigerator, sink, counter, kitchen island, dining table and chairs, window, door."),
        ("set.living_room", "Living Room (interior): sofa/couch, armchair, coffee table, TV cabinet, bookcase, rug, window, doors."),
        ("set.office", "Office (interior): executive desk and swivel chair, two visitor chairs, far chair, filing cabinet, coat rack, window, door."),
        ("set.hospital_corridor", "Hospital Corridor (interior): long hallway, reception desk/counter, waiting bench, wheelchair/doors, window."),
        ("set.back_yard", "Back Yard (exterior): house back door, porch steps and railing, lawn/garden chairs, fence, trees, ladder, driveway car."),
        ("set.street", "Town Street (exterior): road, two sidewalks, curbs, crosswalk, storefront and buildings, parked car, street bench, hydrant, streetlight."),
        ("set.forest_trail", "Forest Trail (exterior): wooded dirt trail, trees, fallen log, boulder overlook, ferns, cliff rocks."),
        ("set.bar", "Neighborhood Bar (interior): bar counter, bar stools, backbar shelves, booths, tables and chairs, front door, window."),
        ("set.car_interior", "Car Interior (interior): driver and front passenger bucket seats, rear bench seat, steering wheel, dashboard, windshield, car doors."),
    ]

    private static let skipBoxPrefixes = [
        "floor_", "ground", "exterior_ground",
        "liquor_", "shelf_wine_", "shelf_glass_", "shelf_brk_", "bar_pilaster_",
        "footrail_brk_", "tap_handle_", "pendant_cord_", "backbar_glass_",
        "ac_dial_", "speedo_dial", "tach_dial", "shifter_stalk", "wiper_",
        "rearview_stalk", "rearview_glass",
    ]

    private static let noiseTags: Set<String> = [
        "asset", "gltf", "3dmodel", "low-poly", "minimal", "digital", "bin", "blocky",
        "brown", "beige", "white", "black", "gray", "grey", "red", "blue", "green",
        "yellow", "orange", "silver", "gold", "wood", "wooden", "metal", "plastic",
        "isometric", "prop", "fantasy", "furniture", "model", "geometry", "chamfered",
        "edge", "minimalist", "retro", "vintage",
    ]

    private static let rulesText = """
You lay out storyboard shots in 3D.  Given a set description and a shot description, return ONE scene JSON object only.  A renderer draws it as a 16:9 frame, and a judge scores only what is visible: every requested person, action, object, place, relation, and camera instruction must be plainly visible, with no floating, sinking into furniture, or sitting on air.

Think as a cinematographer: place cast so the action reads, then place the camera where all subjects and key props are in frame and unobstructed.

## Scene JSON
{"format":"scenesketch.scene/1",
 "set":{"id":"set.kitchen","time":"day"|"night","lights":"<optional preset>"},
 "cast":[{"id":"anna","name":"Anna","look":{"age":35,"sex":"female","build":"thin|average|heavy","skin":"fair|light|medium|tan|dark","hair":{"style":"...","color":"..."},"gray":"none|temples|full","glasses":"none|round|rectangular","beard":"none|trimmed|full","outfit":"..."},
          "at":{"spot":"chair_1","offset":[0,0,0]} or {"spot":"door_1","side":"inside"} or {"position":[x,0,z]},
          "facing":{"toward":"<cast id>"|"spot:<spot id>"|"camera"} or {"yaw":degrees},
          "pose":"pose.sit_chair","hold":{"right":"prop.mug_full"},"layout_lock":true}],
 "props":[{"id":"prop.lamp_table","at":{"position":[x,y,z]},"yaw":0,"pinned":true}],
 "camera":{"shot":"extreme wide|wide|medium|medium close-up|close-up|extreme close-up|over the shoulder|POV","from":{"position":[x,y,z]},"look_at":[x,y,z],"lens_mm":35,"pinned":true}}

Rules:
- Yaw 0 faces -Z, 90 faces -X, 180 faces +Z, -90 faces +X.  Forward is (-sin yaw, 0, -cos yaw).
- Ages snap to 4, 7, 9, 11, 13, 15, 18, 25, 35, 45, 60, 70, 85.  Standing adult is ~1.6-1.8m tall (eyes ~0.1m lower); seated head is ~1.1-1.25m on a chair.
- Hair styles: bob_bangs, bob_blunt, bob_curled, bob_inverted, bun, long_mane, long_straight, medium_shaggy, short_cropped, short_curly, short_sideswept, short_textured.
- Hair colors: black, dark_brown, brown, light_brown, auburn, red, ginger, blond, gray, silver, white.
- Outfits: button_slacks, cardigan, dress, hoodie, overalls, pajamas, pelts_tunic, suit, tshirt_jeans, uniform.
- Seated pose needs a seat spot (carries seat height; use local rotated offset to seat two side-by-side).  Lying on a bed uses the bed spot.  Optional "support_y" on spot overrides resting height.
- Held prop follows hand; hold keys are right, left, or both (for 2h props).
- Prop position is base center; place on a surface by setting y to surface box top.  Two copies may share an id.  You may add missing furniture props; never overlap boxes.
- Camera "pinned":true puts camera exact.  Vertical FOV is 2*atan(12/lens_mm), horizontal 16/9 wider (28mm ~46x75 deg, 50mm ~27x46 deg).
- Interior walls/ceilings between camera and cast are hidden, so camera may sit outside a room, but furniture and cast block sightlines; verify camera-to-face and camera-to-prop rays against boxes.
- Fill the frame so key people read clearly at the requested shot size.  Reply with the JSON object only.
"""

    static func stepAMessages(sentence: String) -> [(role: String, content: String)] {
        let lines = setSummaries.map { "- \($0.id): \($0.description)" }.joined(separator: "\n")
        let system = "Pick the single best 3D set ID for the shot description from the ten sets below.  Reply with ONLY the set ID (for example, set.kitchen).\n\n" + lines
        return [
            (role: "system", content: system),
            (role: "user", content: "Shot description: \(sentence)"),
        ]
    }

    static func systemPrompt(catalogRoot: URL) throws -> String {
        let holdMap = ["one_hand": "1h", "two_hands": "2h", "none": "0"]
        let propsData = try Data(contentsOf: catalogRoot.appendingPathComponent("props/manifest.json"))
        let props = try JSONDecoder().decode([PropEntry].self, from: propsData)
        var propsLines = ["# PROPS (id x,y,z hold=1h|2h|0 on=surface | tags)"]
        for prop in props {
            let tags = dedupTags(ident: prop.id, tags: prop.tags, limit: 2)
            let hold = holdMap[prop.holdable] ?? prop.holdable
            var line = "\(prop.id) \(formatVec1(prop.size)) \(hold) \(prop.placeOn)"
            if !tags.isEmpty { line += " | \(tags)" }
            propsLines.append(line)
        }

        let gripMap = ["free": "free", "one-hand grip": "1h", "two-hand grip": "2h"]
        let posesData = try Data(contentsOf: catalogRoot.appendingPathComponent("poses/manifest.json"))
        let poses = try JSONDecoder().decode([PoseEntry].self, from: posesData)
        let contactOrderByPose = orderedContacts(from: posesData)
        let allowedContacts: Set<String> = ["hips", "torso", "left_hand", "right_hand", "left_knee", "right_knee"]
        var posesLines = ["# POSES (id [contact if not floor] hands=free|1h|2h | tags)"]
        for (index, pose) in poses.enumerated() {
            let orderedPairs = contactOrderByPose[index].filter { allowedContacts.contains($0.0) }
            let contactString = orderedPairs.map { "\($0.0):\($0.1)" }.joined(separator: ",")
            let tags = dedupTags(ident: pose.id, tags: pose.tags, limit: 3)
            let contactPart = contactString.isEmpty ? "" : " [\(contactString)]"
            let hands = gripMap[pose.hands] ?? pose.hands
            var line = "\(pose.id)\(contactPart) \(hands)"
            if !tags.isEmpty { line += " | \(tags)" }
            posesLines.append(line)
        }

        return rulesText + "\n\n" + posesLines.joined(separator: "\n") + "\n\n" + propsLines.joined(separator: "\n")
    }

    static func setBlock(setID: String, catalogRoot: URL) throws -> String {
        let setsData = try Data(contentsOf: catalogRoot.appendingPathComponent("sets/manifest.json"))
        let sets = try JSONDecoder().decode([SetEntry].self, from: setsData)
        guard let set = sets.first(where: { $0.id == setID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let kind = set.interior ? "interior" : "exterior"
        let presets = set.lights.presets.map { "['" + $0.joined(separator: "', '") + "']" } ?? "None"
        var lines = [
            "# SET (meters, +Y up, origin at floor center, boxes min->max)",
            "## \(set.id): \(set.name), size \(formatVec(set.size)), \(kind), lights \(presets)",
        ]
        for wall in set.walls ?? [] {
            lines.append("wall \(wall.id) c=\(formatVec(wall.center)) n=\(formatVec(wall.normal))")
        }
        for opening in set.openings {
            lines.append("open \(opening.id) (\(opening.kind)) at \(formatVec(opening.position)) -> \(formatVec(opening.throughDir))")
        }
        for spot in set.spots {
            var sideParts: [String] = []
            if let inside = spot.inside {
                sideParts.append("inside:\(formatVec(inside.position)) y\(formatRawNumber(inside.yaw))")
            }
            if let outside = spot.outside {
                sideParts.append("outside:\(formatVec(outside.position)) y\(formatRawNumber(outside.yaw))")
            }
            let seat = spot.seatY.map { " seatY=\(formatRawNumber($0))" } ?? ""
            var line = "spot \(spot.id) (\(spot.kind); \(spot.affordances.joined(separator: "/"))) at \(formatVec(spot.position)) y\(formatRawNumber(spot.yaw))\(seat)"
            if !sideParts.isEmpty {
                line += " " + sideParts.joined(separator: " ")
            }
            lines.append(line)
        }
        let glbURL = catalogRoot.appendingPathComponent("sets").appendingPathComponent(set.file)
        let groups: Set<String> = set.interior
            ? ["furniture", "lamps"]
            : ["furniture", "lamps", "floor_and_exterior", "walls"]
        for box in try glbBoxes(from: glbURL, groups: groups) {
            if skipBoxPrefixes.contains(where: { box.name.hasPrefix($0) }) { continue }
            lines.append("box \(box.name) \(formatVec(box.min))->\(formatVec(box.max))")
        }
        return lines.joined(separator: "\n")
    }

    static func stepBUser(setID: String, sentence: String, catalogRoot: URL) throws -> String {
        try setBlock(setID: setID, catalogRoot: catalogRoot) + "\n\nShot description: \(sentence)"
    }

    // MARK: - Formatting

    private static func formatNum(_ x: Double) -> String {
        var s = String(format: "%.2f", x)
        if s == "-0.00" || s == "0.00" { return "0" }
        while s.contains(".") && s.last == "0" { s.removeLast() }
        if s.last == "." { s.removeLast() }
        return s
    }

    private static func formatVec(_ v: [Double]) -> String {
        "[" + v.map(formatNum).joined(separator: ",") + "]"
    }

    private static func formatVec1(_ v: [Double]) -> String {
        v.map { x in
            var s = String(format: "%.1f", x)
            if (s == "0.0" || s == "-0.0") && abs(x) > 0.01 {
                s = String(format: "%.2f", x)
            }
            if s == "0.0" || s == "-0.0" || s == "0.00" || s == "-0.00" { return "0" }
            while s.contains(".") && s.last == "0" { s.removeLast() }
            if s.last == "." { s.removeLast() }
            return s
        }.joined(separator: ",")
    }

    private static func formatRawNumber(_ value: JSONValue) -> String {
        switch value {
        case .int(let n): return String(n)
        case .double(let d):
            if d == d.rounded(), abs(d) < Double(Int64.max / 2) {
                return String(Int64(d))
            }
            return String(d)
        default: return "0"
        }
    }

    private static func dedupTags(ident: String, tags: [String], limit: Int) -> String {
        let tail = ident.split(separator: ".", maxSplits: 1).last.map(String.init) ?? ident
        let idWords = Set(tail.lowercased().components(separatedBy: CharacterSet(charactersIn: "._- \t\n\r")).filter { !$0.isEmpty })
        var out: [String] = []
        var seen = Set<String>()
        for tag in tags {
            let words = tag.lowercased()
                .components(separatedBy: CharacterSet(charactersIn: " _-\t\n\r"))
                .filter { !$0.isEmpty && !idWords.contains($0) && !noiseTags.contains($0) }
            let phrase = words.joined(separator: " ")
            if !phrase.isEmpty && seen.insert(phrase).inserted {
                out.append(phrase)
            }
            if out.count >= limit { break }
        }
        return out.joined(separator: ",")
    }

    // MARK: - GLB Boxes

    struct GLBBox {
        let name: String
        let min: [Double]
        let max: [Double]
    }

    static func glbBoxes(from url: URL, groups: Set<String>) throws -> [GLBBox] {
        let data = try Data(contentsOf: url)
        guard data.count >= 20, data[0..<4] == Data([0x67, 0x6c, 0x54, 0x46]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let length = Int(data[12..<16].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) })
        guard data.count >= 20 + length else { throw CocoaError(.fileReadCorruptFile) }
        let gltf = try JSONDecoder().decode(GLTFDocument.self, from: data[20..<(20 + length)])

        func extent(_ index: Int, _ transform: simd_double4x4) -> [SIMD3<Double>] {
            let node = gltf.nodes[index]
            let m = transform * node.matrix4x4
            var pts: [SIMD3<Double>] = []
            if let meshIdx = node.mesh {
                for prim in gltf.meshes[meshIdx].primitives {
                    guard let posIdx = prim.attributes["POSITION"] else { continue }
                    let acc = gltf.accessors[posIdx]
                    guard let lo = acc.min, let hi = acc.max, lo.count == 3, hi.count == 3 else { continue }
                    for x in [lo[0], hi[0]] {
                        for y in [lo[1], hi[1]] {
                            for z in [lo[2], hi[2]] {
                                let v = m * SIMD4<Double>(x, y, z, 1.0)
                                pts.append(SIMD3<Double>(v.x, v.y, v.z))
                            }
                        }
                    }
                }
            }
            for child in node.children ?? [] {
                pts.append(contentsOf: extent(child, m))
            }
            return pts
        }

        var out: [GLBBox] = []
        guard let rootNodes = gltf.scenes.first?.nodes else { return out }
        for r in rootNodes {
            let rn = gltf.nodes[r]
            guard let name = rn.name, groups.contains(name) else { continue }
            let rm = rn.matrix4x4
            for c in rn.children ?? [] {
                let pts = extent(c, rm)
                if !pts.isEmpty {
                    var lo = pts[0]
                    var hi = pts[0]
                    for p in pts.dropFirst() {
                        lo = simd_min(lo, p)
                        hi = simd_max(hi, p)
                    }
                    out.append(GLBBox(name: gltf.nodes[c].name ?? "?", min: [lo.x, lo.y, lo.z], max: [hi.x, hi.y, hi.z]))
                }
            }
        }
        return out
    }

    // MARK: - Ordered JSON Contact Extraction

    private static func orderedContacts(from posesData: Data) -> [[(String, String)]] {
        guard let text = String(data: posesData, encoding: .utf8) else { return [] }
        // Parse top-level array elements and extract each element's "contact" key-value pairs in source order.
        var scanner = JSONKeyOrderScanner(text)
        return scanner.scanPoseContacts()
    }

    private struct JSONKeyOrderScanner {
        private let chars: [UnicodeScalar]
        private var pos = 0

        init(_ text: String) {
            self.chars = Array(text.unicodeScalars)
        }

        mutating func scanPoseContacts() -> [[(String, String)]] {
            var result: [[(String, String)]] = []
            skipWS()
            guard peek() == "[" else { return result }
            pos += 1
            while pos < chars.count {
                skipWS()
                if peek() == "]" { break }
                if peek() == "," { pos += 1; continue }
                if peek() == "{" {
                    result.append(scanPoseObject())
                } else {
                    skipValue()
                }
            }
            return result
        }

        private mutating func scanPoseObject() -> [(String, String)] {
            var contact: [(String, String)] = []
            pos += 1 // '{'
            while pos < chars.count {
                skipWS()
                if peek() == "}" { pos += 1; break }
                if peek() == "," { pos += 1; continue }
                guard let key = scanString() else { break }
                skipWS()
                if peek() == ":" { pos += 1 }
                skipWS()
                if key == "contact", peek() == "{" {
                    contact = scanFlatStringObject()
                } else {
                    skipValue()
                }
            }
            return contact
        }

        private mutating func scanFlatStringObject() -> [(String, String)] {
            var pairs: [(String, String)] = []
            pos += 1 // '{'
            while pos < chars.count {
                skipWS()
                if peek() == "}" { pos += 1; break }
                if peek() == "," { pos += 1; continue }
                guard let key = scanString() else { break }
                skipWS()
                if peek() == ":" { pos += 1 }
                skipWS()
                if let val = scanString() {
                    pairs.append((key, val))
                } else {
                    skipValue()
                }
            }
            return pairs
        }

        private mutating func skipValue() {
            skipWS()
            guard let ch = peek() else { return }
            switch ch {
            case "\"": _ = scanString()
            case "{":
                pos += 1
                while pos < chars.count {
                    skipWS()
                    if peek() == "}" { pos += 1; return }
                    if peek() == "," { pos += 1; continue }
                    _ = scanString()
                    skipWS()
                    if peek() == ":" { pos += 1 }
                    skipValue()
                }
            case "[":
                pos += 1
                while pos < chars.count {
                    skipWS()
                    if peek() == "]" { pos += 1; return }
                    if peek() == "," { pos += 1; continue }
                    skipValue()
                }
            default:
                while pos < chars.count, let c = peek(), !",}] \t\n\r".unicodeScalars.contains(c) {
                    pos += 1
                }
            }
        }

        private mutating func scanString() -> String? {
            guard peek() == "\"" else { return nil }
            let start = pos
            pos += 1
            var esc = false
            while pos < chars.count {
                let c = chars[pos]
                pos += 1
                if esc { esc = false; continue }
                if c == "\\" { esc = true; continue }
                if c == "\"" { break }
            }
            let slice = String(String.UnicodeScalarView(chars[start..<pos]))
            guard let data = slice.data(using: .utf8),
                  let str = try? JSONDecoder().decode(String.self, from: data) else { return nil }
            return str
        }

        private mutating func skipWS() {
            while pos < chars.count, chars[pos] == " " || chars[pos] == "\n" || chars[pos] == "\r" || chars[pos] == "\t" {
                pos += 1
            }
        }

        private func peek() -> UnicodeScalar? {
            pos < chars.count ? chars[pos] : nil
        }
    }

    // MARK: - Decodable Models

    private struct PropEntry: Decodable {
        let id: String
        let size: [Double]
        let holdable: String
        let placeOn: String
        let tags: [String]
        enum CodingKeys: String, CodingKey {
            case id, size, holdable, tags
            case placeOn = "place_on"
        }
    }

    private struct PoseEntry: Decodable {
        let id: String
        let hands: String
        let tags: [String]
    }

    private struct SetEntry: Decodable {
        struct Lights: Decodable { let presets: [String]? }
        struct Wall: Decodable { let id: String; let center: [Double]; let normal: [Double] }
        struct Opening: Decodable {
            let id: String; let kind: String; let position: [Double]; let throughDir: [Double]
            enum CodingKeys: String, CodingKey {
                case id, kind, position
                case throughDir = "through_dir"
            }
        }
        struct Side: Decodable { let position: [Double]; let yaw: JSONValue }
        struct Spot: Decodable {
            let id: String; let kind: String; let affordances: [String]
            let position: [Double]; let yaw: JSONValue; let seatY: JSONValue?
            let inside: Side?; let outside: Side?
            enum CodingKeys: String, CodingKey {
                case id, kind, position, yaw, seatY, inside, outside
                case affordances = "for"
            }
        }
        let id: String; let name: String; let size: [Double]; let interior: Bool; let file: String
        let lights: Lights; let walls: [Wall]?; let openings: [Opening]; let spots: [Spot]
    }

    private struct GLTFDocument: Decodable {
        struct Scene: Decodable { let nodes: [Int] }
        struct Node: Decodable {
            let name: String?; let mesh: Int?; let children: [Int]?
            let matrix: [Double]?; let translation: [Double]?; let rotation: [Double]?; let scale: [Double]?
            var matrix4x4: simd_double4x4 {
                if let m = matrix, m.count == 16 {
                    // glTF column-major array -> simd_double4x4 columns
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
                let r0 = SIMD4<Double>(
                    (1 - 2 * (y * y + z * z)) * s[0],
                    (2 * (x * y + z * w)) * s[0],
                    (2 * (x * z - y * w)) * s[0],
                    0
                )
                let r1 = SIMD4<Double>(
                    (2 * (x * y - z * w)) * s[1],
                    (1 - 2 * (x * x + z * z)) * s[1],
                    (2 * (y * z + x * w)) * s[1],
                    0
                )
                let r2 = SIMD4<Double>(
                    (2 * (x * z + y * w)) * s[2],
                    (2 * (y * z - x * w)) * s[2],
                    (1 - 2 * (x * x + y * y)) * s[2],
                    0
                )
                let r3 = SIMD4<Double>(t[0], t[1], t[2], 1)
                return simd_double4x4(columns: (r0, r1, r2, r3))
            }
        }
        struct Mesh: Decodable {
            struct Primitive: Decodable { let attributes: [String: Int] }
            let primitives: [Primitive]
        }
        struct Accessor: Decodable { let min: [Double]?; let max: [Double]? }
        let scenes: [Scene]; let nodes: [Node]; let meshes: [Mesh]; let accessors: [Accessor]
    }
}
