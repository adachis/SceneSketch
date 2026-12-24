import SwiftUI

struct Scene3DInspector: View {
    @Binding var document: StoryboardDocument
    let frameIndex: Int
    @Binding var selectedItemID: String?
    let catalog: Scene3DCatalog
    let resolvedCamera: Scene3DDiagnostics.Camera?

    @State private var showAddProp = false
    @State private var propSearch = ""
    @State private var expandedLookIDs: Set<String>
    @State private var draftLens: Double?
    @State private var lensCommitTask: Task<Void, Never>?

    init(
        document: Binding<StoryboardDocument>,
        frameIndex: Int,
        selectedItemID: Binding<String?>,
        catalog: Scene3DCatalog,
        initialExpandedLookIDs: Set<String> = [],
        resolvedCamera: Scene3DDiagnostics.Camera? = nil
    ) {
        _document = document
        self.frameIndex = frameIndex
        _selectedItemID = selectedItemID
        self.catalog = catalog
        self.resolvedCamera = resolvedCamera
        _expandedLookIDs = State(initialValue: initialExpandedLookIDs)
    }

    private var frame: StoryboardFrame {
        document.frames[frameIndex]
    }

    private var sceneObject: [String: JSONValue] {
        frame.scene3D?.objectValue ?? [:]
    }

    private var castMembers: [[String: JSONValue]] {
        (sceneObject["cast"]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    private var propItems: [[String: JSONValue]] {
        (sceneObject["props"]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    private var currentSetID: String {
        sceneObject["set"]?.objectValue?["id"]?.stringValue ?? catalog.sets.first?.id ?? "set.bedroom_small"
    }

    private var cameraObject: [String: JSONValue] {
        sceneObject["camera"]?.objectValue ?? [:]
    }

    private var availableCharactersToAdd: [StoryEntity] {
        let present = Set(castMembers.compactMap { $0["id"]?.stringValue })
        return document.entities.filter { $0.kind == .character && !present.contains($0.id.uuidString) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()

            Text(L("3D scene"))
                .font(.headline)

            setSection
            castSection
            propsSection
            cameraSection
        }
    }

    private var setSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker(L("Set"), selection: Binding(
                    get: { currentSetID },
                    set: { updateSet($0) }
                )) {
                    ForEach(catalog.sets) { set in
                        Text(set.name).tag(set.id)
                    }
                }
                if sceneObject["set"]?["pinned"] == .bool(true) {
                    unpinButton(L("Unpin set")) { unpin("set") }
                }
            }
        }
    }

    private var castSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("Cast")).font(.subheadline.weight(.semibold))
                Spacer()
                if !availableCharactersToAdd.isEmpty {
                    Menu(L("Add")) {
                        ForEach(availableCharactersToAdd) { entity in
                            Button(entity.name) { addCastMember(entity) }
                        }
                    }
                }
            }

            if castMembers.isEmpty {
                Text(L("No characters in scene"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(castMembers.enumerated()), id: \.offset) { idx, member in
                        if let id = member["id"]?.stringValue {
                            castRow(index: idx, id: id, member: member)
                        }
                    }
                }
            }
        }
    }

    private func castRow(index: Int, id: String, member: [String: JSONValue]) -> some View {
        let isSelected = selectedItemID == id
        let name = Scene3DHelper.displayName(for: member, entities: document.entities)
        let currentPose = member["pose"]?.stringValue ?? "pose.stand_neutral"
        let currentHeld = heldPropID(in: member)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    selectedItemID = isSelected ? nil : id
                } label: {
                    HStack {
                        Text(name).fontWeight(.medium)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if member["pinned"] == .bool(true) {
                    unpinButton(L("Unpin %@", name)) { unpin("cast", at: index) }
                }
                Button {
                    removeCastMember(id: id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(L("Remove %@", name))
            }

            Picker(L("Pose"), selection: Binding(
                get: { currentPose },
                set: { updateCastPose(at: index, poseID: $0) }
            )) {
                if !catalog.poses.contains(where: { $0.id == currentPose }) {
                    Text(Scene3DHelper.humanLabel(currentPose, droppingPrefix: "pose.")).tag(currentPose)
                }
                ForEach(catalog.poseGroups, id: \.group) { group in
                    Section(group.label) {
                        ForEach(group.poses) { pose in
                            Text(pose.displayName).tag(pose.id)
                        }
                    }
                }
            }

            Picker(L("Held prop"), selection: Binding(
                get: { currentHeld },
                set: { updateCastHeldProp(at: index, propID: $0) }
            )) {
                Text(L("None")).tag("")
                ForEach(catalog.holdableProps) { prop in
                    Text(prop.displayName).tag(prop.id)
                }
            }

            DisclosureGroup(
                L("Look"),
                isExpanded: Binding(
                    get: { expandedLookIDs.contains(id) },
                    set: { expanded in
                        if expanded {
                            selectedItemID = id
                            expandedLookIDs.insert(id)
                        } else {
                            expandedLookIDs.remove(id)
                        }
                    }
                )
            ) {
                lookEditor(forCastID: id, member: member)
                    .padding(.top, 8)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isSelected ? 1.5 : 1)
        )
    }

    private func lookEditor(forCastID id: String, member: [String: JSONValue]) -> some View {
        let uuid = UUID(uuidString: id)
        let look = (uuid.flatMap { document.characterLooks[$0]?.objectValue }) ?? member["look"]?.objectValue ?? [:]

        let age = look["age"]?.intValue ?? 35
        let sex = look["sex"]?.stringValue ?? "female"
        let build = age <= 13 ? "average" : (look["build"]?.stringValue ?? "average")
        let hairObj = look["hair"]?.objectValue ?? [:]
        let hairStyle = hairObj["style"]?.stringValue ?? (sex == "female" ? "bob_inverted" : "short_textured")
        let hairColor = hairObj["color"]?.stringValue ?? "brown"
        let gray = look["gray"]?.stringValue ?? (age >= 60 ? "full" : (age >= 45 ? "temples" : "none"))
        let glasses: String = {
            if let str = look["glasses"]?.stringValue { return str }
            if look["glasses"]?.boolValue == true { return "rectangular" }
            return "none"
        }()
        let beard = look["beard"]?.stringValue ?? "none"
        let rawOutfit = (look["outfit"]?.stringValue ?? "tshirt_jeans").replacingOccurrences(of: "outfit.", with: "")
        let outfit = catalog.outfitStyles.contains(rawOutfit) ? rawOutfit : "tshirt_jeans"

        func updateLook(_ mutate: (inout [String: JSONValue]) -> Void) {
            var nextDoc = document
            var nextLook = look
            mutate(&nextLook)
            if let uuid, document.entities.contains(where: { $0.id == uuid }) {
                nextDoc.characterLooks[uuid] = .object(nextLook)
                nextDoc.automaticCharacterLookIDs.remove(uuid)
            }
            if var root = nextDoc.frames[frameIndex].scene3D?.objectValue,
               var cast = root["cast"]?.arrayValue,
               let index = cast.firstIndex(where: { $0["id"]?.stringValue == id }),
               var member = cast[index].objectValue {
                member["look"] = .object(nextLook)
                member["pinned"] = .bool(true)
                cast[index] = .object(member)
                root["cast"] = .array(cast)
                nextDoc.frames[frameIndex].scene3D = .object(root)
            }
            document = nextDoc
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L("Age"))
                Spacer()
                Text("\(age)").monospacedDigit()
                Button {
                    let next = max(4, age - 1)
                    updateLook { l in
                        l["age"] = .int(Int64(next))
                        if next <= 13 { l["build"] = .string("average") }
                        if next < 15 { l["beard"] = .string("none") }
                    }
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(age <= 4)
                .accessibilityLabel(L("Decrease age"))
                Button {
                    let next = min(90, age + 1)
                    updateLook { l in
                        l["age"] = .int(Int64(next))
                        if next <= 13 { l["build"] = .string("average") }
                        if next < 15 { l["beard"] = .string("none") }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(age >= 90)
                .accessibilityLabel(L("Increase age"))
            }

            Picker(L("Sex"), selection: Binding(
                get: { sex },
                set: { newSex in
                    updateLook { l in
                        l["sex"] = .string(newSex)
                        if newSex == "female" { l["beard"] = .string("none") }
                    }
                }
            )) {
                ForEach(Scene3DCatalog.sexes, id: \.self) { option in
                    Text(Scene3DHelper.humanLabel(option)).tag(option)
                }
            }

            Picker(L("Build"), selection: Binding(
                get: { build },
                set: { newBuild in updateLook { $0["build"] = .string(newBuild) } }
            )) {
                ForEach(Scene3DCatalog.builds, id: \.self) { option in
                    Text(Scene3DHelper.humanLabel(option)).tag(option)
                }
            }
            .disabled(age <= 13)

            Picker(L("Hair style"), selection: Binding(
                get: { hairStyle },
                set: { newStyle in
                    updateLook { l in
                        var h = l["hair"]?.objectValue ?? [:]
                        h["style"] = .string(newStyle)
                        if h["color"] == nil { h["color"] = .string(hairColor) }
                        l["hair"] = .object(h)
                    }
                }
            )) {
                Text(L("None")).tag("none")
                ForEach(catalog.hairStyles, id: \.self) { style in
                    Text(Scene3DHelper.humanLabel(style)).tag(style)
                }
            }

            Picker(L("Hair color"), selection: Binding(
                get: { hairColor },
                set: { newColor in
                    updateLook { l in
                        var h = l["hair"]?.objectValue ?? [:]
                        if h["style"] == nil { h["style"] = .string(hairStyle) }
                        h["color"] = .string(newColor)
                        l["hair"] = .object(h)
                    }
                }
            )) {
                ForEach(Scene3DCatalog.hairColors, id: \.self) { color in
                    Text(Scene3DHelper.humanLabel(color)).tag(color)
                }
            }

            Picker(L("Gray"), selection: Binding(
                get: { gray },
                set: { newGray in updateLook { $0["gray"] = .string(newGray) } }
            )) {
                ForEach(Scene3DCatalog.grayModes, id: \.self) { mode in
                    Text(Scene3DHelper.humanLabel(mode)).tag(mode)
                }
            }

            Picker(L("Glasses"), selection: Binding(
                get: { glasses },
                set: { newGlasses in updateLook { $0["glasses"] = .string(newGlasses) } }
            )) {
                ForEach(Scene3DCatalog.glassesOptions, id: \.self) { option in
                    Text(Scene3DHelper.humanLabel(option)).tag(option)
                }
            }

            Picker(L("Beard"), selection: Binding(
                get: { beard },
                set: { newBeard in updateLook { $0["beard"] = .string(newBeard) } }
            )) {
                ForEach(Scene3DCatalog.beardOptions, id: \.self) { option in
                    Text(Scene3DHelper.humanLabel(option)).tag(option)
                }
            }
            .disabled(sex != "male" || age < 15)

            Picker(L("Outfit"), selection: Binding(
                get: { outfit },
                set: { newOutfit in updateLook { $0["outfit"] = .string(newOutfit) } }
            )) {
                ForEach(catalog.outfitStyles, id: \.self) { style in
                    Text(Scene3DHelper.humanLabel(style)).tag(style)
                }
            }
        }
    }

    private var propsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("Props")).font(.subheadline.weight(.semibold))
                Spacer()
                Button(L("Add")) {
                    propSearch = ""
                    showAddProp = true
                }
                .popover(isPresented: $showAddProp) {
                    propPickerPopover
                }
            }

            if propItems.isEmpty {
                Text(L("No props in scene"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(propItems.enumerated()), id: \.offset) { idx, prop in
                        if let propID = prop["id"]?.stringValue {
                            let isSelected = selectedItemID == propID
                            let label = Scene3DHelper.humanLabel(propID, droppingPrefix: "prop.")
                            HStack(spacing: 8) {
                                Button {
                                    selectedItemID = isSelected ? nil : propID
                                } label: {
                                    HStack {
                                        Text(label)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if prop["pinned"] == .bool(true) {
                                    unpinButton(L("Unpin %@", label)) { unpin("props", at: idx) }
                                }
                                Button {
                                    removeProp(at: idx, id: propID)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(L("Remove %@", label))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isSelected ? 1.5 : 1)
                            )
                        }
                    }
                }
            }
        }
    }

    private var propPickerPopover: some View {
        let query = propSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = catalog.props.filter { prop in
            if query.isEmpty { return true }
            if prop.displayName.lowercased().contains(query) || prop.id.lowercased().contains(query) {
                return true
            }
            return (prop.tags ?? []).contains { $0.lowercased().contains(query) }
        }
        .sorted { $0.displayName < $1.displayName }

        return VStack(alignment: .leading, spacing: 10) {
            TextField(L("Search props"), text: $propSearch)
                .textFieldStyle(.roundedBorder)
            List(filtered) { prop in
                Button {
                    addProp(prop.id)
                    showAddProp = false
                } label: {
                    HStack {
                        Text(prop.displayName)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
        .padding(14)
        .frame(width: 280, height: 340)
    }

    private var cameraSection: some View {
        let camShot = Scene3DHelper.cameraShot(from: cameraObject["shot"]?.stringValue)
        let fromObj = cameraObject["from"]?.objectValue ?? [:]
        let isFree = Self.isFreeCamera(cameraObject)
        let currentSide = isFree
            ? "free"
            : (["front", "behind", "left", "right"].first { fromObj[$0] != nil } ?? "front")
        let cameraReading = resolvedCamera.flatMap { $0.requestedSide == currentSide ? $0 : nil }
        let displayedSide = cameraReading?.side ?? currentSide
        let currentSubject = fromObj[currentSide]?.stringValue
            ?? castMembers.first?["id"]?.stringValue
            ?? ""
        let currentHeight = fromObj["height"]?.stringValue ?? "eye"
        let storedLens = cameraObject["lens_mm"]?.doubleValue ?? 28
        let displayedLens = draftLens ?? min(85, max(18, storedLens))

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("Camera")).font(.subheadline.weight(.semibold))
                if cameraObject["pinned"] == .bool(true) {
                    unpinButton(L("Unpin camera")) { unpin("camera") }
                }
            }

            Picker(L("Shot size"), selection: Binding(
                get: { camShot },
                set: { updateCameraShot($0) }
            )) {
                ForEach(CameraShot.allCases) { shot in
                    Text(L(shot.rawValue)).tag(shot)
                }
            }

            if isFree || !castMembers.isEmpty {
                Picker(L("Side"), selection: Binding(
                    get: { displayedSide },
                    set: { newSide in
                        guard newSide != "free" else { return }
                        updateCameraFrom(side: newSide, subjectID: currentSubject, height: currentHeight)
                    }
                )) {
                    if isFree {
                        Text(L("Free")).tag("free")
                    }
                    Text(L("Front")).tag("front")
                    Text(L("Behind")).tag("behind")
                    Text(L("Left")).tag("left")
                    Text(L("Right")).tag("right")
                }
                if displayedSide != currentSide {
                    Text(cameraReading?.sideAdjustment == "inside_room"
                         ? L("Moved inside the room.")
                         : L("Moved to keep the subject in frame."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !isFree && !castMembers.isEmpty {
                Picker(L("Subject"), selection: Binding(
                    get: { currentSubject },
                    set: { updateCameraFrom(side: currentSide, subjectID: $0, height: currentHeight) }
                )) {
                    ForEach(Array(castMembers.enumerated()), id: \.offset) { _, member in
                        if let id = member["id"]?.stringValue {
                            Text(Scene3DHelper.displayName(for: member, entities: document.entities)).tag(id)
                        }
                    }
                }
            }

            if !isFree {
                Picker(L("Height"), selection: Binding(
                    get: { currentHeight },
                    set: { updateCameraFrom(side: currentSide, subjectID: currentSubject, height: $0) }
                )) {
                    Text(L("Eye")).tag("eye")
                    Text(L("Low")).tag("low")
                    Text(L("High")).tag("high")
                }
            }

            HStack(spacing: 8) {
                Text(L("Lens"))
                Slider(
                    value: Binding(
                        get: { displayedLens },
                        set: { newValue in
                            draftLens = newValue
                            lensCommitTask?.cancel()
                            lensCommitTask = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(150))
                                guard !Task.isCancelled else { return }
                                let finalLens = draftLens ?? newValue
                                lensCommitTask = nil
                                draftLens = nil
                                updateCameraLens(finalLens)
                            }
                        }
                    ),
                    in: 18...85,
                    step: 1,
                    onEditingChanged: { editing in
                        if !editing, let finalLens = draftLens {
                            lensCommitTask?.cancel()
                            lensCommitTask = nil
                            draftLens = nil
                            updateCameraLens(finalLens)
                        }
                    }
                )
                Text("\(Int(displayedLens.rounded())) mm")
                    .font(.callout)
                    .monospacedDigit()
                    .frame(minWidth: 48, alignment: .trailing)
            }
        }
        .onDisappear {
            lensCommitTask?.cancel()
            lensCommitTask = nil
            draftLens = nil
        }
    }

    // MARK: - Scene Mutations (each assigns `document` once for one undo step)

    private func unpinButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "pin.fill") }
            .buttonStyle(.borderless)
            .help(label)
            .accessibilityLabel(label)
    }

    private func unpin(_ key: String, at index: Int? = nil) {
        updateScene { root in
            if let index, var items = root[key]?.arrayValue, items.indices.contains(index), var item = items[index].objectValue {
                item.removeValue(forKey: "pinned")
                items[index] = .object(item)
                root[key] = .array(items)
            } else if index == nil, var item = root[key]?.objectValue {
                item.removeValue(forKey: "pinned")
                root[key] = .object(item)
            }
        }
    }

    private func updateScene(_ mutate: (inout [String: JSONValue]) -> Void) {
        var nextDoc = document
        var root = nextDoc.frames[frameIndex].scene3D?.objectValue ?? [:]
        mutate(&root)
        nextDoc.frames[frameIndex].scene3D = .object(root)
        document = nextDoc
    }

    private func updateSet(_ setID: String) {
        let newSet = catalog.set(for: setID)
        let validSpotIDs = Set((newSet?.spots ?? []).map(\.id))
        let fallbackSpot = newSet?.spots?.first?.id

        updateScene { root in
            var setObj = root["set"]?.objectValue ?? [:]
            setObj["id"] = .string(setID)
            setObj["pinned"] = .bool(true)
            root["set"] = .object(setObj)

            if let castArr = root["cast"]?.arrayValue {
                root["cast"] = .array(castArr.map { item in
                    guard var obj = item.objectValue,
                          let atObj = obj["at"]?.objectValue,
                          let spot = atObj["spot"]?.stringValue,
                          !validSpotIDs.contains(spot) else { return item }
                    if let fallbackSpot {
                        obj["at"] = .object(["spot": .string(fallbackSpot)])
                    } else {
                        obj["at"] = .object(["position": .array([.double(0), .double(0), .double(0)])])
                    }
                    return .object(obj)
                })
            }
        }
    }

    private func addCastMember(_ entity: StoryEntity) {
        var nextDoc = document
        if nextDoc.characterLooks[entity.id] == nil {
            let resolvedText = (try? EntityTokens.resolve(frame.description, entities: document.entities)) ?? frame.description
            nextDoc.characterLooks[entity.id] = Scene3DHelper.seedLook(for: entity, frameText: resolvedText + "\n" + frame.sourceText)
        }
        var root = nextDoc.frames[frameIndex].scene3D?.objectValue ?? [:]
        var castArr = root["cast"]?.arrayValue ?? []
        let usedSpots = Set(castArr.compactMap { $0.objectValue?["at"]?.objectValue?["spot"]?.stringValue })
        let spots = catalog.set(for: currentSetID)?.spots ?? []
        let freeSpot = spots.first(where: { !usedSpots.contains($0.id) })
        let atVal: JSONValue = freeSpot.map { .object(["spot": .string($0.id)]) }
            ?? .object(["position": .array([.double(Double(castArr.count) * 0.7), .double(0), .double(0)])])

        let idStr = entity.id.uuidString
        castArr.append(.object([
            "id": .string(idStr),
            "at": atVal,
            "facing": .object(["toward": .string("camera")]),
            "pose": .string("pose.stand_neutral"),
            "pinned": .bool(true),
        ]))
        root["cast"] = .array(castArr)
        nextDoc.frames[frameIndex].scene3D = .object(root)
        document = nextDoc
        selectedItemID = idStr
    }

    func removeCastMember(id: String) {
        updateScene { root in
            let updated = Scene3DHelper.removeCastMember(id, from: .object(root))
            root = updated.objectValue ?? root
        }
        if selectedItemID == id {
            selectedItemID = nil
        }
        if expandedLookIDs.contains(id) {
            expandedLookIDs.remove(id)
        }
    }

    private func updateCastPose(at index: Int, poseID: String) {
        updateScene { root in
            var castArr = root["cast"]?.arrayValue ?? []
            guard castArr.indices.contains(index), var obj = castArr[index].objectValue else { return }
            obj["pose"] = .string(poseID)
            obj["pinned"] = .bool(true)
            castArr[index] = .object(obj)
            root["cast"] = .array(castArr)
        }
    }

    private func heldPropID(in member: [String: JSONValue]) -> String {
        guard let hold = member["hold"]?.objectValue else { return "" }
        return hold["both"]?.stringValue ?? hold["right"]?.stringValue ?? hold["left"]?.stringValue ?? ""
    }

    private func updateCastHeldProp(at index: Int, propID: String) {
        updateScene { root in
            var castArr = root["cast"]?.arrayValue ?? []
            guard castArr.indices.contains(index), var obj = castArr[index].objectValue else { return }
            obj["pinned"] = .bool(true)
            if propID.isEmpty {
                obj.removeValue(forKey: "hold")
            } else {
                let handKey = catalog.prop(for: propID)?.holdable == "two_hands" ? "both" : "right"
                obj["hold"] = .object([handKey: .string(propID)])
            }
            castArr[index] = .object(obj)
            root["cast"] = .array(castArr)
        }
    }

    private func addProp(_ propID: String) {
        let spots = catalog.set(for: currentSetID)?.spots ?? []
        let usedSpots = Set(
            castMembers.compactMap { $0["at"]?.objectValue?["spot"]?.stringValue }
            + propItems.compactMap { $0["at"]?.objectValue?["spot"]?.stringValue }
        )
        let freeSpot = spots.first(where: { !usedSpots.contains($0.id) })
        let atVal: JSONValue = freeSpot.map { .object(["spot": .string($0.id)]) }
            ?? .object(["position": .array([.double(0), .double(0), .double(0)])])

        updateScene { root in
            var propsArr = root["props"]?.arrayValue ?? []
            propsArr.append(.object([
                "id": .string(propID),
                "at": atVal,
                "pinned": .bool(true),
            ]))
            root["props"] = .array(propsArr)
        }
        selectedItemID = propID
    }

    private func removeProp(at index: Int, id: String) {
        updateScene { root in
            var propsArr = root["props"]?.arrayValue ?? []
            if propsArr.indices.contains(index) {
                propsArr.remove(at: index)
            }
            root["props"] = .array(propsArr)
        }
        if selectedItemID == id {
            selectedItemID = nil
        }
    }

    static func isFreeCamera(_ camera: [String: JSONValue]) -> Bool {
        camera["from"]?.objectValue?["position"] != nil
    }

    static func applyingCameraShot(_ shot: CameraShot, to root: [String: JSONValue], castMembers: [[String: JSONValue]]) -> [String: JSONValue] {
        var nextRoot = root
        var cam = nextRoot["camera"]?.objectValue ?? [:]
        cam["shot"] = .string(Scene3DHelper.sceneShotString(for: shot))
        let intent = cam["side_intent"]?.stringValue
        if (intent == "pov" && shot != .pov) || (intent == "over_shoulder" && shot != .shoulder) {
            cam.removeValue(forKey: "side_intent")
            cam.removeValue(forKey: "pinned")
        }
        if shot != .pov {
            cam.removeValue(forKey: "through_opening")
            if intent == "pov" || cam["inside_vehicle"]?.boolValue == true {
                cam.removeValue(forKey: "outside_opening")
            }
        }
        if isFreeCamera(cam) {
            let existingDist = cam["from"]?.objectValue?["distance"]?.doubleValue ?? 2.6
            let existingHeight = cam["from"]?.objectValue?["height"]?.stringValue ?? "eye"
            if let subjectID = castMembers.first?["id"]?.stringValue, !subjectID.isEmpty {
                cam["from"] = .object([
                    "front": .string(subjectID),
                    "distance": .double(existingDist),
                    "height": .string(existingHeight),
                ])
                cam["look_at"] = .string("\(subjectID).head")
            } else {
                cam.removeValue(forKey: "from")
                cam.removeValue(forKey: "look_at")
            }
            cam.removeValue(forKey: "pinned")
        }
        nextRoot["camera"] = .object(cam)
        return nextRoot
    }

    static func applyingCameraFrom(side: String, subjectID: String, height: String, to root: [String: JSONValue]) -> [String: JSONValue] {
        var nextRoot = root
        var cam = nextRoot["camera"]?.objectValue ?? [:]
        let existingDist = cam["from"]?.objectValue?["distance"]?.doubleValue ?? 2.6
        if !subjectID.isEmpty {
            cam["from"] = .object([
                side: .string(subjectID),
                "distance": .double(existingDist),
                "height": .string(height),
            ])
            cam["look_at"] = .string("\(subjectID).head")
        } else {
            var fromObj = cam["from"]?.objectValue ?? [:]
            fromObj.removeValue(forKey: "position")
            fromObj["height"] = .string(height)
            cam["from"] = .object(fromObj)
        }
        cam.removeValue(forKey: "pinned")
        cam.removeValue(forKey: "side_intent")
        nextRoot["camera"] = .object(cam)
        return nextRoot
    }

    private func updateCameraShot(_ shot: CameraShot) {
        var nextDoc = document
        nextDoc.frames[frameIndex].shot = shot
        nextDoc.frames[frameIndex].hasExplicitShotSize = true
        let root = nextDoc.frames[frameIndex].scene3D?.objectValue ?? [:]
        var updated = Self.applyingCameraShot(shot, to: root, castMembers: castMembers)
        updated["camera"] = pinCamera(in: updated)
        nextDoc.frames[frameIndex].scene3D = .object(updated)
        document = nextDoc
    }

    private func updateCameraFrom(side: String, subjectID: String, height: String) {
        updateScene { root in
            root = Self.applyingCameraFrom(side: side, subjectID: subjectID, height: height, to: root)
            root["camera"] = pinCamera(in: root)
        }
    }

    private func pinCamera(in root: [String: JSONValue]) -> JSONValue {
        var camera = root["camera"]?.objectValue ?? [:]
        camera["pinned"] = .bool(true)
        return .object(camera)
    }

    static func applyingCameraLens(_ lensMM: Double, to root: [String: JSONValue],
                                   resolved camera: Scene3DDiagnostics.Camera?) -> [String: JSONValue] {
        var next = root
        var spec = root["camera"]?.objectValue ?? [:]
        spec["lens_mm"] = .int(Int64(min(85, max(18, lensMM.rounded()))))
        if let position = camera?.position, let target = camera?.target,
           position.count == 3, target.count == 3 {
            spec["from"] = .object(["position": .array(position.map(JSONValue.double))])
            spec["look_at"] = .array(target.map(JSONValue.double))
        }
        spec["pinned"] = .bool(true)
        next["camera"] = .object(spec)
        return next
    }

    private func updateCameraLens(_ lensMM: Double) {
        updateScene { root in
            root = Self.applyingCameraLens(lensMM, to: root, resolved: resolvedCamera)
        }
    }
}
