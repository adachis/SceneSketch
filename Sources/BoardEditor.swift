import SwiftUI
import AppKit
import PDFKit
import UniformTypeIdentifiers

struct BoardEditor: View {
    @Binding private var storedDocument: StoryboardDocument
    private let renderService: RenderService

    init(document: Binding<StoryboardDocument>, importDescription: ImportDescription = ImportDescription(), renderService: RenderService = .shared, previewScheduler: Scene3DPreviewScheduler? = nil) {
        _storedDocument = document
        self.renderService = renderService
        _importDescription = State(initialValue: importDescription)
        _previews = State(initialValue: previewScheduler ?? Scene3DPreviewScheduler(renderService: renderService))
    }
    private var trackedDocument: Binding<StoryboardDocument> {
        Binding(get: { document }, set: { value in
            importDescription.documentChanged(value)
            storedDocument = value
        })
    }

    private var document: StoryboardDocument {
        get {
            _ = openingLayoutRevision
            return storedDocument.openingLayouts.applying(to: storedDocument)
        }
        nonmutating set { DocumentEditing.apply(newValue, to: trackedDocument, undoManager: undoManager) }
    }
    private var documentBinding: Binding<StoryboardDocument> {
        Binding(get: { document }, set: { DocumentEditing.apply($0, to: trackedDocument, undoManager: undoManager) })
    }
    @Environment(\.undoManager) private var undoManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appearsActive) private var appearsActive
    private var selectedShotTextColor: Color {
        Color(nsColor: appearsActive ? .alternateSelectedControlTextColor : .unemphasizedSelectedTextColor)
    }
    @State private var selectedIDs = Set<UUID>()
    private var selectedID: UUID? {
        get { selectedIDs.count == 1 ? selectedIDs.first : nil }
        nonmutating set { selectedIDs = Set(newValue.map { [$0] } ?? []) }
    }
    @State private var collapsedScenes = Set<UUID>()
    @State private var sceneID: UUID?
    @State private var busy = false
    @State private var stopRequested = false
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var showDelete = false
    @State private var deleteScene = false
    @State private var showLibrary = false
    @State private var importingScript = false
    @State private var importingScene3D = false
    @State private var draft: ScreenplayDraft?
    @State private var importDescription: ImportDescription
    @State private var previews: Scene3DPreviewScheduler
    private struct LayoutProgress: Equatable {
        let current: Int
        let total: Int
        let paused: Bool
        var tryCurrent: Int? = nil
        var tryTotal: Int? = nil

        var text: String {
            if paused { return L("Waiting to lay out 3D scenes…") }
            if let tryCurrent, let tryTotal {
                return L("Building the scene: %@ of %@", String(tryCurrent), String(tryTotal))
            }
            return L("Laying out shot %@ of %@…", String(current), String(total))
        }
    }

    @State private var layoutTask: Task<Void, Never>?
    @State private var layoutProgress: LayoutProgress?
    @State private var pendingLayout = Set<UUID>()
    @State private var activeLayout = Set<UUID>()
    @State private var layoutErrors: [UUID: String] = [:]
    @State private var descriptionEdits: [UUID: Task<Void, Never>] = [:]
    @State private var importLayoutWait = Set<UUID>()
    @State private var openingLayoutIDs = Set<UUID>()
    @State private var openingLayoutRevision = 0
    @State private var pendingImageFallback = Set<UUID>()
    @State private var pendingDrawOvers = Set<UUID>()
    @State private var layoutPanels = Set<UUID>()
    @State private var showExport = false
    @State private var printTask: Task<Void, Never>?
    @State private var printWarning: String?
    @State private var showProduction = false
    @State private var showSetup = false
    @State private var showHistory = false
    @State private var showRecovery = false
    @State private var filter = ShotFilter.all
    @State private var recoverySession = UUID()
    @State private var recoveryTask: Task<Void, Never>?
    @State private var recoveryWarning = ""
    @State private var models = ModelManager.shared
    @AppStorage(SceneDrawOver.preferenceKey) private var automaticDrawOver = SceneDrawOver.defaultEnabled
    @AppStorage("hasOfferedModelSetup") private var hasOfferedModelSetup = false
    @AppStorage("interfaceLanguage") private var interfaceLanguage = ""
    private var selectedIndex: Int? { document.frames.firstIndex { $0.id == selectedID } }
    private var selectedFrames: [StoryboardFrame] { document.frames.filter { selectedIDs.contains($0.id) } }
    private var currentSceneID: UUID? {
        if !selectedFrames.isEmpty {
            return Set(selectedFrames.compactMap(\.sceneID)).count == 1 ? selectedFrames.first?.sceneID : nil
        }
        return sceneID ?? document.scenes.first?.id
    }

    var body: some View {
        VStack(spacing: 8) {
            board
            boardStatus
        }
        .frame(minWidth: 1060, minHeight: 700)
        .environment(\.locale, Locale(identifier: Localization.code))
        .environment(\.layoutDirection, Localization.isRightToLeft ? .rightToLeft : .leftToRight)
        .id(interfaceLanguage)
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    Button(L("Add shot"), action: addFrame)
                    Button(L("Add scene"), action: addScene)
                    Button(L("Duplicate shot"), action: duplicateFrame).disabled(selectedIndex == nil)
                } label: { Label(L("Add"), systemImage: "plus") }.disabled(busy)
                Button { showLibrary = true } label: { Label(L("Story Library"), systemImage: "person.2.crop.square.stack") }.disabled(busy)
                Button { importingScript = true } label: { Label(L("Import screenplay"), systemImage: "doc.badge.arrow.up") }.disabled(busy)
                Button { showExport = true } label: { Label(L("Export"), systemImage: "square.and.arrow.up") }.disabled(busy)
                Menu {
                    Button(L("Production details…")) { showProduction = true }
                    Button(L("Model setup…")) { showSetup = true }
                    Button(L("Recover storyboard…")) { showRecovery = true }
                    Divider()
                    Button(L("Generate this scene")) { generate(ids: document.frames.filter { $0.sceneID == currentSceneID }.map(\.id)) }
                    Button(L("Generate missing images")) { generate(ids: document.frames.filter { $0.sceneID == currentSceneID && document.currentImage(for: $0) == nil }.map(\.id)) }
                    Button(L("Render history…")) { showHistory = true }.disabled(selectedIndex.flatMap { document.frames[$0].image } == nil)
                    Button(L("Export selected image…"), action: exportImage).disabled(selectedIndex.map { !canExportImage(document.frames[$0]) } ?? true)
                    Button(L("Export 3D scene…"), action: exportScene3D).disabled(selectedIndex.flatMap { document.frames[$0].scene3D } == nil)
                    Divider()
                    Button(models.catalog3DInstalled ? L("Lay out 3D scenes") : L("Download 3D catalog…")) { requestLayout(ids: Set(document.frames.map(\.id))) }
                        .disabled(layoutTask != nil || document.frames.isEmpty)
                    Button(L("Lay out again")) {
                        if let selectedID { requestLayout(ids: [selectedID]) }
                    }.disabled(layoutTask != nil || selectedID == nil)
                    Button(L("Attach 3D scene…")) { importingScene3D = true }.disabled(selectedIndex == nil)
                    Button(L("Remove 3D scene"), role: .destructive, action: removeScene3D).disabled(selectedIndex.flatMap { document.frames[$0].scene3D } == nil)
                    Divider()
                    Button(L("Delete selected shot"), role: .destructive) { showDelete = true }.disabled(selectedIndex == nil)
                    Button(L("Delete this scene…"), role: .destructive) { deleteScene = true }.disabled(currentSceneID == nil)
                } label: { Label(L("Scene actions"), systemImage: "ellipsis.circle") }.disabled(busy)
                if busy { Button(stopRequested ? L("Stopping…") : L("Stop after frame")) { stopRequested = true }.disabled(stopRequested) }
            }
        }
        .onAppear {
            if selectedIDs.isEmpty { selectedID = document.frames.first?.id }; sceneID = document.scenes.first?.id
            let missing = document.frames.filter { $0.scene3D == nil && !$0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            openingLayoutIDs = Set(missing.map(\.id))
            requestLayout(ids: openingLayoutIDs, automatic: true)
            if !hasOfferedModelSetup && !models.requiredReady && !models.catalog3DInstalled { hasOfferedModelSetup = true; showSetup = true }
        }
        .onDisappear {
            importDescription.cancel()
            importLayoutWait.removeAll()
            layoutTask?.cancel()
            pendingLayout.removeAll()
            pendingImageFallback.removeAll()
            descriptionEdits.values.forEach { $0.cancel() }
            descriptionEdits.removeAll()
            previews.cancelAll()
            printTask?.cancel()
            recoveryTask?.cancel()
        }
        .onChange(of: selectedID, initial: true) { schedulePreviews() }
        .onChange(of: models.catalog3DInstalled) { _, available in
            if available {
                pendingImageFallback.removeAll()
                pendingLayout.formUnion(document.frames.filter { $0.scene3D == nil }.map(\.id))
                startLayout()
            }
            schedulePreviews()
        }
        .onChange(of: models.layoutModelLabel) { startLayout() }
        .onChange(of: models.drawingReady) { startImageFallback() }
        .onChange(of: models.isWorking) {
            if !models.isWorking {
                startLayout()
                startImageFallback()
                schedulePreviews()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in models.refresh() }
        .focusedSceneValue(\.boardCommands, BoardCommandContext(available: availableCommands, perform: perform))
        .onChange(of: storedDocument) { previous, snapshot in
            observeDescriptions(from: previous, to: snapshot)
            previews.retainFrames(Set(document.frames.filter { $0.scene3D != nil }.map(\.id)))
            schedulePreviews()
            importDescription.documentChanged(snapshot)
            let valid = Set(snapshot.frames.filter { filter.includes($0) }.map(\.id))
            let previousSelection = selectedIDs
            selectedIDs.formIntersection(valid)
            if (!previousSelection.isEmpty || previous.frames.isEmpty) && selectedIDs.isEmpty {
                selectedID = snapshot.frames.first(where: { filter.includes($0) })?.id
            }
            recoveryTask?.cancel()
            let session = recoverySession
            recoveryTask = Task {
                do {
                    try await Task.sleep(for: .seconds(2))
                    try await RecoveryStorage.shared.save(snapshot, session: session)
                    recoveryWarning = ""
                } catch is CancellationError {} catch { recoveryWarning = L("Recovery snapshot couldn’t be saved.  Save your storyboard with File > Save.") }
            }
        }
        .onChange(of: filter) { _, value in
            selectedIDs.formIntersection(Set(document.frames.filter { value.includes($0) }.map(\.id)))
            if selectedIDs.isEmpty {
                selectedID = document.frames.first(where: { value.includes($0) })?.id
            }
        }
        .sheet(isPresented: $showRecovery) { RecoveryView { value in document = value; selectedID = value.frames.first?.id; sceneID = value.scenes.first?.id } }
        .overlay(alignment: .bottom) { if !recoveryWarning.isEmpty { Text(recoveryWarning).padding(8).background(.regularMaterial) } }
        .sheet(isPresented: $showExport) { ExportView(document: documentBinding, renderService: renderService) }
        .sheet(isPresented: $showProduction) { ProductionDetailsView(details: documentBinding.production) }
        .sheet(isPresented: $showSetup) { ModelSetupView() }
        .sheet(isPresented: $showLibrary) { LibraryEditor(document: documentBinding) }
        .sheet(item: $draft, onDismiss: {
            if importDescription.progress == nil {
                Task { await renderService.releaseUnusedEnrichment() }
            }
        }) { value in
            ImportReview(draft: value) { approved, describe in
                let (updated, imported) = approved.incorporating(into: document)
                if describe { importLayoutWait.formUnion(imported.frames.map(\.id)) }
                document = updated; selectedID = document.frames.last?.id; sceneID = document.scenes.last?.id
                if describe {
                    importDescription.enqueue(imported, document: trackedDocument, undoManager: undoManager, service: renderService) { ids in
                        importLayoutWait.subtract(ids)
                        requestLayout(ids: ids, automatic: true)
                    }
                } else {
                    Task { await renderService.releaseUnusedEnrichment() }
                }
                status = L("Imported scenes: %@. Shots: %@.", String(approved.scenes.count), String(approved.frames.count))
            }
        }
        .fileImporter(isPresented: $importingScript, allowedContentTypes: [.pdf, .plainText, .xml, UTType(filenameExtension: "fountain") ?? .plainText, UTType(filenameExtension: "fdx") ?? .xml]) { result in
            do { importScript(try result.get()) } catch { errorMessage = L("The screenplay couldn’t be opened.") }
        }
        .fileImporter(isPresented: $importingScene3D, allowedContentTypes: [.json]) { result in
            do { try attachScene3D(try result.get()) } catch { errorMessage = L("The 3D scene file couldn’t be opened.") }
        }
        .alert(L("Couldn’t complete the action"), isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) { Button(L("OK")) { errorMessage = nil } } message: { Text(errorMessage ?? L("Please try again.")) }
        .confirmationDialog(L("Delete this shot and its image?"), isPresented: $showDelete, titleVisibility: .visible) {
            Button(L("Delete shot"), role: .destructive) {
                guard let index = selectedIndex else { return }
                let preservedScene = currentSceneID; document.frames.remove(at: index); document.removeUnusedReferences(); sceneID = preservedScene; selectedID = document.frames.first(where: { $0.sceneID == preservedScene })?.id
            }
        }
        .confirmationDialog(L("Delete this scene and all its shots?"), isPresented: $deleteScene, titleVisibility: .visible) {
            Button(L("Delete scene"), role: .destructive) {
                let id = currentSceneID
                document.frames.removeAll { $0.sceneID == id }; document.scenes.removeAll { $0.id == id }; document.removeUnusedReferences()
                selectedID = document.frames.first?.id; sceneID = document.scenes.first?.id
            }
        }
    }

    private var board: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                TextField(L("Story title"), text: documentBinding.title).font(.headline).textFieldStyle(.plain).padding(16)
                Picker(L("Filter shots"), selection: $filter) { ForEach(ShotFilter.allCases) { Text(L($0.rawValue)).tag($0) } }
                    .labelsHidden().accessibilityLabel(L("Filter shots")).padding(.horizontal, 12).padding(.bottom, 8)
                List(selection: $selectedIDs) {
                    ForEach(document.scenes) { scene in
                        Section(isExpanded: Binding(get: { !collapsedScenes.contains(scene.id) }, set: { if $0 { collapsedScenes.remove(scene.id) } else { collapsedScenes.insert(scene.id) } })) {
                            ForEach(document.frames.filter { $0.sceneID == scene.id && filter.includes($0) }) { frame in
                                HStack(spacing: 9) {
                                    FrameImage(data: document.panelImage(for: frame, preview: cachedPreview(for: frame))).frame(width: 70, height: 40).clipped().cornerRadius(4)
                                    Text(frame.title)
                                        .foregroundColor(selectedIDs.contains(frame.id) ? selectedShotTextColor : (colorScheme == .dark ? .white : nil))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                    if frame.approved { Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).accessibilityLabel(L("Approved")) }
                                }.padding(.vertical, 4).tag(frame.id)
                                    .contextMenu {
                                        Button(models.catalog3DInstalled ? L("Lay out again") : L("Download 3D catalog…")) { requestLayout(ids: [frame.id]) }
                                            .disabled(busy || layoutTask != nil)
                                    }
                            }
                            .onMove { source, destination in moveFrames(sceneID: scene.id, source: source, destination: destination) }
                        } header: {
                            Button { sceneID = scene.id; selectedID = nil } label: {
                                HStack { Text(scene.title).lineLimit(2); Spacer(); Text(filter == .all ? "\(document.frames.filter { $0.sceneID == scene.id }.count)" : "\(document.frames.filter { $0.sceneID == scene.id && filter.includes($0) }.count) / \(document.frames.filter { $0.sceneID == scene.id }.count)").monospacedDigit() }
                                    .padding(.trailing, 8)
                                    .padding(.bottom, 8)
                            }.buttonStyle(.plain).foregroundColor(colorScheme == .dark ? .white : nil).contextMenu {
                                Button(L("Edit scene")) { sceneID = scene.id; selectedID = nil }
                                Button(L("Move scene up")) { moveScene(scene.id, offset: -1) }
                                Button(L("Move scene down")) { moveScene(scene.id, offset: 1) }
                            }
                        }
                    }
                }.disabled(busy)
                if selectedIDs.count > 1 { selectionFooter }
            }.navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 340)
        } detail: {
            if selectedIDs.count > 1 {
                selectionDetails
            } else if let index = selectedIndex {
                let id = document.frames[index].id
                FrameEditor(
                    document: documentBinding,
                    frameID: document.frames[index].id,
                    busy: busy,
                    status: status,
                    showHistory: $showHistory,
                    generate: { generate(ids: [id], drawOver: true) },
                    drawOverAvailable: models.drawingReady && SceneDrawOver.canDraw,
                    previewImage: cachedPreview(for: document.frames[index]),
                    layoutInProgress: activeLayout.contains(document.frames[index].id) ||
                        pendingLayout.contains(document.frames[index].id) && models.layoutModelLabel != nil && models.catalog3DInstalled,
                    layoutStatus: activeLayout.contains(document.frames[index].id) ? layoutProgress?.text : nil,
                    layoutError: layoutErrors[document.frames[index].id],
                    needsLayoutModel: models.catalog3DInstalled && models.layoutModelLabel == nil && pendingLayout.contains(document.frames[index].id),
                    downloadLayoutModel: { models.install([.enrichment]) },
                    onDescriptionCommit: { commitDescription(id) }
                )
                .id(document.frames[index].id)
            } else if let sceneIndex = document.scenes.firstIndex(where: { $0.id == currentSceneID }) {
                sceneEditor(sceneIndex)
            } else { ContentUnavailableView(L("Add a scene to begin"), systemImage: "rectangle.stack") }
        }
    }

    private func cachedPreview(for frame: StoryboardFrame) -> Data? {
        guard frame.renderedKind == .scene3D || storedDocument.currentImage(for: frame) == nil,
              let scene = document.resolvedScene3D(for: frame),
              let key = Scene3DPreviewKey(frameID: frame.id, scene: scene) else { return nil }
        return previews.image(for: key)
    }

    private func schedulePreviews() {
        guard models.catalog3DInstalled, !models.isWorking else { return }
        for frame in document.frames
        where cachedPreview(for: frame) == nil &&
            (frame.renderedKind == .scene3D || storedDocument.isImageStale(for: frame) ||
                ((frame.id == selectedID || frame.scene3DOrigin == .automatic) && frame.image == nil)) {
            guard let scene = document.resolvedScene3D(for: frame) else { continue }
            let legacyRender = frame.renderedKind == .scene3D ? document.currentImage(for: frame) : nil
            previews.schedule(frameID: frame.id, resolvedScene: scene, legacyRender: legacyRender, onImage: acceptPreview)
        }
    }

    private func acceptPreview(key: Scene3DPreviewKey, image: Data) {
        var next = document
        guard let index = next.frames.firstIndex(where: { $0.id == key.frameID }),
              let scene = next.resolvedScene3D(for: next.frames[index]),
              Scene3DPreviewKey(frameID: key.frameID, scene: scene) == key else { return }
        previews.store(image, for: key)
        guard !openingLayoutIDs.contains(key.frameID), !next.frames[index].approved,
              next.frames[index].canAccept3DPreview,
              next.frames[index].image != nil || layoutPanels.contains(key.frameID),
              next.frames[index].renderedSceneFingerprint != key.fingerprint else { return }

        // DocumentEditing captured the scene and approval change in one undo step.
        next.frames[index].updatePreviewImage(image, fingerprint: key.fingerprint, kind: .pencil)
        layoutPanels.remove(key.frameID)
        storedDocument = next
    }

    @ViewBuilder private var boardStatus: some View {
        if layoutProgress != nil || importDescription.progress != nil || importDescription.failure != nil || printTask != nil ||
            printWarning != nil || (selectedIndex == nil && !status.isEmpty) {
            VStack(alignment: .leading, spacing: 8) {
                if printTask != nil {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text(L("Preparing storyboard for printing…"))
                        Spacer(minLength: 8)
                        Button(L("Cancel print")) { printTask?.cancel() }
                    }
                }
                if let printWarning {
                    HStack(spacing: 12) {
                        ScrollView {
                            Text(printWarning).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 70)
                        Button(L("Dismiss")) { self.printWarning = nil }
                    }
                }
                if selectedIndex == nil && !status.isEmpty {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
                if let progress = layoutProgress {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(progress.current - 1), total: Double(progress.total))
                            .accessibilityLabel(L("3D layout progress"))
                            .frame(width: 100)
                        Text(progress.text)
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                        Spacer(minLength: 8)
                        Button(L("Cancel layout")) { pendingLayout.removeAll(); layoutTask?.cancel() }
                    }
                }
                if let progress = importDescription.progress {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(progress.current - 1), total: Double(progress.total))
                            .accessibilityLabel(L("Shot description progress"))
                            .frame(width: 100)
                        Text(progress.paused
                             ? L("Shot descriptions paused for rendering")
                             : L("Describing shot %@ of %@…", String(progress.current), String(progress.total)))
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                        Spacer(minLength: 8)
                        Button(L("Cancel description")) {
                            importDescription.cancel()
                            let ids = importLayoutWait
                            importLayoutWait.removeAll()
                            requestLayout(ids: ids, automatic: true)
                        }
                    }
                } else if let failure = importDescription.failure {
                    Text(failure).font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
    }

    private var selectionFooter: some View {
        HStack {
            Text(L("%@ shots selected", String(selectedIDs.count))).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(L("Merge"), action: mergeSelectedShots)
                .disabled(busy || !document.canMergeShots(selectedIDs))
                .help(L("Merge selected shots"))
        }.padding(12)
    }
    private var selectionDetails: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("%@ shots selected", String(selectedIDs.count))).font(.title2.bold())
            Text(document.canMergeShots(selectedIDs)
                 ? L("Merge combines descriptions, source text, references, and shot details.  The first shot’s title and camera are kept, and every rendered image stays in history.")
                 : L("Select shots in one scene to merge."))
                .foregroundStyle(.secondary)
            List(selectedFrames) { frame in Text(frame.title) }
        }.padding(24)
    }
    private func sceneEditor(_ index: Int) -> some View {
        Form {
            TextField(L("Scene"), text: documentBinding.scenes[index].title)
            Picker(L("Location"), selection: documentBinding.scenes[index].locationID) {
                Text(L("None")).tag(Optional<UUID>.none)
                ForEach(document.entities.filter { $0.kind == .location }) { Text($0.name).tag(Optional($0.id)) }
            }
            TextField(L("Scene notes"), text: documentBinding.scenes[index].synopsis, axis: .vertical).lineLimit(4...8)
            HStack {
                Button(L("Add shot"), action: addFrame)
                Button(L("Generate scene")) { generate(ids: document.frames.filter { $0.sceneID == document.scenes[index].id }.map(\.id)) }
            }
            if !document.scenes[index].sourceText.isEmpty { DisclosureGroup(L("Screenplay source")) { Text(document.scenes[index].sourceText).textSelection(.enabled) } }
        }.formStyle(.grouped).disabled(busy)
    }
    private func addFrame() {
        if document.scenes.isEmpty { addScene() }
        let id = currentSceneID ?? sceneID ?? document.scenes.first?.id
        let frame = StoryboardFrame(title: L("Shot %@", String(document.frames.filter { $0.sceneID == id }.count + 1)), sceneID: id)
        document.frames.append(frame); selectedID = frame.id
    }
    private func addScene() {
        let scene = StoryScene(title: L("Scene %@", String(document.scenes.count + 1)))
        document.scenes.append(scene); sceneID = scene.id; selectedID = nil
    }
    private func moveScene(_ id: UUID, offset: Int) {
        guard let index = document.scenes.firstIndex(where: { $0.id == id }), document.scenes.indices.contains(index+offset) else { return }
        document.scenes.swapAt(index, index+offset)
    }
    private func moveFrames(sceneID: UUID, source: IndexSet, destination: Int) {
        guard filter == .all else { return }
        var local = document.frames.filter { $0.sceneID == sceneID }; local.move(fromOffsets: source, toOffset: destination)
        var iterator = local.makeIterator()
        for i in document.frames.indices where document.frames[i].sceneID == sceneID { if let next = iterator.next() { document.frames[i] = next } }
    }
    private func canRender(_ frame: StoryboardFrame) -> Bool {
        !frame.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (frame.scene3D != nil && models.catalog3DInstalled)
    }

    private var availableCommands: Set<BoardAction> {
        if busy { return stopRequested ? [] : [.stop] }
        if showLibrary || showExport || showProduction || showSetup || showRecovery || showHistory || importingScript || importingScene3D || showDelete || deleteScene || draft != nil { return [] }
        var result: Set<BoardAction> = [.library, .addShot, .addScene, .importScript, .export, .production, .setup, .recover]
        if currentSceneID != nil { result.formUnion([.renderScene, .renderMissing]) }
        if !document.frames.isEmpty && printTask == nil { result.insert(.print) }
        if document.canMergeShots(selectedIDs) { result.insert(.merge) }
        if !document.frames.isEmpty { result.formUnion([.previous, .next]) }
        if selectedIndex != nil {
            result.formUnion([.duplicate, .delete, .attachScene3D])
            if let i = selectedIndex, document.frames[i].scene3D != nil {
                result.insert(.removeScene3D)
                result.insert(.exportScene3D)
            }
            if let i = selectedIndex, canRender(document.frames[i]) { result.insert(.render) }
            if let i = selectedIndex, document.frames[i].image != nil {
                result.insert(.history)
                if document.currentImage(for: document.frames[i]) != nil { result.insert(.approve) }
            }
        }
        return result
    }
    private func perform(_ action: BoardAction) {
        guard availableCommands.contains(action) else { return }
        switch action {
        case .library: showLibrary = true
        case .addShot: addFrame()
        case .addScene: addScene()
        case .duplicate: duplicateFrame()
        case .merge: mergeSelectedShots()
        case .importScript: importingScript = true
        case .export: showExport = true
        case .print: printStoryboard()
        case .exportScene3D: exportScene3D()
        case .production: showProduction = true
        case .setup: showSetup = true
        case .recover: showRecovery = true
        case .render: if let selectedID { generate(ids: [selectedID], drawOver: true) }
        case .renderScene: generate(ids: document.frames.filter { $0.sceneID == currentSceneID }.map(\.id))
        case .renderMissing: generate(ids: document.frames.filter { $0.sceneID == currentSceneID && document.currentImage(for: $0) == nil }.map(\.id))
        case .stop: stopRequested = true
        case .previous: navigate(-1)
        case .next: navigate(1)
        case .approve:
            if let i = selectedIndex, document.currentImage(for: document.frames[i]) != nil {
                document.frames[i].approved.toggle()
            }
        case .history: showHistory = true
        case .attachScene3D: importingScene3D = true
        case .removeScene3D: removeScene3D()
        case .delete: showDelete = true
        }
    }
    private func navigate(_ offset: Int) {
        let frames = document.scenes.flatMap { scene in document.frames.filter { $0.sceneID == scene.id && filter.includes($0) } }
        guard !frames.isEmpty else { return }
        let current = frames.firstIndex(where: { $0.id == selectedID }) ?? 0
        let next = max(0, min(frames.count - 1, current + offset))
        selectedID = frames[next].id
        if let scene = frames[next].sceneID { collapsedScenes.remove(scene) }
    }
    private func duplicateFrame() {
        guard let i = selectedIndex else { return }
        let copy = document.frames[i].duplicated()
        document.frames.insert(copy, at: i + 1); selectedID = copy.id
        filter = .all
    }
    private func mergeSelectedShots() {
        guard !busy else { return }
        var next = document
        guard let id = next.mergeShots(selectedIDs) else { return }
        DocumentEditing.apply(next, to: trackedDocument, undoManager: undoManager, name: L("Merge shots"))
        filter = .all
        selectedID = id
    }
    private func attachScene3D(_ url: URL) throws {
        guard let frameID = selectedID else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let scene = Scene3DHelper.deduplicateIDs(in: try JSONValue.decodeObject(from: data))
        DocumentEditing.setScene3D(scene, for: frameID, in: trackedDocument, undoManager: undoManager)
        status = L("3D scene attached.")
    }

    private func removeScene3D() {
        guard let frameID = selectedID else { return }
        DocumentEditing.setScene3D(nil, for: frameID, in: trackedDocument, undoManager: undoManager)
        status = L("3D scene removed.")
    }

    private func observeDescriptions(from previous: StoryboardDocument, to next: StoryboardDocument) {
        let old = Dictionary(uniqueKeysWithValues: previous.frames.map { ($0.id, $0) })
        let live = Set(next.frames.map(\.id))
        for id in Set(descriptionEdits.keys).subtracting(live) {
            descriptionEdits.removeValue(forKey: id)?.cancel()
        }
        pendingLayout.formIntersection(live)
        pendingImageFallback.formIntersection(live)
        layoutPanels.formIntersection(live)
        openingLayoutIDs.formIntersection(live)
        layoutErrors = layoutErrors.filter { live.contains($0.key) }
        let added = live.subtracting(old.keys).subtracting(activeLayout).subtracting(importLayoutWait)
        requestLayout(ids: added, automatic: true)
        for frame in next.frames where !importLayoutWait.contains(frame.id) {
            guard let before = old[frame.id] else { continue }
            guard before.description != frame.description else { continue }
            openingLayoutIDs.remove(frame.id)
            pendingLayout.remove(frame.id)
            pendingImageFallback.remove(frame.id)
            layoutErrors.removeValue(forKey: frame.id)
            descriptionEdits.removeValue(forKey: frame.id)?.cancel()
            let id = frame.id
            descriptionEdits[id] = Task {
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                commitDescription(id)
            }
        }
    }

    private func commitDescription(_ id: UUID) {
        guard let edit = descriptionEdits.removeValue(forKey: id) else { return }
        edit.cancel()
        requestLayout(ids: [id], automatic: true)
    }

    private func requestLayout(ids: Set<UUID>, automatic: Bool = false) {
        let described = Set(document.frames.filter {
            ids.contains($0.id) && (!automatic || !$0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.map(\.id))
        guard !described.isEmpty else { return }
        if !models.catalog3DInstalled && !automatic { showSetup = true; return }
        pendingLayout.formUnion(described)
        if !models.catalog3DInstalled {
            pendingImageFallback.formUnion(described.subtracting(openingLayoutIDs))
            startImageFallback()
        }
        startLayout()
    }

    private func startLayout() {
        guard layoutTask == nil, !models.isWorking, models.catalog3DInstalled, models.layoutModelLabel != nil else { return }
        let snapshot = document
        let ids = pendingLayout.subtracting(importLayoutWait)
        guard !ids.isEmpty else { return }
        pendingLayout.subtract(ids)
        let opening = openingLayoutIDs.intersection(ids)
        activeLayout = ids
        layoutProgress = .init(current: 1, total: ids.count, paused: true)
        for id in ids { layoutErrors.removeValue(forKey: id) }
        layoutTask = Task {
            defer {
                activeLayout.removeAll()
                layoutProgress = nil
                layoutTask = nil
                if !Task.isCancelled { startLayout() }
            }
            do {
                let layout = try await renderService.layoutScenes(in: snapshot, ids: ids, descriptionDriven: true, tryProgress: { tryCurrent, tryTotal in
                    let shot = layoutProgress?.current ?? 1
                    let total = layoutProgress?.total ?? ids.count
                    layoutProgress = LayoutProgress(current: shot, total: total, paused: false, tryCurrent: tryCurrent, tryTotal: tryTotal)
                }, progress: { current, total in
                    let tryCur = layoutProgress?.current == current ? layoutProgress?.tryCurrent : nil
                    let tryTot = layoutProgress?.current == current ? layoutProgress?.tryTotal : nil
                    layoutProgress = LayoutProgress(current: current, total: total, paused: false, tryCurrent: tryCur, tryTotal: tryTot)
                })
                try Task.checkCancellation()
                let applicable = Set(document.frames.compactMap { frame -> UUID? in
                    guard let old = snapshot.frames.first(where: { $0.id == frame.id }),
                          ids.contains(frame.id), frame.description == old.description else { return nil }
                    if frame.scene3D != old.scene3D || frame.scene3DOrigin != old.scene3DOrigin ||
                        frame.layoutShotSize != old.layoutShotSize {
                        if descriptionEdits[frame.id] == nil { pendingLayout.insert(frame.id) }
                        return nil
                    }
                    return frame.id
                })
                let applied = DocumentEditing.applyLayout(
                    layout, from: snapshot, to: trackedDocument, undoManager: undoManager,
                    descriptionDriven: true, opening: opening
                )
                if applied && !opening.isEmpty { openingLayoutRevision += 1 }
                for id in applicable {
                    if let failure = layout.failures[id] { layoutErrors[id] = failure }
                    else if layout.shots[id] == nil {
                        layoutErrors[id] = L("The pinned set isn’t installed.")
                    }
                }
                if applied {
                    layoutPanels.formUnion(applicable.intersection(layout.shots.keys).subtracting(opening))
                }
                schedulePreviews()
                if applied && automaticDrawOver && models.drawingReady && SceneDrawOver.canDraw {
                    pendingDrawOvers.formUnion(document.frames.filter { frame in
                        guard applicable.contains(frame.id), !opening.contains(frame.id),
                              !frame.approved, frame.preservesPanel != true,
                              let shot = layout.shots[frame.id], frame.scene3D == Scene3DHelper.canonicalizeCastIDs(shot.scene) else { return false }
                        return frame.renderedKind != .drawOver || document.isImageStale(for: frame)
                    }.map(\.id))
                    startPendingDrawOvers()
                }
            } catch is CancellationError {
                return
            } catch {
                for frame in document.frames where ids.contains(frame.id) &&
                    frame.description == snapshot.frames.first(where: { $0.id == frame.id })?.description {
                    layoutErrors[frame.id] = SceneLayoutError.message(error)
                }
            }
        }
    }

    private func startImageFallback() {
        guard !models.catalog3DInstalled, !models.isWorking, models.drawingReady, !busy else { return }
        let ids = document.frames.filter { pendingImageFallback.contains($0.id) && !$0.approved && $0.preservesPanel != true }.map(\.id)
        pendingImageFallback.removeAll()
        if !ids.isEmpty { generate(ids: ids, drawOver: false, automatic: true) }
    }

    private func startPendingDrawOvers() {
        guard !busy, !pendingDrawOvers.isEmpty else { return }
        let ids = document.frames.filter { pendingDrawOvers.contains($0.id) }.map(\.id)
        pendingDrawOvers.removeAll()
        if automaticDrawOver && !models.isWorking { generate(ids: ids, drawOver: true, automatic: true) }
    }

    private func generate(ids: [UUID], drawOver: Bool? = nil, automatic: Bool = false) {
        guard !busy else { return }
        models.refresh()
        guard !models.isWorking else { showSetup = true; return }
        let readyIDs = ids.filter { id in
            guard let frame = document.frames.first(where: { $0.id == id }), canRender(frame) else { return false }
            return models.drawingReady || (frame.scene3D != nil && models.catalog3DInstalled)
        }
        let needsSetup = !models.drawingReady && ids.contains { id in
            guard let frame = document.frames.first(where: { $0.id == id }), canRender(frame) else { return false }
            return frame.scene3D == nil || !models.catalog3DInstalled
        }
        guard !readyIDs.isEmpty else {
            if needsSetup { showSetup = true }
            return
        }
        busy = true
        stopRequested = false
        RuntimeActivity.shared.beginBatch()
        Task {
            await renderService.beginRenderBatch()
            var completed = 0; var failed = false
            for (offset, id) in readyIDs.enumerated() {
                if stopRequested { break }
                guard let index = document.frames.firstIndex(where: { $0.id == id }), canRender(document.frames[index]) else { continue }
                var frame = document.frames[index]
                if automatic && (frame.approved || frame.preservesPanel == true) { continue }
                if frame.image != nil { frame.seed = UInt64.random(in: 1...UInt64(UInt32.max)) }
                let request = frame; let snapshot = document
                do {
                    status = L("Shot %@ of %@: preparing…", String(offset+1), String(readyIDs.count))
                    let result = try await renderService.render(frame: request, document: snapshot, drawOver: drawOver ?? automaticDrawOver) { update in Task { @MainActor in status = L("Shot %@ of %@: %@", String(offset+1), String(readyIDs.count), update) } }
                    if let i = document.frames.firstIndex(where: { $0.id == id }) {
                        let live = document.frames[i]
                        if automatic && (live.approved || live.preservesPanel == true || live.description != request.description ||
                            document.resolvedScene3D(for: live) != snapshot.resolvedScene3D(for: request)) { continue }
                        document.frames[i].storeRender(image: result.image, prompt: result.prompt, seed: result.seed, source: request, referenceIDs: result.referenceIDs, renderKind: result.renderKind, renderedSceneFingerprint: result.renderedSceneFingerprint); completed += 1
                    }
                } catch { errorMessage = RenderService.userMessage(for: error); failed = true; break }
            }
            await renderService.endRenderBatch()
            RuntimeActivity.shared.endBatch()
            status = failed ? L("Generation failed after %@ frames.", String(completed)) : stopRequested ? L("Stopped after %@ frames.", String(completed)) : L("Generated %@ of %@ frames.", String(completed), String(readyIDs.count))
            busy = false
            if stopRequested { pendingDrawOvers.removeAll() }
            if needsSetup && !stopRequested { showSetup = true }
            startPendingDrawOvers()
            startImageFallback()
        }
    }
    private func importScript(_ url: URL) {
        busy = true; status = L("Reading screenplay…")
        Task {
            do {
                var parsed = try await Task.detached { try ScreenplayImporter.read(url) { update in Task { @MainActor in status = update } } }.value
                status = L("Checking location descriptions…")
                await filterImportedLocations(in: &parsed)
                draft = parsed
                status = L("Review the imported screenplay.")
            } catch { errorMessage = (error as? ImportError)?.localizedDescription ?? L("The screenplay couldn’t be read.  Try a PDF, Final Draft, Fountain, or text file."); status = L("Import failed.") }
            busy = false
        }
    }
    func filterImportedLocations(in draft: inout ScreenplayDraft) async {
        await renderService.filterLocationDescriptions(in: &draft)
    }

    private func canExportImage(_ frame: StoryboardFrame) -> Bool {
        document.currentImage(for: frame) != nil || (frame.scene3D != nil && models.catalog3DInstalled)
    }

    private func exportImage() {
        guard let index = selectedIndex else { return }
        let frame = document.frames[index]
        guard canExportImage(frame) else { return }
        let scene = document.resolvedScene3D(for: frame)
        let currentImage = document.currentImage(for: frame)
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]; panel.nameFieldStringValue = frame.title + ".png"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    let data: Data
                    if let scene, CatalogPaths.isInstalled(),
                       (currentImage == nil || (frame.renderedKind != .drawOver && frame.renderedKind != .pencil)) {
                        data = try await renderService.render3DPreview(scene3D: scene, waitForAvailability: true)
                    } else if let currentImage {
                        data = currentImage
                    } else { return }
                    try data.write(to: url, options: .atomic)
                    status = L("Image exported.")
                } catch {
                    errorMessage = L("The image couldn’t be exported.")
                }
            }
        }
    }

    private func printStoryboard() {
        guard printTask == nil else { return }
        printWarning = nil
        let snapshot = document
        let scenes = Set(snapshot.scenes.map(\.id))
        let defaults = UserDefaults.standard
        var options = StoryboardExportOptions()
        options.paper = ExportPaper(rawValue: defaults.string(forKey: "exportPaper") ?? "") ?? .letter
        options.orientation = ExportOrientation(rawValue: defaults.string(forKey: "exportOrientation") ?? "") ?? .landscape
        options.layout = ExportLayout(rawValue: defaults.integer(forKey: "exportLayout")) ?? .six
        printTask = Task {
            defer { printTask = nil }
            do {
                let result = try await StoryboardExporter.renderedPDF(document: snapshot, scenes: scenes, options: options, service: renderService)
                try Task.checkCancellation()
                guard let printable = PDFDocument(data: result.data),
                      let printInfo = NSPrintInfo.shared.copy() as? NSPrintInfo else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                printInfo.paperSize = options.paper.size
                printInfo.orientation = options.orientation == .landscape ? .landscape : .portrait
                printable.printOperation(for: printInfo, scalingMode: .pageScaleToFit, autoRotate: true)?.run()
                printWarning = result.warning
            } catch is CancellationError {} catch {
                errorMessage = L("The storyboard couldn’t be prepared for printing.")
            }
        }
    }

    private func exportScene3D() {
        guard let index = selectedIndex,
              let resolved = document.resolvedScene3D(for: document.frames[index]),
              let data = try? resolved.encodedData(sortedKeys: true, prettyPrinted: true) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = document.frames[index].title + ".scene.json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
                status = L("3D scene exported.")
            } catch {
                errorMessage = L("The 3D scene couldn’t be saved.  Choose another location.")
            }
        }
    }
}

struct FrameImage: View {
    let data: Data?
    var body: some View {
        if let data, let image = NSImage(data: data) { Image(nsImage: image).resizable().scaledToFit() }
        else { Rectangle().fill(.quaternary.opacity(0.4)).aspectRatio(16/9, contentMode: .fit).overlay(Image(systemName: "rectangle.dashed").foregroundStyle(.secondary)) }
    }
}
