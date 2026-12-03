import ArcaeaCore
import Foundation

struct ScoreDraft: Equatable {
    enum ClearStatus: Int, CaseIterable {
        case cleared = 0
        case failed = 1
        case unknown = 2
        case fullRecall = 3
        case pureMemory = 4
        case automatic = 5

        init(_ value: Bool?) {
            switch value {
            case .some(true): self = .cleared
            case .some(false): self = .failed
            case .none: self = .unknown
            }
        }

        var value: Bool? {
            type.cleared
        }

        init(type: ClearType) {
            switch type {
            case .unknown: self = .unknown
            case .trackLost: self = .failed
            case .clear: self = .cleared
            case .fullRecall: self = .fullRecall
            case .pureMemory: self = .pureMemory
            }
        }

        var type: ClearType {
            switch self {
            case .unknown, .automatic: return .unknown
            case .failed: return .trackLost
            case .cleared: return .clear
            case .fullRecall: return .fullRecall
            case .pureMemory: return .pureMemory
            }
        }

        var label: String { self == .automatic ? "按判定识别" : type.displayName }
    }

    enum ValidationError: LocalizedError, Equatable {
        case invalidScore
        case invalidNotes
        case scoreOutOfRange(Int)
        case incompleteJudgments
        case invalidJudgments
        case scoreJudgmentsMismatch
        case invalidShinyPure(Int)
        case shinyScoreMismatch
        case storedJudgmentsNeedReview
        case clearConflict
        case partialScoreChange

        var errorDescription: String? {
            switch self {
            case .invalidScore:
                return "请输入整数分数。"
            case .invalidNotes:
                return "谱面物量无效。"
            case let .scoreOutOfRange(maximum):
                return "分数须在 0 至 \(formattedScore(maximum)) 之间。"
            case .incompleteJudgments:
                return "请同时填写 Far 和 Lost，不记录判定时可将判定栏全部留空。"
            case .invalidJudgments:
                return "Far 和 Lost 须为非负整数，合计不能超过谱面物量。"
            case .scoreJudgmentsMismatch:
                return "当前分数超出这组判定的合法范围。"
            case let .invalidShinyPure(maximum):
                return "大 Pure 须为 0 至 \(maximum) 之间的整数。"
            case .shinyScoreMismatch:
                return "大 Pure 与当前分数不一致，可调整数值或按判定回填分数。"
            case .storedJudgmentsNeedReview:
                return "原判定与当前谱面不一致。请核对并修改判定，或按判定回填分数。"
            case .clearConflict: return "通关标签与 Far / Lost 不一致，请核对本局。"
            case .partialScoreChange: return "原局只记录了部分判定。改分时请补全并核对 Far、Lost 及大 Pure。"
            }
        }
    }

    struct ValidatedScore {
        let value: Int
        let judgments: Judgments?
        let cleared: Bool?
    }

    let notes: Int
    var score: String
    var clearStatus: ClearStatus
    var far: String { didSet { if far != oldValue { reviewRequired = false } } }
    var lost: String { didSet { if lost != oldValue { reviewRequired = false } } }
    var shinyPure: String { didSet { if shinyPure != oldValue { reviewRequired = false } } }
    private var reviewRequired = false
    private var originalPartial: ScorePlay?

    init(record: LocalScore?, notes: Int) {
        self.notes = notes
        score = record.map { String($0.value) } ?? ""
        clearStatus = record == nil ? .automatic : ClearStatus(record?.cleared)
        let judgments = record?.judgments
        far = judgments.map { String($0.far) } ?? ""
        lost = judgments.map { String($0.lost) } ?? ""
        shinyPure = judgments.map { String($0.shinyPure) } ?? ""
        if let record, let judgments {
            reviewRequired = JudgmentRange.from(notes: notes, far: judgments.far, lost: judgments.lost)?
                .fromScore(record.value) != judgments
        }
    }

    init(play: ScorePlay?, notes: Int) {
        self.init(record: play?.localScore, notes: notes)
        if let play {
            clearStatus = ClearStatus(type: play.clearType)
            if play.localScore.judgments == nil, [play.pure, play.shinyPure, play.far, play.lost].contains(where: { $0 != nil }) {
                originalPartial = play
                far = play.far.map(String.init) ?? ""
                lost = play.lost.map(String.init) ?? ""
                shinyPure = play.shinyPure.map(String.init) ?? ""
            }
        }
    }

    init(reading: OcrReading?, notes: Int) {
        self.init(record: nil, notes: notes)
        score = reading?.score.map(String.init) ?? ""
        far = reading?.far.map(String.init) ?? ""
        lost = reading?.lost.map(String.init) ?? ""
        shinyPure = reading?.shinyPure.map(String.init) ?? ""
        clearStatus = ClearStatus(type: reading?.resolvedClearType(notes: notes) ?? .unknown)
    }

    init(returnState: OcrReturnState, notes: Int) {
        self.init(record: nil, notes: notes)
        if case let .editScore(_, _, _, scoreText, farText, lostText, shinyText, clearedIndex) = returnState {
            score = scoreText
            far = farText
            lost = lostText
            shinyPure = shinyText
            clearStatus = ClearStatus(rawValue: clearedIndex) ?? .unknown
        }
    }

    func returnState(chartId: Int, reading: OcrReading?, reviewTitle: String?) -> OcrReturnState {
        .editScore(chartId: chartId, reading: reading, reviewTitle: reviewTitle, scoreText: score,
                   farText: far, lostText: lost, shinyText: shinyPure,
                   clearedIndex: clearStatus.rawValue)
    }

    var hasInput: Bool {
        ![score, far, lost, shinyPure].allSatisfy { $0.trimmed.isEmpty }
    }

    var failedWithZeroLost: Bool { clearStatus == .failed && Int(lost.trimmed) == 0 }

    func judgmentRange() throws -> JudgmentRange? {
        if far.trimmed.isEmpty && lost.trimmed.isEmpty && shinyPure.trimmed.isEmpty { return nil }
        guard !far.trimmed.isEmpty, !lost.trimmed.isEmpty else { throw ValidationError.incompleteJudgments }
        guard let far = Int(far.trimmed), let lost = Int(lost.trimmed),
              let range = JudgmentRange.from(notes: notes, far: far, lost: lost) else {
            throw ValidationError.invalidJudgments
        }
        return range
    }

    func preview(in range: JudgmentRange) -> Judgments? {
        if score.trimmed.isEmpty {
            return (try? backfilledValue(in: range)).flatMap(range.fromScore)
        }
        return Int(score.trimmed).flatMap(range.fromScore)
    }

    mutating func backfillScore() throws {
        guard let range = try judgmentRange() else { throw ValidationError.incompleteJudgments }
        score = String(try backfilledValue(in: range))
        reviewRequired = false
    }

    func validatedScore() throws -> ValidatedScore {
        guard !reviewRequired else { throw ValidationError.storedJudgmentsNeedReview }
        let value = try scoreValue()
        guard let range = try judgmentRange() else {
            return ValidatedScore(value: value, judgments: nil, cleared: clearStatus.value)
        }
        guard let judgments = range.fromScore(value) else { throw ValidationError.scoreJudgmentsMismatch }
        if !shinyPure.trimmed.isEmpty, try backfilledValue(in: range) != value {
            throw ValidationError.shinyScoreMismatch
        }
        return ValidatedScore(value: value, judgments: judgments, cleared: clearStatus.value)
    }

    func validatedPlay(updatedAt: Int64 = ScoreStore.currentTimestamp()) throws -> ScorePlay {
        if failedWithZeroLost { throw ValidationError.clearConflict }
        let value: ValidatedScore
        if let originalPartial, far.trimmed == (originalPartial.far.map(String.init) ?? ""),
           lost.trimmed == (originalPartial.lost.map(String.init) ?? ""), shinyPure.trimmed == (originalPartial.shinyPure.map(String.init) ?? "") {
            let score = try scoreValue()
            if score == originalPartial.score {
                return ScorePlay(score: score, updatedAt: updatedAt, pure: originalPartial.pure, shinyPure: originalPartial.shinyPure,
                    far: originalPartial.far, lost: originalPartial.lost, clearType: clearStatus.type)
            }
            let nonPure = originalPartial.pure.flatMap { (0...notes).contains($0) ? notes - $0 : nil }
            guard let far = originalPartial.far ?? nonPure.flatMap({ total in originalPartial.lost.map { total - $0 } }),
                  let lost = originalPartial.lost ?? nonPure.map({ $0 - far }) else { throw ValidationError.partialScoreChange }
            guard let judgments = JudgmentRange.from(notes: notes, far: far, lost: lost)?.fromScore(score),
                  originalPartial.pure.map({ $0 == judgments.pure }) != false,
                  originalPartial.shinyPure.map({ $0 == judgments.shinyPure }) != false else { throw ValidationError.scoreJudgmentsMismatch }
            value = ValidatedScore(value: score, judgments: judgments, cleared: clearStatus.value)
        } else { value = try validatedScore() }
        let judgments = value.judgments
        if clearStatus == .failed, judgments?.lost == 0 { throw ValidationError.clearConflict }
        if originalPartial != nil, judgments == nil { throw ValidationError.incompleteJudgments }
        var type = clearStatus.type
        if clearStatus == .automatic, let judgments, judgments.lost == 0 { type = judgments.far == 0 ? .pureMemory : .fullRecall }
        if let judgments, ((type == .pureMemory && judgments.far != 0) || (type == .fullRecall && judgments.far == 0) ||
            ([ClearType.fullRecall, .pureMemory].contains(type) && judgments.lost != 0)) { throw ValidationError.clearConflict }
        return ScorePlay(score: value.value, updatedAt: updatedAt, pure: judgments?.pure, shinyPure: judgments?.shinyPure,
            far: judgments?.far, lost: judgments?.lost, clearType: type)
    }

    private func scoreValue() throws -> Int {
        let (maximum, overflow) = 10_000_000.addingReportingOverflow(notes)
        guard notes > 0, !overflow else { throw ValidationError.invalidNotes }
        guard let value = Int(score.trimmed) else { throw ValidationError.invalidScore }
        guard (0...maximum).contains(value) else { throw ValidationError.scoreOutOfRange(maximum) }
        return value
    }

    private func backfilledValue(in range: JudgmentRange) throws -> Int {
        let text = shinyPure.trimmed
        let shiny = text.isEmpty ? 0 : Int(text)
        guard let shiny, let value = range.fromShinyPure(shiny) else {
            throw ValidationError.invalidShinyPure(range.pure)
        }
        return value
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
