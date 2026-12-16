import ArcaeaCore
import Foundation
import SwiftUI

struct ScoreReview {
    let catalogData: Data
    let catalog: CloudCatalog
    let mapping: [Int: String]
    let baselineURL: URL
    let previous: CloudScoreBaseline?
    let original: ScoreBackupRestorePreview
    let local: [String: CloudScoreChart]
    let remote: CloudScoreRemote
    let plan: CloudScorePlan
}

@MainActor
final class CloudStore: ObservableObject {
    @Published private var session: CloudSession?
    @Published private(set) var response: CloudResponse?
    @Published private(set) var catalog: CloudCatalog?
    @Published private(set) var errorMessage: String?
    @Published private(set) var restoreFailed = false
    @Published private(set) var requiresPairing = false
    @Published private(set) var isPairing = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var isSyncingScores = false
    @Published private(set) var scoreReview: ScoreReview?
    @Published private(set) var scoreChoices: [String: CloudScoreChoice] = [:]
    @Published private(set) var scoreMessage: String?
    @Published private(set) var sessionID = UUID()
    @Published private(set) var practicePreview: PracticeSyncPreview?
    @Published private(set) var practicePendingCount = 0
    @Published private(set) var practiceErrorMessage: String?
    @Published private(set) var practiceMessage: String?
    @Published private(set) var isFetchingPractice = false
    @Published private(set) var isSavingPractice = false
    @Published private(set) var practiceNeedsFetch = false
    @Published private(set) var practiceWriteDenied = false

    var isBound: Bool { session != nil }
    var mode: CloudMode? { session?.mode }
    var needsKey: Bool { session?.mode == .e2ee && session?.key == nil }
    var canWriteScores: Bool { session?.canWritePractice == true }
    var canConfirmScores: Bool {
        guard let scoreReview, !isSyncingScores, !isRefreshing, !isPairing, !requiresPairing, !needsKey else { return false }
        return scoreReview.plan.conflicts.allSatisfy { scoreChoices[$0.chartId] != nil }
    }
    var canWritePractice: Bool { session?.canWritePractice == true && !practiceWriteDenied }
    var canConfirmPractice: Bool {
        guard let preview = practicePreview, isBound, !needsKey, !requiresPairing,
              !isPairing, !isFetchingPractice, !isSavingPractice, !practiceNeedsFetch,
              preview.plan.conflicts.isEmpty else { return false }
        return !preview.plan.requiresUpload || canWritePractice
    }

    private let api: CloudApi
    private let scoreClient: CloudScoreClient
    private let keychain = KeychainStore()
    private let service: String
    private let account: String
    private var didRestore = false
    private var operationID = UUID()
    private var practiceOperationID = UUID()

    init(api: CloudApi = CloudApi(), service: String = "dev.chartarchive.arcaea.cloud", account: String = "paired-profile",
         scoreClient: CloudScoreClient = CloudScoreClient()) {
        self.api = api
        self.scoreClient = scoreClient
        self.service = service
        self.account = account
    }

    func restore() {
        guard !didRestore else { return }
        didRestore = true
        do {
            if let data = try keychain.load(service: service, account: account) {
                session = try JSONDecoder().decode(CloudSession.self, from: data)
            }
            restoreFailed = false
            errorMessage = nil
        } catch {
            restoreFailed = true
            errorMessage = "无法读取已保存的绑定。\(error.localizedDescription)"
        }
    }

    func retryRestore() {
        cancelPending()
        cancelPractice()
        session = nil
        response = nil
        catalog = nil
        didRestore = false
        restore()
        sessionID = UUID()
    }

    func pair(text: String, key: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        restore()
        guard !restoreFailed else { return false }
        cancelPractice()
        let id = beginOperation()
        isPairing = true
        defer { finishOperation(id) }
        do {
            let input = try CloudPairing.parse(text: text, key: key)
            let paired = try await api.pair(input)
            guard isCurrent(id) else { return false }
            do {
                try persist(paired)
            } catch {
                errorMessage = "无法保存绑定凭据。\(error.localizedDescription)"
                return false
            }
            session = paired
            response = nil
            catalog = nil
            requiresPairing = false
            sessionID = UUID()
            return true
        } catch {
            if isCurrent(id), !(error is CancellationError) {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    @discardableResult
    func updateKey(_ key: String) -> Bool {
        guard let session, session.mode == .e2ee else { return false }
        do {
            let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CloudCrypto.isValidKey(value) else { throw CloudError.invalidKey }
            let updated = try session.withKey(value)
            do {
                try persist(updated)
            } catch {
                errorMessage = "无法保存解密密钥。\(error.localizedDescription)"
                return false
            }
            cancelPending()
            cancelPractice()
            self.session = updated
            response = nil
            catalog = nil
            errorMessage = nil
            sessionID = UUID()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func refresh(catalogData: Data) async {
        guard !Task.isCancelled else { return }
        restore()
        guard let session, !restoreFailed, !requiresPairing, !needsKey, !isPairing, !isSyncingScores else { return }
        let id = beginOperation()
        isRefreshing = true
        defer { finishOperation(id) }
        do {
            let currentCatalog = try CloudCatalog.read(data: catalogData)
            let fetched = try await api.fetchBest(session: session, catalog: currentCatalog)
            guard isCurrent(id) else { return }
            catalog = currentCatalog
            response = fetched
        } catch {
            guard isCurrent(id), !(error is CancellationError) else { return }
            response = nil
            catalog = nil
            errorMessage = error.localizedDescription
            if let httpError = error as? CloudHttpError, httpError.authorizationExpired {
                requiresPairing = true
                cancelPractice()
            }
        }
    }

    @discardableResult
    func unbind() -> Bool {
        cancelPending()
        cancelPractice()
        do {
            try keychain.delete(service: service, account: account)
            session = nil
            response = nil
            catalog = nil
            errorMessage = nil
            restoreFailed = false
            requiresPairing = false
            didRestore = true
            sessionID = UUID()
            return true
        } catch {
            errorMessage = "解除绑定失败，凭据仍保留在设备上。\(error.localizedDescription)"
            return false
        }
    }

    func cancelPending() {
        operationID = UUID()
        isPairing = false
        isRefreshing = false
        isSyncingScores = false
        discardScoreReview()
    }

    func discardScoreReview() {
        scoreReview = nil
        scoreChoices = [:]
        scoreMessage = nil
    }

    func chooseScore(_ choice: CloudScoreChoice?, chartId: String) {
        guard !isSyncingScores else { return }
        scoreChoices[chartId] = choice
    }

    func chooseAllScores(_ choice: CloudScoreChoice) {
        guard !isSyncingScores, let scoreReview else { return }
        scoreChoices = Dictionary(uniqueKeysWithValues: scoreReview.plan.conflicts.map { ($0.chartId, choice) })
    }

    private func baselineURL(store: AppStore, session: CloudSession) throws -> URL {
        let identity = PracticeSyncIdentity(session: session)
        let database = try store.readPracticeSyncState(identity: identity).context.databaseID
        guard let uuid = UUID(uuidString: database) else { throw CloudError.invalidResponse }
        return store.scoresDatabaseURL.deletingLastPathComponent()
            .appendingPathComponent("score-sync-\(uuid.uuidString)-\(session.profileId)-\(session.mode.rawValue).json")
    }

    func reviewScores(store: AppStore) async {
        guard !Task.isCancelled, let session, !requiresPairing, !needsKey, !isPairing, !isSyncingScores,
              store.catalogState == .ready, let data = store.snapshot.webCatalogData else { return }
        let id = beginOperation()
        isSyncingScores = true
        defer { finishOperation(id) }
        do {
            let catalog = try CloudCatalog.read(data: data)
            let mapping = PracticeSync.chartMapping(songs: store.snapshot.songs, catalog: catalog)
            guard !mapping.isEmpty else { throw CloudError.invalidResponse }
            let url = try baselineURL(store: store, session: session)
            let previous: CloudScoreBaseline?
            do {
                previous = try JSONDecoder().decode(CloudScoreBaseline.self, from: Data(contentsOf: url))
            } catch CocoaError.fileReadNoSuchFile {
                previous = nil
            }
            let original = try store.previewBackupRestore(data: store.exportBackup())
            guard original.diff.isEmpty, original.changedPlanIDs.isEmpty else { throw ScoreStore.StoreError.stalePreview }
            let local = CloudScoreMerge.localCharts(backup: original.backup, mapping: mapping)
            let remote = try await scoreClient.fetch(session: session, catalog: catalog, mapping: mapping, previous: previous)
            guard isCurrent(id) else { return }
            let plan = CloudScoreMerge.merge(local: local, remote: remote.baseline.charts, baseline: previous,
                                             catalog: catalog, mapping: mapping)
            scoreReview = ScoreReview(catalogData: data, catalog: catalog, mapping: mapping, baselineURL: url,
                                      previous: previous, original: original, local: local, remote: remote, plan: plan)
        } catch {
            if isCurrent(id) { scoreError(error) }
        }
    }

    func confirmScores(store: AppStore, publish: Bool) async {
        guard !Task.isCancelled, canConfirmScores, let session, let review = scoreReview,
              !publish || canWriteScores else { return }
        let id = operationID
        isSyncingScores = true
        errorMessage = nil
        defer { finishOperation(id) }
        do {
            let latest = try await scoreClient.fetch(session: session, catalog: review.catalog, mapping: review.mapping,
                                                     previous: review.previous)
            guard isCurrent(id) else { return }
            guard review.remote.sameRevisions(as: latest) else { throw CloudScoreSyncError.stale }
            guard store.catalogState == .ready, store.snapshot.webCatalogData == review.catalogData,
                  try baselineURL(store: store, session: session) == review.baselineURL else {
                throw ScoreStore.StoreError.stalePreview
            }
            let plan = CloudScoreMerge.merge(local: review.local, remote: latest.baseline.charts, baseline: review.previous,
                                             choices: scoreChoices, catalog: review.catalog, mapping: review.mapping)
            guard plan.conflicts == review.plan.conflicts else { throw CloudScoreSyncError.stale }
            let merged = try plan.applying(to: review.original.backup, mapping: review.mapping, timestamp: ScoreStore.currentTimestamp())
            let preview = try store.previewBackupRestore(data: JSONEncoder().encode(merged))
            guard preview.stateToken == review.original.stateToken, preview.changedPlanIDs.isEmpty else {
                throw ScoreStore.StoreError.stalePreview
            }
            let accepted: CloudScoreBaseline
            if publish {
                accepted = try await scoreClient.publish(plan, against: latest, session: session, catalog: review.catalog)
            } else {
                // Pull acknowledges exactly what was read. Local choices still need publishing.
                accepted = latest.baseline
            }
            guard isCurrent(id) else { return }
            guard store.snapshot.webCatalogData == review.catalogData else { throw ScoreStore.StoreError.stalePreview }
            if !preview.diff.isEmpty {
                try store.restoreBackup(preview)
                cancelPractice()
                refreshPracticePending(store: store)
            }
            try JSONEncoder().encode(accepted).write(to: review.baselineURL, options: [.atomic, .completeFileProtection])
            discardScoreReview()
            let summary = preview.diff.summary
            let action = publish ? "已双向同步" : "已拉取合并"
            let message = "\(action)。本机新增 \(summary.added) 张，更新 \(summary.modified) 张，删除 \(summary.deleted) 张。"
            isSyncingScores = false
            await refresh(catalogData: review.catalogData)
            if self.session == session, !isSyncingScores, scoreReview == nil { scoreMessage = message }
        } catch {
            guard isCurrent(id) else { return }
            discardScoreReview()
            scoreError(error)
        }
    }

    private func scoreError(_ error: Error) {
        errorMessage = error.localizedDescription
        if case let CloudScoreSyncError.partial(cause) = error {
            if (cause as? CloudHttpError)?.authorizationExpired == true { requiresPairing = true }
        } else if (error as? CloudHttpError)?.authorizationExpired == true {
            requiresPairing = true
        }
        if requiresPairing { cancelPractice() }
    }

    func refreshPracticePending(store: AppStore) {
        guard let session else {
            practicePendingCount = store.plans.values.filter { !$0.isEmpty }.count
            return
        }
        do {
            let read = try store.readPracticeSyncState(identity: PracticeSyncIdentity(session: session))
            let mapping: [Int: String]?
            if store.catalogState == .ready, let data = store.snapshot.webCatalogData {
                mapping = PracticeSync.chartMapping(songs: store.snapshot.songs, catalog: try CloudCatalog.read(data: data))
            } else { mapping = nil }
            practicePendingCount = PracticeSyncPreview.pendingCount(read: read, mapping: mapping)
        } catch {
            practiceErrorMessage = error.localizedDescription
        }
    }

    func fetchPractice(store: AppStore, afterConflict: Bool = false) async {
        guard !Task.isCancelled else { return }
        restore()
        guard let session, !restoreFailed, !requiresPairing, !needsKey, !isPairing else { return }
        let id = UUID()
        practiceOperationID = id
        let binding = sessionID
        isFetchingPractice = true
        isSavingPractice = false
        practiceNeedsFetch = true
        practiceErrorMessage = nil
        practiceMessage = nil
        if let previous = practicePreview {
            practicePreview = try? PracticeSyncPreview(read: previous.read, snapshot: previous.snapshot,
                                                       songs: previous.songs, catalog: previous.catalog)
        }
        refreshPracticePending(store: store)
        defer { finishPractice(id) }
        do {
            guard store.catalogState == .ready, let data = store.snapshot.webCatalogData else {
                throw CloudError.invalidResponse
            }
            let read = try store.readPracticeSyncState(identity: PracticeSyncIdentity(session: session))
            let songs = store.snapshot.songs
            let catalog = try CloudCatalog.read(data: data)
            let fetched = try await api.fetchPractice(session: session)
            guard practiceIsCurrent(id, binding: binding) else { return }
            practicePreview = try PracticeSyncPreview(read: read, snapshot: fetched, songs: songs, catalog: catalog)
            practiceNeedsFetch = false
            practiceWriteDenied = false
            if afterConflict {
                practiceMessage = "云端版本已改变，已重新读取。请检查新预览并重新选择冲突后确认。"
            }
            refreshPracticePending(store: store)
        } catch {
            guard practiceIsCurrent(id, binding: binding), !(error is CancellationError) else { return }
            handlePracticeError(error)
        }
    }

    func resolvePracticeConflict(id: String, choice: PracticeConflictChoice) {
        guard !isFetchingPractice, !isSavingPractice, !practiceNeedsFetch, var preview = practicePreview else { return }
        do {
            try preview.resolve(id: id, choice: choice)
            practicePreview = preview
        } catch { practiceErrorMessage = error.localizedDescription }
    }

    func confirmPractice(store: AppStore) async {
        guard !Task.isCancelled, let session, let preview = practicePreview else { return }
        guard canConfirmPractice else {
            if preview.plan.requiresUpload && !canWritePractice { handlePracticeError(PracticeSyncError.readonly) }
            return
        }
        let id = UUID()
        practiceOperationID = id
        let binding = sessionID
        isSavingPractice = true
        practiceErrorMessage = nil
        practiceMessage = nil
        defer { finishPractice(id) }
        do {
            let current = try store.readPracticeSyncState(identity: PracticeSyncIdentity(session: session)).context
            let context = preview.read.context
            guard current.identity == context.identity, current.databaseID == context.databaseID,
                  current.epoch == context.epoch, current.generation == context.generation,
                  current.baselineRevision == context.baselineRevision else {
                throw ScoreStore.StoreError.stalePracticeContext
            }
            let revision: Int64
            if preview.plan.requiresUpload {
                revision = try await api.uploadPractice(session: session, plan: preview.plan)
            } else { revision = preview.plan.revision }
            guard practiceIsCurrent(id, binding: binding) else { return }
            let saved = try store.acknowledgePracticeSync(context: context, plan: preview.plan, acceptedRevision: revision)
            practicePendingCount = saved.pendingLocalCount
            practicePreview = nil
            practiceMessage = saved.pendingLocalCount == 0
                ? "已确认同步至 revision \(revision)。"
                : "已确认 revision \(revision)，另有 \(saved.pendingLocalCount) 张谱面的本机变更待同步。"
        } catch {
            guard practiceIsCurrent(id, binding: binding), !(error is CancellationError) else { return }
            if error as? PracticeSyncError == .revisionConflict {
                isSavingPractice = false
                await fetchPractice(store: store, afterConflict: true)
            } else {
                if let storeError = error as? ScoreStore.StoreError, case .stalePracticeContext = storeError {
                    practiceNeedsFetch = true
                }
                handlePracticeError(error)
                refreshPracticePending(store: store)
            }
        }
    }

    func cancelPractice() {
        practiceOperationID = UUID()
        isFetchingPractice = false
        isSavingPractice = false
        practicePreview = nil
        practiceNeedsFetch = false
        practiceWriteDenied = false
        practiceErrorMessage = nil
        practiceMessage = nil
    }

    private func handlePracticeError(_ error: Error) {
        practiceErrorMessage = error.localizedDescription
        if error as? PracticeSyncError == .authorizationRequired {
            requiresPairing = true
            cancelPending()
            response = nil
            catalog = nil
        }
        if error as? PracticeSyncError == .readonly { practiceWriteDenied = true }
    }

    private func practiceIsCurrent(_ id: UUID, binding: UUID) -> Bool {
        practiceOperationID == id && sessionID == binding && !Task.isCancelled
    }

    private func finishPractice(_ id: UUID) {
        guard practiceOperationID == id else { return }
        isFetchingPractice = false
        isSavingPractice = false
    }

    private func persist(_ session: CloudSession) throws {
        try keychain.save(data: JSONEncoder().encode(session), service: service, account: account)
    }

    private func beginOperation() -> UUID {
        cancelPending()
        errorMessage = nil
        return operationID
    }

    private func isCurrent(_ id: UUID) -> Bool {
        operationID == id && !Task.isCancelled
    }

    private func finishOperation(_ id: UUID) {
        guard operationID == id else { return }
        isPairing = false
        isRefreshing = false
        isSyncingScores = false
    }
}
