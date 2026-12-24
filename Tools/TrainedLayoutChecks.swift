import Darwin
import Foundation
import MLX
import SwiftUI

enum TrainedLayoutChecks {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct PromptReference: Decodable {
        struct Message: Decodable {
            let role: String
            let content: String
        }
        let sentence: String
        let stepA: [Message]
        let system: String
        let sets: [String: String]
        let stepBUser: [String: String]
    }

    static func proof1Prompts(args: [String]) throws {
        guard let refPath = args.first else {
            throw Failure("Usage: StoryboardCheck trained-proof-1 REFERENCE.json")
        }
        let ref = try JSONDecoder().decode(PromptReference.self, from: Data(contentsOf: URL(fileURLWithPath: refPath)))
        let catalogRoot = try CatalogPaths.root()

        let stepA = TrainedLayoutPrompt.stepAMessages(sentence: ref.sentence)
        guard stepA.count == ref.stepA.count,
              zip(stepA, ref.stepA).allSatisfy({ $0.role == $1.role && Array($0.content.utf8) == Array($1.content.utf8) }) else {
            throw Failure("Step A messages do not match Python byte-for-byte")
        }

        let sys = try TrainedLayoutPrompt.systemPrompt(catalogRoot: catalogRoot)
        if Array(sys.utf8) != Array(ref.system.utf8) {
            let sLines = sys.components(separatedBy: "\n")
            let rLines = ref.system.components(separatedBy: "\n")
            for idx in 0..<max(sLines.count, rLines.count) {
                let sl = idx < sLines.count ? sLines[idx] : "<EOF>"
                let rl = idx < rLines.count ? rLines[idx] : "<EOF>"
                if sl != rl {
                    print("First diff at line \(idx + 1):\n  swift : \(sl.debugDescription)\n  python: \(rl.debugDescription)")
                    break
                }
            }
            throw Failure("System prompt mismatch: swift=\(sys.utf8.count)B vs python=\(ref.system.utf8.count)B")
        }

        for (setID, expectedBlock) in ref.sets.sorted(by: { $0.key < $1.key }) {
            let actualBlock = try TrainedLayoutPrompt.setBlock(setID: setID, catalogRoot: catalogRoot)
            if Array(actualBlock.utf8) != Array(expectedBlock.utf8) {
                let sLines = actualBlock.components(separatedBy: "\n")
                let rLines = expectedBlock.components(separatedBy: "\n")
                for idx in 0..<max(sLines.count, rLines.count) {
                    let sl = idx < sLines.count ? sLines[idx] : "<EOF>"
                    let rl = idx < rLines.count ? rLines[idx] : "<EOF>"
                    if sl != rl {
                        print("First diff in \(setID) at line \(idx + 1):\n  swift : \(sl.debugDescription)\n  python: \(rl.debugDescription)")
                        break
                    }
                }
                throw Failure("Set block mismatch for \(setID): swift=\(actualBlock.utf8.count)B vs python=\(expectedBlock.utf8.count)B")
            }
            if let expectedUser = ref.stepBUser[setID] {
                let actualUser = try TrainedLayoutPrompt.stepBUser(setID: setID, sentence: ref.sentence, catalogRoot: catalogRoot)
                guard Array(actualUser.utf8) == Array(expectedUser.utf8) else {
                    throw Failure("Step B user prompt mismatch for \(setID)")
                }
            }
        }
        print("PASS Proof 1: Step A, system prompt (\(sys.utf8.count) bytes), and all \(ref.sets.count) set prompts match Python byte-for-byte")
    }

    private struct Proof2Reference: Decodable {
        struct Item: Decodable {
            let index: Int
            let sentence: String
            let set_raw: String
            let set_id: String
            let prompt_tokens: [Int]
            let text: String
            let answer_tokens: [Int]
        }
        let sys_len: Int
        let avg_loss_10: Double
        let losses_10: [Double]
        let results: [Item]
    }

    private struct Proof2Output: Encodable {
        struct Item: Encodable {
            let index: Int
            let set_id: String
            let text: String
        }
        let exactMatches: Int
        let swiftAvgLoss: Double
        let pyAvgLoss: Double
        let items: [Item]
    }

    static func proof2Generation(args: [String]) async throws {
        guard let refPath = args.first else {
            throw Failure("Usage: StoryboardCheck trained-proof-2 PROOF2_PY.json [ADAPTER_DIR [OUT.json]]")
        }
        let ref = try JSONDecoder().decode(Proof2Reference.self, from: Data(contentsOf: URL(fileURLWithPath: refPath)))
        let adapterDir = args.count > 1 && !args[1].isEmpty ? URL(fileURLWithPath: args[1], isDirectory: true) : nil
        let outJSONPath = args.count > 2 ? args[2] : nil
        let modelRoot = try ModelPaths.root()
        let catalogRoot = try CatalogPaths.root()
        let model = try await TrainedLayoutModel.load(modelRoot: modelRoot, adapterDirectory: adapterDir)
        await model.setAdapterEnabled(true)

        let validSets = TrainedLayoutPrompt.setSummaries.map(\.id).sorted()
        var exactMatches = 0
        var diffs: [(Int, String)] = []
        var outputs: [Proof2Output.Item] = []
        outputs.reserveCapacity(ref.results.count)
        for item in ref.results {
            let setRaw = try await model.pickSetRaw(sentence: item.sentence)
            let low = setRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let sid = validSets.first(where: { low.contains($0) || low.contains(String($0.dropFirst("set.".count))) }) ?? "set.living_room"
            if item.index == 1 {
                let (sysLen, fullToks) = try await model.tokenizeStepB(setID: sid, sentence: item.sentence, catalogRoot: catalogRoot)
                print("Token check [01]: sysLen=\(sysLen)/\(ref.sys_len), fullTokensEqual=\(fullToks == item.prompt_tokens), swiftToks=\(fullToks.count), pyToks=\(item.prompt_tokens.count)")
            }
            let t0 = ContinuousClock.now
            let text = try await model.generateStepB(setID: sid, sentence: item.sentence, catalogRoot: catalogRoot, temperature: 0.0, topP: 1.0)
            let elapsed = ContinuousClock.now - t0
            outputs.append(.init(index: item.index, set_id: sid, text: text))
            if sid == item.set_id && text == item.text {
                exactMatches += 1
                print(String(format: "[%02d/%d] match=YES set=%@/%@ time=%@", item.index, ref.results.count, sid, item.set_id, "\(elapsed)"))
            } else {
                var detailText = "set: \(sid) vs \(item.set_id), swiftLen=\(text.count) pyLen=\(item.text.count)"
                if sid == item.set_id,
                   let d = try await model.firstDifferenceDetails(
                       promptTokens: item.prompt_tokens,
                       expectedAnswerTokens: item.answer_tokens,
                       actualText: text,
                       catalogRoot: catalogRoot
                   ) {
                    detailText += String(
                        format: " | firstDiff step=%d sw=(%d %@ p=%.6f) py=(%d %@ p=%.6f)",
                        d.step,
                        d.swiftToken,
                        d.swiftText.debugDescription,
                        d.swiftProbForSwift,
                        d.pythonToken,
                        d.pythonText.debugDescription,
                        d.swiftProbForPython
                    )
                }
                diffs.append((item.index, detailText))
                print(String(format: "[%02d/%d] match=NO %@ time=%@", item.index, ref.results.count, detailText, "\(elapsed)"))
            }
            fflush(stdout)
        }

        let lossItems = ref.results.prefix(10).map { ($0.prompt_tokens, $0.answer_tokens) }
        let swiftLoss = try await model.averageAnswerLoss(items: lossItems, catalogRoot: catalogRoot)
        let lossDiff = abs(swiftLoss - ref.avg_loss_10)
        if let outJSONPath {
            let payload = Proof2Output(
                exactMatches: exactMatches,
                swiftAvgLoss: swiftLoss,
                pyAvgLoss: ref.avg_loss_10,
                items: outputs
            )
            let data = try JSONEncoder().encode(payload)
            try data.write(to: URL(fileURLWithPath: outJSONPath))
        }
        let peakGB = Double(MLX.Memory.peakMemory) / 1_073_741_824.0
        print(String(format: "Proof 2 summary: exact=%d/%d, swiftAvgLoss=%.6f, pyAvgLoss=%.6f, diff=%.6f, peakMem=%.2fGB",
                     exactMatches, ref.results.count, swiftLoss, ref.avg_loss_10, lossDiff, peakGB))
        for (idx, desc) in diffs {
            print("  diff \(idx): \(desc)")
        }
        guard exactMatches >= 36 else {
            throw Failure("Exact matches \(exactMatches) < 36")
        }
        guard lossDiff <= 0.01 else {
            throw Failure(String(format: "Average answer loss diff %.6f > 0.01", lossDiff))
        }
        print("PASS Proof 2")
    }

    private struct Proof3Case: Decodable {
        let name: String
        let input: [String: JSONValue]
        let snapped: [String: JSONValue]
        let problems: [String]
        let fixed: [String: JSONValue]
    }

    static func proof3Repair(args: [String]) throws {
        guard let refPath = args.first else {
            throw Failure("Usage: StoryboardCheck trained-proof-3 PROOF3_REF.json")
        }
        let catalogRoot = try CatalogPaths.root()
        let snapper: SceneSnapper
        let postprocessor: ScenePostprocessor
        let cases: [Proof3Case]
        do {
            snapper = try SceneSnapper(catalogRoot: catalogRoot)
            postprocessor = try ScenePostprocessor(catalogRoot: catalogRoot)
            cases = try JSONDecoder().decode([Proof3Case].self, from: Data(contentsOf: URL(fileURLWithPath: refPath)))
        } catch {
            throw Failure("Decode error: \(error)")
        }

        var passed = 0
        var mismatchDetails: [String] = []
        for item in cases {
            var work = item.input
            _ = snapper.problems(&work)
            _ = snapper.snap(&work)
            let probs = snapper.problems(&work)
            let fixed = postprocessor.postprocess(work)

            var caseErrs: [String] = []
            if probs != item.problems {
                caseErrs.append("problems mismatch: swift=\(probs) py=\(item.problems)")
            }
            compareJSON(.object(work), .object(item.snapped), path: "snapped", out: &caseErrs)
            compareJSON(.object(fixed), .object(item.fixed), path: "fixed", out: &caseErrs)

            if caseErrs.isEmpty {
                passed += 1
            } else if mismatchDetails.count < 20 {
                mismatchDetails.append("\(item.name): " + caseErrs.prefix(4).joined(separator: "; "))
            }
        }

        print("Proof 3 summary: passed=\(passed)/\(cases.count)")
        for line in mismatchDetails {
            print("  FAIL \(line)")
        }
        guard passed == cases.count else {
            throw Failure("Proof 3 mismatches: \(cases.count - passed) of \(cases.count) failed")
        }
        print("PASS Proof 3: all \(cases.count) scenes match Python structure and numbers within 0.001")
    }

    private static func compareJSON(
        _ actual: JSONValue,
        _ expected: JSONValue,
        path: String,
        out: inout [String]
    ) {
        switch (actual, expected) {
        case (.null, .null):
            return
        case (.bool(let a), .bool(let e)):
            if a != e { out.append("\(path): bool \(a) != \(e)") }
        case (.string(let a), .string(let e)):
            if a != e { out.append("\(path): string \(a) != \(e)") }
        case (.int, .int), (.int, .double), (.double, .int), (.double, .double):
            if let a = actual.doubleValue, let e = expected.doubleValue {
                if abs(a - e) > 0.001 {
                    out.append(String(format: "%@: %.6f != %.6f (diff=%.6f)", path, a, e, abs(a - e)))
                }
            }
        case (.array(let a), .array(let e)):
            if a.count != e.count {
                out.append("\(path): array count \(a.count) != \(e.count)")
                return
            }
            for idx in a.indices {
                compareJSON(a[idx], e[idx], path: "\(path)[\(idx)]", out: &out)
                if out.count >= 12 { return }
            }
        case (.object(let a), .object(let e)):
            let aKeys = Set(a.keys)
            let eKeys = Set(e.keys)
            if aKeys != eKeys {
                let extra = aKeys.subtracting(eKeys).sorted()
                let missing = eKeys.subtracting(aKeys).sorted()
                out.append("\(path): keys extra=\(extra) missing=\(missing)")
                return
            }
            for k in e.keys.sorted() {
                if let av = a[k], let ev = e[k] {
                    compareJSON(av, ev, path: "\(path).\(k)", out: &out)
                    if out.count >= 12 { return }
                }
            }
        default:
            out.append("\(path): type mismatch")
        }
    }

    // MARK: - Proof 4: Looking

    private struct Proof4Shot: Decodable {
        let index: Int
        let tag: String
        let sentence: String
        let pythonStatements: [String]
        let pythonOwn: [String: [Double]]
        let pythonDiag: [String: Double]
        let pythonPick: String
    }

    private struct Proof4Ref: Decodable {
        let candRoot: String
        let candidates: [String]
        let shots: [Proof4Shot]
    }

    static func proof4Looking(args: [String]) async throws {
        guard args.count >= 1 else {
            throw NSError(domain: "TrainedLayoutChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "usage: trained-proof-4 <proof4_ref.json> [out_results.json]"])
        }
        let refData = try Data(contentsOf: URL(fileURLWithPath: args[0]))
        let ref = try JSONDecoder().decode(Proof4Ref.self, from: refData)
        let candRoot = URL(fileURLWithPath: ref.candRoot, isDirectory: true)
        let modelRoot = try ModelPaths.root()
        guard let catalogRoot = CatalogPaths.existingRoot() else {
            throw NSError(domain: "TrainedLayoutChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "Install the 3D catalog or set SCENESKETCH_CATALOG_DIR"])
        }
        let postprocessor = try ScenePostprocessor(catalogRoot: catalogRoot)

        let model = try await TrainedLayoutModel.load(modelRoot: modelRoot, requireAdapter: false)
        await model.setAdapterEnabled(false)
        defer {
            Task { await model.unload() }
        }

        var sumAbsDiff = 0.0
        var probCount = 0
        var samePicks = 0
        var totalShots = 0
        var outRecords: [[String: JSONValue]] = []

        let tagFilter: Set<String>? = {
            if let i = args.firstIndex(of: "--tags"), i + 1 < args.count {
                return Set(args[i + 1].split(separator: ",").map(String.init))
            }
            return nil
        }()

        for shot in ref.shots where tagFilter == nil || tagFilter!.contains(shot.tag) {
            let swiftStatements = try await model.deriveStatements(sentence: shot.sentence)
            var swOnPyStmts: [String: [Double]] = [:]
            var swOnSwStmts: [String: [Double]] = [:]
            var swiftDiag: [String: Double] = [:]
            var candOrder: [String] = []

            for cand in ref.candidates {
                let pngURL = candRoot.appendingPathComponent(cand).appendingPathComponent("\(shot.tag)-3d.png")
                let sumURL = candRoot.appendingPathComponent(cand).appendingPathComponent("\(shot.tag)-summary.txt")
                guard FileManager.default.fileExists(atPath: pngURL.path),
                      let pngData = try? Data(contentsOf: pngURL),
                      let stats = TrainedLayoutSummary.imageStats(pngData: pngData) else {
                    continue
                }
                candOrder.append(cand)
                let summaryText = (try? String(contentsOf: sumURL, encoding: .utf8)) ?? ""
                swiftDiag[cand] = postprocessor.scoreSummary(summaryText, imageStats: (stats.meanLum, stats.fracDark))

                let pyProbs = try await model.yesProbabilities(image: stats.cgImage, statements: shot.pythonStatements)
                for (sIdx, p) in pyProbs.enumerated() {
                    if let refProbs = shot.pythonOwn[cand], sIdx < refProbs.count {
                        sumAbsDiff += abs(p - refProbs[sIdx])
                        probCount += 1
                    }
                }
                swOnPyStmts[cand] = pyProbs
                swOnSwStmts[cand] = try await model.yesProbabilities(image: stats.cgImage, statements: swiftStatements)
            }

            guard !candOrder.isEmpty else { continue }
            totalShots += 1
            let maxDiag = candOrder.compactMap { swiftDiag[$0] }.max() ?? 0.0
            var swiftPick = candOrder[0]
            var bestKey = (-Double.infinity, Int.min)
            for (cIdx, cand) in candOrder.enumerated() {
                let own = swOnSwStmts[cand] ?? []
                let meanOwn = own.isEmpty ? 0.0 : own.reduce(0.0, +) / Double(own.count)
                let score = meanOwn + 0.2 * ((swiftDiag[cand] ?? 0.0) - maxDiag) / 500.0
                let key = (score, -cIdx)
                if cIdx == 0 || key.0 > bestKey.0 || (key.0 == bestKey.0 && key.1 > bestKey.1) {
                    bestKey = key
                    swiftPick = cand
                }
            }
            if swiftPick == shot.pythonPick {
                samePicks += 1
            }
            print("[\(shot.tag)/\(ref.shots.count)] pick sw=\(swiftPick) py=\(shot.pythonPick) same=\(swiftPick == shot.pythonPick ? "YES" : "NO")")
            fflush(stdout)

            outRecords.append([
                "tag": .string(shot.tag),
                "pythonPick": .string(shot.pythonPick),
                "swiftPick": .string(swiftPick),
                "swiftStatements": .array(swiftStatements.map(JSONValue.string)),
                "pythonStatements": .array(shot.pythonStatements.map(JSONValue.string)),
                "swiftProbsOnPythonStmts": .object(swOnPyStmts.mapValues { .array($0.map(JSONValue.double)) }),
                "swiftProbsOnSwiftStmts": .object(swOnSwStmts.mapValues { .array($0.map(JSONValue.double)) }),
            ])
        }

        let meanAbsProbDiff = probCount > 0 ? sumAbsDiff / Double(probCount) : 1.0
        let peakGB = Double(MLX.Memory.peakMemory) / Double(1_073_741_824)
        print(String(format: "Proof 4 summary: meanAbsYesDiff=%.4f (count=%d), samePicks=%d/%d, peakMLX=%.2f GB", meanAbsProbDiff, probCount, samePicks, totalShots, peakGB))

        if args.count >= 2 {
            let payload: [String: JSONValue] = [
                "meanAbsYesDiff": .double(meanAbsProbDiff),
                "probCount": .int(Int64(probCount)),
                "samePicks": .int(Int64(samePicks)),
                "totalShots": .int(Int64(totalShots)),
                "peakMLXGB": .double(peakGB),
                "shots": .array(outRecords.map(JSONValue.object)),
            ]
            try JSONValue.object(payload).encodedData(sortedKeys: true, prettyPrinted: true)
                .write(to: URL(fileURLWithPath: args[1]), options: .atomic)
        }

        guard meanAbsProbDiff <= 0.05 else {
            throw NSError(domain: "TrainedLayoutChecks", code: 2, userInfo: [NSLocalizedDescriptionKey: "Mean Yes prob diff \(meanAbsProbDiff) exceeds 0.05"])
        }
        guard samePicks >= 34 else {
            throw NSError(domain: "TrainedLayoutChecks", code: 3, userInfo: [NSLocalizedDescriptionKey: "Same picks \(samePicks)/\(totalShots) below 34/40"])
        }
        print("PASS Proof 4: mean Yes diff \(String(format: "%.4f", meanAbsProbDiff)) <= 0.05 and same pick \(samePicks)/\(totalShots) >= 34")
    }

    // MARK: - Proof 5: App Facts, Pins, Cancel, Rerun

    @MainActor
    static func proof5AppFacts() async throws {
        let modelRoot = try ModelPaths.root()
        guard let catalogRoot = CatalogPaths.existingRoot() else {
            throw NSError(domain: "TrainedLayoutChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "Install the 3D catalog or set SCENESKETCH_CATALOG_DIR"])
        }
        let catalog = Scene3DCatalogStore.shared.current()
        let model = try await TrainedLayoutModel.load(modelRoot: modelRoot)
        let service = RenderService()
        defer {
            Task {
                await model.unload()
                await service.teardownSceneRenderer()
            }
        }
        let pipeline = try TrainedLayoutPipeline(model: model, catalog: catalog, catalogRoot: catalogRoot)
        let renderer = try SceneRenderer(hostMode: .noWindow, catalogRoot: catalogRoot)
        defer {
            Task { await renderer.unloadAndTeardown() }
        }

        // 5a: Named library character keeps its look and id
        let mildredID = UUID()
        let mildredLook: [String: JSONValue] = [
            "age": .int(68),
            "sex": .string("female"),
            "hair": .string("bun"),
            "outfit": .string("cardigan"),
        ]
        var mildred = StoryEntity(kind: .character, name: "Mildred", description: "elderly woman in a cardigan")
        mildred.id = mildredID

        // 5b: Heading set & time of day + period + 5a in one document
        var doc = StoryboardDocument()
        doc.production.period = .period
        doc.entities = [mildred]
        doc.characterLooks[mildredID] = .object(mildredLook)
        let barScene = StoryScene(title: "INT. BAR - NIGHT")
        let shot1 = StoryboardFrame(title: "Shot 1", description: "Mildred stands near the doorway looking inside.", sceneID: barScene.id)
        let manScene = StoryScene(title: "INT. KITCHEN - DAY")
        let manShot1 = StoryboardFrame(title: "Shot 2", description: "The man stands by the counter.", sceneID: manScene.id)
        let manShot2 = StoryboardFrame(title: "Shot 3", description: "The man sits at the kitchen table.", sceneID: manScene.id)
        doc.scenes = [barScene, manScene]
        doc.frames = [shot1, manShot1, manShot2]

        let res1 = try await pipeline.runDocument(
            doc, ids: [shot1.id, manShot1.id], rendererProvider: { renderer }, progress: { _, _, _, _ in }
        )
        guard let sc1 = res1.shots[shot1.id]?.scene else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5a: shot1 failed to lay out"])
        }
        guard sc1["set"]?["id"] == .string("set.bar"),
              sc1["set"]?["time"] == .string("night"),
              sc1["set"]?["period"] == .string("period") else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5d: heading set/time/period mismatch: \(String(describing: sc1["set"]))"])
        }
        guard let mCast = (sc1["cast"]?.arrayValue ?? []).first(where: { $0["id"]?.stringValue?.lowercased() == mildredID.uuidString.lowercased() }),
              mCast["look"] == .object(mildredLook) else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5a: library character did not preserve id & look"])
        }
        guard sc1["camera"]?["pinned"] != .bool(true),
              sc1["set"]?["pinned"] != .bool(true),
              (sc1["cast"]?.arrayValue ?? []).allSatisfy({ $0["pinned"] != .bool(true) }),
              (sc1["props"]?.arrayValue ?? []).allSatisfy({ $0["pinned"] != .bool(true) }) else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5a: fresh layout emitted unrequested pinned flag on scene items"])
        }

        // Apply layout to document so manShot1's scene is saved before manShot2 runs separately
        let docBinding = Binding(get: { doc }, set: { doc = $0 })
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let applied = DocumentEditing.applyLayout(res1, from: doc, to: docBinding, undoManager: undo, descriptionDriven: true)
        undo.endUndoGrouping()
        guard applied else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5a: applyLayout failed"])
        }

        let res2 = try await pipeline.runDocument(
            doc, ids: [manShot2.id], rendererProvider: { renderer }, progress: { _, _, _, _ in }
        )
        guard let man1 = doc.frames[1].scene3D?["cast"]?.arrayValue?.first,
              let man2 = res2.shots[manShot2.id]?.scene["cast"]?.arrayValue?.first,
              let id1 = man1["id"]?.stringValue?.lowercased(),
              let id2 = man2["id"]?.stringValue?.lowercased(),
              id1 == id2, man1["look"] == man2["look"] else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5b: unlisted 'the man' look/id differed across shots"])
        }

        // 5c: Pinned camera, character, and prop don't move
        var pinDoc = StoryboardDocument()
        pinDoc.entities = [mildred]
        pinDoc.characterLooks[mildredID] = .object(mildredLook)
        let pinScene = StoryScene(title: "INT. LIVING ROOM - DAY")
        let pinnedCastObj: JSONValue = .object([
            "id": .string(mildredID.uuidString.lowercased()),
            "name": .string("Mildred"),
            "look": .object(mildredLook),
            "pose": .string("pose.stand_neutral"),
            "at": .object(["position": .array([.double(1.1), .double(0.0), .double(0.3)])]),
            "facing": .object(["yaw": .double(35)]),
            "pinned": .bool(true),
        ])
        let pinnedPropObj: JSONValue = .object([
            "id": .string("prop.book_single"),
            "at": .object(["position": .array([.double(-0.5), .double(0.75), .double(0.2)])]),
            "pinned": .bool(true),
        ])
        let pinnedCamObj: JSONValue = .object([
            "from": .object(["position": .array([.double(2.2), .double(1.5), .double(2.4)])]),
            "look_at": .array([.double(0.0), .double(1.0), .double(0.0)]),
            "shot": .string("wide"),
            "lens_mm": .double(35),
            "pinned": .bool(true),
        ])
        var pinFrame = StoryboardFrame(title: "Pinned", description: "Mildred stands near the sofa in the living room.", sceneID: pinScene.id)
        pinFrame.scene3D = .object([
            "set": .object(["id": .string("set.living_room"), "time": .string("day"), "pinned": .bool(true)]),
            "cast": .array([pinnedCastObj]),
            "props": .array([pinnedPropObj]),
            "camera": pinnedCamObj,
        ])
        pinDoc.scenes = [pinScene]
        pinDoc.frames = [pinFrame]
        let pinRes = try await pipeline.runDocument(
            pinDoc, ids: [pinFrame.id], rendererProvider: { renderer }, progress: { _, _, _, _ in }
        )
        guard let pinOut = pinRes.shots[pinFrame.id]?.scene else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5c: pinned shot failed"])
        }
        guard pinOut["camera"] == pinnedCamObj,
              pinOut["cast"]?.arrayValue?.first == pinnedCastObj,
              (pinOut["props"]?.arrayValue ?? []).contains(pinnedPropObj) else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5c: pinned camera, cast, or prop moved"])
        }

        // 5g: Pinned cast across set change with unpinned camera stays pinned AND remains visible in new set's camera
        var kitchenPinDoc = StoryboardDocument()
        kitchenPinDoc.entities = [mildred]
        kitchenPinDoc.characterLooks[mildredID] = .object(mildredLook)
        let draggedMildred: JSONValue = .object([
            "id": .string(mildredID.uuidString.lowercased()),
            "name": .string("Mildred"),
            "look": .object(mildredLook),
            "pose": .string("pose.look_binoculars"),
            "hold": .object(["both": .string("prop.binoculars")]),
            "at": .object(["position": .array([.double(-1.45), .double(0.0), .double(-1.65)])]),
            "facing": .object(["yaw": .double(180)]),
            "pinned": .bool(true),
        ])
        var kitchenPinFrame = StoryboardFrame(
            title: "Pinned Set Change",
            description: "Mildred watches the neighbor's yard through binoculars from her kitchen window at dawn.",
            sceneID: nil
        )
        kitchenPinFrame.scene3D = .object([
            "set": .object(["id": .string("set.bedroom_small"), "time": .string("night")]),
            "cast": .array([draggedMildred]),
            "props": .array([]),
            "camera": .object([
                "from": .object(["position": .array([.double(0.2), .double(1.75), .double(-0.75)])]),
                "look_at": .array([.double(0.0), .double(1.52), .double(-1.55)]),
                "shot": .string("wide"),
                "lens_mm": .double(28),
            ]),
        ])
        kitchenPinDoc.frames = [kitchenPinFrame]
        let kitchenPinRes = try await pipeline.runDocument(
            kitchenPinDoc, ids: [kitchenPinFrame.id], rendererProvider: { renderer }, progress: { _, _, _, _ in }
        )
        guard let kitchenOut = kitchenPinRes.shots[kitchenPinFrame.id]?.scene else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5g: pinned cast across set change failed"])
        }
        guard kitchenOut["set"]?["id"] == .string("set.kitchen"),
              kitchenOut["cast"]?.arrayValue?.first?["at"] == draggedMildred["at"],
              kitchenOut["cast"]?.arrayValue?.first?["pinned"] == .bool(true) else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5g: pinned cast moved or wrong set"])
        }
        let kitchenData = try kitchenOut.encodedData(sortedKeys: true)
        let kitchenRender = try await renderer.render(kitchenData, size: CGSize(width: 1024, height: 576), background: "paper")
        let kitchenDiag = kitchenRender.diagnosticsJSON.flatMap { try? JSONDecoder().decode(Scene3DDiagnostics.self, from: Data($0.utf8)) }
        guard let diagCast = kitchenDiag?.cast,
              let kMildred = diagCast.first(where: { $0.id.lowercased() == mildredID.uuidString.lowercased() }),
              kMildred.inFrustum, !kMildred.occluded else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5g: pinned cast not visible in kitchen camera: \(String(describing: kitchenDiag?.cast))"])
        }

        // 5e: Cancel in each phase leaves document unchanged; 5f: second run on same shot works
        var cancelDoc = StoryboardDocument()
        let cScene = StoryScene(title: "INT. OFFICE - DAY")
        let cFrame = StoryboardFrame(title: "Cancel", description: "A detective sits at the desk reading a folder.", sceneID: cScene.id)
        cancelDoc.scenes = [cScene]
        cancelDoc.frames = [cFrame]
        let snapshotDoc = cancelDoc

        for phase in [TrainedLayoutPhase.generate, .render, .look] {
            let phaseReached = LockedFlag()
            let task = Task<SceneLayoutResult, Error> {
                try await pipeline.runDocument(
                    cancelDoc,
                    ids: [cFrame.id],
                    rendererProvider: { renderer },
                    phaseHook: { hit in
                        if hit == phase { phaseReached.set() }
                    },
                    progress: { _, _, _, _ in }
                )
            }
            while !phaseReached.value {
                try await Task.sleep(for: .milliseconds(30))
            }
            if phase == .generate {
                try await Task.sleep(for: .milliseconds(400))
            }
            let cancelStart = ContinuousClock.now
            task.cancel()
            var wasCancelled = false
            do {
                _ = try await task.value
            } catch is CancellationError {
                wasCancelled = true
            }
            let cancelSec = cancelStart.duration(to: .now).asSeconds
            print("  5e cancel in \(phase.rawValue): \(String(format: "%.3f", cancelSec))s (wasCancelled=\(wasCancelled))")
            guard wasCancelled, cancelSec <= 2.0 else {
                throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5e: cancel in \(phase.rawValue) failed or took \(cancelSec)s"])
            }
            guard cancelDoc == snapshotDoc else {
                throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5e: cancel mutated document"])
            }
        }

        // Second run on the same shot works and reports try progress
        let seenTries = LockedCounter()
        let rerunRes = try await pipeline.runDocument(
            cancelDoc, ids: [cFrame.id], rendererProvider: { renderer },
            progress: { _, _, tryCur, tryTot in
                if let tryCur, let tryTot { seenTries.record(tryCur, tryTot) }
            }
        )
        guard rerunRes.shots[cFrame.id]?.scene["cast"]?.arrayValue?.isEmpty == false else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5f: second run on same shot failed"])
        }
        let localized = L("Building the scene: %@ of %@", "2", "4")
        guard localized == "Building the scene: 2 of 4", !seenTries.items.isEmpty else {
            throw NSError(domain: "TrainedLayoutChecks", code: 5, userInfo: [NSLocalizedDescriptionKey: "5f: progress label mismatch: \(localized)"])
        }
        print("PASS Proof 5: library look/id, unlisted continuity, pinned cast/prop/camera, heading set/time/period, cancel in all phases, and second run")
    }

    // MARK: - Proof 6: StoryboardCheck describe-render SENTENCES.txt OUTDIR [--resume] [--save-tries]

    @MainActor
    static func describeRender(args: [String]) async throws {
        guard args.count >= 2 else {
            throw NSError(domain: "TrainedLayoutChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "usage: describe-render SENTENCES.txt OUTDIR [--resume] [--save-tries]"])
        }
        let sentURL = URL(fileURLWithPath: args[0])
        let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
        let resumeExisting = args.dropFirst(2).contains("--resume")
        let saveTries = args.dropFirst(2).contains("--save-tries")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let rawLines = try String(contentsOf: sentURL, encoding: .utf8)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let modelRoot = try ModelPaths.root()
        guard let catalogRoot = CatalogPaths.existingRoot() else {
            throw NSError(domain: "TrainedLayoutChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "Install the 3D catalog or set SCENESKETCH_CATALOG_DIR"])
        }
        let catalog = Scene3DCatalogStore.shared.current()

        MLX.Memory.peakMemory = 0
        let model = try await TrainedLayoutModel.load(modelRoot: modelRoot)
        let renderer = try SceneRenderer(hostMode: .noWindow, catalogRoot: catalogRoot)
        defer {
            Task {
                await model.unload()
                await renderer.unloadAndTeardown()
            }
        }
        let pipeline = try TrainedLayoutPipeline(model: model, catalog: catalog, catalogRoot: catalogRoot)

        var times: [Double] = []
        var drawn = 0
        let overallStart = ContinuousClock.now

        for (idx, sent) in rawLines.enumerated() {
            let tag = String(format: "%02d", idx + 1)
            let sceneOut = outDir.appendingPathComponent("\(tag)-scene.json")
            let pngOut = outDir.appendingPathComponent("\(tag)-3d.png")
            let pencilOut = outDir.appendingPathComponent("\(tag)-pencil.png")
            let sumOut = outDir.appendingPathComponent("\(tag)-summary.txt")
            let choiceOut = outDir.appendingPathComponent("\(tag)-choice.json")
            if resumeExisting,
               FileManager.default.fileExists(atPath: sceneOut.path),
               FileManager.default.fileExists(atPath: pngOut.path),
               FileManager.default.fileExists(atPath: pencilOut.path),
               FileManager.default.fileExists(atPath: sumOut.path),
               FileManager.default.fileExists(atPath: choiceOut.path) {
                drawn += 1
                print("[\(tag)/\(rawLines.count)] resumed=YES")
                fflush(stdout)
                continue
            }

            var doc = StoryboardDocument()
            let scene = StoryScene(title: "Shot \(idx + 1)")
            let frame = StoryboardFrame(title: "Shot \(idx + 1)", description: sent, sceneID: scene.id)
            doc.scenes = [scene]
            doc.frames = [frame]

            let t0 = ContinuousClock.now
            do {
                let outcome = try await pipeline.runShot(
                    frame: frame,
                    document: doc,
                    storyScene: scene,
                    renderPencil: true,
                    rendererProvider: { renderer }
                )
                let sec = t0.duration(to: .now).asSeconds
                times.append(sec)
                drawn += 1

                try outcome.scene.encodedData(sortedKeys: true, prettyPrinted: true).write(to: sceneOut, options: .atomic)
                try outcome.png3D.write(to: pngOut, options: .atomic)
                if let pencil = outcome.pencilPNG {
                    try pencil.write(to: pencilOut, options: .atomic)
                }
                try outcome.summary.write(to: sumOut, atomically: true, encoding: .utf8)

                if saveTries {
                    for cand in outcome.candidates {
                        let dir = outDir.appendingPathComponent("tries/cand_\(cand.tryIndex)", isDirectory: true)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try cand.scene.encodedData(sortedKeys: true, prettyPrinted: true)
                            .write(to: dir.appendingPathComponent("\(tag)-scene.json"), options: .atomic)
                        try cand.png3D.write(to: dir.appendingPathComponent("\(tag)-3d.png"), options: .atomic)
                        try SceneDrawOver.pencilImage(cand.png3D)
                            .write(to: dir.appendingPathComponent("\(tag)-pencil.png"), options: .atomic)
                        try cand.summary.write(to: dir.appendingPathComponent("\(tag)-summary.txt"), atomically: true, encoding: .utf8)
                    }
                }

                let choiceJSON: [String: JSONValue] = [
                    "set": .string(outcome.setID),
                    "pick": .int(Int64(outcome.chosenTry)),
                    "statements": .array(outcome.statements.map(JSONValue.string)),
                    "candidates": .array(outcome.candidates.map { cand in
                        .object([
                            "try": .int(Int64(cand.tryIndex)),
                            "own": .array(cand.ownProbs.map(JSONValue.double)),
                            "meanOwn": .double(cand.meanOwn),
                            "diagScore": .double(cand.diagScore),
                            "choiceScore": .double(cand.choiceScore),
                        ])
                    }),
                ]
                try JSONValue.object(choiceJSON).encodedData(sortedKeys: true, prettyPrinted: true).write(to: choiceOut, options: .atomic)
                print(String(format: "[%@/%d] drawn=YES pick=%d time=%.2fs", tag, rawLines.count, outcome.chosenTry, sec))
            } catch {
                let sec = t0.duration(to: .now).asSeconds
                times.append(sec)
                print(String(format: "[%@/%d] drawn=NO err=%@ time=%.2fs", tag, rawLines.count, error.localizedDescription, sec))
            }
            fflush(stdout)
        }

        let sortedTimes = times.sorted()
        let medianSec = sortedTimes.isEmpty ? 0.0 : (sortedTimes.count % 2 == 1
            ? sortedTimes[sortedTimes.count / 2]
            : 0.5 * (sortedTimes[sortedTimes.count / 2 - 1] + sortedTimes[sortedTimes.count / 2]))
        let worstSec = sortedTimes.last ?? 0.0
        let totalSec = overallStart.duration(to: .now).asSeconds
        let peakMLXGB = Double(MLX.Memory.peakMemory) / Double(1_073_741_824)
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let peakRSSGB = Double(ru.ru_maxrss) / Double(1_073_741_824)
        print(String(format: "describe-render summary: drawn=%d/%d, median=%.2fs, worst=%.2fs, total=%.1fs, peakMLX=%.2f GB, peakRSS=%.2f GB", drawn, rawLines.count, medianSec, worstSec, totalSec, peakMLXGB, peakRSSGB))
    }

    @MainActor
    static func memoryLimitCheck(args: [String]) async throws {
        let mode = args.first ?? "generate"
        guard mode == "generate" || mode == "drawover" else {
            throw Failure("Usage: StoryboardCheck memory-limit-check <generate|drawover> [ADAPTER_PATH]")
        }
        let adapterURL = args.dropFirst().first.map { URL(fileURLWithPath: $0) }
            ?? Localization.resourceRoot.appendingPathComponent("StoryboardStyle.safetensors")
        guard FileManager.default.isReadableFile(atPath: adapterURL.path) else {
            throw Failure("Missing style adapter at \(adapterURL.path)")
        }
        guard CatalogPaths.existingRoot() != nil else {
            throw Failure("Install the 3D catalog or set SCENESKETCH_CATALOG_DIR")
        }

        let expectedLimit = TrainedLayoutModel.memoryLimitBytes
        let initialLimit = MLX.Memory.memoryLimit
        print(
            "memory-limit-check mode=\(mode) expectedLimit=\(expectedLimit) " +
            "(\(String(format: "%.2f", Double(expectedLimit) / 1_073_741_824.0)) GiB) initialLimit=\(initialLimit)"
        )
        MLX.Memory.peakMemory = 0

        var doc = StoryboardDocument()
        doc.scenes[0].title = "INT. KITCHEN - DAY"
        doc.frames[0].description = "A woman stands beside the kitchen counter holding a warm ceramic mug in soft morning light."
        doc.frames[0].seed = 5700

        if mode == "generate" {
            let rendered = try await RenderService.shared.render(
                frame: doc.frames[0], document: doc, adapterURL: adapterURL
            ) { _ in }
            let postGenLimit = MLX.Memory.memoryLimit
            let postGenActive = MLX.Memory.activeMemory
            let postGenPeak = MLX.Memory.peakMemory
            let postGenFootprint = currentFootprintBytes()
            let postGenRSS = peakRSSBytes()
            print(
                "after-generate: limit=\(postGenLimit) active=\(String(format: "%.2f", Double(postGenActive) / 1_048_576.0)) MiB " +
                "peakMLX=\(String(format: "%.2f", Double(postGenPeak) / 1_073_741_824.0)) GiB " +
                "footprint=\(String(format: "%.2f", Double(postGenFootprint) / 1_073_741_824.0)) GiB " +
                "peakRSS=\(String(format: "%.2f", Double(postGenRSS) / 1_073_741_824.0)) GiB imageBytes=\(rendered.image.count)"
            )
            guard postGenLimit == expectedLimit else {
                throw Failure("Post-generate MLX.Memory.memoryLimit \(postGenLimit) != TrainedLayoutModel.memoryLimitBytes \(expectedLimit)")
            }
            guard postGenActive < 256 * 1_024 * 1_024 else {
                throw Failure("Image generation model remained resident after render: activeMemory=\(postGenActive)")
            }
            guard postGenPeak <= expectedLimit else {
                throw Failure("Post-generate peak MLX memory \(postGenPeak) exceeded limit \(expectedLimit)")
            }
        } else {
            let refPNG = try blankPNGData(width: 1024, height: 576)
            let (imageBytes, inPipelineLimit, inPipelineActive, inPipelineFootprint) = try await RenderService.shared.withForegroundModel {
                let pipeline = try await SceneDrawOver.makePipeline(adapter: adapterURL) { _ in }
                let limit = MLX.Memory.memoryLimit
                let resident = MLX.Memory.activeMemory
                let footprint = currentFootprintBytes()
                let drawing = try await SceneDrawOver.draw(
                    pipeline: pipeline,
                    reference: refPNG,
                    prompt: "A woman stands beside the kitchen counter holding a warm ceramic mug.",
                    seed: 5700
                ) { _ in }
                return (drawing.image.count, limit, resident, footprint)
            }
            let postDrawLimit = MLX.Memory.memoryLimit
            let postDrawActive = MLX.Memory.activeMemory
            let postDrawPeak = MLX.Memory.peakMemory
            let postDrawFootprint = currentFootprintBytes()
            let postDrawRSS = peakRSSBytes()
            print(
                "after-drawover: inPipelineLimit=\(inPipelineLimit) " +
                "inPipelineActive=\(String(format: "%.2f", Double(inPipelineActive) / 1_073_741_824.0)) GiB " +
                "inPipelineFootprint=\(String(format: "%.2f", Double(inPipelineFootprint) / 1_073_741_824.0)) GiB " +
                "limit=\(postDrawLimit) active=\(String(format: "%.2f", Double(postDrawActive) / 1_048_576.0)) MiB " +
                "peakMLX=\(String(format: "%.2f", Double(postDrawPeak) / 1_073_741_824.0)) GiB " +
                "footprint=\(String(format: "%.2f", Double(postDrawFootprint) / 1_073_741_824.0)) GiB " +
                "peakRSS=\(String(format: "%.2f", Double(postDrawRSS) / 1_073_741_824.0)) GiB imageBytes=\(imageBytes)"
            )
            guard inPipelineLimit == expectedLimit && postDrawLimit == expectedLimit else {
                throw Failure("SceneDrawOver.makePipeline MLX.Memory.memoryLimit \(inPipelineLimit)/\(postDrawLimit) != TrainedLayoutModel.memoryLimitBytes \(expectedLimit)")
            }
            guard postDrawActive < 256 * 1_024 * 1_024 else {
                throw Failure("Draw-over pipeline remained resident after release: activeMemory=\(postDrawActive)")
            }
            guard postDrawPeak <= expectedLimit else {
                throw Failure("Post-drawover peak MLX memory \(postDrawPeak) exceeded limit \(expectedLimit)")
            }
        }

        let layout = try await RenderService.shared.layoutScenes(
            in: doc, ids: [doc.frames[0].id], descriptionDriven: true,
            phaseHook: { phase in
                let active = MLX.Memory.activeMemory
                let peak = MLX.Memory.peakMemory
                let footprint = currentFootprintBytes()
                print(
                    "layout-phase=\(phase.rawValue): limit=\(MLX.Memory.memoryLimit) " +
                    "active=\(String(format: "%.2f", Double(active) / 1_073_741_824.0)) GiB " +
                    "peakMLX=\(String(format: "%.2f", Double(peak) / 1_073_741_824.0)) GiB " +
                    "footprint=\(String(format: "%.2f", Double(footprint) / 1_073_741_824.0)) GiB"
                )
            }
        )
        let postLayoutLimit = MLX.Memory.memoryLimit
        let postLayoutActive = MLX.Memory.activeMemory
        let postLayoutPeak = MLX.Memory.peakMemory
        let postLayoutFootprint = currentFootprintBytes()
        let postLayoutRSS = peakRSSBytes()
        print(
            "after-layout: limit=\(postLayoutLimit) active=\(String(format: "%.2f", Double(postLayoutActive) / 1_048_576.0)) MiB " +
            "peakMLX=\(String(format: "%.2f", Double(postLayoutPeak) / 1_073_741_824.0)) GiB " +
            "footprint=\(String(format: "%.2f", Double(postLayoutFootprint) / 1_073_741_824.0)) GiB " +
            "peakRSS=\(String(format: "%.2f", Double(postLayoutRSS) / 1_073_741_824.0)) GiB shots=\(layout.shots.count)"
        )
        guard layout.shots.count == 1 else {
            throw Failure("Expected 1 laid out shot, got \(layout.shots.count)")
        }
        guard postLayoutLimit == expectedLimit else {
            throw Failure("Post-layout MLX.Memory.memoryLimit \(postLayoutLimit) != TrainedLayoutModel.memoryLimitBytes \(expectedLimit)")
        }
        guard postLayoutActive < 256 * 1_024 * 1_024 else {
            throw Failure("Layout model remained resident after unload: activeMemory=\(postLayoutActive)")
        }
        guard postLayoutPeak <= expectedLimit else {
            throw Failure("Overall peak MLX memory \(postLayoutPeak) exceeded limit \(expectedLimit)")
        }
        print("PASS memory-limit-check (\(mode)): limit=\(expectedLimit), peakMLX=\(String(format: "%.2f", Double(postLayoutPeak) / 1_073_741_824.0)) GiB, peakRSS=\(String(format: "%.2f", Double(postLayoutRSS) / 1_073_741_824.0)) GiB")
    }

    private static func blankPNGData(width: Int, height: Int) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
            throw Failure("Could not allocate bitmap")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw Failure("Could not encode PNG")
        }
        return data
    }

    private static func peakRSSBytes() -> Int {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        return ru.ru_maxrss
    }

    private static func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let code = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return code == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }

    func set() {
        lock.lock(); flag = true; lock.unlock()
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [(Int, Int)] = []

    var items: [(Int, Int)] {
        lock.lock(); defer { lock.unlock() }
        return list
    }

    func record(_ a: Int, _ b: Int) {
        lock.lock(); list.append((a, b)); lock.unlock()
    }
}

private extension Duration {
    var asSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
