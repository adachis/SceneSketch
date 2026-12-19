import AppKit
import CoreImage
import Flux2Core
import MLXLMCommon
import Foundation
import MLX
import SwiftUI

@MainActor
enum DrawOverChecks {
    private struct InvalidArguments: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Panel: Sendable {
        let folder: URL
        let reference: Data
        let prompt: SceneDrawOverPrompt
    }

    private struct Metric: Codable {
        let requestedSeed: UInt64
        let selectedSeed: UInt64
        let seconds: Double
        let peakMLXBytes: Int
        let processFootprintBytes: UInt64
        let artifactScore: Int
        let expectedFacing: [String]
    }

    static func run(_ args: [String]) async throws {
        let renderOnly = args.contains("--render-only")
        let memory: MemoryOptimizationConfig = args.contains("--moderate-memory") ? .moderate : .ultraLowMemory
        let composition: SceneDrawOverPrompt.Composition = args.contains("--descriptive") ? .descriptive : .referenceFocused
        let positional = args.filter { !["--render-only", "--reference-focused", "--descriptive", "--moderate-memory"].contains($0) }
        guard positional.count >= (renderOnly ? 2 : 4) else {
            throw InvalidArguments(message: "Usage: drawover-cases CASE_DIRECTORY OUTPUT_DIRECTORY ADAPTER SEED [SEED …] [--descriptive] [--moderate-memory], or drawover-cases CASE_DIRECTORY OUTPUT_DIRECTORY --render-only")
        }
        let input = URL(fileURLWithPath: positional[0], isDirectory: true)
        let output = URL(fileURLWithPath: positional[1], isDirectory: true)
        let seeds = positional.dropFirst(3).compactMap(UInt64.init)
        guard renderOnly || (seeds.count == positional.count - 3 && Set(seeds).count == seeds.count) else {
            throw InvalidArguments(message: "Provide distinct unsigned integer seeds.")
        }
        let files = try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".scene.json") }
            .sorted {
                let lhs = $0.lastPathComponent
                let rhs = $1.lastPathComponent
                let first = lhs.hasPrefix("mildred-")
                let second = rhs.hasPrefix("mildred-")
                return first == second ? lhs < rhs : first
            }
        guard !files.isEmpty, let catalogURL = CatalogPaths.existingRoot() else {
            throw InvalidArguments(message: "A scene directory and mounted catalog are required.")
        }
        _ = NSApplication.shared
        let catalog = Scene3DCatalogStore.shared.current()
        let renderer = try SceneRenderer(hostMode: .noWindow, catalogRoot: catalogURL)
        var panels: [Panel] = []
        do {
            for file in files {
                let name = String(file.lastPathComponent.dropLast(".scene.json".count))
                let folder = output.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let data = try Data(contentsOf: file)
                let scene = try JSONValue.decodeObject(from: data)
                let referenceURL = folder.appendingPathComponent("render.png")
                let diagURL = folder.appendingPathComponent("diagnostics.json")
                let reference: Data
                let diagnostics: String?
                if let bytes = try? Data(contentsOf: referenceURL),
                   let saved = try? String(contentsOf: diagURL, encoding: .utf8),
                   (try? Data(contentsOf: folder.appendingPathComponent("scene.json"))) == data {
                    reference = bytes
                    diagnostics = saved
                } else {
                    let result = try await renderer.render(data, size: CGSize(width: 1024, height: 576))
                    reference = result.pngData
                    diagnostics = result.diagnosticsJSON
                    try reference.write(to: referenceURL, options: .atomic)
                    try diagnostics?.write(to: diagURL, atomically: true, encoding: .utf8)
                    try data.write(to: folder.appendingPathComponent("scene.json"), options: .atomic)
                }
                let prompt = SceneDrawOverPrompt(
                    scene: scene, diagnostics: diagnostics, catalog: catalog, period: nil, composition: composition
                )
                let promptURL = folder.appendingPathComponent("prompt.txt")
                if let previous = try? String(contentsOf: promptURL, encoding: .utf8), previous != prompt.text,
                   try FileManager.default.contentsOfDirectory(atPath: folder.path).contains(where: { $0.hasPrefix("seed-") }) {
                    throw InvalidArguments(message: "The prompt changed for \(name). Use a new output directory for a different variant.")
                }
                try prompt.text.write(to: promptURL, atomically: true, encoding: .utf8)
                let firstPanel = name == files[0].lastPathComponent.dropLast(".scene.json".count)
                if firstPanel || renderOnly {
                    let pencil = try SceneDrawOver.pencilImage(reference)
                    if renderOnly {
                        try pencil.write(to: folder.appendingPathComponent("pencil.png"), options: .atomic)
                    }
                    if firstPanel {
                        try pencil.write(to: output.appendingPathComponent("pencil.png"), options: .atomic)
                    }
                }
                panels.append(Panel(folder: folder, reference: reference, prompt: prompt))
            }
        } catch {
            await renderer.unloadAndTeardown()
            throw error
        }
        await renderer.unloadAndTeardown()
        if renderOnly { return }

        let adapter = URL(fileURLWithPath: positional[2])
        let prepared = panels
        try await RenderService.shared.withForegroundModel {
            if ProcessInfo.processInfo.environment["SCENESKETCH_DRAWOVER_PROFILE"] == "1" {
                Flux2Profiler.shared.enable()
            }
            defer { Flux2Profiler.shared.disable() }
            let pipeline = try await SceneDrawOver.makePipeline(adapter: adapter, memoryOptimization: memory) { _ in }
            for panel in prepared {
                for seed in seeds {
                    let imageURL = panel.folder.appendingPathComponent("seed-\(seed).png")
                    let metricURL = panel.folder.appendingPathComponent("seed-\(seed).json")
                    if FileManager.default.fileExists(atPath: imageURL.path),
                       FileManager.default.fileExists(atPath: metricURL.path) { continue }
                    MLX.Memory.peakMemory = 0
                    let start = Date()
                    let drawing = try await SceneDrawOver.draw(
                        pipeline: pipeline, reference: panel.reference, prompt: panel.prompt.text, seed: seed
                    ) { _ in }
                    let metric = Metric(
                        requestedSeed: seed, selectedSeed: drawing.seed, seconds: Date().timeIntervalSince(start),
                        peakMLXBytes: MLX.Memory.peakMemory, processFootprintBytes: processFootprint(),
                        artifactScore: drawing.artifactScore, expectedFacing: panel.prompt.expectedFacing
                    )
                    try drawing.image.write(to: imageURL, options: .atomic)
                    try drawing.firstImage?.write(to: panel.folder.appendingPathComponent("initial-\(seed).png"), options: .atomic)
                    try JSONEncoder().encode(metric).write(to: metricURL, options: .atomic)
                    FileHandle.standardError.write(Data(
                        "\(panel.folder.lastPathComponent) \(seed) → \(drawing.seed) (\(Int(metric.seconds)) s)\n".utf8
                    ))
                }
            }
        }
    }

    static func lifecycle(_ args: [String]) async throws {
        guard args.count == 3 else {
            throw InvalidArguments(message: "Usage: drawover-lifecycle SCENE ADAPTER OUTPUT_DIRECTORY")
        }
        _ = NSApplication.shared
        let scene = try JSONValue.decodeObject(from: Data(contentsOf: URL(fileURLWithPath: args[0])))
        let adapter = URL(fileURLWithPath: args[1])
        let output = URL(fileURLWithPath: args[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let service = RenderService()
        var document = StoryboardDocument()
        document.frames[0].scene3D = scene
        document.frames[0].seed = 5700
        let original = document.frames[0]
        let pencil = try await service.render(frame: original, document: document, adapterURL: adapter, drawOver: false) { _ in }
        precondition(pencil.renderKind == .pencil && pencil.renderedSceneFingerprint == scene.sceneFingerprint)
        let fallback = try await service.render(
            frame: original, document: document, adapterURL: output.appendingPathComponent("missing"), drawOver: true
        ) { _ in }
        precondition(fallback.renderKind == .pencil && fallback.image == pencil.image)
        try pencil.image.write(to: output.appendingPathComponent("pencil.png"))

        var drawn = Data([1, 2, 3])
        if SceneDrawOver.canDraw {
            let result = try await service.render(frame: original, document: document, adapterURL: adapter, drawOver: true) { _ in }
            precondition(result.renderKind == .drawOver && result.renderedSceneFingerprint == scene.sceneFingerprint)
            let activeRenderer = await service.hasActiveSceneRenderer
            precondition(!activeRenderer, "The 3D renderer remained mounted after drawing.")
            drawn = result.image
            try drawn.write(to: output.appendingPathComponent("drawn.png"))
            print("PASS: app render path produced a drawing and released the 3D renderer.")
        } else {
            print("SKIP: live drawing failed the memory gate. Exercising draw-over history with fixture data.")
        }
        document.frames[0].storeRender(image: drawn, prompt: "Camera-first prompt", seed: 5700, source: original,
                                       referenceIDs: [], renderKind: .drawOver, renderedSceneFingerprint: scene.sceneFingerprint)
        let drawID = document.frames[0].imageRevision
        document.frames[0].approved = true
        let export = try await StoryboardExporter.renderMissing3DImages(
            document: document, scenes: Set(document.scenes.map(\.id)), service: service
        )
        precondition(export.document.frames[0].image == drawn)
        var root = scene.objectValue ?? [:]
        var setting = root["set"]?.objectValue ?? [:]
        setting["time"] = .string("dawn")
        root["set"] = .object(setting)
        let binding = Binding(get: { document }, set: { document = $0 })
        DocumentEditing.setScene3D(.object(root), for: original.id, in: binding, undoManager: nil)
        precondition(document.isImageStale(for: document.frames[0]) && !document.frames[0].approved)
        document.frames[0].updatePreviewImage(pencil.image, fingerprint: document.frames[0].scene3D!.sceneFingerprint!, kind: .pencil)
        precondition(document.frames[0].image == drawn)
        let staleExport = try await StoryboardExporter.renderMissing3DImages(
            document: document, scenes: Set(document.scenes.map(\.id)), service: service
        )
        precondition(staleExport.document.frames[0].renderedKind == .pencil && staleExport.document.frames[0].image != drawn)
        document.frames[0].storeRender(image: pencil.image, prompt: "", seed: 5900, source: original,
                                       referenceIDs: [], renderKind: .pencil, renderedSceneFingerprint: scene.sceneFingerprint)
        document = try StoryboardDocument(data: document.encodedData())
        document.frames[0].selectVersion(drawID)
        precondition(document.frames[0].renderedKind == .drawOver && document.frames[0].seed == 5700)
        precondition(document.isImageStale(for: document.frames[0]))
        await service.teardownSceneRenderer()
        print("PASS: pencil fallback, draw-over fingerprint, approval invalidation, exports, and render history.")
    }

    static func checkPeople(_ args: [String]) async throws {
        guard args.count == 1 else { throw InvalidArguments(message: "Usage: drawover-people OUTPUT_DIRECTORY") }
        let root = URL(fileURLWithPath: args[0], isDirectory: true)
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let modelRoot = try RenderService.modelDirectory()
        let question = """
            List the visible people from left to right.  For each person give one orientation: front if they face the viewer, side if seen in profile, or back if they face away and we see their back.  Include partly visible figures when clearly a person.  Return only a JSON array of orientation strings, such as ["back","side"].  For an empty scene return [].
            """
        try await RenderService.shared.withForegroundModel {
            try ModelPaths.require(.vision)
            let model = try await VisualDescriber.load(modelRoot: modelRoot)
            for folder in folders {
                let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                for image in files.sorted(by: { $0.path < $1.path }) where image.pathExtension == "png" && image.lastPathComponent.hasPrefix("seed-") {
                    let stem = image.deletingPathExtension()
                    let metric = try JSONDecoder().decode(Metric.self, from: Data(contentsOf: stem.appendingPathExtension("json")))
                    let target = stem.appendingPathExtension("people.json")
                    if FileManager.default.fileExists(atPath: target.path) { continue }
                    let cgImage = try ReferenceImages.cgImage(Data(contentsOf: image), maximumEdge: 768)
                    let session = ChatSession(model, generateParameters: .init(maxTokens: 96, temperature: 0),
                                              additionalContext: ["enable_thinking": false])
                    let response = try await session.respond(to: question, image: .ciImage(CIImage(cgImage: cgImage)))
                    var observed: [String]?
                    if let first = response.firstIndex(of: "["), let last = response.lastIndex(of: "]"), first <= last {
                        observed = try? JSONDecoder().decode([String].self, from: Data(response[first...last].utf8))
                    }
                    let result = PeopleCheck(expected: metric.expectedFacing, observed: observed, response: response)
                    try JSONEncoder().encode(result).write(to: target, options: .atomic)
                    print(folder.lastPathComponent, image.lastPathComponent, result.agreesWithScene)
                }
            }
        }
    }

    private struct PeopleCheck: Encodable {
        let expected: [String]
        let observed: [String]?
        let response: String

        var agreesWithScene: Bool { observed == expected }
    }

    static func screenshots(_ args: [String]) async throws {
        guard args.count == 3 else {
            throw InvalidArguments(message: "Usage: drawover-screenshots SCENE PENCIL_IMAGE OUTPUT_DIRECTORY")
        }
        _ = NSApplication.shared
        let scene = try JSONValue.decodeObject(from: Data(contentsOf: URL(fileURLWithPath: args[0])))
        let image = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        let output = URL(fileURLWithPath: args[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var document = StoryboardDocument()
        var frame = StoryboardFrame(title: "At the bedroom window", description: "Mildred looks into the yard.",
                                    sceneID: document.scenes[0].id)
        frame.scene3D = scene
        frame.storeRender(image: image, prompt: "", seed: 5700, source: frame, referenceIDs: [],
                          renderKind: .drawOver, renderedSceneFingerprint: Data())
        document.frames = [frame]
        for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            try await Scene3DChecks.renderHostedImage(
                FrameEditor(document: .constant(document), frameID: frame.id, busy: false, status: "",
                            showHistory: .constant(false), generate: {}, drawOverAvailable: true,
                            catalogInstalledOverride: true, previewImage: image)
                    .background(.background).environment(\.colorScheme, scheme),
                size: CGSize(width: 1200, height: 920), to: output.appendingPathComponent("inspector-\(name).png")
            )
            try await Scene3DChecks.renderHostedImage(
                SceneSketchSettings().generalPane.background(.background).environment(\.colorScheme, scheme),
                size: CGSize(width: 700, height: 640), to: output.appendingPathComponent("settings-\(name).png")
            )
        }
    }

    nonisolated private static func processFootprint() -> UInt64 {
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
