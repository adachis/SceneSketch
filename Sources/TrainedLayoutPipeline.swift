import AppKit
import CoreGraphics
import Foundation
import ImageIO
import MLX

enum TrainedLayoutSummary {
    static func format(
        sentence: String,
        scene: JSONValue,
        catalog: Scene3DCatalog,
        diagnostics: Scene3DDiagnostics?
    ) -> String {
        let setID = scene["set"]?["id"]?.stringValue ?? "unknown"
        let set = catalog.set(for: setID)
        var lines = [sentence, "", "Set: \(set?.name ?? setID) (\(setID))"]
        for actor in scene["cast"]?.arrayValue ?? [] {
            let look = actor["look"]
            let at = actor["at"]
            let mark = at?["spot"]?.stringValue ?? "world position"
            let position = SceneLayoutBlocking.position(at, in: set?.spots ?? []).map {
                [$0.x, $0.y, $0.z].map { String(format: "%.2f", $0) }.joined(separator: ", ")
            }
            let props = Set(actor["hold"]?.objectValue?.values.compactMap(\.stringValue) ?? []).sorted()
            let id = actor["id"]?.stringValue ?? ""
            let visibility = diagnostics?.cast?.first { $0.id == id }
            let framing = visibility.map {
                "  in frame \($0.inFrustum), head \($0.headVisible ?? 0), torso \($0.torsoVisible ?? 0)"
            } ?? ""
            lines.append("\(actor["name"]?.stringValue ?? id): \(look?["sex"]?.stringValue ?? "unknown"), "
                         + "\(Int(look?["age"]?.doubleValue ?? 0)), \(actor["pose"]?.stringValue ?? "unknown"), "
                         + "\(mark) at \(position ?? "unknown"), held \(props.isEmpty ? "none" : props.joined(separator: ", "))"
                         + framing)
        }
        for item in diagnostics?.requiredVisibility ?? [] where item.kind != "cast" {
            let percent = Int((item.visible * 100).rounded())
            lines.append("Required \(item.kind) \(item.id): in frame \(item.inFrustum), visible \(percent)%")
        }
        let camera = diagnostics?.camera
        let position = camera?.position?.map { String(format: "%.2f", $0) }.joined(separator: ", ") ?? "unknown"
        lines.append("Camera: \(scene["camera"]?["shot"]?.stringValue ?? "unknown"), "
                     + "\(camera?.side ?? "unresolved"), \(position)")
        return lines.joined(separator: "\n") + "\n"
    }

    static func imageStats(pngData: Data) -> (cgImage: CGImage, meanLum: Double, fracDark: Double)? {
        guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok: Bool = bytes.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else {
                return false
            }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        var sumRGB = 0
        var darkPixels = 0
        let pixelCount = width * height
        for idx in 0..<pixelCount {
            let base = idx * 4
            let r = Int(bytes[base])
            let g = Int(bytes[base + 1])
            let b = Int(bytes[base + 2])
            sumRGB += r + g + b
            if max(r, max(g, b)) < 18 {
                darkPixels += 1
            }
        }
        let meanLum = Double(sumRGB) / Double(pixelCount * 3)
        let fracDark = Double(darkPixels) / Double(pixelCount)
        return (cg, meanLum, fracDark)
    }
}

struct TrainedLayoutCandidateResult: Sendable {
    let tryIndex: Int
    let scene: JSONValue
    let png3D: Data
    let summary: String
    let diagScore: Double
    let ownProbs: [Double]
    let meanOwn: Double
    let choiceScore: Double
}

struct TrainedLayoutShotOutcome: Sendable {
    let setID: String
    let scene: JSONValue
    let size: CameraShot
    let looks: [UUID: JSONValue]
    let png3D: Data
    let pencilPNG: Data?
    let summary: String
    let statements: [String]
    let candidates: [TrainedLayoutCandidateResult]
    let chosenTry: Int
}

enum TrainedLayoutPhase: String, Sendable {
    case set, generate, render, look
}

struct TrainedLayoutPipeline: Sendable {
    let model: TrainedLayoutModel
    let catalog: Scene3DCatalog
    let catalogRoot: URL
    let snapper: SceneSnapper
    let postprocessor: ScenePostprocessor

    init(model: TrainedLayoutModel, catalog: Scene3DCatalog, catalogRoot: URL) throws {
        self.model = model
        self.catalog = catalog
        self.catalogRoot = catalogRoot
        self.snapper = try SceneSnapper(catalogRoot: catalogRoot)
        self.postprocessor = try ScenePostprocessor(catalogRoot: catalogRoot)
    }

    func runDocument(
        _ document: StoryboardDocument,
        ids: Set<UUID>,
        replaceEdited: UUID? = nil,
        castByFrame: [UUID: Set<UUID>] = [:],
        rendererProvider: @Sendable () async throws -> SceneRenderer,
        phaseHook: (@Sendable (TrainedLayoutPhase) async -> Void)? = nil,
        progress: @Sendable (Int, Int, Int?, Int?) async -> Void
    ) async throws -> SceneLayoutResult {
        guard !catalog.sets.isEmpty, !catalog.poses.isEmpty else {
            throw SceneLayoutError.unavailableCatalog
        }
        let frames = document.frames.filter { ids.contains($0.id) }
        let scenes = Dictionary(document.scenes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entities = Dictionary(document.entities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let selected = Set(frames.map(\.id))
        let protected = document.frames.filter {
            $0.scene3D != nil && $0.scene3DOrigin != .automatic && $0.id != replaceEdited
        }
        let protectedCast = protected.reduce(into: Set<UUID>()) {
            $0.formUnion(Scene3DHelper.castIDs(in: $1.scene3D))
        }

        var previousCast: [UUID: [JSONValue]] = [:]
        var accumulatedLooks: [UUID: [UUID: JSONValue]] = [:]

        func remember(_ scene: JSONValue, in group: UUID) {
            let current = scene["cast"]?.arrayValue ?? []
            let currentIDs = Set(current.compactMap { $0["id"]?.stringValue?.lowercased() })
            let absent = (previousCast[group] ?? []).filter {
                guard let id = $0["id"]?.stringValue else { return false }
                return !currentIDs.contains(id.lowercased())
            }
            previousCast[group] = current + absent
            for member in current {
                if let idStr = member["id"]?.stringValue,
                   let uuid = UUID(uuidString: idStr),
                   let look = member["look"],
                   accumulatedLooks[group]?[uuid] == nil {
                    accumulatedLooks[group, default: [:]][uuid] = look
                }
            }
        }

        var result = SceneLayoutResult()
        var completed = 0
        for frame in document.frames {
            try Task.checkCancellation()
            let group = frame.sceneID ?? frame.id
            guard selected.contains(frame.id) else {
                if let existing = frame.scene3D {
                    remember(existing, in: group)
                }
                continue
            }

            completed += 1
            let keepsSet = Scene3DHelper.requiresPinnedSet(frame.scene3D)
            let requiredSet = keepsSet ? frame.scene3D?["set"]?["id"]?.stringValue : nil
            if let requiredSet, catalog.set(for: requiredSet) == nil {
                result.unavailablePinnedSets.insert(requiredSet)
                continue
            }

            let start = ContinuousClock.now
            let shotIndex = completed
            let shotTotal = frames.count
            await progress(shotIndex, shotTotal, 1, 4)
            do {
                let storyScene = frame.sceneID.flatMap { scenes[$0] }
                let outcome = try await runShot(
                    frame: frame,
                    document: document,
                    storyScene: storyScene,
                    entities: entities,
                    previousSceneCast: previousCast[group] ?? [],
                    accumulatedLooks: accumulatedLooks[group] ?? [:],
                    protectedCast: protectedCast,
                    castByFrame: castByFrame,
                    renderPencil: false,
                    rendererProvider: rendererProvider,
                    phaseHook: phaseHook
                ) { tryNum, totalTries in
                    await progress(shotIndex, shotTotal, tryNum, totalTries)
                }
                try Task.checkCancellation()
                let duration = start.duration(to: .now).components
                let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
                result.shots[frame.id] = SceneLayoutResult.Shot(scene: outcome.scene, size: outcome.size, seconds: seconds)
                for (id, look) in outcome.looks where result.looks[id] == nil {
                    result.looks[id] = look
                }
                accumulatedLooks[group, default: [:]].merge(outcome.looks) { _, new in new }
                remember(outcome.scene, in: group)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.failures[frame.id] = SceneLayoutError.message(error)
            }
        }
        return result
    }

    func runShot(
        frame: StoryboardFrame,
        document: StoryboardDocument,
        storyScene: StoryScene?,
        entities: [UUID: StoryEntity]? = nil,
        previousSceneCast: [JSONValue] = [],
        accumulatedLooks: [UUID: JSONValue] = [:],
        protectedCast: Set<UUID> = [],
        castByFrame: [UUID: Set<UUID>] = [:],
        renderPencil: Bool = false,
        rendererProvider: @Sendable () async throws -> SceneRenderer,
        phaseHook: (@Sendable (TrainedLayoutPhase) async -> Void)? = nil,
        progress: @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async throws -> TrainedLayoutShotOutcome {
        try Task.checkCancellation()
        let entityMap = entities ?? Dictionary(document.entities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let action = ShotEnrichmentPolicy.actionText(for: frame, entities: document.entities)
        let promptSentence = action.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !promptSentence.isEmpty else {
            throw SceneLayoutError.invalidChoices
        }

        // Step 1: Set selection (pinned -> exact heading/location match -> model Step A)
        await phaseHook?(.set)
        await model.setAdapterEnabled(true)
        let keepsSet = Scene3DHelper.requiresPinnedSet(frame.scene3D)
        let requiredSet = keepsSet ? frame.scene3D?["set"]?["id"]?.stringValue : nil
        let location = storyScene?.locationID.flatMap { entityMap[$0] }
        let heading = SceneLayoutRules.sceneHeading(storyScene)
        let locationName = location?.name ?? ""
        let locationDesc = location?.description ?? ""
        let outsideLookingIn = SceneLayoutRules.matches(
            #"\boutside\b[^.!?]{0,120}\b(?:look\w*|view\w*)\s+(?:inside|in)\b"#,
            locationDesc.lowercased()
        )
        let setCandidates = SceneLayoutRules.setCandidates(
            heading: heading, location: locationName, catalog: catalog, includesInteriorView: outsideLookingIn
        )
        let setID: String
        if let pinnedSetID = requiredSet, catalog.set(for: pinnedSetID) != nil {
            setID = pinnedSetID
        } else if let exact = setCandidates.exact {
            setID = exact.id
        } else {
            let rawSet = try await model.pickSetRaw(sentence: promptSentence)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let validSets = catalog.sets.map(\.id).sorted()
            setID = validSets.first { sid in
                let short = sid.split(separator: ".", maxSplits: 1).dropFirst().first.map(String.init) ?? sid
                return rawSet.contains(sid) || rawSet.contains(short)
            } ?? "set.living_room"
        }

        // Step 2 & Step 3: 4 tries (0 greedy, 1..3 temp=0.6 topP=0.95), up to 2 resamples at temp=0.4
        await model.clearShotCache()
        struct PreparedCandidate {
            let tryIndex: Int
            let factsScene: [String: JSONValue]
            let fixedScene: [String: JSONValue]
            let looks: [UUID: JSONValue]
        }
        var prepared: [PreparedCandidate] = []
        for tryIdx in 0..<4 {
            try Task.checkCancellation()
            await progress(tryIdx + 1, 4)
            if tryIdx == 0 {
                await phaseHook?(.generate)
            }
            let kTemp: Float = (tryIdx == 0) ? 0.0 : 0.6
            let kTopP: Float = (tryIdx == 0) ? 1.0 : 0.95
            do {
                let rawText = try await model.generateStepB(
                    setID: setID,
                    sentence: promptSentence,
                    catalogRoot: catalogRoot,
                    temperature: kTemp,
                    topP: kTopP,
                    reuseShotCache: true
                )
                var (snapped, probs) = snapper.decodeAndSnap(rawText: rawText)
                var retries = 0
                while (snapped.isEmpty || !probs.isEmpty) && retries < 2 {
                    try Task.checkCancellation()
                    retries += 1
                    let retryText = try await model.generateStepB(
                        setID: setID,
                        sentence: promptSentence,
                        catalogRoot: catalogRoot,
                        temperature: 0.4,
                        topP: 0.95,
                        reuseShotCache: true
                    )
                    let (retrySnapped, retryProbs) = snapper.decodeAndSnap(rawText: retryText)
                    if !retrySnapped.isEmpty && retryProbs.isEmpty {
                        snapped = retrySnapped
                        probs = retryProbs
                        break
                    }
                }
                guard !snapped.isEmpty && probs.isEmpty else { continue }
                let facts = TrainedLayoutAppFacts.apply(
                    to: snapped,
                    frame: frame,
                    document: document,
                    storyScene: storyScene,
                    action: action,
                    catalog: catalog,
                    previousSceneCast: previousSceneCast,
                    accumulatedLooks: accumulatedLooks,
                    protectedCast: protectedCast,
                    castByFrame: castByFrame
                )
                var repaired = postprocessor.postprocess(facts.scene, respectPins: true)
                let postProblems = snapper.problems(&repaired)
                guard postProblems.isEmpty else { continue }
                prepared.append(PreparedCandidate(
                    tryIndex: tryIdx,
                    factsScene: facts.scene,
                    fixedScene: repaired,
                    looks: facts.resolvedLooks
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        guard !prepared.isEmpty else {
            throw SceneLayoutError.invalidScene
        }

        // Step 4: Offscreen render each valid candidate and confirm camera repairs
        await phaseHook?(.render)
        let renderer = try await rendererProvider()
        struct RenderedCandidate {
            let tryIndex: Int
            let scene: [String: JSONValue]
            let png3D: Data
            let cgImage: CGImage
            let summary: String
            let diagScore: Double
            let pinnedVisible: Bool
            let looks: [UUID: JSONValue]
        }
        var rendered: [RenderedCandidate] = []
        let cameraPinned = frame.scene3D?["camera"]?["pinned"] == .bool(true)
        let pinnedCastIDs = Set(
            Scene3DHelper.pinnedMembers(in: frame.scene3D, list: "cast")
                .compactMap { $0["id"]?.stringValue?.lowercased() }
        )
        func allPinnedVisible(in diag: Scene3DDiagnostics?) -> Bool {
            guard !pinnedCastIDs.isEmpty else { return true }
            let members = diag?.cast ?? []
            return pinnedCastIDs.allSatisfy { pid in
                members.contains { $0.id.lowercased() == pid && $0.inFrustum && !$0.occluded }
            }
        }
        let decoder = JSONDecoder()

        for item in prepared {
            try Task.checkCancellation()
            do {
                var finalObj = item.fixedScene
                let data = try JSONValue.object(finalObj).encodedData(sortedKeys: true)
                var render = try await renderer.render(data, size: CGSize(width: 1024, height: 576), background: "paper")
                try Task.checkCancellation()
                var diagnostics = render.diagnosticsJSON.flatMap { try? decoder.decode(Scene3DDiagnostics.self, from: Data($0.utf8)) }
                var summary = TrainedLayoutSummary.format(
                    sentence: promptSentence, scene: .object(finalObj), catalog: catalog, diagnostics: diagnostics
                )
                guard var stats = TrainedLayoutSummary.imageStats(pngData: render.pngData) else { continue }

                if !cameraPinned, finalObj["camera"] != item.factsScene["camera"] {
                    var origScene = finalObj
                    origScene["camera"] = item.factsScene["camera"]
                    let origData = try JSONValue.object(origScene).encodedData(sortedKeys: true)
                    let origRender = try await renderer.render(origData, size: CGSize(width: 1024, height: 576), background: "paper")
                    try Task.checkCancellation()
                    let origDiag = origRender.diagnosticsJSON.flatMap { try? decoder.decode(Scene3DDiagnostics.self, from: Data($0.utf8)) }
                    let origSummary = TrainedLayoutSummary.format(
                        sentence: promptSentence, scene: .object(origScene), catalog: catalog, diagnostics: origDiag
                    )
                    let currentPinnedOK = allPinnedVisible(in: diagnostics)
                    let origPinnedOK = allPinnedVisible(in: origDiag)
                    let shouldRevert: Bool
                    if origPinnedOK && !currentPinnedOK {
                        shouldRevert = true
                    } else if currentPinnedOK && !origPinnedOK {
                        shouldRevert = false
                    } else if let origStats = TrainedLayoutSummary.imageStats(pngData: origRender.pngData) {
                        shouldRevert = postprocessor.shouldRevertRepairedCamera(
                            rawScene: item.factsScene,
                            fixedScene: finalObj,
                            origSummary: origSummary,
                            origMeanLum: origStats.meanLum,
                            newSummary: summary,
                            newMeanLum: stats.meanLum
                        )
                    } else {
                        shouldRevert = false
                    }
                    if shouldRevert, let origStats = TrainedLayoutSummary.imageStats(pngData: origRender.pngData) {
                        finalObj["camera"] = item.factsScene["camera"]
                        render = origRender
                        diagnostics = origDiag
                        summary = origSummary
                        stats = origStats
                    }
                }

                if !cameraPinned, !pinnedCastIDs.isEmpty, !allPinnedVisible(in: diagnostics) {
                    let fallbacks = postprocessor.pinnedCameraFallbacks(in: finalObj, pinnedCastIDs: pinnedCastIDs)
                    for (fbPos, fbLook) in fallbacks {
                        try Task.checkCancellation()
                        var fbScene = finalObj
                        if case .object(var cam) = fbScene["camera"] {
                            var frm = cam["from"]?.objectValue ?? [:]
                            frm["position"] = .array(fbPos.map(JSONValue.double))
                            cam["from"] = .object(frm)
                            cam["look_at"] = .array(fbLook.map(JSONValue.double))
                            fbScene["camera"] = .object(cam)
                        }
                        let fbData = try JSONValue.object(fbScene).encodedData(sortedKeys: true)
                        let fbRender = try await renderer.render(fbData, size: CGSize(width: 1024, height: 576), background: "paper")
                        try Task.checkCancellation()
                        let fbDiag = fbRender.diagnosticsJSON.flatMap { try? decoder.decode(Scene3DDiagnostics.self, from: Data($0.utf8)) }
                        if allPinnedVisible(in: fbDiag), let fbStats = TrainedLayoutSummary.imageStats(pngData: fbRender.pngData) {
                            finalObj = fbScene
                            render = fbRender
                            diagnostics = fbDiag
                            summary = TrainedLayoutSummary.format(
                                sentence: promptSentence, scene: .object(finalObj), catalog: catalog, diagnostics: diagnostics
                            )
                            stats = fbStats
                            break
                        }
                    }
                }

                let diagScore = postprocessor.scoreSummary(summary, imageStats: (stats.meanLum, stats.fracDark))
                rendered.append(RenderedCandidate(
                    tryIndex: item.tryIndex,
                    scene: finalObj,
                    png3D: render.pngData,
                    cgImage: stats.cgImage,
                    summary: summary,
                    diagScore: diagScore,
                    pinnedVisible: allPinnedVisible(in: diagnostics),
                    looks: item.looks
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        guard !rendered.isEmpty else {
            throw SceneLayoutError.invalidScene
        }

        // Step 5: Detach adapter, derive 4..6 statements, score Yes probabilities, pick best
        try Task.checkCancellation()
        await phaseHook?(.look)
        await model.setAdapterEnabled(false)
        let statements = try await model.deriveStatements(sentence: promptSentence)
        let pool = rendered.contains(where: \.pinnedVisible) ? rendered.filter(\.pinnedVisible) : rendered
        let maxDiag = pool.map(\.diagScore).max() ?? 0.0

        var candidates: [TrainedLayoutCandidateResult] = []
        var bestIdx = 0
        var bestKey = (-Double.infinity, Int.min)

        for (idx, item) in pool.enumerated() {
            try Task.checkCancellation()
            let probs = try await model.yesProbabilities(image: item.cgImage, statements: statements)
            let meanOwn = probs.isEmpty ? 0.0 : probs.reduce(0.0, +) / Double(probs.count)
            let choiceScore = meanOwn + 0.2 * (item.diagScore - maxDiag) / 500.0
            let key = (choiceScore, -item.tryIndex)
            if idx == 0 || key.0 > bestKey.0 || (key.0 == bestKey.0 && key.1 > bestKey.1) {
                bestKey = key
                bestIdx = idx
            }
            candidates.append(TrainedLayoutCandidateResult(
                tryIndex: item.tryIndex,
                scene: .object(item.scene),
                png3D: item.png3D,
                summary: item.summary,
                diagScore: item.diagScore,
                ownProbs: probs,
                meanOwn: meanOwn,
                choiceScore: choiceScore
            ))
        }

        let winner = pool[bestIdx]
        let pencilPNG = renderPencil ? try SceneDrawOver.pencilImage(winner.png3D) : nil
        let shotSize = CameraShot(rawValue: winner.scene["camera"]?["shot"]?.stringValue ?? "") ?? frame.shot

        return TrainedLayoutShotOutcome(
            setID: setID,
            scene: .object(winner.scene),
            size: shotSize,
            looks: winner.looks,
            png3D: winner.png3D,
            pencilPNG: pencilPNG,
            summary: winner.summary,
            statements: statements,
            candidates: candidates,
            chosenTry: winner.tryIndex
        )
    }
}
