import SwiftUI
import UniformTypeIdentifiers

enum FrameViewMode: String, CaseIterable, Identifiable {
    case scene3D = "3D"
    case image = "Image"
    var id: String { rawValue }
}

extension EnvironmentValues {
    @Entry var initialFrameViewMode: FrameViewMode = .image
}

struct Scene3DPreviewKey: Equatable {
    let frameID: UUID
    let fingerprint: Data

    init?(frameID: UUID, scene: JSONValue) {
        guard let fingerprint = scene.sceneFingerprint else { return nil }
        self.frameID = frameID
        self.fingerprint = fingerprint
    }
}

@MainActor
@Observable
final class Scene3DPreviewScheduler {
    private struct Request {
        let key: Scene3DPreviewKey
        let scene: JSONValue
        let legacyRender: Data?
    }

    private struct Preview {
        let key: Scene3DPreviewKey
        let image: Data
    }

    private var previews: [UUID: Preview] = [:]
    @ObservationIgnored private var recentlyUsed: [UUID] = []
    @ObservationIgnored private var pending: [UUID: Request] = [:]
    @ObservationIgnored private var active: Scene3DPreviewKey?
    @ObservationIgnored private var workerTask: Task<Void, Never>?
    @ObservationIgnored private var workerToken = UUID()
    @ObservationIgnored private var lastRenderTime: ContinuousClock.Instant?
    private let clock = ContinuousClock()
    private let renderService: RenderService

    init(renderService: RenderService = .shared) { self.renderService = renderService }

    func image(for key: Scene3DPreviewKey) -> Data? {
        guard let preview = previews[key.frameID], preview.key == key else { return nil }
        markUsed(key.frameID)
        return preview.image
    }

    func store(_ image: Data, for key: Scene3DPreviewKey) {
        previews[key.frameID] = Preview(key: key, image: image)
        markUsed(key.frameID)
        if recentlyUsed.count > 64 {
            previews.removeValue(forKey: recentlyUsed.removeFirst())
        }
    }

    private func markUsed(_ frameID: UUID) {
        recentlyUsed.removeAll { $0 == frameID }
        recentlyUsed.append(frameID)
    }

    func retainFrames(_ frameIDs: Set<UUID>) {
        for id in recentlyUsed where !frameIDs.contains(id) {
            previews.removeValue(forKey: id)
        }
        recentlyUsed.removeAll { !frameIDs.contains($0) }
        pending = pending.filter { frameIDs.contains($0.key) }
        if let active, !frameIDs.contains(active.frameID) { self.active = nil }
    }

    func schedule(
        frameID: UUID, resolvedScene: JSONValue, legacyRender: Data? = nil,
        onImage: @escaping @MainActor (Scene3DPreviewKey, Data) -> Void
    ) {
        guard let key = Scene3DPreviewKey(frameID: frameID, scene: resolvedScene) else { return }
        if let image = image(for: key) {
            pending.removeValue(forKey: frameID)
            onImage(key, image)
            return
        }
        if active == key {
            pending.removeValue(forKey: frameID)
            return
        }
        pending[frameID] = Request(key: key, scene: resolvedScene, legacyRender: legacyRender)
        guard workerTask == nil else { return }

        let token = UUID()
        workerToken = token
        workerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.workerToken == token {
                    self.active = nil
                    self.workerTask = nil
                }
            }
            while !self.pending.isEmpty {
                do {
                    try Task.checkCancellation()
                    // Coalesce rapid edits and render at most twice a second.
                    if let last = self.lastRenderTime {
                        let remaining = Duration.milliseconds(500) - last.duration(to: self.clock.now)
                        if remaining > .zero { try await Task.sleep(for: remaining) }
                    }
                    guard let id = self.pending.keys.first,
                          let request = self.pending.removeValue(forKey: id) else { continue }
                    self.active = request.key
                    let png: Data
                    if let legacyRender = request.legacyRender,
                       let pencil = await Task.detached(priority: .utility, operation: {
                           try? SceneDrawOver.pencilImage(legacyRender)
                       }).value {
                        png = pencil
                    } else {
                        png = try await self.renderService.render3DPreview(scene3D: request.scene)
                    }
                    try Task.checkCancellation()
                    self.lastRenderTime = self.clock.now
                    guard self.active == request.key else { continue }
                    self.active = nil
                    onImage(request.key, png)
                } catch is CancellationError {
                    return
                } catch {
                    self.active = nil
                }
            }
        }
    }

    func cancelAll() {
        previews.removeAll()
        recentlyUsed.removeAll()
        pending.removeAll()
        active = nil
        workerToken = UUID()
        workerTask?.cancel()
        workerTask = nil
    }
}

struct FrameEditor: View {
    @Binding var document: StoryboardDocument
    let frameID: UUID
    let busy: Bool
    let status: String
    @Binding var showHistory: Bool
    let generate: () -> Void
    var drawOverAvailable = false
    var catalogInstalledOverride: Bool? = nil
    var previewImage: Data? = nil
    var layoutInProgress = false
    var layoutStatus: String? = nil
    var layoutError: String? = nil
    var needsLayoutModel = false
    var downloadLayoutModel: () -> Void = {}
    var onDescriptionCommit: () -> Void = {}

    @State private var insertion: UUID?
    @State private var showReferences = false
    @State private var importing = false
    @State private var message = ""
    @State private var removing: UUID?

    @State private var viewMode: FrameViewMode = .image
    @State private var tool: SceneEditorTool = .arrange
    @State private var selectedItemID: String?
    @State private var diagnostics: Scene3DDiagnostics?
    @State private var models = ModelManager.shared
    @State private var activity = RuntimeActivity.shared
    @Environment(\.initialFrameViewMode) private var initialViewMode
    private var index: Int? { document.frames.firstIndex { $0.id == frameID } }
    private var context: StoryContext? { index.flatMap { try? StoryContext(frame: document.frames[$0], document: document) } }

    private var resolvedScene: JSONValue? {
        guard let index else { return nil }
        return document.resolvedScene3D(for: document.frames[index])
    }

    private var blockingMessages: [String] {
        guard let diagnostics, let resolvedScene else { return [] }
        return Scene3DHelper.blockingMessages(from: diagnostics, scene: resolvedScene, entities: document.entities)
    }

    var body: some View {
        if let index {
            let frame = document.frames[index]
            let catalogReady = catalogInstalledOverride ?? models.catalog3DInstalled
            let hasScene3D = frame.scene3D != nil

            HSplitView {
                VStack(spacing: 0) {
                    if hasScene3D && catalogReady {
                        editorStage(frame: frame)
                    } else if catalogReady {
                        setupStage(frame: frame)
                    } else {
                        FrameImage(data: document.panelImage(for: frame, preview: previewImage))
                            .padding(24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    HStack {
                        Text(status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        Spacer()
                        if busy { ProgressView().controlSize(.small) }
                    }
                    .frame(height: 46)
                    .padding(.horizontal, 18)
                }
                .frame(minWidth: 360)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        TextField(L("Shot title"), text: $document.frames[index].title)
                            .font(.title2)
                            .textFieldStyle(.plain)
                        HStack {
                            Toggle(L("Approved"), isOn: $document.frames[index].approved)
                                .toggleStyle(.checkbox)
                                .disabled(document.currentImage(for: frame) == nil)
                            Spacer()
                            Button(L("History…")) { showHistory = true }
                                .disabled(document.frames[index].image == nil)
                        }
                        if document.isImageStale(for: frame), frame.renderedKind == .drawOver || frame.preservesPanel == true {
                            Text(L("Drawing is out of date")).font(.callout).foregroundStyle(.secondary)
                        }
                        if hasScene3D && catalogReady {
                            generationButton(frame: frame, sceneAvailable: true)
                        }
                        Picker(L("Scene"), selection: $document.frames[index].sceneID) {
                            ForEach(document.scenes) { Text($0.title).tag(Optional($0.id)) }
                        }
                        Picker(L("Camera"), selection: Binding(
                            get: { document.frames[index].shot },
                            set: { size in
                                var next = document
                                next.frames[index].shot = size
                                next.frames[index].hasExplicitShotSize = true
                                document = next
                            }
                        )) {
                            ForEach(CameraShot.allCases) { Text(L($0.rawValue)).tag($0) }
                        }
                        HStack {
                            Text(L("Description")).font(.headline)
                            Spacer()
                            Menu {
                                ForEach(EntityKind.allCases) { kind in
                                    Section(L(kind.label)) {
                                        ForEach(document.entities.filter { $0.kind == kind }) { entity in
                                            Button(entity.name) { insertion = entity.id }
                                        }
                                    }
                                }
                            } label: {
                                Label(L("Insert"), systemImage: "at")
                            }
                            .disabled(document.entities.isEmpty)
                        }
                        TokenTextEditor(text: $document.frames[index].description, entities: document.entities,
                                        insertion: $insertion, onCommit: onDescriptionCommit)
                            .frame(minHeight: 140)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                        if layoutInProgress {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(layoutStatus ?? L("Laying out 3D scene…")).font(.callout)
                            }
                        } else if needsLayoutModel {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(L("Install a layout model to create 3D scenes.")).font(.callout)
                                Button(L("Download layout model"), action: downloadLayoutModel)
                                    .disabled(!models.canManage)
                            }
                        } else if let layoutError {
                            Text(layoutError).font(.callout).foregroundStyle(.secondary)
                        }
                        Button { showReferences.toggle() } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(L("References"))
                                    Spacer()
                                    Text("\(context?.references.count ?? 0) / \(StoryContext.referenceLimit)").monospacedDigit()
                                    Image(systemName: "chevron.down")
                                }
                                ProgressView(value: Double(context?.references.count ?? 0), total: Double(StoryContext.referenceLimit))
                                if let c = context, c.missingSelectionCount > 0 {
                                    Text(L("Additional images: %@", String(c.missingSelectionCount)))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showReferences) {
                            referencePicker(index).padding(16).frame(width: 380, height: 420)
                        }
                        Button(L("Add shot reference…")) { importing = true }
                            .disabled(document.frames[index].referenceIDs.count >= 3)
                        DisclosureGroup(L("Shot details")) {
                            VStack(spacing: 9) {
                                TextField(L("Shot number (automatic if empty)"), text: $document.frames[index].details.number)
                                TextField(L("Lens"), text: $document.frames[index].details.lens)
                                TextField(L("Duration"), text: $document.frames[index].details.duration)
                                TextField(L("Camera movement"), text: $document.frames[index].details.movement)
                                TextField(L("Dialogue"), text: $document.frames[index].details.dialogue, axis: .vertical).lineLimit(2...5)
                                TextField(L("Production notes"), text: $document.frames[index].details.notes, axis: .vertical).lineLimit(2...5)
                            }.padding(.top, 8)
                        }
                        if !message.isEmpty {
                            Text(message).font(.caption).foregroundStyle(.secondary)
                        }
                        if !document.frames[index].sourceText.isEmpty {
                            DisclosureGroup(L("Screenplay source")) {
                                ScrollView {
                                    Text(document.frames[index].sourceText).font(.caption).textSelection(.enabled)
                                }.frame(maxHeight: 90)
                            }
                        }
                        if hasScene3D && catalogReady {
                            Scene3DInspector(
                                document: $document,
                                frameIndex: index,
                                selectedItemID: $selectedItemID,
                                catalog: Scene3DCatalogStore.shared.current(),
                                resolvedCamera: diagnostics?.camera
                            )
                            .padding(.top, 4)
                        }
                        if (!hasScene3D || !catalogReady) && !layoutInProgress && !needsLayoutModel {
                            generationButton(frame: frame, sceneAvailable: false)
                        }
                    }
                    .padding(20)
                }
                .frame(minWidth: 310, idealWidth: 350, maxWidth: 400)
                .disabled(busy)
            }
            .onAppear { viewMode = initialViewMode }
            .onChange(of: frameID) {
                selectedItemID = nil
                diagnostics = nil
                viewMode = initialViewMode
            }
            .sheet(isPresented: $showHistory) { RenderHistoryView(document: $document, frameID: frameID) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
                do {
                    let urls = try result.get(); let remaining = 3-document.frames[index].referenceIDs.count
                    guard urls.count <= remaining else { message = L("Choose up to %@ more shot reference images.", String(remaining)); return }
                    let images = try urls.map { url in
                        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try ReferenceImages.importFile(url)
                    }
                    document.references.append(contentsOf: images); document.frames[index].referenceIDs.append(contentsOf: images.map(\.id))
                    document.frames[index].selectedReferenceIDs = nil; message = L("Reference images added.")
                } catch { message = L("The images couldn’t be added.  Choose PNG, JPEG, or HEIC files under 50 MB.") }
            }
            .confirmationDialog(L("Remove this shot reference?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                Button(L("Remove reference"), role: .destructive) { if let id = removing { document.frames[index].referenceIDs.removeAll { $0 == id }; document.removeUnusedReferences() }; removing = nil }
            }
        }
    }

    private func generationButton(frame: StoryboardFrame, sceneAvailable: Bool) -> some View {
        Button {
            if sceneAvailable { viewMode = .image }
            generate()
        } label: {
            Label(generationLabel(frame: frame, sceneAvailable: sceneAvailable), systemImage: "pencil.and.outline")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!sceneAvailable && frame.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func generationLabel(frame: StoryboardFrame, sceneAvailable: Bool) -> String {
        if busy { return L("Generating…") }
        if sceneAvailable {
            if !drawOverAvailable { return L("Render pencil panel") }
            return frame.renderedKind == .drawOver ? L("Redraw panel") : L("Draw over 3D scene")
        }
        return frame.image == nil ? L("Generate frame") : L("Generate another")
    }

    @ViewBuilder
    private func editorStage(frame: StoryboardFrame) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Picker(L("View"), selection: $viewMode) {
                    Text(L("3D")).tag(FrameViewMode.scene3D)
                    Text(L("Image")).tag(FrameViewMode.image)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)

                Spacer()

                if viewMode == .scene3D {
                    Picker(L("Tool"), selection: $tool) {
                        ForEach(SceneEditorTool.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)

            if viewMode == .scene3D, let resolvedScene {
                SceneEditorWebView(
                    frameID: frameID,
                    scene: resolvedScene,
                    tool: tool,
                    selectedID: selectedItemID,
                    suspended: activity.isModelJobActive,
                    onChange: { updatedScene, _ in
                        applyWebViewChange(updatedScene)
                    },
                    onSelect: { id in
                        selectedItemID = id
                    },
                    onDiagnostics: { diag in
                        diagnostics = diag
                    }
                )
                .id(frameID)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FrameImage(data: document.panelImage(for: frame, preview: previewImage))
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !blockingMessages.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(blockingMessages, id: \.self) { problem in
                        Text(problem)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private func setupStage(frame: StoryboardFrame) -> some View {
        if layoutInProgress || needsLayoutModel {
            FrameImage(data: document.panelImage(for: frame, preview: previewImage))
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if document.currentImage(for: frame) != nil || previewImage != nil {
            VStack(spacing: 12) {
                FrameImage(data: document.panelImage(for: frame, preview: previewImage))
                Button(L("Set up 3D scene")) {
                    setupScene3D()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Rectangle()
                .fill(.quaternary.opacity(0.4))
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    Button(L("Set up 3D scene")) {
                        setupScene3D()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func setupScene3D() {
        guard let index else { return }
        let catalog = Scene3DCatalogStore.shared.current()
        let result = Scene3DHelper.createInitialScene(for: document.frames[index], in: document, catalog: catalog)
        var nextDoc = document
        for (id, look) in result.seededLooks {
            if nextDoc.characterLooks[id] == nil {
                nextDoc.characterLooks[id] = look
            }
        }
        nextDoc.frames[index].scene3D = result.scene
        document = nextDoc
        viewMode = .scene3D
    }

    private func applyWebViewChange(_ updatedScene: JSONValue) {
        guard let index else { return }
        var cleaned = updatedScene
        if var root = updatedScene.objectValue {
            let old = document.frames[index].scene3D
            if old?["set"]?["pinned"] == .bool(true), var set = root["set"]?.objectValue {
                set["pinned"] = .bool(true)
                root["set"] = .object(set)
            }
            if let castArr = root["cast"]?.arrayValue {
                let people = old?["cast"]?.arrayValue ?? []
                root["cast"] = .array(castArr.map { item in
                    guard var obj = item.objectValue, let id = obj["id"]?.stringValue else { return item }
                    obj["name"] = people.first { $0["id"]?.stringValue?.lowercased() == id.lowercased() }?["name"]
                    if let uuid = UUID(uuidString: id), document.characterLooks[uuid] != nil { obj.removeValue(forKey: "look") }
                    return .object(obj)
                })
            }
            cleaned = .object(root)
        }
        var nextDoc = document
        nextDoc.frames[index].scene3D = cleaned
        document = nextDoc
    }

    private func referencePicker(_ index: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text(L("Images for this frame")).font(.headline); Spacer(); Button(L("Auto")) { document.frames[index].selectedReferenceIDs = nil } }
            if let c = context {
                Text(L("%@ of %@ selected", String(c.references.count), String(StoryContext.referenceLimit))).font(.caption)
                List(c.availableReferences) { reference in
                    HStack {
                        Toggle(isOn: Binding(get: { context?.references.contains(where: { $0.id == reference.id }) ?? false }, set: { on in
                            var ids = context?.references.map(\.id) ?? []
                            if on && ids.count < StoryContext.referenceLimit { ids.append(reference.id) } else if !on { ids.removeAll { $0 == reference.id } }
                            document.frames[index].selectedReferenceIDs = ids
                        })) { HStack { ReferenceThumbnail(image: reference.image).frame(width: 52, height: 48); VStack(alignment: .leading) { Text(reference.kind == nil ? L("Reference images") : reference.label); Text(reference.image.name).font(.caption).foregroundStyle(.secondary) } } }
                        .disabled(c.references.count >= StoryContext.referenceLimit && !c.references.contains(where: { $0.id == reference.id }))
                        if document.frames[index].referenceIDs.contains(reference.id) { Button { removing = reference.id } label: { Image(systemName: "trash") }.buttonStyle(.plain) }
                    }
                }
            }
        }
    }
}
