import AppKit
import Foundation

@MainActor
enum SentencePanelChecks {
    static func run(input: URL, output: URL, layout: Bool = true) async throws {
        let sentences = try String(contentsOf: input, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !sentences.isEmpty else { throw CocoaError(.coderInvalidValue) }
        let shots = sentences.enumerated().map { index, sentence in
            SceneLayoutChecks.DescriptionSuite.Shot(id: String(format: "%02d", index + 1), text: sentence)
        }
        if layout {
            try await SceneLayoutChecks.layoutDescriptions(shots, output: output, requirePreferredModel: true,
                                                           sceneSuffix: "-scene.json")
        }

        let app = NSApplication.shared
        if app.activationPolicy() == .prohibited { app.setActivationPolicy(.accessory) }
        let renderer = try SceneRenderer(hostMode: .noWindow)
        var panels: [(String, NSImage)] = []
        var missing = [String]()
        do {
            for shot in shots {
                let base = output.appendingPathComponent(shot.id)
                func path(_ suffix: String) -> URL { URL(fileURLWithPath: base.path + suffix) }
                let sceneURL = path("-scene.json")
                guard FileManager.default.fileExists(atPath: sceneURL.path) else {
                    missing.append(shot.id)
                    continue
                }
                let source = try Data(contentsOf: sceneURL)
                let scene = try JSONDecoder().decode(JSONValue.self, from: source)
                let render: Rendered3DResult
                do {
                    render = try await renderer.render(source, size: CGSize(width: 1024, height: 576), background: "paper")
                } catch {
                    let detail = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
                    throw NSError(domain: "SentencePanelChecks", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "Shot \(shot.id): \(detail)"
                    ])
                }
                let pencil = try SceneDrawOver.pencilImage(render.pngData)
                try render.pngData.write(to: path("-3d.png"), options: .atomic)
                try pencil.write(to: path("-pencil.png"), options: .atomic)
                let diagnostics = render.diagnosticsJSON.flatMap {
                    try? JSONDecoder().decode(Scene3DDiagnostics.self, from: Data($0.utf8))
                }
                try summary(shot.text, scene: scene, diagnostics: diagnostics)
                    .write(to: path("-summary.txt"), atomically: true, encoding: .utf8)
                guard let image = NSImage(data: pencil) else { throw CocoaError(.fileReadCorruptFile) }
                panels.append((shot.text, image))
            }
            if !panels.isEmpty {
                try contactSheet(panels).write(to: output.appendingPathComponent("contact.png"), options: .atomic)
            }
        } catch {
            await renderer.unloadAndTeardown()
            throw error
        }
        await renderer.unloadAndTeardown()
        if !missing.isEmpty {
            throw CocoaError(.fileNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "Missing layouts for sentence numbers " + missing.joined(separator: ", ")
            ])
        }
    }

    private static func summary(_ sentence: String, scene: JSONValue, diagnostics: Scene3DDiagnostics?) -> String {
        let setID = scene["set"]?["id"]?.stringValue ?? "unknown"
        let set = Scene3DCatalogStore.shared.current().set(for: setID)
        var lines = [sentence, "", "Set: \(set?.name ?? setID) (\(setID))"]
        for actor in scene["cast"]?.arrayValue ?? [] {
            let look = actor["look"]
            let at = actor["at"]
            let mark = at?["spot"]?.stringValue ?? "world position"
            let position = SceneLayoutBlocking.position(at, in: set?.spots ?? []).map {
                [ $0.x, $0.y, $0.z ].map { String(format: "%.2f", $0) }.joined(separator: ", ")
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

    private static func contactSheet(_ panels: [(String, NSImage)]) throws -> Data {
        let columns = min(3, panels.count)
        let panelWidth: CGFloat = 376
        let panelHeight = panelWidth * 9 / 16
        let gap: CGFloat = 16
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black]
        let labels = panels.map { NSAttributedString(string: $0.0, attributes: attributes) }
        let textHeights = labels.map {
            ceil($0.boundingRect(with: NSSize(width: panelWidth, height: .greatestFiniteMagnitude),
                                 options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        }
        let rows = stride(from: 0, to: panels.count, by: columns).map { first in
            panelHeight + gap + (textHeights[first..<min(first + columns, panels.count)].max() ?? 0)
        }
        let size = NSSize(width: CGFloat(columns) * panelWidth + CGFloat(columns + 1) * gap,
                          height: rows.reduce(gap) { $0 + $1 + gap })
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            var top = size.height - gap
            for (row, height) in rows.enumerated() {
                for column in 0..<columns {
                    let index = row * columns + column
                    guard index < panels.count else { break }
                    let x = gap + CGFloat(column) * (panelWidth + gap)
                    panels[index].1.draw(in: NSRect(x: x, y: top - panelHeight, width: panelWidth, height: panelHeight))
                    let text = NSRect(x: x, y: top - panelHeight - gap - textHeights[index],
                                      width: panelWidth, height: textHeights[index])
                    labels[index].draw(with: text, options: [.usesLineFragmentOrigin, .usesFontLeading])
                }
                top -= height + gap
            }
            return true
        }
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        return png
    }
}
