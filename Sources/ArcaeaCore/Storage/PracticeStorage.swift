import Foundation

public struct PracticeSyncIdentity: Codable, Equatable, Sendable {
    public let api: String
    public let profileID: String
    public let mode: CloudMode

    public init(session: CloudSession) {
        api = session.api
        profileID = session.profileId
        mode = session.mode
    }

    public init(profileID: String, mode: CloudMode) {
        api = CloudOrigin.production
        self.profileID = profileID
        self.mode = mode
    }

    var storageKey: String {
        get throws {
            guard api == CloudOrigin.production, !profileID.isEmpty else { throw PracticeSyncError.invalidPayload }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
    }
}

public struct PracticeSyncContext: Equatable, Sendable {
    public let identity: PracticeSyncIdentity
    public let databaseID: String
    public let epoch: Int64
    public let generation: Int64
    public let baselineRevision: Int64?
    let startingLocalPlans: [Int: ChartPlan]
}

public struct PracticeSyncRead: Equatable, Sendable {
    public let context: PracticeSyncContext
    public let baseline: PracticeSyncBaseline?
    public let localPlans: [Int: ChartPlan]
}

public struct PracticeSyncAcknowledgment: Equatable, Sendable {
    public let plans: [Int: ChartPlan]
    public let pendingLocalCount: Int
    public let baseline: PracticeSyncBaseline
}
