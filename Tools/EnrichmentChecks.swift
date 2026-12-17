import Foundation
import Darwin
import MLX
import SwiftUI

enum EnrichmentChecks {
    private static let traitLeakCheckRegex = try! NSRegularExpression(
        pattern: #"\b(?:\d{1,3}-year-old|\d{1,3}\s+years?\s+old|middle[- ]aged|elderly|teens?|teenager|blonde?|brunette|redhead|glasses|spectacles|bespectacled|biracial|caucasian|(?:blue|green|hazel)\s+eyes|(?:light|dark|brown|fair)\s+skin)\b"#,
        options: .caseInsensitive
    )

    @MainActor
    static func runConan4BCheck(scriptURL: URL, modelRoot: URL) async throws {
        guard case .qwen3_4B(let directory) = ShotEnricher.resolveModel(at: modelRoot, forceFallback: true),
              directory.lastPathComponent == "text" else {
            throw ModelError.notInstalled(.drawing)
        }
        let imported = try ScreenplayImporter.read(scriptURL) { _ in }
        let five = Array(imported.frames.filter { !EntityTokens.mentioned($0.description, entities: imported.entities).filter { $0.kind == .character }.isEmpty }.prefix(5))
        precondition(five.count == 5, "Expected five Conan shots with character mentions")
        var draft = imported
        draft.frames = five
        let start = ContinuousClock.now
        var shotStart = start
        var durations: [Double] = []
        var descriptions: [UUID: String] = [:]
        let summary = try await RenderService.shared.enrich(
            draft: draft,
            forceFallback: true,
            progress: { _, _, _ in
                let now = ContinuousClock.now
                if shotStart != start { durations.append(seconds(shotStart.duration(to: now))) }
                shotStart = now
            },
            onShot: { id, description in descriptions[id] = description; return true }
        )
        durations.append(seconds(shotStart.duration(to: .now)))
        precondition(summary.totalShots == 5 && summary.enrichedShots + summary.fallbackShots == 5)
        precondition(summary.enrichedShots == descriptions.count && !descriptions.isEmpty)
        for frame in five {
            guard let description = descriptions[frame.id] else {
                precondition(!frame.sourceText.isEmpty && !frame.description.isEmpty, "Fallback must retain the parsed shot")
                continue
            }
            let resolved = try EntityTokens.resolve(description, entities: draft.entities)
            let words = resolved.split(whereSeparator: \.isWhitespace)
            precondition(!words.isEmpty && words.count <= 60, "Word count out of bounds: \(words.count)")
            let range = NSRange(location: 0, length: (resolved as NSString).length)
            precondition(traitLeakCheckRegex.firstMatch(in: resolved, range: range) == nil, "Trait leak in: \(resolved)")
            for entity in draft.entities where entity.kind == .character {
                let knownName = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: entity.name) + #"(?![\p{L}\p{N}])"#
                if resolved.range(of: knownName, options: [.regularExpression, .caseInsensitive]) != nil {
                    precondition(description.contains(EntityTokens.token(entity.id)), "Unlinked name in: \(resolved)")
                }
            }
        }
        precondition(descriptions.values.contains { !EntityTokens.matches($0).isEmpty }, "Expected re-linked characters")
        let active = MLX.Memory.activeMemory
        let cache = MLX.Memory.cacheMemory
        precondition(active < 1_048_576 && cache == 0, "Model memory was not released: active \(active), cache \(cache)")
        print("After unloading: \(active) active bytes, \(cache) cache bytes")
        print("PASS: Conan 4B enrichment (\(summary.enrichedShots) enriched, \(summary.fallbackShots) fallback, \(metrics(durations, peak: summary.peakMemoryBytes)))")
    }

    @MainActor
    static func measureImportedShots(scriptURL: URL, modelRoot: URL, unlimitedCache: Bool) async throws {
        var draft = try ScreenplayImporter.read(scriptURL) { _ in }
        draft.frames = Array(draft.frames.prefix(40))
        let (initial, imported) = draft.incorporating(into: StoryboardDocument())
        var document = initial
        let binding = Binding(get: { document }, set: { document = $0 })
        let service = RenderService { _ in
            let session = try await ShotEnricher.Session.load(modelRoot: modelRoot, cacheLimit: unlimitedCache ? nil : 256 * 1_024 * 1_024)
            printMemory("loaded")
            return session
        }
        printMemory("before load")
        var count = 0
        let summary = try await service.enrich(draft: imported, progress: { _, _, _ in }, onShot: { id, description in
            DocumentEditing.setImportedDescription(description, for: id, in: binding, undoManager: nil)
            count += 1
            printMemory("applied \(count)")
            return true
        })
        precondition(summary.modelLabel == "Qwen3.5-9B-4bit" && summary.enrichedShots + summary.fallbackShots == 40)
        printMemory("unloaded")
        print("Run completed: \(summary.enrichedShots) enriched, \(summary.fallbackShots) fallback, \(summary.peakMemoryBytes) peak active MLX bytes")
    }

    private static func printMemory(_ phase: String) {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS)
        let stats = MLX.Memory.snapshot()
        let line = "\(phase): active=\(stats.activeMemory) cache=\(stats.cacheMemory) peak=\(stats.peakMemory) "
            + "footprint=\(info.phys_footprint) lifetimePeak=\(info.ledger_phys_footprint_peak) "
            + "resident=\(info.resident_size) external=\(info.external) graphics=\(info.ledger_tag_graphics_footprint)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func metrics(_ times: [Double], peak: Int) -> String {
        let sorted = times.sorted()
        let middle = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        let mean = times.reduce(0, +) / Double(times.count)
        return String(format: "mean %.3f s/shot, median %.3f s/shot, MLX peak %.3f GB", mean, median, Double(peak) / 1e9)
    }

    static func runSelectedShotsBenchmark(
        selectedURL: URL,
        shotsJSONLURL: URL,
        outputURL: URL,
        modelRoot: URL,
        forceFallback: Bool,
        bibleURL: URL? = nil
    ) async throws {
        let selectedData = try Data(contentsOf: selectedURL)
        let selected = try JSONSerialization.jsonObject(with: selectedData) as? [String: Any] ?? [:]
        guard let sequences = selected["sequences"] as? [[String: Any]],
              let expectedCount = selected["total_target_shots"] as? Int, expectedCount > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var locLookup: [String: String] = [:]
        if let bibleURL,
           let bibleData = try? Data(contentsOf: bibleURL),
           let bible = try? JSONSerialization.jsonObject(with: bibleData) as? [String: Any],
           let screenplays = bible["screenplays"] as? [[String: Any]] {
            for sp in screenplays {
                let spName = sp["screenplay"] as? String ?? ""
                for loc in sp["locations"] as? [[String: Any]] ?? [] {
                    let locName = (loc["name"] as? String ?? "").normalizedName
                    let desc = loc["description"] as? String ?? ""
                    locLookup[spName + "::" + locName] = desc
                }
            }
        }

        // Load prototype 9B descriptions from shots.jsonl keyed by (screenplay, source_text).
        var protoByKey: [String: String] = [:]
        do {
            let jsonl = try String(contentsOf: shotsJSONLURL, encoding: .utf8)
            for line in jsonl.components(separatedBy: .newlines) where !line.isEmpty {
                if let rowData = line.data(using: .utf8),
                   let row = try? JSONSerialization.jsonObject(with: rowData) as? [String: Any],
                   let sp = row["screenplay"] as? String,
                   let src = row["source_text"] as? String,
                   let heading = row["scene_heading"] as? String,
                   let models = row["models"] as? [String: Any],
                   let q9 = models["qwen3_5_9b_4bit"] as? [String: Any],
                   let desc = q9["visual_description"] as? String {
                    protoByKey[sp + "::" + heading + "::" + src] = desc
                }
            }
        }

        MLX.Memory.peakMemory = 0
        let session = try await ShotEnricher.Session.load(modelRoot: modelRoot, forceFallback: forceFallback)


        var rows: [String] = []
        var times: [Double] = []
        var validCount = 0
        var under60Count = 0
        var leakCount = 0
        var processed = 0
        let total = sequences.reduce(0) { $0 + ($1["shots"] as? [[String: Any]] ?? []).count }

        for seq in sequences {
            let spName = seq["screenplay"] as? String ?? ""
            let locName = (seq["location_name"] as? String ?? "").normalizedName
            let locDesc = locLookup[spName + "::" + locName] ?? ""
            let shots = seq["shots"] as? [[String: Any]] ?? []
            var previousShots: [String] = []
            for shot in shots {
                let heading = shot["scene_heading"] as? String ?? ""
                let chars = shot["characters_so_far"] as? [String] ?? []
                let speaker = shot["preceding_speaker"] as? String ?? ""
                let action = shot["action_text"] as? String ?? ""
                let sourceText = shot["source_text"] as? String ?? action
                let isTarget = shot["is_target"] as? Bool ?? false
                let entities = chars.map { StoryEntity(kind: .character, name: $0) }
                let pack = ShotEnrichmentPolicy.formatContextPack(
                    sceneHeading: heading,
                    locationDescription: locDesc,
                    charactersSoFar: chars,
                    previousShots: previousShots,
                    precedingSpeaker: speaker,
                    currentAction: action
                )
                processed += 1
                let start = ContinuousClock.now
                let outcome = try await session.enrichShot(contextPack: pack, entities: entities)
                let elapsed = seconds(start.duration(to: .now))
                let appDesc = outcome.usedFallback ? action : try EntityTokens.resolve(outcome.linkedDescription, entities: entities)
                previousShots.append(appDesc)
                if processed.isMultiple(of: 5) || processed == total {
                    FileHandle.standardError.write(Data("Processed \(processed)/\(total) shots\n".utf8))
                }

                if isTarget {
                    times.append(elapsed)
                    if !outcome.usedFallback { validCount += 1 }
                    if appDesc.split(whereSeparator: \.isWhitespace).count <= 60 { under60Count += 1 }
                    let range = NSRange(location: 0, length: (appDesc as NSString).length)
                    if traitLeakCheckRegex.firstMatch(in: appDesc, range: range) != nil { leakCount += 1 }
                    guard let prototype = protoByKey[spName + "::" + heading + "::" + sourceText], !prototype.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let record: [String: Any] = [
                        "screenplay": spName,
                        "source_text": sourceText,
                        "prototype_9b_description": prototype,
                        "app_description": appDesc,
                        "seconds": (elapsed * 1000).rounded() / 1000
                    ]
                    let lineData = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
                    rows.append(String(decoding: lineData, as: UTF8.self))
                }
            }
        }

        guard rows.count == expectedCount else { throw CocoaError(.fileReadCorruptFile) }
        try (rows.joined(separator: "\n") + "\n").write(to: outputURL, atomically: true, encoding: .utf8)
        await session.unload()
        print("Model: \(session.choice.label) | shots: \(times.count) | valid: \(validCount)/\(times.count) | <=60w: \(under60Count)/\(times.count) | leaks: \(leakCount) | \(metrics(times, peak: MLX.Memory.peakMemory))")
    }
}
