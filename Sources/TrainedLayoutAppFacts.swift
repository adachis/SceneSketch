import CryptoKit
import Foundation

enum TrainedLayoutAppFacts {
    private static let timeCues: [(String, String)] = [
        (#"\b(?:dawn|daybreak|sunrise|first light|(?:the )?sun (?:comes? up|rises?|rising))\b"#, "dawn"),
        (#"\b(?:dusk|sunset|sundown|twilight)\b"#, "dusk"),
        (#"\b(?:night|nighttime|midnight|after dark|moonlight)\b"#, "night"),
        (#"\bevening\b"#, "evening"),
        (#"\b(?:day|daytime|daylight|noon|midday|afternoon|morning)\b"#, "day"),
    ]

    private static let darkTimes: Set<String> = ["night", "evening", "dusk", "dawn", "midnight"]

    private static func detectedTime(in text: String) -> String? {
        let lower = text.lowercased()
        return timeCues.first { SceneLayoutRules.matches($0.0, lower) }?.1
    }

    private static func allowedOutfits(for period: ProductionPeriod) -> (allowed: Set<String>, fallback: String) {
        switch period {
        case .modern:
            return (Set(Scene3DCatalog.empty.outfitStyles), "tshirt_jeans")
        case .period:
            return (["pelts_tunic", "pajamas", "suit", "cardigan", "dress", "overalls", "button_slacks", "uniform"], "button_slacks")
        case .fantasy:
            return (["pelts_tunic"], "pelts_tunic")
        }
    }

    private static func applyPeriod(_ look: [String: JSONValue], period: ProductionPeriod) -> [String: JSONValue] {
        var updated = look
        let (allowed, fallback) = allowedOutfits(for: period)
        if let outfit = updated["outfit"]?.stringValue, allowed.contains(outfit) {
            return updated
        }
        updated["outfit"] = .string(fallback)
        return updated
    }

    private static func normalizedRoleKey(_ text: String) -> String {
        let stripped = text
            .replacingOccurrences(of: #"\s*\([^)]*\)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)^(?:a|an|the|another)\s+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.normalizedName
    }

    private static func deterministicUnlistedID(group: UUID, key: String, index: Int) -> UUID {
        let digest = Array(SHA256.hash(data: Data("\(group.uuidString)/unlisted/\(key)/\(index)".utf8)).prefix(16))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        ))
    }

    private static func remapCastReferences(
        in root: inout [String: JSONValue],
        castList: inout [[String: JSONValue]],
        map: [String: String],
        skipPinnedCast: Bool
    ) {
        guard !map.isEmpty else { return }
        for idx in castList.indices {
            if skipPinnedCast && castList[idx]["pinned"] == .bool(true) { continue }
            if case .object(var facing) = castList[idx]["facing"],
               let toward = facing["toward"]?.stringValue,
               let mapped = map[toward.lowercased()] {
                facing["toward"] = .string(mapped)
                castList[idx]["facing"] = .object(facing)
            }
        }
        if case .object(var cam) = root["camera"],
           !(skipPinnedCast && cam["pinned"] == .bool(true)) {
            func remapRef(_ raw: String) -> String {
                let parts = raw.split(separator: ".", maxSplits: 1)
                guard let first = parts.first, let mapped = map[String(first).lowercased()] else { return raw }
                return parts.count > 1 ? mapped + "." + String(parts[1]) : mapped
            }
            if let lookAt = cam["look_at"]?.stringValue {
                cam["look_at"] = .string(remapRef(lookAt))
            }
            if case .object(var frm) = cam["from"] {
                for key in ["behind", "front", "left", "right"] {
                    if let val = frm[key]?.stringValue, let mapped = map[val.lowercased()] {
                        frm[key] = .string(mapped)
                    }
                }
                cam["from"] = .object(frm)
            }
            if let tight = cam["tight_subject"]?.stringValue, let mapped = map[tight.lowercased()] {
                cam["tight_subject"] = .string(mapped)
            }
            root["camera"] = .object(cam)
        }
    }

    private static func isAlias(_ candidate: String, for entityName: String) -> Bool {
        if candidate == entityName { return true }
        let parts = entityName.split(separator: " ").map(String.init)
        return parts.count > 1 && (parts.first == candidate || parts.last == candidate)
    }

    static func apply(
        to snapped: [String: JSONValue],
        frame: StoryboardFrame,
        document: StoryboardDocument,
        storyScene: StoryScene?,
        action: String,
        catalog: Scene3DCatalog,
        previousSceneCast: [JSONValue],
        accumulatedLooks: [UUID: JSONValue],
        protectedCast: Set<UUID>,
        castByFrame: [UUID: Set<UUID>] = [:]
    ) -> (scene: [String: JSONValue], resolvedLooks: [UUID: JSONValue]) {
        var root = snapped
        // Strip model-generated pin flags before merging any user pins from the existing frame.
        if case .object(var setObj) = root["set"] {
            setObj.removeValue(forKey: "pinned")
            root["set"] = .object(setObj)
        }
        if case .object(var camObj) = root["camera"] {
            camObj.removeValue(forKey: "pinned")
            root["camera"] = .object(camObj)
        }
        if case .array(let propsArr) = root["props"] {
            root["props"] = .array(propsArr.map { val in
                guard var obj = val.objectValue else { return val }
                obj.removeValue(forKey: "pinned")
                return .object(obj)
            })
        }
        if case .array(let castArr) = root["cast"] {
            root["cast"] = .array(castArr.map { val in
                guard var obj = val.objectValue else { return val }
                obj.removeValue(forKey: "pinned")
                return .object(obj)
            })
        }
        let period = document.production.period ?? .modern
        let group = frame.sceneID ?? frame.id
        let existing = frame.scene3D.map { Scene3DHelper.canonicalizeCastIDs($0, lowercase: true) }

        // 1. Apply set period & heading night/day when description doesn't specify time
        if case .object(var setObj) = root["set"] {
            setObj["period"] = .string(period.rawValue)
            let heading = SceneLayoutRules.sceneHeading(storyScene)
            if detectedTime(in: action) == nil, let headingTime = detectedTime(in: heading) {
                setObj["time"] = .string(headingTime)
                if darkTimes.contains(headingTime) {
                    if let light = setObj["lights"]?.stringValue, ["daylight", "morning_sun"].contains(light) {
                        setObj.removeValue(forKey: "lights")
                    }
                } else {
                    if let light = setObj["lights"]?.stringValue,
                       ["moonlight", "dark_powercut", "night_dash", "streetlight_night"].contains(light) {
                        setObj.removeValue(forKey: "lights")
                    }
                }
            }
            root["set"] = .object(setObj)
        }

        // 2. Gather library characters & deterministic DescriptionCast entities for unlisted cast
        let linked = Set(EntityTokens.mentioned(frame.description, entities: document.entities).map(\.id))
        let named = Set(ShotEnrichmentPolicy.charactersInText(action, entities: document.entities).map(\.normalizedName))
        let explicitCast = castByFrame[frame.id]
        let knownLibrary = document.entities.filter { entity in
            entity.kind == .character && (explicitCast?.contains(entity.id)
                ?? ((linked.contains(entity.id) || named.contains(entity.name.normalizedName)) &&
                    DescriptionCast.presentMention(of: entity.name, in: action) != nil))
        }
        var expectedAll = DescriptionCast.characters(in: action, detected: [], known: knownLibrary, group: group)
        expectedAll += DescriptionCast.missingPossessors(in: action, placed: expectedAll, group: group)
        let knownIDs = Set(knownLibrary.map(\.id))
        let unlistedEntities = expectedAll.filter { !knownIDs.contains($0.id) }

        // 3. Match generated cast members to library characters and stable unlisted IDs
        var usedLibrary = Set<UUID>()
        var usedUnlisted = Set<UUID>()
        var newLooks: [UUID: JSONValue] = [:]
        var idRemap: [String: String] = [:]
        var castList = (root["cast"]?.arrayValue ?? []).compactMap { $0.objectValue }
        var roleOccurrences: [String: Int] = [:]

        for idx in castList.indices {
            var member = castList[idx]
            let rawID = member["id"]?.stringValue ?? ""
            let rawName = member["name"]?.stringValue ?? rawID
            let nameNorm = normalizedRoleKey(rawName)
            let idNorm = normalizedRoleKey(rawID)

            var matchedEntity: StoryEntity? = nil
            var isLibrary = false

            if let uuid = UUID(uuidString: rawID), let lib = knownLibrary.first(where: { $0.id == uuid && !usedLibrary.contains($0.id) }) {
                matchedEntity = lib
                isLibrary = true
            } else if let lib = knownLibrary.first(where: { !usedLibrary.contains($0.id) && ($0.name.normalizedName == nameNorm || $0.name.normalizedName == idNorm) }) {
                matchedEntity = lib
                isLibrary = true
            } else if let lib = knownLibrary.first(where: { !usedLibrary.contains($0.id) && (isAlias(nameNorm, for: $0.name.normalizedName) || isAlias(idNorm, for: $0.name.normalizedName)) }) {
                matchedEntity = lib
                isLibrary = true
            } else if let uuid = UUID(uuidString: rawID), let unlisted = unlistedEntities.first(where: { $0.id == uuid && !usedUnlisted.contains($0.id) }) {
                matchedEntity = unlisted
            } else if let unlisted = unlistedEntities.first(where: {
                !usedUnlisted.contains($0.id) && (normalizedRoleKey($0.name) == nameNorm || normalizedRoleKey($0.name) == idNorm)
            }) {
                matchedEntity = unlisted
            } else if let unlisted = unlistedEntities.first(where: {
                !usedUnlisted.contains($0.id) && !nameNorm.isEmpty &&
                (nameNorm.split(separator: " ").last.map(String.init) == normalizedRoleKey($0.name) ||
                 normalizedRoleKey($0.name).split(separator: " ").last.map(String.init) == nameNorm)
            }) {
                matchedEntity = unlisted
            } else {
                let remainingUnlisted = unlistedEntities.filter { !usedUnlisted.contains($0.id) }
                let genSex = member["look"]?["sex"]?.stringValue?.lowercased()
                let sexMatched = remainingUnlisted.filter { entity in
                    guard let genSex else { return true }
                    return entity.description.lowercased().contains(genSex)
                }
                if sexMatched.count == 1 && castList.count == unlistedEntities.count + knownLibrary.count {
                    matchedEntity = sexMatched[0]
                }
            }

            let targetID: UUID
            let resolvedLook: JSONValue
            if let entity = matchedEntity {
                targetID = entity.id
                if isLibrary {
                    usedLibrary.insert(entity.id)
                    member["name"] = .string(entity.name)
                    if let saved = document.characterLooks[entity.id],
                       !(document.automaticCharacterLookIDs.contains(entity.id) && !protectedCast.contains(entity.id)) {
                        resolvedLook = saved
                    } else if let acc = accumulatedLooks[entity.id] {
                        resolvedLook = acc
                    } else if !entity.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        resolvedLook = SceneLayoutRules.look(for: entity, period: period)
                    } else if let existingSaved = document.characterLooks[entity.id] {
                        resolvedLook = existingSaved
                    } else if case .object(let genLook) = member["look"] {
                        resolvedLook = .object(applyPeriod(genLook, period: period))
                    } else {
                        resolvedLook = SceneLayoutRules.look(for: entity, period: period)
                    }
                } else {
                    usedUnlisted.insert(entity.id)
                    if let saved = document.characterLooks[entity.id] ?? accumulatedLooks[entity.id] {
                        resolvedLook = saved
                    } else if let prev = previousSceneCast.first(where: {
                        $0["id"]?.stringValue?.lowercased() == entity.id.uuidString.lowercased()
                    })?["look"] {
                        resolvedLook = prev
                    } else if case .object(let genLook) = member["look"] {
                        resolvedLook = .object(applyPeriod(genLook, period: period))
                    } else {
                        resolvedLook = SceneLayoutRules.look(for: entity, period: period)
                    }
                }
            } else {
                let roleKey = nameNorm.isEmpty ? "person" : nameNorm
                let occ = roleOccurrences[roleKey, default: 0]
                roleOccurrences[roleKey] = occ + 1
                targetID = deterministicUnlistedID(group: group, key: roleKey, index: occ)
                if let saved = document.characterLooks[targetID] ?? accumulatedLooks[targetID] {
                    resolvedLook = saved
                } else if let prev = previousSceneCast.first(where: {
                    $0["id"]?.stringValue?.lowercased() == targetID.uuidString.lowercased() ||
                    normalizedRoleKey($0["name"]?.stringValue ?? "") == roleKey
                })?["look"] {
                    resolvedLook = prev
                } else if case .object(let genLook) = member["look"] {
                    resolvedLook = .object(applyPeriod(genLook, period: period))
                } else {
                    resolvedLook = .object(["age": .int(35), "sex": .string("male"), "outfit": .string(allowedOutfits(for: period).fallback)])
                }
            }

            let targetStr = targetID.uuidString.lowercased()
            if !rawID.isEmpty, rawID.lowercased() != targetStr {
                idRemap[rawID.lowercased()] = targetStr
            }
            member["id"] = .string(targetStr)
            member["look"] = resolvedLook
            newLooks[targetID] = resolvedLook
            castList[idx] = member
        }

        // Remap cast IDs in facing.toward and camera fields
        remapCastReferences(in: &root, castList: &castList, map: idRemap, skipPinnedCast: false)
        root["cast"] = .array(castList.map(JSONValue.object))

        // 4. Preserve pinned set, cast, props, and camera
        if existing?["set"]?["pinned"] == .bool(true), let pinnedSet = existing?["set"] {
            root["set"] = pinnedSet
        }

        let oldSet = existing?["set"]?["id"]?.stringValue.flatMap(catalog.set(for:))
        let newSetID = root["set"]?["id"]?.stringValue
        let pinnedCast = Scene3DHelper.pinnedMembers(in: existing, list: "cast").map { member -> JSONValue in
            guard let oldSet, oldSet.id != newSetID,
                  var fields = member.objectValue,
                  let origin = SceneLayoutBlocking.position(member["at"], in: oldSet.spots ?? []),
                  let facing = member["facing"]?["toward"]?.stringValue, facing.hasPrefix("spot:") else {
                return member
            }
            let mark = String(facing.dropFirst("spot:".count))
            let target = SceneLayoutBlocking.position(.object(["spot": .string(mark)]), in: oldSet.spots ?? [])
            let direction = target.flatMap { SceneLayoutBlocking.direction(from: origin, to: $0) }
            fields["facing"] = direction.map(SceneLayoutBlocking.facing) ?? .object(["yaw": .double(0)])
            return .object(fields)
        }
        if !pinnedCast.isEmpty {
            var updatedCast = (root["cast"]?.arrayValue ?? []).compactMap { $0.objectValue }
            var pinnedRemap: [String: String] = [:]
            for pinned in pinnedCast {
                guard let pid = pinned["id"]?.stringValue?.lowercased() else { continue }
                let pname = normalizedRoleKey(pinned["name"]?.stringValue ?? "")
                if let matchIdx = updatedCast.firstIndex(where: {
                    $0["id"]?.stringValue?.lowercased() == pid ||
                    (!pname.isEmpty && normalizedRoleKey($0["name"]?.stringValue ?? "") == pname)
                }) {
                    if let oldID = updatedCast[matchIdx]["id"]?.stringValue?.lowercased(), oldID != pid {
                        pinnedRemap[oldID] = pid
                    }
                    if let obj = pinned.objectValue {
                        updatedCast[matchIdx] = obj
                    }
                } else if let obj = pinned.objectValue {
                    updatedCast.append(obj)
                }
                if let uuid = UUID(uuidString: pid), let look = pinned["look"] {
                    newLooks[uuid] = look
                }
            }
            remapCastReferences(in: &root, castList: &updatedCast, map: pinnedRemap, skipPinnedCast: true)
            root["cast"] = .array(updatedCast.map(JSONValue.object))
        }

        let pinnedProps = Scene3DHelper.pinnedMembers(in: existing, list: "props")
        if !pinnedProps.isEmpty {
            var updatedProps = (root["props"]?.arrayValue ?? []).compactMap { $0.objectValue }
            for pinned in pinnedProps {
                guard let pObj = pinned.objectValue else { continue }
                let pid = pObj["id"]?.stringValue
                if let replaceIdx = updatedProps.firstIndex(where: { $0["id"]?.stringValue == pid && $0["pinned"] != .bool(true) }) {
                    updatedProps[replaceIdx] = pObj
                } else {
                    updatedProps.append(pObj)
                }
            }
            root["props"] = .array(updatedProps.map(JSONValue.object))
        }

        if existing?["camera"]?["pinned"] == .bool(true), let pinnedCam = existing?["camera"] {
            root["camera"] = pinnedCam
            if let pinnedFocus = existing?["focus"] {
                root["focus"] = pinnedFocus
            }
        }

        return (root, newLooks)
    }
}
