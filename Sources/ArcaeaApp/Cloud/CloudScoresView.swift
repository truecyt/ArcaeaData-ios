import ArcaeaCore
import SwiftUI

@MainActor
struct CloudScoresView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var cloud: CloudStore
    @State private var showsPairing = false
    @State private var showsUnbind = false
    @State private var showsKey = false
    @State private var key = ""
    @State private var refreshTask: Task<Void, Never>?

    var body: some View {
        List {
            NavigationLink {
                PracticeSyncView(cloud: cloud)
            } label: {
                Label("收藏与目标同步", systemImage: "arrow.triangle.2.circlepath")
            }
            .cloudListRow()
            if let message = cloud.errorMessage {
                VStack(alignment: .leading, spacing: 12) {
                    Text(message)
                        .foregroundStyle(Ink.color(Ink.dangerText))
                    if cloud.restoreFailed {
                        Button("重新读取绑定") { cloud.retryRestore() }
                        Button("清除设备上的绑定", role: .destructive) { showsUnbind = true }
                    }
                }
                .catalogCard()
                .cloudListRow()
            }
            if cloud.isBound {
                boundContent
            } else if !cloud.restoreFailed {
                VStack(alignment: .leading, spacing: 12) {
                    Text("同步网页成绩与 Best 50")
                        .font(.title2.bold())
                    Text("在网页创建设备配对码后，可审阅本机与网页成绩、合并纪录并查看排名。")
                        .foregroundStyle(Ink.color(Ink.muted))
                    Button("绑定网页档案") { showsPairing = true }
                        .buttonStyle(.borderedProminent)
                }
                .catalogCard()
                .cloudListRow()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: 712)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Ink.color(Ink.text))
        .background(Ink.color(Ink.background).ignoresSafeArea())
        .navigationTitle("网页成绩")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Ink.color(Ink.primary))
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if cloud.isBound {
                    Button {
                        startRefresh()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .disabled(cloud.isRefreshing || cloud.isSyncingScores || cloud.isPairing || cloud.needsKey || cloud.requiresPairing || store.catalogState != .ready || store.snapshot.webCatalogData == nil)
                }
            }
        }
        .task(id: RefreshIdentity(sessionID: cloud.sessionID, catalogData: store.snapshot.webCatalogData, catalogReady: store.catalogState == .ready)) {
            cloud.restore()
            guard store.catalogState == .ready, let catalogData = store.snapshot.webCatalogData else { return }
            await cloud.refresh(catalogData: catalogData)
        }
        .onDisappear {
            refreshTask?.cancel()
            if cloud.isRefreshing || cloud.isSyncingScores { cloud.cancelPending() }
        }
        .sheet(isPresented: $showsPairing) {
            CloudPairingSheet(cloud: cloud)
        }
        .sheet(isPresented: $showsKey, onDismiss: { key = "" }) {
            keySheet
        }
        .confirmationDialog("解除网页档案绑定？", isPresented: $showsUnbind, titleVisibility: .visible) {
            Button("解除绑定", role: .destructive) {
                refreshTask?.cancel()
                cloud.unbind()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除此设备 Keychain 中的网页授权与解密密钥。")
        }
    }

    @ViewBuilder
    private var boundContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(cloud.mode == .e2ee ? "端到端加密" : "标准")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Ink.color(Ink.primary).opacity(0.16), in: Capsule())
            if cloud.requiresPairing {
                Button("重新配对网页档案") { showsPairing = true }
                    .buttonStyle(.borderedProminent)
            } else if cloud.needsKey {
                Text("此档案已加密，请补充密钥以读取成绩。")
                Button("补充密钥") { showsKey = true }
                    .buttonStyle(.borderedProminent)
            } else if cloud.mode == .e2ee {
                Button("更新密钥") { showsKey = true }
            }
            if cloud.isRefreshing { ProgressView("正在读取网页成绩…") }
            if store.catalogState != .ready {
                Text("请等待当前曲库就绪后刷新网页成绩。")
                    .foregroundStyle(Ink.color(Ink.muted))
                if case .failed = store.catalogState {
                    Button("重试读取曲库", action: store.retryCatalog)
                }
            } else if store.snapshot.webCatalogData == nil {
                Text("当前曲库缺少网页谱面数据，暂时无法读取网页成绩。")
                    .foregroundStyle(Ink.color(Ink.dangerText))
            }
            Button("解除绑定", role: .destructive) { showsUnbind = true }
        }
        .disabled(cloud.isSyncingScores)
        .buttonStyle(.borderless)
        .catalogCard()
        .cloudListRow()
        if !cloud.needsKey, !cloud.requiresPairing, store.catalogState == .ready, store.snapshot.webCatalogData != nil {
            scoreSync
        }
        if let response = cloud.response {
            summary(response)
                .catalogCard()
                .cloudListRow()
            if response.best.entries.isEmpty {
                Text("此网页档案暂无可排名的成绩。")
                    .foregroundStyle(Ink.color(Ink.muted))
                    .catalogCard()
                    .cloudListRow()
            }
            ForEach(Array(response.best.entries.enumerated()), id: \.offset) { index, entry in
                Group {
                    if let record = response.plays[entry.chartId] {
                        DisclosureGroup { playDetails(record, historical: response.historicalClears[entry.chartId]) } label: { rankingRow(entry, rank: index + 1) }
                    } else { rankingRow(entry, rank: index + 1) }
                }
                .catalogCard()
                .cloudListRow()
            }
            let otherIDs = Set(response.plays.keys).union(response.historicalClears.keys).subtracting(response.best.entries.map(\.chartId)).sorted()
            if !otherIDs.isEmpty {
                NavigationLink("其余谱面的单局纪录（\(otherIDs.count)）") {
                    List(otherIDs, id: \.self) { id in
                        DisclosureGroup {
                            playDetails(response.plays[id], historical: response.historicalClears[id])
                        } label: {
                            if let chart = cloud.catalog?.charts[id] { Text("\(chart.title) · \(chart.difficulty)") }
                            else { Text(id) }
                        }
                    }
                    .navigationTitle("其余网页纪录")
                }
                .cloudListRow()
            }
        } else if !cloud.needsKey && !cloud.requiresPairing && !cloud.isRefreshing {
            Text("尚未读取网页成绩，请点击刷新。")
                .foregroundStyle(Ink.color(Ink.muted))
                .cloudListRow()
        }
    }

    @ViewBuilder
    private var scoreSync: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("成绩同步").font(.headline)
            if let message = cloud.scoreMessage { Text(message) }
            if cloud.isSyncingScores {
                ProgressView("正在同步成绩…")
            } else if let review = cloud.scoreReview {
                Text("自动合并 · 本机变更 \(review.plan.localChanges) 张，云端变更 \(review.plan.remoteChanges) 张")
                Text("最高分版本 \(review.remote.baseline.revision)")
                if review.remote.supportsClears, let revision = review.remote.baseline.clearRevision {
                    Text("通关纪录版本 \(revision)")
                } else {
                    Text("网站仅支持最高分同步，独立通关纪录保存在本机。")
                }
                if !review.plan.conflicts.isEmpty {
                    Text("冲突 \(review.plan.conflicts.count) 张 · 已选 \(cloud.scoreChoices.count) 张")
                    HStack {
                        Button("全选本机") { cloud.chooseAllScores(.local) }
                        Button("全选云端") { cloud.chooseAllScores(.remote) }
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Button("拉取并审阅成绩") {
                    refreshTask = Task { await cloud.reviewScores(store: store) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(cloud.isRefreshing || cloud.isPairing || store.scoresState != .ready)
            }
        }
        .font(.subheadline)
        .catalogCard()
        .cloudListRow()
        if let review = cloud.scoreReview, !cloud.isSyncingScores {
            ForEach(review.plan.conflicts) { conflict in
                conflictRow(conflict, chart: review.catalog.charts[conflict.chartId])
                    .catalogCard()
                    .cloudListRow()
            }
            VStack(alignment: .leading, spacing: 10) {
                if cloud.canWriteScores {
                    Button("确认双向同步") {
                        refreshTask = Task { await cloud.confirmScores(store: store, publish: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!cloud.canConfirmScores)
                }
                Button("仅合并到本机") {
                    refreshTask = Task { await cloud.confirmScores(store: store, publish: false) }
                }
                .buttonStyle(.bordered)
                .disabled(!cloud.canConfirmScores)
                Button("取消审阅", role: .cancel) { cloud.discardScoreReview() }
                    .buttonStyle(.borderless)
            }
            .catalogCard()
            .cloudListRow()
        }
    }

    private func conflictRow(_ conflict: CloudScoreConflict, chart: CloudChart?) -> some View {
        let fields = conflict.fields
        let titles = [fields.contains(.highScore) ? "最高分" : nil, fields.contains(.bestClear) ? "最佳通关" : nil,
                      fields.contains(.deletion) ? "删除" : nil].compactMap { $0 }
        return VStack(alignment: .leading, spacing: 10) {
            Text(chart.map { "\($0.title) · \($0.difficulty)" } ?? conflict.chartId).font(.headline)
            Text(titles.joined(separator: " · ") + "冲突")
                .foregroundStyle(Ink.color(Ink.dangerText))
            comparison("本机", value: conflict.local, fields: fields)
            Divider()
            comparison("云端", value: conflict.remote, fields: fields)
            Picker("保留哪一侧", selection: Binding(
                get: { cloud.scoreChoices[conflict.chartId] },
                set: { cloud.chooseScore($0, chartId: conflict.chartId) }
            )) {
                Text("待选择").tag(CloudScoreChoice?.none)
                Text("本机").tag(Optional(CloudScoreChoice.local))
                Text("云端").tag(Optional(CloudScoreChoice.remote))
            }
            .pickerStyle(.segmented)
        }
    }

    private func comparison(_ title: String, value: CloudScoreChart, fields: Set<CloudScoreField>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            if value.deleted {
                Text("已删除")
            } else {
                if fields.contains(.highScore) {
                    if let high = value.highScore { ScorePlayView(title: "最高分", play: high) }
                    else { Text("无最高分") }
                }
                if fields.contains(.bestClear) {
                    switch value.bestClear {
                    case let .play(play):
                        if fields.contains(.highScore), play == value.highScore { Text("最佳通关与最高分为同一局") }
                        else { ScorePlayView(title: "最佳通关", play: play) }
                    case let .historical(clear): HistoricalClearView(clear: clear)
                    case nil: Text("无最佳通关纪录")
                    }
                }
            }
        }
        .font(.subheadline)
    }

    private func summary(_ response: CloudResponse) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("网页 Best 50")
                .font(.title2.bold())
            Text("估算 PTT \(response.best.potential.map { $0.formatted(.number.precision(.fractionLength(4))) } ?? "—")")
                .font(.title3.bold().monospacedDigit())
            Text("revision \(response.revision) · catalogVersion \(response.catalogVersion)")
                .font(.caption.monospaced())
                .textSelection(.enabled)
            if let revision = response.clearRevision {
                Text("通关纪录 revision \(revision)").font(.caption.monospaced())
            }
            if let notice = response.detailNotice {
                Text(notice).font(.subheadline)
            }
            Text("已计算（calculated）\(response.best.calculated) · 无法计算（unavailable）\(response.best.unavailable) · 未匹配（unmatched）\(response.best.unmatched)")
                .font(.subheadline)
            if response.best.estimated {
                Text("部分成绩或谱面信息不完整，PTT 为估算值。")
                    .font(.subheadline)
            }
            if response.catalogVersion != cloud.catalog?.version {
                Text("网页结果曲库版本与当前曲库不同，部分谱面信息可能无法对应。")
                    .font(.subheadline)
            }
        }
    }

    private func playDetails(_ record: CloudChartPlays?, historical: HistoricalClear?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let record {
                ScorePlayView(title: record.bestClear == record.highScore ? "最高分与最佳通关（同一局）" : "最高分那局", play: record.highScore)
            }
            if let historical {
                HistoricalClearView(clear: historical)
            } else if let record, let best = record.bestClear {
                if best != record.highScore { ScorePlayView(title: "最佳通关那局", play: best) }
            } else {
                Text("尚无已知的最佳通关纪录").font(.subheadline)
            }
        }
        .padding(.vertical, 6)
    }

    private func rankingRow(_ entry: CloudEntry, rank: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("#\(rank) \(cloud.catalog?.charts[entry.chartId]?.title ?? "谱面 ID \(entry.chartId)")")
                .font(.headline)
            if let chart = cloud.catalog?.charts[entry.chartId] {
                Text("\(chart.difficulty) · \(chart.pack)")
                    .font(.subheadline)
                    .foregroundStyle(Ink.color(Ink.muted))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { scoreAndGrade(entry) }
                VStack(alignment: .leading, spacing: 4) { scoreAndGrade(entry) }
            }
            Text("单曲评级 \(entry.rating.formatted(.number.precision(.fractionLength(4))))\(entry.estimated ? "（估算）" : "")")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(Ink.color(Ink.muted))
        }
        .accessibilityElement(children: .combine)
    }

    private func scoreAndGrade(_ entry: CloudEntry) -> some View {
        Group {
            Text(entry.score.formatted(.number))
                .font(.title3.bold().monospacedDigit())
            if let score = Int(exactly: entry.score) { GradeIcon(score: score) }
        }
    }

    private var keySheet: some View {
        NavigationStack {
            Form {
                Section("端到端加密密钥") {
                    SecureField("43 位 Base64URL 密钥", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    if let message = cloud.errorMessage {
                        Text(message)
                            .foregroundStyle(Ink.color(Ink.dangerText))
                    }
                    Button("保存密钥并刷新") {
                        if cloud.updateKey(key) {
                            refreshTask?.cancel()
                            refreshTask = nil
                            key = ""
                            showsKey = false
                        }
                    }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle(cloud.needsKey ? "补充密钥" : "更新密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showsKey = false }
                }
            }
        }
        .tint(Ink.color(Ink.primary))
    }

    private func startRefresh() {
        guard let catalogData = store.snapshot.webCatalogData else { return }
        refreshTask?.cancel()
        refreshTask = Task { await cloud.refresh(catalogData: catalogData) }
    }

    private struct RefreshIdentity: Hashable {
        let sessionID: UUID
        let catalogData: Data?
        let catalogReady: Bool
    }
}

private extension View {
    func cloudListRow() -> some View {
        listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
