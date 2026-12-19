import Foundation
import Synchronization

/// Holds background layouts without marking the open file as edited.
final class OpeningSceneLayouts: Sendable, Equatable {
    private struct Entry: Sendable {
        let original: StoryboardFrame
        let updated: StoryboardFrame
    }

    private let entries = Mutex<[UUID: Entry]>([:])

    // The cache does not participate in document edits or undo comparisons.
    static func == (_: OpeningSceneLayouts, _: OpeningSceneLayouts) -> Bool { true }

    func store(before: StoryboardFrame, after: StoryboardFrame) {
        entries.withLock { $0[before.id] = Entry(original: before, updated: after) }
    }

    func applying(to document: StoryboardDocument) -> StoryboardDocument {
        entries.withLock { entries in
            guard !entries.isEmpty else { return document }
            var result = document
            for index in result.frames.indices {
                let frame = result.frames[index]
                guard let entry = entries[frame.id], frame == entry.original else { continue }
                result.frames[index] = entry.updated
            }
            return result
        }
    }
}
