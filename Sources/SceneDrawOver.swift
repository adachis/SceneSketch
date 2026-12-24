import CoreGraphics
import Foundation
import Flux2Core
import FluxTextEncoders
import ImageIO
import MLX
import UniformTypeIdentifiers
import Metal

struct SceneDrawOverPrompt {
    enum Composition {
        case descriptive, referenceFocused
    }

    struct Diagnostics: Decodable {
        struct Person: Decodable {
            let id: String
            let inFrustum: Bool
            let occluded: Bool
            let screenBox: [Double]
            let facingCamera: Double

            var facing: String {
                if facingCamera < -0.55 { return "back" }
                if facingCamera > 0.65 { return "front" }
                return "side"
            }

            var center: Double {
                guard screenBox.count == 4 else { return 512 }
                return (screenBox[0] + screenBox[2]) / 2
            }
        }

        struct Camera: Decodable {
            let position: [Double]
            let target: [Double]
        }

        let cast: [Person]
        let camera: Camera
    }

    let text: String
    let expectedFacing: [String]

    init(
        scene: JSONValue, diagnostics: String?, catalog: Scene3DCatalog, period: ProductionPeriod?,
        composition: Composition = .referenceFocused
    ) {
        let root = scene.objectValue ?? [:]
        let set = root["set"]?.objectValue ?? [:]
        let camera = root["camera"]?.objectValue ?? [:]
        let cast = root["cast"]?.arrayValue?.compactMap(\.objectValue) ?? []
        let resolved = diagnostics.flatMap { try? JSONDecoder().decode(Diagnostics.self, from: Data($0.utf8)) }
        let shot = camera["shot"]?.stringValue ?? root["shot_type"]?.stringValue ?? "wide"
        let shotLabel = shot.contains("close-up") || shot == "over the shoulder" || shot == "POV" ? shot : "\(shot) shot"
        let setID = set["id"]?.stringValue ?? ""
        let setInfo = catalog.sets.first { $0.id == setID }
        let place = setInfo?.name.lowercased() ?? (setID.isEmpty ? "set" : Self.label(setID, prefix: "set."))
        let cameraPosition = resolved?.camera.position ?? []
        let size = setInfo?.size ?? []
        let inside = setInfo?.interior == true && (size.count != 3 || cameraPosition.count != 3 ||
            (abs(cameraPosition[0]) < size[0] / 2 && abs(cameraPosition[2]) < size[2] / 2))
        let location: String
        if inside {
            location = "from inside the \(place)"
        } else if setInfo?.interior == true {
            location = "from outside, looking into the \(place)"
        } else {
            location = "at the \(place)"
        }

        let sceneTime = set["time"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let time = switch sceneTime {
        case nil, "", "night", "midnight": "at night"
        case "evening": "in the evening"
        case "dawn": "at dawn"
        case "dusk": "at dusk"
        default: "during the day"
        }
        let depicted = (resolved?.cast ?? []).filter { $0.inFrustum && !$0.occluded }.sorted { $0.center < $1.center }
        expectedFacing = depicted.map(\.facing)
        let subjectLines = depicted.compactMap { person -> String? in
            guard let member = cast.first(where: { $0["id"]?.stringValue == person.id }) else { return nil }
            return Self.describe(member, person: person, peopleCount: depicted.count, catalog: catalog, composition: composition)
        }

        let periodLabel = switch set["period"]?.stringValue ?? root["period"]?.stringValue ?? period?.rawValue {
        case "period": "Period setting."
        case "fantasy": "Fantasy setting."
        case "modern": "Contemporary setting."
        default: ""
        }
        let castCount = depicted.count == 1 ? "One person." : "\(depicted.count) people."
        let population = resolved == nil ? "" : (depicted.isEmpty ? "Empty of people." : castCount)
        let singleBackView = composition == .referenceFocused && depicted.count == 1 && depicted[0].facing == "back"
        let angle = singleBackView ? ", looking at the subject from behind" : ""
        let opening = ["\(shotLabel.prefix(1).uppercased())\(shotLabel.dropFirst())", location, time]
            .filter { !$0.isEmpty }.joined(separator: " ") + angle
        let body = ([opening + ".", periodLabel, population] + subjectLines).filter { !$0.isEmpty }.joined(separator: "  ")
        let style = "Loose colored-pencil outlines, visible hatching, and soft painted shading.  Edge-to-edge wordless artwork."
        let direction = switch composition {
        case .descriptive:
            "Redraw the reference as one storyboard panel.  Match its composition, viewpoint, poses, and facing exactly."
        case .referenceFocused:
            "Trace the reference composition in colored pencil from the identical camera position.  Preserve each person's silhouette, direction, and scale, including partly visible figures.  Keep the same openings and objects in their original places.  Leave bare walls bare."
        }
        text = "SBFRM7.  " + AgeRemap.apply(RenderTextPolicy.prepare(body)) + "  " + direction + "  " + style
    }

    private static func describe(
        _ member: [String: JSONValue], person: Diagnostics.Person, peopleCount: Int, catalog: Scene3DCatalog,
        composition: Composition
    ) -> String {
        let look = member["look"]?.objectValue ?? [:]
        let age = look["age"]?.intValue
        let child = (age ?? 30) < 18
        let noun = switch look["sex"]?.stringValue {
        case "female": child ? "girl" : "woman"
        case "male": child ? "boy" : "man"
        default: child ? "child" : "person"
        }
        let appearance = age.map { "\($0)-year-old \(noun)" } ?? noun
        let hair = look["hair"]?.objectValue ?? [:]
        let hairDescription = [hair["style"]?.stringValue, hair["color"]?.stringValue]
            .compactMap { $0 }.map { label($0) }.joined(separator: " ")
        let glasses = look["glasses"]?.boolValue == true ||
            ["round", "rectangular"].contains(look["glasses"]?.stringValue ?? "")
        let features = [
            hairDescription.isEmpty ? nil : hairDescription + " hair",
            person.facing == "front" && glasses ? "glasses" : nil,
        ].compactMap { $0 }
        let withFeatures = features.isEmpty ? "" : " with " + features.joined(separator: " and ")
        let screenPosition = person.center < 380 ? "at left" : person.center > 644 ? "at right" : "near the center"
        let position = peopleCount > 1 ? " \(screenPosition)" : ""
        let orientation = switch person.facing {
        case "back": "seen from behind"
        case "front": "facing the viewer"
        default: "seen from the side"
        }
        let at = member["at"]?.objectValue ?? [:]
        let spot = at["spot"]?.stringValue ?? ""
        let pose = member["pose"]?.stringValue ?? ""
        let posture = catalog.poses.first { $0.id == pose }?.layoutPosture
        let action: String
        if pose.contains("binoculars") {
            action = spot.contains("window") ? "leans toward the open window" : "leans forward"
        } else if pose.contains("drive") {
            action = "sits at the wheel"
        } else if pose.contains("walk") {
            action = "walks"
        } else if pose.contains("run") {
            action = "runs"
        } else if pose.contains("read") {
            action = posture == .sitting ? "sits reading" : "reads"
        } else if pose.contains("lean") {
            action = "leans forward"
        } else {
            action = switch posture {
            case .sitting: "sits"
            case .lying: "lies down"
            case .crouching: "crouches"
            case .kneeling: "kneels"
            default: "stands"
            }
        }
        let hold = member["hold"]?.objectValue ?? [:]
        let propIDs = ["both", "left", "right"].compactMap { hold[$0]?.stringValue }
        var props: [String] = []
        for id in propIDs where !props.contains(id) { props.append(id) }
        let held = props.map { id in
            catalog.props.first { $0.id == id }?.displayName.lowercased() ?? label(id, prefix: "prop.")
        }
        let propClause: String
        if held.contains("binoculars"), person.facing == "back" {
            propClause = composition == .referenceFocused
                ? ", with both hands raised toward the view and the binoculars pointing away from the camera"
                : ", hands raised on the far side holding binoculars"
        } else {
            propClause = held.isEmpty ? "" : ", holding " + held.joined(separator: " and ")
        }
        if composition == .referenceFocused {
            let visibleFeatures = peopleCount <= 2 ? withFeatures : ""
            return "A \(appearance)\(visibleFeatures)\(position) \(action)\(propClause), \(orientation)."
        }
        return "A \(appearance)\(withFeatures)\(position), \(orientation), \(action)\(propClause)."
    }

    private static func label(_ id: String, prefix: String = "") -> String {
        Scene3DHelper.humanLabel(id, droppingPrefix: prefix).lowercased()
    }
}

struct DrawOverDrawing: Sendable {
    let image: Data
    let seed: UInt64
    let firstImage: Data?
    let artifactScore: Int
}

enum SceneDrawOver {
    static let preferenceKey = "drawOver3DScenes"
    static let defaultEnabled = false
    // The draw-over evaluation Mac has 36 GB. Keep automatic use disabled until
    // this memory class passes the fidelity bar, and guard manual use separately.
    static let minimumMemory: UInt64 = 16 * 1024 * 1024 * 1024

    static var canDraw: Bool {
        ProcessInfo.processInfo.physicalMemory >= minimumMemory &&
            (MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? 0) >= 10 * 1024 * 1024 * 1024 &&
            hasMemoryHeadroom()
    }

    static var automaticEnabled: Bool {
        UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? defaultEnabled
    }

    private static func hasMemoryHeadroom() -> Bool {
        var statistics = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return false }
        let reclaimablePages = UInt64(statistics.free_count) + UInt64(statistics.inactive_count)
        return reclaimablePages * UInt64(getpagesize()) >= 8 * 1024 * 1024 * 1024
    }

    static func makePipeline(
        adapter: URL, memoryOptimization: MemoryOptimizationConfig = .ultraLowMemory,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> Flux2Pipeline {
        try ModelPaths.require(.drawing)
        MLX.Memory.memoryLimit = TrainedLayoutModel.memoryLimitBytes
        let root = try RenderService.modelDirectory()
        ModelRegistry.customModelsDirectory = root
        TextEncoderModelDownloader.customModelsDirectory = root
        TextEncoderModelDownloader.reconfigureHubApi()
        try ModelRegistry.setPathOverride(root.appendingPathComponent("flux/transformer"), for: .transformer(.klein4B_bf16))
        try ModelRegistry.setPathOverride(root.appendingPathComponent("vae"), for: .vae(.smallDecoder))
        let pipeline = Flux2Pipeline(
            model: .klein4B,
            quantization: .init(textEncoder: .mlx4bit, transformer: .int4),
            memoryOptimization: memoryOptimization,
            vaeVariant: .smallDecoder,
            kleinEncoderPath: root.appendingPathComponent("text")
        )
        pipeline.memoryProfile = .conservative
        pipeline.keepTextEncoderLoaded = false
        pipeline.clearCacheEveryNSteps = memoryOptimization == .ultraLowMemory ? 1 : 5
        try await pipeline.loadModels { fraction, _ in
            progress(L("Loading image model: %@%%", String(Int(fraction * 100))))
        }
        _ = try pipeline.loadLoRA(.init(filePath: adapter.path, scale: StyleAdapter.scale))
        return pipeline
    }

    static func draw(
        pipeline: Flux2Pipeline, reference: Data, prompt: String, seed: UInt64,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> DrawOverDrawing {
        let render = try ReferenceImages.cgImage(reference, maximumEdge: 1024)
        func generate(_ seed: UInt64) async throws -> CGImage {
            try Task.checkCancellation()
            return try await pipeline.generateImageToImage(
                prompt: prompt, images: [render], height: 576, width: 1024, steps: 4,
                guidance: 1, seed: seed, upsamplePrompt: false, maxReferencePixels: 1_048_576,
                onProgress: { step, total in progress(L("Drawing %@ of %@…", String(step), String(total))) }
            )
        }
        let original = try await generate(seed)
        let score = await RenderTextPolicy.panelArtifactScore(original)
        let originalData = try png(original)
        if score > 0 {
            do {
                let retry = try await generate(seed &+ 1)
                let retryScore = await RenderTextPolicy.panelArtifactScore(retry)
                if retryScore < score {
                    return DrawOverDrawing(image: try png(retry), seed: seed &+ 1, firstImage: originalData, artifactScore: retryScore)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A completed panel is still available if its optional retry fails.
            }
        }
        return DrawOverDrawing(image: originalData, seed: seed, firstImage: nil, artifactScore: score)
    }

    static func pencilImage(_ render: Data) throws -> Data {
        let image = try ReferenceImages.cgImage(render, maximumEdge: 1024)
        let width = image.width
        let height = image.height
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let storage = context.data else { throw RenderError.encoding }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = storage.assumingMemoryBound(to: UInt8.self)
        let luminance = (0..<(width * height)).map { index in
            let start = index * 4
            return (54 * Int(pixels[start]) + 183 * Int(pixels[start + 1]) + 19 * Int(pixels[start + 2])) >> 8
        }
        for y in 0..<height {
            let above = max(0, y - 1) * width
            let below = min(height - 1, y + 1) * width
            let row = y * width
            for x in 0..<width {
                let index = row + x
                let tone = luminance[index]
                let horizontal = abs(luminance[row + min(width - 1, x + 1)] - luminance[row + max(0, x - 1)])
                let vertical = abs(luminance[below + x] - luminance[above + x])
                let contour = min(77, (horizontal + vertical) * 2)
                let darkness = 255 - tone
                let pencilStroke = (x + 2 * y) % 9 < 2 ? darkness / 12 : 0
                let crossStroke = (2 * x - y + height) % 13 < 1 ? darkness / 21 : 0
                let grain = ((x &* 73) ^ (y &* 151) ^ ((x + y) &* 131)) & 7
                let graphite = contour + pencilStroke + crossStroke + grain
                for channel in 0..<3 {
                    let offset = index * 4 + channel
                    let color = (Int(pixels[offset]) * 3 + tone) / 4
                    let paper = 255 - 5 * channel
                    pixels[offset] = UInt8(clamping: (color * 52 + paper * 48) / 100 - graphite)
                }
            }
        }
        guard let result = context.makeImage() else { throw RenderError.encoding }
        return try png(result)
    }

    private static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw RenderError.encoding
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw RenderError.encoding }
        return data as Data
    }
}
