import ArcaeaCore
import Foundation

struct OcrBatchProgress {
    var completed: Int
    let total: Int
    let itemID: UUID?
    var stage: String
}

struct OcrBatchRowReview {
    enum Kind: Equatable {
        case waiting, systemVerified, needsApproval, needsCorrection, approved, failed, skipped, saved
    }

    let kind: Kind
    let issues: [OcrReviewIssue]
    let chartID: Int?
    let detectedChart: OcrChart?
    let draft: ScoreDraft
    let isSelected: Bool
    let hasManualDraft: Bool
    let canBulkSelect: Bool
    let record: ScoreRecord?

    init(item: OcrBatchItem, songs: [Song], charts: [Int: Chart]) {
        let state = item.draft
        let reading = item.reading ?? state?.embeddedReading
        detectedChart = reading?.chart
        let approved = item.confirmedRecord
        let prior = item.status == .confirmed ? approved : nil
        let summary = reading?.reviewSummary(songs: songs, previouslyConfirmed: prior)
        let editedID: Int?
        if case let .editScore(chartId, _, _, _, _, _, _, _)? = state { editedID = chartId }
        else { editedID = nil }
        hasManualDraft = editedID != nil
        let chart = (editedID ?? approved?.chartID ?? summary?.match?.chart.id).flatMap { charts[$0] }
        chartID = chart?.id
        let input: ScoreDraft
        if let state, editedID != nil { input = ScoreDraft(returnState: state, notes: chart?.notes ?? 0) }
        else if let approved { input = ScoreDraft(play: approved.highScore, notes: chart?.notes ?? 0) }
        else { input = ScoreDraft(reading: reading, notes: chart?.notes ?? 0) }
        draft = input

        let validated: ScoreRecord?
        if let prior, prior.hasLegacyZeroLostFailure, prior.chartID == chart?.id,
           input.clearStatus == .failed, let value = try? input.validatedScore(), let judgments = value.judgments,
           value.value == prior.score, judgments == prior.localScore.judgments {
            validated = prior
        } else { validated = chart.flatMap { try? Self.validatedRecord(input, chart: $0, updatedAt: approved?.updatedAt) } }
        let matchesSummary = summary?.match?.chart.id == chart?.id && summary?.score?.value == approved?.score &&
            summary?.score?.judgments == approved?.localScore.judgments && summary?.score?.cleared == approved?.cleared &&
            (summary?.play?.clearType == approved?.highScore.clearType || (approved?.clearType == nil && reading?.clearType == nil))
        let validApproval = approved != nil && approved?.chartID == validated?.chartID && approved?.highScore == validated?.highScore &&
            item.regionsRequireReview != true && (editedID != nil || matchesSummary)
        record = validated
        isSelected = item.status == .confirmed && validApproval
        var reasons = summary?.issues ?? []
        switch item.status {
        case .saved: kind = .saved
        case .skipped: kind = .skipped
        case .failed: kind = .failed
        case .processing: kind = .waiting
        default:
            if editedID != nil || approved != nil {
                if validApproval {
                    reasons = []
                    kind = editedID == nil && matchesSummary && summary?.systemVerified == true ? .systemVerified : .approved
                } else {
                    reasons = Self.draftIssues(draft, chart: chart)
                    kind = .needsCorrection
                    if approved != nil && reasons.isEmpty {
                        reasons = summary?.issues ?? []
                        if reasons.isEmpty { reasons = [.formula] }
                    }
                }
            } else if item.regionsRequireReview == true { kind = .needsCorrection }
            else if item.status == .ready && state == nil && reading == nil { kind = .waiting }
            else if item.status == .ready || state == .options || reading == nil { kind = .needsCorrection; reasons = [.legacy] }
            else if summary?.score != nil, validated != nil { kind = summary?.systemVerified == true ? .systemVerified : .needsApproval }
            else { kind = .needsCorrection }
        }
        issues = reasons
        canBulkSelect = kind == .systemVerified && item.status == .review && approved == nil
    }

    static func validatedRecord(_ draft: ScoreDraft, chart: Chart, updatedAt: Int64? = nil) throws -> ScoreRecord {
        guard draft.notes == chart.notes else { throw RowError(issue: .notes) }
        let value = try draft.validatedPlay(updatedAt: updatedAt ?? ScoreStore.currentTimestamp())
        guard value.clearType != .unknown else { throw RowError(issue: .clear) }
        guard value.localScore.judgments != nil else { throw RowError(issue: .missing(.far)) }
        return ScoreRecord(chartID: chart.id, play: value)
    }

    static func draftIssues(_ draft: ScoreDraft, chart: Chart?) -> [OcrReviewIssue] {
        var issues: [OcrReviewIssue] = []
        if chart == nil { issues.append(.chart) }
        if draft.clearStatus == .unknown { issues.append(.clear) }
        for (field, text) in [(OcrRegionKind.score, draft.score), (.far, draft.far), (.lost, draft.lost)] {
            let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if input.isEmpty { issues.append(.missing(field)) }
            else if field != .score, let chart, chart.notes > 0,
                    Int(input).map({ (0...chart.notes).contains($0) }) != true {
                issues.append(.invalidCount(field))
            }
        }
        guard issues.isEmpty, let chart else { return issues }
        do { _ = try validatedRecord(draft, chart: chart) }
        catch let error as RowError { issues.append(error.issue) }
        catch let error as ScoreDraft.ValidationError {
            switch error {
            case .invalidNotes: issues.append(.notes)
            case .clearConflict:
                issues.append(.clearConflict)
                if draft.failedWithZeroLost { issues.append(.conflicting(.lost)) }
            case .shinyScoreMismatch, .invalidShinyPure: issues.append(.shinyPure)
            case .invalidScore, .scoreOutOfRange: issues.append(.conflicting(.score))
            default: issues.append(.formula)
            }
        } catch { issues.append(.legacy) }
        return issues
    }

    struct RowError: LocalizedError {
        let issue: OcrReviewIssue
        var errorDescription: String? { issue.description }
    }
}

extension OcrReturnState {
    var embeddedReading: OcrReading? {
        switch self {
        case let .review(reading): return reading
        case let .editScore(_, reading, _, _, _, _, _, _): return reading
        default: return nil
        }
    }
}
