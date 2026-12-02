import ArcaeaCore
import SwiftUI

@MainActor
final class OcrBatchInlineDrafts: ObservableObject {
    struct Edit {
        var chartID: Int?
        var draft: ScoreDraft
    }

    private struct Pending {
        let token = UUID()
        var expecting: OcrBatchItem
        let edit: Edit
        var failed = false
    }

    @Published private var pending: [UUID: Pending] = [:]

    var hasPending: Bool { !pending.isEmpty }
    var hasFailure: Bool { pending.values.contains(where: \.failed) }
    func edit(for id: UUID) -> Edit? { pending[id]?.edit }
    func failed(_ id: UUID) -> Bool { pending[id]?.failed == true }

    func closeOverview(batchID: UUID, coordinator: OcrFlowCoordinator) {
        guard let batch = coordinator.batch, batch.id == batchID else { return }
        if !coordinator.batchEditable || (batch.status == .paused && coordinator.batchProgress == nil && !hasPending) {
            coordinator.finish()
            return
        }
        coordinator.runBatchAction {
            try await coordinator.waitForBatchWrites()
            guard coordinator.batch?.id == batchID, !self.hasFailure else { return }
            try await coordinator.pauseBatch(dismiss: true)
        }
    }

    func discardFailed(_ id: UUID) {
        if failed(id) { pending[id] = nil }
    }

    func retry(batchID: UUID, item: OcrBatchItem, coordinator: OcrFlowCoordinator) {
        guard let change = pending[item.id], change.failed else { return }
        pending[item.id] = nil
        update(change.edit, batchID: batchID, item: item, coordinator: coordinator)
    }

    func update(_ edit: Edit, batchID: UUID, item: OcrBatchItem, coordinator: OcrFlowCoordinator) {
        let id = item.id
        let change = Pending(expecting: pending[id]?.expecting ?? item, edit: edit)
        pending[id] = change
        coordinator.enqueueBatchWrite {
            guard let current = self.pending[id], current.token == change.token else { return }
            do {
                try await coordinator.editBatchRow(batchID: batchID, item: current.expecting,
                    chartID: current.edit.chartID, draft: current.edit.draft)
                if self.pending[id]?.token == change.token { self.pending[id] = nil }
                else if coordinator.batch?.id == batchID, let saved = coordinator.batch?.items.first(where: { $0.id == id }) {
                    self.pending[id]?.expecting = saved
                }
            } catch {
                if self.pending[id]?.token == change.token {
                    self.pending[id]?.failed = true
                    coordinator.notice = "本张草稿未暂存。\(error.localizedDescription)"
                }
            }
        }
    }
}
