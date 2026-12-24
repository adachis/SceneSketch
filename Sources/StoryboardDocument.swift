import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let storyboard = UTType(exportedAs: "com.adachis.storyboard.document", conformingTo: .json)
}

enum CameraShot: String, Codable, CaseIterable, Identifiable, Sendable {
    case extremeWide = "Extreme wide shot", wide = "Wide shot", medium = "Medium shot", mediumClose = "Medium close-up", close = "Close-up", extremeClose = "Extreme close-up", shoulder = "Over the shoulder", pov = "POV"
    var id: String { rawValue }
}

enum ProductionPeriod: String, Codable, CaseIterable, Sendable {
    case modern, period, fantasy

    static func guess(from screenplay: String) -> Self {
        let text = screenplay.lowercased()
        if text.range(of: #"\b(?:spellcasting|casts? (?:a |the )spell|enchanted kingdom|dragon (?:breathes? fire|flies|attacks?))\b"#,
                      options: .regularExpression) != nil { return .fantasy }
        let era = #"\b(?:medieval|victorian|old west|(?:american|u\.s\.) civil war) (?:era|period|england|london|village|town|setting|battlefield)\b"#
        let year = #"(?m)(?:^\s*(?:year|circa|c\.)\s+|^\s*(?:int|ext)\.[^\n]*?[–—-]\s*)1[4-8]\d{2}(?:[ \t]*(?:ad|ce))?[ \t]*$"#
        if text.range(of: era, options: .regularExpression) != nil ||
            text.range(of: year, options: .regularExpression) != nil { return .period }
        return .modern
    }

    var label: String {
        switch self {
        case .modern: L("Modern")
        case .period: L("Period")
        case .fantasy: L("Fantasy")
        }
    }
}

struct ProductionDetails: Codable, Equatable, Sendable {
    var production = ""
    var director = ""
    var artist = ""
    var revision = ""
    var date = ""
    var period: ProductionPeriod?
}

struct ShotDetails: Codable, Equatable, Sendable {
    var number = ""
    var lens = ""
    var duration = ""
    var movement = ""
    var dialogue = ""
    var notes = ""
}

enum EntityKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case character, location, prop
    var id: String { rawValue }
    var label: String { switch self { case .character: "Characters"; case .location: "Locations"; case .prop: "Props" } }
    var symbol: String { switch self { case .character: "person.crop.circle"; case .location: "mappin.and.ellipse"; case .prop: "cube" } }
    var newName: String { switch self { case .character: L("New character"); case .location: L("New location"); case .prop: L("New prop") } }
    var promptLabel: String { switch self { case .character: "Character"; case .location: "Location"; case .prop: "Prop" } }
}

struct StoryEntity: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var kind: EntityKind
    var name: String
    var description = ""
    var referenceIDs: [UUID] = []
}

struct ReferenceImage: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var data: Data
}

struct StoryScene: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var title = L("Scene 1")
    var synopsis = ""
    var locationID: UUID?
    var sourceText = ""
}

enum JSONValue: Codable, Equatable, Sendable {
    subscript(key: String) -> JSONValue? { objectValue?[key] }

    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }
    var arrayValue: [JSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
    var intValue: Int? {
        switch self {
        case .int(let value): return Int(exactly: value)
        case .double(let value):
            guard value.isFinite else { return nil }
            let rounded = value.rounded()
            guard rounded >= Double(Int.min), rounded < Double(Int.max) else { return nil }
            return Int(rounded)
        default: return nil
        }
    }
    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }
    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    func encodedData(sortedKeys: Bool = false, prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = []
        if sortedKeys { formatting.insert(.sortedKeys) }
        if prettyPrinted { formatting.insert(.prettyPrinted) }
        encoder.outputFormatting = formatting
        return try encoder.encode(self)
    }

    var sceneFingerprint: Data? {
        guard let data = try? encodedData(sortedKeys: true) else { return nil }
        return Data(SHA256.hash(data: data))
    }

    static func decodeObject(from data: Data) throws -> JSONValue {
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case .object = value else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}

enum RenderKind: String, Codable, Equatable, Sendable {
    case scene3D = "3d"
    case drawOver
    case pencil
}

struct RenderVersion: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var createdAt: Date
    var image: Data
    var prompt: String
    var seed: UInt64
    var description: String
    var shot: CameraShot
    var referenceIDs: [UUID]
    var renderKind: RenderKind?
    var renderedSceneFingerprint: Data?
}

enum ShotFilter: String, CaseIterable, Identifiable {
    case all = "All shots", missing = "Missing images", unapproved = "Unapproved", approved = "Approved"
    var id: String { rawValue }
    func includes(_ frame: StoryboardFrame) -> Bool {
        switch self { case .all: true; case .missing: frame.image == nil; case .unapproved: !frame.approved; case .approved: frame.approved }
    }
}

enum Scene3DOrigin: String, Codable, Sendable {
    case automatic, userEdited
}

struct StoryboardFrame: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var title = L("Untitled frame")
    var description = ""
    var shot = CameraShot.wide
    var seed = UInt64.random(in: 1...UInt64(UInt32.max))
    var image: Data?
    var renderedPrompt: String?
    var imageRevision = UUID()
    var sceneID: UUID?
    var referenceIDs: [UUID] = []
    var selectedReferenceIDs: [UUID]?
    var sourceText = ""
    var details = ShotDetails()
    var approved = false
    var history: [RenderVersion] = []
    var renderedAt = Date()
    var renderedDescription: String?
    var renderedShot: CameraShot?
    var renderedReferenceIDs: [UUID] = []
    var renderedKind: RenderKind?
    var renderedSceneFingerprint: Data?
    var scene3D: JSONValue? {
        didSet {
            scene3D = scene3D.map(Scene3DHelper.canonicalizeCastIDs)
            if oldValue != scene3D { scene3DOrigin = scene3D == nil ? nil : .userEdited }
        }
    }
    var scene3DOrigin: Scene3DOrigin?
    var hasExplicitShotSize: Bool?
    var preservesPanel: Bool?

    var layoutShotSize: CameraShot? {
        (hasExplicitShotSize ?? (shot != .wide)) ? shot : nil
    }

    mutating func setAutomaticScene3D(_ scene: JSONValue, shotSize: CameraShot) {
        let existingSize = layoutShotSize
        scene3D = scene
        scene3DOrigin = .automatic
        shot = existingSize ?? shotSize
        hasExplicitShotSize = existingSize != nil
    }
    var currentVersion: RenderVersion? {
        image.map { RenderVersion(id: imageRevision, createdAt: renderedAt, image: $0, prompt: renderedPrompt ?? "", seed: seed,
            description: renderedDescription ?? description, shot: renderedShot ?? shot, referenceIDs: renderedReferenceIDs, renderKind: renderedKind, renderedSceneFingerprint: renderedSceneFingerprint) }
    }
    var versions: [RenderVersion] { (history + (currentVersion.map { [$0] } ?? [])).sorted { $0.createdAt > $1.createdAt } }
    mutating func storeRender(image: Data, prompt: String, seed: UInt64, source: StoryboardFrame, referenceIDs: [UUID], renderKind: RenderKind? = nil, renderedSceneFingerprint: Data? = nil) {
        if let currentVersion { history.append(currentVersion) }
        preservesPanel = nil
        self.image = image; renderedPrompt = prompt; self.seed = seed; imageRevision = UUID(); renderedAt = Date()
        renderedDescription = source.description; renderedShot = source.shot; renderedReferenceIDs = referenceIDs; renderedKind = renderKind; approved = false
        self.renderedSceneFingerprint = renderKind != nil ? renderedSceneFingerprint : nil
    }
    var canAccept3DPreview: Bool {
        preservesPanel != true && (image == nil || renderedKind == .scene3D || renderedKind == .pencil)
    }
    mutating func updatePreviewImage(_ image: Data, fingerprint: Data, kind: RenderKind = .scene3D) {
        guard canAccept3DPreview else { return }
        self.image = image; renderedPrompt = ""; imageRevision = UUID(); renderedAt = Date()
        renderedDescription = description; renderedShot = shot; renderedReferenceIDs = []; renderedKind = kind
        renderedSceneFingerprint = fingerprint
    }
    mutating func selectVersion(_ id: UUID) {
        guard let index = history.firstIndex(where: { $0.id == id }) else { return }
        let selected = history.remove(at: index)
        preservesPanel = nil
        if let currentVersion { history.append(currentVersion) }
        image = selected.image; renderedPrompt = selected.prompt; seed = selected.seed; imageRevision = selected.id
        renderedAt = selected.createdAt; renderedDescription = selected.description; renderedShot = selected.shot
        renderedReferenceIDs = selected.referenceIDs; renderedKind = selected.renderKind; approved = false
        renderedSceneFingerprint = selected.renderedSceneFingerprint
    }
    func duplicated() -> Self {
        var copy = self; copy.id = UUID(); copy.title = L("%@ copy", title); copy.seed = UInt64.random(in: 1...UInt64(UInt32.max))
        copy.image = nil; copy.history = []; copy.renderedPrompt = nil; copy.renderedDescription = nil
        copy.renderedShot = nil; copy.renderedReferenceIDs = []; copy.renderedKind = nil; copy.renderedSceneFingerprint = nil; copy.imageRevision = UUID(); copy.approved = false
        return copy
    }

    enum CodingKeys: String, CodingKey { case id, title, description, shot, seed, image, renderedPrompt, imageRevision, sceneID, referenceIDs, selectedReferenceIDs, sourceText, details, approved, history, renderedAt, renderedDescription, renderedShot, renderedReferenceIDs, renderedKind, renderedSceneFingerprint, scene3D, scene3DOrigin, hasExplicitShotSize, preservesPanel }
    init(title: String = L("Untitled frame"), description: String = "", shot: CameraShot = .wide, image: Data? = nil, sceneID: UUID? = nil) {
        self.title = title; self.description = description; self.shot = shot; self.image = image; self.sceneID = sceneID
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        description = try c.decode(String.self, forKey: .description)
        shot = try c.decode(CameraShot.self, forKey: .shot)
        seed = try c.decode(UInt64.self, forKey: .seed)
        image = try c.decodeIfPresent(Data.self, forKey: .image)
        renderedPrompt = try c.decodeIfPresent(String.self, forKey: .renderedPrompt)
        imageRevision = try c.decodeIfPresent(UUID.self, forKey: .imageRevision) ?? UUID()
        sceneID = try c.decodeIfPresent(UUID.self, forKey: .sceneID)
        referenceIDs = try c.decodeIfPresent([UUID].self, forKey: .referenceIDs) ?? []
        selectedReferenceIDs = try c.decodeIfPresent([UUID].self, forKey: .selectedReferenceIDs)
        sourceText = try c.decodeIfPresent(String.self, forKey: .sourceText) ?? ""
        details = try c.decodeIfPresent(ShotDetails.self, forKey: .details) ?? ShotDetails()
        approved = try c.decodeIfPresent(Bool.self, forKey: .approved) ?? false
        history = try c.decodeIfPresent([RenderVersion].self, forKey: .history) ?? []
        renderedAt = try c.decodeIfPresent(Date.self, forKey: .renderedAt) ?? Date(timeIntervalSince1970: 0)
        renderedDescription = try c.decodeIfPresent(String.self, forKey: .renderedDescription)
        renderedShot = try c.decodeIfPresent(CameraShot.self, forKey: .renderedShot)
        renderedReferenceIDs = try c.decodeIfPresent([UUID].self, forKey: .renderedReferenceIDs) ?? []
        renderedKind = try c.decodeIfPresent(RenderKind.self, forKey: .renderedKind)
        renderedSceneFingerprint = try c.decodeIfPresent(Data.self, forKey: .renderedSceneFingerprint)
        scene3D = try c.decodeIfPresent(JSONValue.self, forKey: .scene3D).map(Scene3DHelper.canonicalizeCastIDs)
        scene3DOrigin = try c.decodeIfPresent(Scene3DOrigin.self, forKey: .scene3DOrigin) ?? (scene3D == nil ? nil : .userEdited)
        hasExplicitShotSize = try c.decodeIfPresent(Bool.self, forKey: .hasExplicitShotSize)
        preservesPanel = try c.decodeIfPresent(Bool.self, forKey: .preservesPanel)
        guard Set(history.map(\.id)).count == history.count, !history.contains(where: { $0.id == imageRevision }) else { throw CocoaError(.fileReadCorruptFile) }
    }
}

struct StoryboardDocument: FileDocument, Equatable, Sendable {
    static var readableContentTypes: [UTType] { [.storyboard] }
    var version = 4
    var title = L("Untitled story")
    var production = ProductionDetails()
    var entities: [StoryEntity] = []
    var references: [ReferenceImage] = []
    var scenes = [StoryScene()]
    var frames = [StoryboardFrame()]
    var characterLooks: [UUID: JSONValue] = [:]
    var automaticCharacterLookIDs: Set<UUID> = []
    let openingLayouts = OpeningSceneLayouts()

    init() { frames[0].sceneID = scenes[0].id }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        try self.init(data: data)
    }
    init(data: Data) throws {
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard (1...4).contains(payload.version) else { throw CocoaError(.fileReadUnsupportedScheme) }
        title = payload.title ?? L("Untitled story")
        production = payload.production ?? ProductionDetails()
        entities = payload.entities ?? []; references = payload.references ?? []
        scenes = payload.scenes ?? [StoryScene()]; frames = payload.frames
        var loadedLooks: [UUID: JSONValue] = [:]
        for (key, value) in payload.characterLooks ?? [:] {
            if let uuid = UUID(uuidString: key) { loadedLooks[uuid] = value }
        }
        characterLooks = loadedLooks
        automaticCharacterLookIDs = Set(payload.automaticCharacterLookIDs ?? []).intersection(loadedLooks.keys)
        if scenes.isEmpty { scenes = [StoryScene()] }
        let sceneIDs = Set(scenes.map(\.id))
        for i in frames.indices where frames[i].sceneID == nil || !sceneIDs.contains(frames[i].sceneID!) { frames[i].sceneID = scenes[0].id }
        for i in frames.indices where frames[i].approved && isImageStale(for: frames[i]) {
            frames[i].approved = false
        }
        guard Set(entities.map(\.id)).count == entities.count,
              Set(frames.map(\.id)).count == frames.count,
              Set(references.map(\.id)).count == references.count,
              sceneIDs.count == scenes.count else { throw CocoaError(.fileReadCorruptFile) }
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try openingLayouts.applying(to: self).encodedData())
    }
    func encodedData() throws -> Data {
        let rawLooks: [String: JSONValue]? = characterLooks.isEmpty
            ? nil
            : Dictionary(uniqueKeysWithValues: characterLooks.map { ($0.key.uuidString, $0.value) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Payload(version: 4, title: title, production: production, entities: entities, references: references, scenes: scenes, frames: frames, characterLooks: rawLooks,
                                          automaticCharacterLookIDs: automaticCharacterLookIDs.isEmpty ? nil :
                                              automaticCharacterLookIDs.sorted { $0.uuidString < $1.uuidString }))
    }
    private struct Payload: Codable {
        var version: Int
        var title: String?
        var production: ProductionDetails?
        var entities: [StoryEntity]?
        var references: [ReferenceImage]?
        var scenes: [StoryScene]?
        var frames: [StoryboardFrame]
        var characterLooks: [String: JSONValue]?
        var automaticCharacterLookIDs: [UUID]?
    }
    func resolvedScene3D(for frame: StoryboardFrame) -> JSONValue? {
        guard let scene3D = frame.scene3D, var root = scene3D.objectValue else { return frame.scene3D }
        if let castArr = root["cast"]?.arrayValue {
            let updatedCast: [JSONValue] = castArr.map { item in
                guard var obj = item.objectValue else { return item }
                if let idStr = obj["id"]?.stringValue,
                   let uuid = UUID(uuidString: idStr),
                   let look = characterLooks[uuid] {
                    obj["look"] = look
                }
                return .object(obj)
            }
            root["cast"] = .array(updatedCast)
        }
        return .object(root)
    }
    func isImageStale(for frame: StoryboardFrame) -> Bool {
        guard frame.image != nil else { return false }
        if frame.preservesPanel == true, let rendered = frame.renderedDescription, rendered != frame.description { return true }
        guard frame.renderedKind != nil else { return false }
        guard let saved = frame.renderedSceneFingerprint, let scene = resolvedScene3D(for: frame) else { return true }
        return saved != scene.sceneFingerprint
    }

    func currentImage(for frame: StoryboardFrame) -> Data? {
        isImageStale(for: frame) ? nil : frame.image
    }

    func panelImage(for frame: StoryboardFrame, preview: Data?) -> Data? {
        if frame.preservesPanel == true { return frame.image ?? preview }
        let current = currentImage(for: frame)
        if frame.renderedKind == .scene3D { return preview ?? current }
        return current ?? preview
    }

    mutating func removeEntity(_ id: UUID) {
        guard let entity = entities.first(where: { $0.id == id }) else { return }
        let savedLook = characterLooks[id]
        let deletedID = id.uuidString
        for i in frames.indices {
            frames[i].description = frames[i].description.replacingOccurrences(of: EntityTokens.token(id), with: entity.name)
            if let scene3D = frames[i].scene3D {
                frames[i].scene3D = Self.detachCastMember(in: scene3D, id: deletedID, savedLook: savedLook)
            }
        }
        for i in scenes.indices where scenes[i].locationID == id { scenes[i].locationID = nil }
        characterLooks.removeValue(forKey: id)
        automaticCharacterLookIDs.remove(id)
        entities.removeAll { $0.id == id }; removeUnusedReferences()
    }
    mutating func mergeEntity(_ sourceID: UUID, into targetID: UUID) {
        guard sourceID != targetID, let source = entities.first(where: { $0.id == sourceID }),
              let targetIndex = entities.firstIndex(where: { $0.id == targetID }), entities[targetIndex].kind == source.kind else { return }
        let sourceStr = sourceID.uuidString
        let targetStr = targetID.uuidString
        for i in frames.indices {
            frames[i].description = frames[i].description.replacingOccurrences(of: EntityTokens.token(sourceID), with: EntityTokens.token(targetID))
            if let scene3D = frames[i].scene3D {
                frames[i].scene3D = Self.mergeCastMember(in: scene3D, from: sourceStr, into: targetStr)
            }
        }
        for i in scenes.indices where scenes[i].locationID == sourceID { scenes[i].locationID = targetID }
        if characterLooks[targetID] == nil, let sourceLook = characterLooks[sourceID] {
            characterLooks[targetID] = sourceLook
            if automaticCharacterLookIDs.contains(sourceID) { automaticCharacterLookIDs.insert(targetID) }
        }
        characterLooks.removeValue(forKey: sourceID)
        automaticCharacterLookIDs.remove(sourceID)
        for id in source.referenceIDs where !entities[targetIndex].referenceIDs.contains(id) { entities[targetIndex].referenceIDs.append(id) }
        if !source.description.isEmpty && !entities[targetIndex].description.contains(source.description) {
            entities[targetIndex].description += entities[targetIndex].description.isEmpty ? source.description : "\n" + source.description
        }
        entities.removeAll { $0.id == sourceID }
    }

    private static func remapScene3DStrings(_ value: JSONValue, from sourceID: String, to targetID: String) -> JSONValue {
        switch value {
        case .string(let raw):
            if raw == sourceID {
                return .string(targetID)
            }
            if raw.hasPrefix(sourceID + ".") {
                return .string(targetID + String(raw.dropFirst(sourceID.count)))
            }
            return value
        case .array(let items):
            return .array(items.map { remapScene3DStrings($0, from: sourceID, to: targetID) })
        case .object(let dict):
            return .object(dict.mapValues { remapScene3DStrings($0, from: sourceID, to: targetID) })
        default:
            return value
        }
    }

    private static func sanitizeSelfFacing(in castArray: [JSONValue]) -> [JSONValue] {
        castArray.map { item in
            guard var obj = item.objectValue,
                  let memberID = obj["id"]?.stringValue,
                  var facing = obj["facing"]?.objectValue,
                  let toward = facing["toward"]?.stringValue,
                  toward == memberID || toward.hasPrefix(memberID + ".") else {
                return item
            }
            facing["toward"] = .string("camera")
            facing.removeValue(forKey: "through")
            obj["facing"] = .object(facing)
            return .object(obj)
        }
    }

    private static func mergeCastMember(in scene3D: JSONValue, from sourceID: String, into targetID: String) -> JSONValue {
        guard var root = scene3D.objectValue else { return scene3D }
        if let castArr = root["cast"]?.arrayValue {
            let hasTarget = castArr.contains { $0.objectValue?["id"]?.stringValue == targetID }
            if hasTarget {
                var keptTarget = false
                let filtered = castArr.filter { item in
                    guard let memberID = item.objectValue?["id"]?.stringValue else { return true }
                    if memberID == sourceID { return false }
                    if memberID == targetID {
                        if keptTarget { return false }
                        keptTarget = true
                    }
                    return true
                }
                root["cast"] = .array(filtered)
            }
        }
        guard var remappedRoot = remapScene3DStrings(.object(root), from: sourceID, to: targetID).objectValue else {
            return scene3D
        }
        if let castArr = remappedRoot["cast"]?.arrayValue {
            remappedRoot["cast"] = .array(sanitizeSelfFacing(in: castArr))
        }
        return .object(remappedRoot)
    }

    private static func detachCastMember(in scene3D: JSONValue, id deletedID: String, savedLook: JSONValue?) -> JSONValue {
        guard var root = scene3D.objectValue,
              let castArr = root["cast"]?.arrayValue,
              castArr.contains(where: { $0.objectValue?["id"]?.stringValue == deletedID }) else {
            return scene3D
        }
        var existingIDs = Set(castArr.compactMap { $0.objectValue?["id"]?.stringValue })
        func nextUnnamedID() -> String {
            let base = "person"
            if existingIDs.insert(base).inserted { return base }
            var suffix = 2
            while !existingIDs.insert("\(base)-\(suffix)").inserted {
                suffix += 1
            }
            return "\(base)-\(suffix)"
        }

        let unnamedID = nextUnnamedID()
        let updatedCast: [JSONValue] = castArr.map { item in
            guard var obj = item.objectValue,
                  obj["id"]?.stringValue == deletedID else {
                return item
            }
            if let savedLook {
                obj["look"] = savedLook
            }
            obj["id"] = .string(unnamedID)
            return .object(obj)
        }
        root["cast"] = .array(updatedCast)
        return remapScene3DStrings(.object(root), from: deletedID, to: unnamedID)
    }
    mutating func removeUnusedReferences() {
        let used = Set(entities.flatMap(\.referenceIDs) + frames.flatMap(\.referenceIDs) + frames.flatMap(\.renderedReferenceIDs) + frames.flatMap { $0.history.flatMap(\.referenceIDs) })
        references.removeAll { !used.contains($0.id) }
    }
}
