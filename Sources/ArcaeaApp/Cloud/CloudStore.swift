import ArcaeaCore
import Foundation
import SwiftUI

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
    @Published private(set) var sessionID = UUID()

    var isBound: Bool { session != nil }
    var mode: CloudMode? { session?.mode }
    var needsKey: Bool { session?.mode == .e2ee && session?.key == nil }

    private let api = CloudApi()
    private let keychain = KeychainStore()
    private let service = "dev.chartarchive.arcaea.cloud"
    private let account = "paired-profile"
    private var didRestore = false
    private var operationID = UUID()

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
        didRestore = false
        restore()
        sessionID = UUID()
    }

    func pair(text: String, key: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        restore()
        guard !restoreFailed else { return false }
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
        guard let session, !restoreFailed, !requiresPairing, !needsKey, !isPairing else { return }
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
            errorMessage = error.localizedDescription
            if let httpError = error as? CloudHttpError, httpError.authorizationExpired {
                requiresPairing = true
            }
        }
    }

    @discardableResult
    func unbind() -> Bool {
        cancelPending()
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
    }
}
