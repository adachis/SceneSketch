import CoreML
import Foundation
import Vision

enum RenderTextPolicy {
    static func letteringScore(_ image: CGImage, cpuOnly: Bool = false) -> Int {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = cpuOnly ? .fast : .accurate
        if cpuOnly, let stages = try? request.supportedComputeStageDevices {
            for (stage, devices) in stages {
                if let cpu = devices.first(where: { if case .cpu = $0 { true } else { false } }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0.012
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return 0 }
        return (request.results ?? []).reduce(0) { score, observation in
            guard let text = observation.topCandidates(1).first, text.confidence >= 0.4 else { return score }
            let characters = text.string.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            return score + (characters >= 2 ? characters : 0)
        }
    }

    static func panelArtifactScore(_ image: CGImage) async -> Int {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let score = letteringScore(image, cpuOnly: true) + (hasPanelBorder(image) ? 4 : 0)
                continuation.resume(returning: score)
            }
        }
    }

    private static func hasPanelBorder(_ image: CGImage) -> Bool {
        let width = 256, height = 144
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let data = context.data else { return false }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        func hasRule(horizontal: Bool, farEdge: Bool) -> Bool {
            let length = horizontal ? width : height
            let depth = horizontal ? height : width
            for offset in 1...12 {
                let line = farEdge ? depth - 1 - offset : offset
                let margin = farEdge ? line + 2 : line - 2
                guard margin >= 0, margin < depth else { continue }
                var dark = 0
                var lighter = 0
                for index in 8..<(length - 8) {
                    let sample = horizontal ? line * width + index : index * width + line
                    let outside = horizontal ? margin * width + index : index * width + margin
                    if pixels[sample] < 95 {
                        dark += 1
                        if Int(pixels[outside]) - Int(pixels[sample]) >= 40 { lighter += 1 }
                    }
                }
                if dark * 10 >= (length - 16) * 9 && lighter * 4 >= (length - 16) * 3 { return true }
            }
            return false
        }
        let top = hasRule(horizontal: true, farEdge: true)
        let bottom = hasRule(horizontal: true, farEdge: false)
        let left = hasRule(horizontal: false, farEdge: false)
        let right = hasRule(horizontal: false, farEdge: true)
        return (top && bottom) || (left && right) || ((top || bottom) && (left || right))
    }

    static func prepare(_ input: String) -> String {
        var result = input
        let replacements: [(String, String)] = [
            (#"(?i)\b(menu\s+boards?|chalkboards?|blackboards?)\b"#, "blank board"),
            (#"(?i)\b(menus?)\b"#, "blank card"),
            (#"(?i)(?<!hand )\b(signs?|signage|posters?|billboards?)\b(?!\s+(?:language|of\b))"#, "blank panel"),
            (#"(?i)\b(newspapers?)\b"#, "plain folded paper"),
            (#"(?i)\b(logos?|watermarks?|captions?|subtitles?)\b"#, "plain surface"),
            (#"(?i)\b(reading|saying|label(?:l)?ed|printed with|bearing the words|with the text|that reads|that says)\s*[\"“][^\"”]*[\"”]"#, "with a blank surface"),
            (#"(?i)\b(reading|saying|label(?:l)?ed|printed with|bearing the words|with the text|that reads|that says)\s*'[^']*'"#, "with a blank surface")
        ]
        for (pattern, replacement) in replacements {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return result
    }
}
