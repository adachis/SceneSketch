import Observation
import SwiftUI

@MainActor @Observable
final class ImportDescription {
    struct Progress {
        let current: Int
        let total: Int
        let paused: Bool
    }

    private(set) var progress: Progress?
    private(set) var failure: String?
    private var task: Task<Void, Never>?
    private var taskID: UUID?
    private struct Pending {
        let draft: ScreenplayDraft
        let onComplete: @MainActor (Set<UUID>) -> Void
    }

    private var pending: [Pending] = []
    private var originals: [UUID: String] = [:]

    func enqueue(_ draft: ScreenplayDraft, document: Binding<StoryboardDocument>, undoManager: UndoManager?,
                 service: RenderService = .shared,
                 onComplete: @escaping @MainActor (Set<UUID>) -> Void = { _ in }) {
        guard !draft.frames.isEmpty else { return }
        for frame in draft.frames { originals[frame.id] = frame.description }
        pending.append(Pending(draft: draft, onComplete: onComplete))
        guard task == nil else { return }
        failure = nil
        progress = Progress(current: 1, total: draft.frames.count, paused: false)
        let id = UUID()
        taskID = id
        task = Task {
            defer {
                if taskID == id {
                    task = nil
                    taskID = nil
                    progress = nil
                    originals.removeAll()
                }
            }
            while !pending.isEmpty && !Task.isCancelled {
                let job = pending.removeFirst()
                let next = job.draft
                do {
                    _ = try await service.enrich(draft: next, shouldDescribe: { frame in
                        self.canDescribe(frame.id, in: document.wrappedValue)
                    }, progress: { current, total, paused in
                        guard self.taskID == id else { return }
                        self.progress = Progress(current: current, total: total, paused: paused)
                    }, onShot: { id, description in
                        guard self.canDescribe(id, in: document.wrappedValue) else { return false }
                        self.originals.removeValue(forKey: id)
                        let library = Set(document.wrappedValue.entities.map(\.id))
                        var updated = description
                        for entity in next.entities where !library.contains(entity.id) {
                            updated = updated.replacingOccurrences(of: EntityTokens.token(entity.id), with: entity.name)
                        }
                        DocumentEditing.setImportedDescription(updated, for: id, in: document, undoManager: undoManager)
                        return true
                    })
                } catch is CancellationError {
                    break
                } catch {
                    if taskID == id { failure = L("Couldn’t describe the imported shots.") }
                }
                guard taskID == id else { break }
                for frame in next.frames { originals.removeValue(forKey: frame.id) }
                if !Task.isCancelled { job.onComplete(Set(next.frames.map(\.id))) }
            }
        }
    }

    func documentChanged(_ document: StoryboardDocument) {
        guard !originals.isEmpty else { return }
        let unchanged = Set(document.frames.compactMap { originals[$0.id] == $0.description ? $0.id : nil })
        originals = originals.filter { unchanged.contains($0.key) }
    }

    private func canDescribe(_ id: UUID, in document: StoryboardDocument) -> Bool {
        guard !Task.isCancelled, let original = originals[id],
              let frame = document.frames.first(where: { $0.id == id }) else { return false }
        return frame.description == original
    }

    func cancel() {
        pending.removeAll()
        originals.removeAll()
        task?.cancel()
        task = nil
        taskID = nil
        progress = nil
    }
}
