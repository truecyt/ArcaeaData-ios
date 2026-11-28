import ArcaeaCore
import Foundation
import SwiftUI

enum PracticeFutureClear: String, CaseIterable, Identifiable {
    case cleared, notCleared, unknown

    var id: String { rawValue }
    var value: Bool? {
        switch self {
        case .cleared: return true
        case .notCleared: return false
        case .unknown: return nil
        }
    }
    var label: String {
        switch self {
        case .cleared: return "已通关"
        case .notCleared: return "未通关"
        case .unknown: return "未知"
        }
    }

    init(record: LocalScore?) {
        guard let record else {
            self = .cleared
            return
        }
        switch record.cleared {
        case true?: self = .cleared
        case false?: self = .notCleared
        case nil: self = .unknown
        }
    }
}

struct PracticeGoalDraft {
    enum Kind: String, CaseIterable, Identifiable {
        case score, grade, rating
        var id: String { rawValue }
        var label: String {
            switch self {
            case .score: return "分数"
            case .grade: return "分数等级"
            case .rating: return "单曲评级"
            }
        }
    }

    static let grades = ["D", "C", "B", "A", "AA", "EX", "EX+"]
    var kind: Kind
    var scoreText: String
    var grade: String
    var ratingText: String
    var futureClear: PracticeFutureClear
    private let favorite: Bool

    init(plan: ChartPlan, record: LocalScore?) {
        if plan.targetGrade != nil {
            kind = .grade
        } else if plan.targetRating != nil {
            kind = .rating
        } else {
            kind = .score
        }
        scoreText = plan.targetScore.map(String.init) ?? ""
        grade = plan.targetGrade ?? "EX"
        ratingText = plan.targetRating.map { String($0) } ?? ""
        favorite = plan.favorite
        futureClear = PracticeFutureClear(record: record)
    }

    func validatedPlan(chart: Chart?, locale: Locale = .current) throws -> ChartPlan {
        let plan: ChartPlan
        switch kind {
        case .score:
            let text = scoreText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }), let score = Int(text) else {
                throw PracticeDraftError.invalidScore
            }
            plan = ChartPlan(favorite: favorite, targetScore: score)
        case .grade:
            plan = ChartPlan(favorite: favorite, targetGrade: grade)
        case .rating:
            let text = ratingText.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
            guard let rating = Double(text),
                  rating.isFinite, rating >= 0 else { throw PracticeDraftError.invalidRating }
            plan = ChartPlan(favorite: favorite, targetRating: rating)
        }
        if let issue = PracticeGoals.validationIssue(plan: plan, chart: chart) { throw PracticeDraftError.goal(issue) }
        return plan
    }
}

enum PracticeDraftError: LocalizedError {
    case invalidScore, invalidRating, goal(PracticeGoalIssue)

    var errorDescription: String? {
        switch self {
        case .invalidScore: return "请输入非负整数分数。"
        case .invalidRating: return "请输入有限且非负的单曲评级。"
        case let .goal(issue): return PracticePlanText.issue(issue)
        }
    }
}

enum PracticePlanText {
    static func target(_ plan: ChartPlan) -> String {
        if let score = plan.targetScore { return "目标分数 \(formattedScore(score))" }
        if let grade = plan.targetGrade { return "目标等级 \(grade)" }
        if let rating = plan.targetRating {
            return "目标单曲评级 \(rating.formatted(.number.precision(.fractionLength(0...10))))"
        }
        return "未设置目标"
    }

    static func status(_ status: PracticeTargetStatus) -> String {
        switch status {
        case .noTarget: return "未设置目标"
        case .pending: return "待练"
        case .achieved: return "已达成"
        case let .unavailable(issue): return "目标暂不可用。\(self.issue(issue))"
        }
    }

    static func issue(_ issue: PracticeGoalIssue) -> String {
        switch issue {
        case .missingChart: return "当前曲库未收录此谱面。已保存的收藏和目标仍保留。"
        case .invalidConstant: return "当前谱面定数无效，无法计算评级。"
        case .invalidNotes: return "当前谱面物量无效，无法计算理论上限。"
        case .invalidTarget: return "目标无效，请选择一种分数、七档分数等级或数值单曲评级。"
        case .exceedsTheoreticalMaximum: return "目标超过当前谱面的理论上限。"
        }
    }
}

@MainActor
struct PracticeGoalEditor: View {
    let chartID: Int
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PracticeGoalDraft
    @State private var errorMessage: String?

    init(chart: Chart, plan: ChartPlan, record: LocalScore?) {
        chartID = chart.id
        _draft = State(initialValue: PracticeGoalDraft(plan: plan, record: record))
    }

    private var song: Song? { store.snapshot.songs.first { $0.charts.contains { $0.id == chartID } } }
    private var chart: Chart? { song?.charts.first { $0.id == chartID } }
    private var validatedPlan: ChartPlan? { try? draft.validatedPlan(chart: chart) }

    var body: some View {
        NavigationStack {
            Form {
                if store.scoresState == .ready && store.catalogState == .ready, let chart, let song {
                    Section {
                        Text(chart.displayTitle(in: song)).font(.headline)
                        Text("\(chart.difficultyLabel) · #\(chart.id)")
                        if let record = store.scores[chartID] {
                            LabeledContent("当前分数", value: formattedScore(record.value))
                            LabeledContent("实际通关", value: PracticeFutureClear(record: record).label)
                            LabeledContent("实际单曲评级", value: ratingText(Potential.playRating(
                                constant: chart.constant, score: Int64(record.value), cleared: record.cleared)))
                        } else {
                            Text("尚未录入实际成绩")
                        }
                        let saved = store.plans[chartID] ?? ChartPlan()
                        LabeledContent("已保存目标", value: PracticePlanText.target(saved))
                        let actualStatus = PracticeGoals.status(plan: saved, chart: chart, record: store.scores[chartID])
                        Text("实际状态 · \(PracticePlanText.status(actualStatus))")
                    }
                    targetFields(chart: chart)
                    Section("预测通关假设") {
                        Picker("未来通关", selection: $draft.futureClear) {
                            ForEach(PracticeFutureClear.allCases) { value in Text(value.label).tag(value) }
                        }
                        Text("有成绩时默认沿用实际通关状态，无成绩时默认已通关。此选项仅用于预测，实际达成仍按已保存成绩和实际通关判断。")
                            .font(.footnote)
                    }
                    let forecast = PracticeGoals.forecast(chartID: chartID, plan: validatedPlan ?? ChartPlan(),
                        songs: store.snapshot.songs, scores: store.scores, futureCleared: draft.futureClear.value)
                    forecastSection(forecast)
                    Section {
                        Text("表格估算 PTT =（前 50 评级和 + 前 10 评级和）÷ 60。B50、B10 分别固定除以 50、10，缺位按零，前十计两次。完整本地成绩重排，评级相同按谱面编号升序。")
                        Text("沿用工作簿单曲评级，明确已通关加 0.2。此处未计游戏 Recent。未来判定未知，分数或分数等级不能证明 FR / PM。预测不会写入成绩。")
                    } header: { Text("估算说明") }
                    .font(.footnote)
                    if store.plans[chartID]?.hasTarget == true {
                        Section {
                            Button(role: .destructive) { clearTarget() } label: {
                                Text("清除已保存目标")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                        } footer: { Text("收藏会继续保留。") }
                    }
                } else {
                    Section {
                        Text("当前无法编辑目标，请返回清单检查曲库和本机数据状态。")
                        if chart == nil { Text(PracticePlanText.issue(.missingChart)) }
                    }
                }
            }
            .navigationTitle("目标与推分估算")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存目标") { save() }
                        .disabled(validatedPlan == nil || store.scoresState != .ready || store.catalogState != .ready)
                }
            }
            .alert("无法保存目标", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }

    private func targetFields(chart: Chart) -> some View {
        Section("目标") {
            Picker("目标类型", selection: $draft.kind) {
                ForEach(PracticeGoalDraft.Kind.allCases) { kind in Text(kind.label).tag(kind) }
            }
            switch draft.kind {
            case .score:
                TextField("整数目标分数", text: $draft.scoreText).keyboardType(.numberPad)
                    .accessibilityLabel("目标分数")
            case .grade:
                Picker("分数等级", selection: $draft.grade) {
                    ForEach(PracticeGoalDraft.grades, id: \.self) { grade in Text(grade).tag(grade) }
                }
            case .rating:
                TextField("数值单曲评级", text: $draft.ratingText).keyboardType(.decimalPad)
                    .accessibilityLabel("目标单曲评级")
            }
            if let maximum = PracticeGoals.maximumScore(chart: chart) {
                Text("理论最高分 \(formattedScore(maximum))")
                    .font(.footnote)
            }
            if let error = validationMessage {
                Text(error).font(.footnote).foregroundStyle(Ink.color(Ink.dangerText))
            }
        }
    }

    private var validationMessage: String? {
        do { _ = try draft.validatedPlan(chart: chart); return nil }
        catch { return error.localizedDescription }
    }

    private func forecastSection(_ forecast: PracticeForecast) -> some View {
        Section("推分预测") {
            LabeledContent("当前 B50", value: forecast.entry.currentInB50 ? "已在榜" : "未在榜")
            switch forecast.entry.threshold {
            case let .score(score):
                LabeledContent("进入 B50 的绝对最低分", value: formattedScore(score))
            case .unreachable:
                Text("当前通关假设下，即使理论最高分也无法进入 B50。")
            case let .invalid(issue): Text(PracticePlanText.issue(issue))
            }
            Text("入榜门槛先排除这张谱面的旧成绩，再与完整集合比较。已在榜时仍显示绝对门槛。")
                .font(.footnote)
            if validatedPlan != nil {
                Text("草稿目标实际状态 · \(PracticePlanText.status(forecast.targetStatus))")
            }
            switch forecast.resolution {
            case .noTarget:
                Text("输入有效目标后查看变化。")
            case let .score(score):
                LabeledContent("达到目标所需分数", value: formattedScore(score))
                if forecast.usedExistingBest {
                    Text("现有成绩评级更高或相同，预测保留现有成绩。")
                        .font(.footnote)
                }
                forecastMetric("B50", before: forecast.before.b50, after: forecast.after.b50, delta: forecast.deltaB50)
                forecastMetric("B10", before: forecast.before.b10, after: forecast.after.b10, delta: forecast.deltaB10)
                forecastMetric("表格估算 PTT", before: forecast.before.estimatedPtt,
                               after: forecast.after.estimatedPtt, delta: forecast.deltaEstimatedPtt)
            case .unreachable:
                Text("此单曲评级目标在所选通关假设下不可达，可调整假设。目标本身仍可保存。")
            case let .invalid(issue): Text(PracticePlanText.issue(issue))
            }
        }
    }

    private func forecastMetric(_ label: String, before: Double, after: Double, delta: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline.weight(.semibold))
            Text("\(ratingText(before)) → \(ratingText(after))（\(delta >= 0 ? "+" : "")\(ratingText(delta))）")
                .font(.subheadline.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
    }

    private func ratingText(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(5)))
    }

    private func save() {
        guard let chart else { errorMessage = PracticePlanText.issue(.missingChart); return }
        do {
            let plan = try draft.validatedPlan(chart: chart)
            try store.setTarget(chart: chart, targetScore: plan.targetScore,
                                targetGrade: plan.targetGrade, targetRating: plan.targetRating)
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }

    private func clearTarget() {
        do { try store.clearTarget(chartID: chartID); dismiss() }
        catch { errorMessage = error.localizedDescription }
    }
}
