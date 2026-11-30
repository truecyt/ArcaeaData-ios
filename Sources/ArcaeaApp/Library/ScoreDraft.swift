import ArcaeaCore
import Foundation

struct ScoreDraft: Equatable {
    enum ClearStatus: CaseIterable, Hashable {
        case cleared
        case failed
        case unknown

        init(_ value: Bool?) {
            switch value {
            case .some(true): self = .cleared
            case .some(false): self = .failed
            case .none: self = .unknown
            }
        }

        var value: Bool? {
            switch self {
            case .cleared: return true
            case .failed: return false
            case .unknown: return nil
            }
        }

        var label: String {
            switch self {
            case .cleared: return "已通关"
            case .failed: return "未通关"
            case .unknown: return "通关状态未知"
            }
        }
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

    init(record: LocalScore?, notes: Int) {
        self.notes = notes
        score = record.map { String($0.value) } ?? ""
        clearStatus = ClearStatus(record?.cleared)
        let judgments = record?.judgments
        far = judgments.map { String($0.far) } ?? ""
        lost = judgments.map { String($0.lost) } ?? ""
        shinyPure = judgments.map { String($0.shinyPure) } ?? ""
        if let record, let judgments {
            reviewRequired = JudgmentRange.from(notes: notes, far: judgments.far, lost: judgments.lost)?
                .fromScore(record.value) != judgments
        }
    }

    init(reading: OcrReading?, notes: Int) {
        self.init(record: nil, notes: notes)
        score = reading?.score.map(String.init) ?? ""
        far = reading?.far.map(String.init) ?? ""
        lost = reading?.lost.map(String.init) ?? ""
        shinyPure = reading?.shinyPure.map(String.init) ?? ""
        clearStatus = ClearStatus(reading?.cleared)
    }

    init(returnState: OcrReturnState, notes: Int) {
        self.init(record: nil, notes: notes)
        if case let .editScore(_, _, _, scoreText, farText, lostText, shinyText, clearedIndex) = returnState {
            score = scoreText
            far = farText
            lost = lostText
            shinyPure = shinyText
            clearStatus = ClearStatus.allCases.indices.contains(clearedIndex) ? ClearStatus.allCases[clearedIndex] : .unknown
        }
    }

    func returnState(chartId: Int, reading: OcrReading?, reviewTitle: String?) -> OcrReturnState {
        .editScore(chartId: chartId, reading: reading, reviewTitle: reviewTitle, scoreText: score,
                   farText: far, lostText: lost, shinyText: shinyPure,
                   clearedIndex: ClearStatus.allCases.firstIndex(of: clearStatus) ?? 2)
    }

    var hasInput: Bool {
        ![score, far, lost, shinyPure].allSatisfy { $0.trimmed.isEmpty }
    }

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
        let range = try judgmentRange()
        let (maximum, overflow) = 10_000_000.addingReportingOverflow(notes)
        guard notes > 0, !overflow else { throw ValidationError.invalidNotes }
        guard let value = Int(score.trimmed) else { throw ValidationError.invalidScore }
        guard (0...maximum).contains(value) else { throw ValidationError.scoreOutOfRange(maximum) }
        guard let range else {
            return ValidatedScore(value: value, judgments: nil, cleared: clearStatus.value)
        }
        guard let judgments = range.fromScore(value) else { throw ValidationError.scoreJudgmentsMismatch }
        if !shinyPure.trimmed.isEmpty, try backfilledValue(in: range) != value {
            throw ValidationError.shinyScoreMismatch
        }
        return ValidatedScore(value: value, judgments: judgments, cleared: clearStatus.value)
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
