import AppKit
import Foundation
import SwiftUI
import FluxTextEncoders
import MLX

@main
struct StoryboardCheck {
    @MainActor
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let mode = args.first else { return }
        if mode == "drawover-cases" {
            try await DrawOverChecks.run(Array(args.dropFirst()))
            return
        } else if mode == "drawover-lifecycle" {
            try await DrawOverChecks.lifecycle(Array(args.dropFirst()))
            return
        } else if mode == "drawover-people" {
            try await DrawOverChecks.checkPeople(Array(args.dropFirst()))
            return
        } else if mode == "drawover-screenshots" {
            try await DrawOverChecks.screenshots(Array(args.dropFirst()))
            return
        } else if mode == "renderer-decisions" {
            try await ReleaseCandidateChecks.rendererDecisions(
                input: URL(fileURLWithPath: args[1], isDirectory: true),
                output: URL(fileURLWithPath: args[2], isDirectory: true)
            )
            return
        } else if mode == "catalog-http-check" {
            try await ReleaseCandidateChecks.catalogHTTP(server: URL(string: args[1])!)
            return
        } else if mode == "catalog-file-check" || mode == "release-board-check" {
            guard args.count == 3 else { throw CocoaError(.validationMissingMandatoryProperty) }
            let input = URL(fileURLWithPath: args[1])
            let output = URL(fileURLWithPath: args[2], isDirectory: true)
            if mode == "catalog-file-check" { try await ReleaseCandidateChecks.catalog(zip: input, output: output) }
            else { try await ReleaseCandidateChecks.board(script: input, output: output) }
            return
        } else if mode == "description-layout-check" {
            do { try await DescriptionLayoutChecks.run(mode: args[1], output: URL(fileURLWithPath: args[2], isDirectory: true)) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "trained-proof-1" {
            do { try TrainedLayoutChecks.proof1Prompts(args: Array(args.dropFirst())) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "trained-proof-2" {
            do { try await TrainedLayoutChecks.proof2Generation(args: Array(args.dropFirst())) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "trained-proof-3" {
            do { try TrainedLayoutChecks.proof3Repair(args: Array(args.dropFirst())) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "trained-proof-4" {
            do { try await TrainedLayoutChecks.proof4Looking(args: Array(args.dropFirst())) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "trained-proof-5" {
            do { try await TrainedLayoutChecks.proof5AppFacts() }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "describe-render" {
            do { try await TrainedLayoutChecks.describeRender(args: Array(args.dropFirst())) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "memory-limit-check" {
            do { try await TrainedLayoutChecks.memoryLimitCheck(args: Array(args.dropFirst())) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "sentence-render" {
            guard args.count == 3 else { throw CocoaError(.validationMissingMandatoryProperty) }
            do {
                try await SentencePanelChecks.run(input: URL(fileURLWithPath: args[1]),
                                                  output: URL(fileURLWithPath: args[2], isDirectory: true))
            } catch {
                print("FAIL: \(error.localizedDescription)")
                exit(1)
            }
            return
        } else if mode == "layout3d-cases" {
            try await SceneLayoutChecks.run(args: Array(args.dropFirst()))
            return
        } else if mode == "layout3d-cancel" {
            do { try await SceneLayoutChecks.cancelCachedLayout() }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "layout3d-screenshots" {
            try await SceneLayoutChecks.screenshots(args: Array(args.dropFirst()))
            return
        } else if mode == "layout3d-review" {
            do { try await SceneLayoutReviewChecks.run(filter: args.dropFirst().first) }
            catch { print(error.localizedDescription); exit(1) }
            return
        } else if mode == "layout3d-inference" {
            do { try await SceneLayoutInferenceChecks.run() }
            catch { print(error.localizedDescription); exit(1) }
            return
        } else if mode == "layout3d-unit" {
            do { try await SceneLayoutChecks.unit() }
            catch { print(error.localizedDescription); exit(1) }
            return
        } else if mode == "render3d" {
            try await Scene3DChecks.runRender3D(args: Array(args.dropFirst()))
            return
        } else if mode == "scene3d-cases" {
            try await Scene3DChecks.runCases()
            return
        } else if mode == "editor3d-cases" {
            try await Scene3DChecks.runEditorCases()
            return
        } else if mode == "stage2-swift-regression" {
            do { try await Scene3DChecks.runSwiftRegression(args[1]) }
            catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
            return
        } else if mode == "scene3d-screenshots" {
            guard args.count >= 2 else { throw CocoaError(.validationMissingMandatoryProperty) }
            try Scene3DChecks.runScreenshots(outDir: URL(fileURLWithPath: args[1], isDirectory: true))
            return
        } else if mode == "editor3d-screenshots" {
            guard args.count >= 2 else { throw CocoaError(.validationMissingMandatoryProperty) }
            try await Scene3DChecks.runEditorScreenshots(outDir: URL(fileURLWithPath: args[1], isDirectory: true))
            return
        }
        let root = try RenderService.modelDirectory()
        TextEncoderModelDownloader.customModelsDirectory = root
        TextEncoderModelDownloader.reconfigureHubApi()
        if mode == "fidelity" {
            var document = StoryboardDocument()
            document.scenes[0].title = "INT. LIVING ROOM - EVENING"
            let person = StoryEntity(kind: .character, name: "Mildred", description: "A young girl with an oval face and long straight brown hair.")
            let tv = StoryEntity(kind: .prop, name: "TV", description: "A box-shaped black CRT television with a curved glass screen.")
            document.entities = [person, tv]
            document.frames[0].description = EntityTokens.token(person.id) + " lowers the binoculars, glancing over to the " + EntityTokens.token(tv.id) + "."
            if args.count > 3 {
                let source = try ReferenceImages.cgImage(Data(contentsOf: URL(fileURLWithPath: args[3])), maximumEdge: 2048)
                let bounds = CGRect(x: Double(source.width) * 0.184, y: Double(source.height) * 0.239, width: Double(source.width) * 0.533, height: Double(source.height) * 0.498)
                if let crop = source.cropping(to: bounds) {
                    let bitmap = NSBitmapImageRep(cgImage: crop)
                    let ref = ReferenceImage(name: "Character reference", data: bitmap.representation(using: .png, properties: [:])!)
                    document.references = [ref]; document.entities[0].referenceIDs = [ref.id]
                }
            }
            document.frames[0].seed = 5700
            let result = try await RenderService.shared.render(frame: document.frames[0], document: document, adapterURL: URL(fileURLWithPath: args[1])) { print($0) }
            try result.image.write(to: URL(fileURLWithPath: args[2]))
            print("Prompt: " + result.prompt)
            print("MLX active: \(MLX.Memory.activeMemory); peak: \(MLX.Memory.peakMemory)")
        } else if mode == "synthesis" {
            print(try await RenderService.shared.synthesizeDescription(existing: args[1], observations: [args[2]], kind: EntityKind(rawValue: args[3]) ?? .character))
        } else if mode == "editor-check" {
            try await ReleaseChecks.editor()
        } else if mode == "age-remap" {
            try AgeRemapChecks.run()
        } else if mode == "staging-cases" {
            try StagingChecks.run()
        } else if mode == "release" {
            try await ReleaseChecks.run()
        } else if mode == "props" {
            try PropChecks.run()
        } else if mode == "parser" {
            try ParsingChecks.run()
        } else if mode == "enrich-check" {
            guard args.count == 2 else { throw CocoaError(.validationMissingMandatoryProperty) }
            try await EnrichmentChecks.runConan4BCheck(scriptURL: URL(fileURLWithPath: args[1]), modelRoot: root)
        } else if mode == "enrich-workflow" {
            try await ImportDescriptionChecks.run()
        } else if mode == "enrich-memory" {
            try await EnrichmentChecks.measureImportedShots(
                scriptURL: URL(fileURLWithPath: args[1]), modelRoot: root,
                unlimitedCache: args.contains("--unlimited-cache")
            )
        } else if mode == "enrich-screenshots" {
            try await ImportDescriptionChecks.capture(
                scriptURL: URL(fileURLWithPath: args[1]), output: URL(fileURLWithPath: args[2], isDirectory: true),
                live: args.contains("--live")
            )
        } else if mode == "enrich-selected" {
            guard args.count >= 4 else { throw CocoaError(.validationMissingMandatoryProperty) }
            let bibleIndex = args.firstIndex(of: "--bible")
            let bibleURL = bibleIndex.flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil }
            try await EnrichmentChecks.runSelectedShotsBenchmark(
                selectedURL: URL(fileURLWithPath: args[1]),
                shotsJSONLURL: URL(fileURLWithPath: args[2]),
                outputURL: URL(fileURLWithPath: args[3]),
                modelRoot: root,
                forceFallback: args.contains("--fallback"),
                bibleURL: bibleURL
            )
        } else if mode == "merge" {
            try MergeChecks.run()
        } else if mode == "selection-check" {
            try await MergeChecks.selection()
        } else if mode == "lettering-check" {
            for path in args.dropFirst() {
                let image = try ReferenceImages.cgImage(Data(contentsOf: URL(fileURLWithPath: path)), maximumEdge: 2048)
                print("\(URL(fileURLWithPath: path).lastPathComponent): \(RenderTextPolicy.letteringScore(image))")
            }
        } else if mode == "ui-language" {
            try await InterfaceChecks.render(language: args[1], output: URL(fileURLWithPath: args[2]))
        } else if mode == "models" {
            try await ModelChecks.run(catalogURL: URL(fileURLWithPath: args[1]), server: URL(string: args[2])!)
        } else if mode == "exports" {
            try ExportChecks.run(output: URL(fileURLWithPath: args[1]), image: URL(fileURLWithPath: args[2]))
        } else if mode == "library-layout" {
            try await LibraryLayoutChecks.run()
        } else if mode == "batch-check" {
            var document = StoryboardDocument()
            document.frames[0].description = "A traveler waits alone beside a river in a small town at sunrise. A wooden bridge crosses the water."
            for index in 0..<3 {
                document.frames[0].seed = UInt64(5700 + index)
                let result = try await RenderService.shared.render(frame: document.frames[0], document: document, adapterURL:URL(fileURLWithPath:args[1])) { _ in }
                document.frames[0].image = result.image
                print("Completed batch frame \(index+1)")
            }
        } else if mode == "ocr-test" {
            try StoryChecks.ocr()
        } else if mode == "parse" {
            let value = try ScreenplayImporter.read(URL(fileURLWithPath: args[1])) { _ in }
            let data = try JSONSerialization.data(withJSONObject: ["title":value.title,"scenes":value.scenes.map { scene in ["title":scene.title,"shots":value.frames.filter { $0.sceneID == scene.id }.count] },"characters":value.entities.filter { $0.kind == .character }.map { ["name":$0.name,"description":$0.description] },"locations":value.entities.filter { $0.kind == .location }.map(\.name),"locationDescriptions":value.entities.filter { $0.kind == .location && !$0.description.isEmpty }.count,"props":value.entities.filter { $0.kind == .prop }.map { ["name":$0.name,"description":$0.description] },"shotCount":value.frames.count,"warnings":value.warnings], options: [.prettyPrinted,.sortedKeys])
            if args.count > 2 { try data.write(to: URL(fileURLWithPath: args[2])) } else { print(String(decoding:data,as:UTF8.self)) }
        } else if mode == "story" {
            try StoryChecks.run()
        } else if mode == "vision" {
            let reference = try ReferenceImages.importFile(URL(fileURLWithPath: args[1]))
            print(try await RenderService.shared.describe(image: reference, kind: args.count > 2 ? EntityKind(rawValue: args[2]) ?? .character : .character))
        } else if mode == "reference" || mode == "character-reference" {
            var document = StoryboardDocument()
            let count = min(3, Int(args[3]) ?? 1)
            for _ in 0..<count { let value = try ReferenceImages.importFile(URL(fileURLWithPath: args[1])); document.references.append(value); document.frames[0].referenceIDs.append(value.id) }
            if mode == "character-reference" {
                var character = StoryEntity(kind: .character, name: "Mara", description: "An adult woman with shoulder-length wavy brown hair and an oval face.")
                character.referenceIDs = document.frames[0].referenceIDs
                document.entities = [character]; document.frames[0].referenceIDs = []
                document.frames[0].description = args[4].replacingOccurrences(of: "{character}", with: EntityTokens.token(character.id))
            } else { document.frames[0].description = args[4] }
            document.frames[0].seed = 5700
            let result = try await RenderService.shared.render(frame: document.frames[0], document: document, adapterURL: URL(fileURLWithPath: args[2])) { print($0) }
            try result.image.write(to: URL(fileURLWithPath: args[5]))
            print(result.prompt)
        } else if mode == "document" {
            if args.count == 2 {
                let url = URL(fileURLWithPath: args[1])
                let saved = try Data(contentsOf: url)
                let reopened = try StoryboardDocument(data: saved)
                precondition(!CatalogPaths.isInstalled())
                precondition(reopened.frames.allSatisfy { $0.scene3D == nil })
                precondition(reopened.frames.contains { $0.approved && reopened.currentImage(for: $0) != nil })
                let originalPayload = try JSONValue.decodeObject(from: saved)
                let resavedPayload = try JSONValue.decodeObject(from: reopened.encodedData())
                let onDisk = try Data(contentsOf: url)
                precondition(resavedPayload == originalPayload && onDisk == saved)
                print("PASS: opening the legacy board left the file untouched and preserved its complete payload across a save.")
                return
            }
            var original = StoryboardDocument()
            original.frames[0].description = "Two hikers on a bridge"
            original.frames[0].image = Data([1, 2, 3])
            let restored = try StoryboardDocument(data: original.encodedData())
            precondition(restored.frames[0].id == original.frames[0].id)
            precondition(restored.frames[0].image == original.frames[0].image)
            precondition(restored.frames[0].description == original.frames[0].description)
            do {
                _ = try StoryboardDocument(data: Data("{invalid".utf8))
                preconditionFailure("Corrupt documents must fail")
            } catch {}
            print("Document round trip and corrupt-file rejection passed")
        } else if mode == "normalize" {
            let description = args.dropFirst().joined(separator: " ")
            print(try await PromptNormalizer.rewrite(description, shot: "Wide shot", modelRoot: root))
        } else if mode == "render" {
            guard args.count >= 4 else { throw CocoaError(.validationMissingMandatoryProperty) }
            var frame = StoryboardFrame()
            frame.description = args[3]
            frame.seed = 5700
            let result = try await RenderService.shared.render(frame: frame, adapterURL: URL(fileURLWithPath: args[1])) { print($0) }
            try result.image.write(to: URL(fileURLWithPath: args[2]))
            print("Prompt: \(result.prompt)")
        } else if mode == "preview" {
            guard args.count >= 3 else { throw CocoaError(.validationMissingMandatoryProperty) }
            var document = StoryboardDocument()
            document.frames = [StoryboardFrame(title: "The platform", description: "A traveler waits at a rural train station.", image: try Data(contentsOf: URL(fileURLWithPath: args[1])))]
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            app.appearance = NSAppearance(named: .aqua)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: BoardEditor(document: .constant(document)))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let capture = Process()
                capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-l", String(window.windowNumber), args[2]]
                do {
                    try capture.run()
                    capture.waitUntilExit()
                    print("Preview capture status: \(capture.terminationStatus)")
                } catch { print(error.localizedDescription) }
                exit(0)
            }
            app.run()
        }
    }
}
