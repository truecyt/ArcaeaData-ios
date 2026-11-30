import ArcaeaCore
import SwiftUI

@MainActor
struct PracticeSyncView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var cloud: CloudStore
    @State private var operation: Task<Void, Never>?
    @State private var showsPairing = false
    @State private var showsKey = false
    @State private var showsConfirmation = false
    @State private var key = ""

    private var busy: Bool { cloud.isFetchingPractice || cloud.isSavingPractice }
    private var ready: Bool { store.catalogState == .ready && store.scoresState == .ready && store.snapshot.webCatalogData != nil }

    var body: some View {
        List {
            Section {
                Text("同步收藏与目标")
                    .font(.title2.bold())
                Text("本机仍有 \(cloud.practicePendingCount) 张谱面的变更待同步。")
                Text("读取后预览双方变化，确认时保存合并结果。")
                    .font(.footnote).foregroundStyle(Ink.color(Ink.muted))
                bindingControls
                if !ready {
                    Text("请等待本机成绩与网页曲库就绪后同步。")
                        .foregroundStyle(Ink.color(Ink.muted))
                    if case .failed = store.scoresState { Button("重试本机成绩", action: store.retryScores) }
                    if case .failed = store.catalogState { Button("重试曲库", action: store.retryCatalog) }
                }
                if cloud.isBound {
                    Button(action: fetch) {
                        Label(cloud.practicePreview == nil ? "读取并预览" : "重新读取并预览", systemImage: "arrow.down.circle")
                            .frame(minHeight: 44)
                    }
                    .disabled(busy || !ready || cloud.requiresPairing || cloud.needsKey || cloud.isPairing)
                }
                if cloud.isFetchingPractice { ProgressView("正在读取练习计划…") }
                if cloud.isSavingPractice { ProgressView("正在保存并确认同步…") }
                if busy || cloud.practicePreview != nil {
                    Button("取消本次同步", role: .cancel) { cancel() }
                        .frame(minHeight: 44)
                }
            }
            if let message = cloud.practiceErrorMessage {
                Section { Text(message).foregroundStyle(Ink.color(Ink.dangerText)) }
            }
            if let message = cloud.practiceMessage {
                Section { Text(message).foregroundStyle(Ink.color(Ink.primary)) }
            }
            if let preview = cloud.practicePreview { previewContent(preview) }
        }
        .scrollContentBackground(.hidden)
        .frame(maxWidth: 712)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Ink.color(Ink.text))
        .background(Ink.color(Ink.background).ignoresSafeArea())
        .navigationTitle("收藏与目标同步")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Ink.color(Ink.primary))
        .task(id: cloud.sessionID) {
            cloud.restore()
            cloud.refreshPracticePending(store: store)
        }
        .onChange(of: store.plans) { _ in cloud.refreshPracticePending(store: store) }
        .onChange(of: store.catalogState) { _ in cloud.refreshPracticePending(store: store) }
        .onDisappear { cancel() }
        .sheet(isPresented: $showsPairing) { CloudPairingSheet(cloud: cloud) }
        .sheet(isPresented: $showsKey, onDismiss: { key = "" }) { keySheet }
        .confirmationDialog("确认同步收藏与目标？", isPresented: $showsConfirmation, titleVisibility: .visible) {
            Button(cloud.practicePreview?.plan.requiresUpload == true ? "确认合并并上传" : "确认应用到本机") {
                operation?.cancel()
                operation = Task { await cloud.confirmPractice(store: store) }
            }
            .disabled(!cloud.canConfirmPractice)
            Button("取消", role: .cancel) {}
        } message: {
            if let preview = cloud.practicePreview {
                Text("本机更新 \(preview.localChanges.count) 个字段，云端更新 \(preview.uploadChanges.count) 个字段。预览后另行编辑的本机字段会保留并继续标为待同步。")
            }
        }
    }

    @ViewBuilder
    private var bindingControls: some View {
        if cloud.restoreFailed {
            Text(cloud.errorMessage ?? "无法读取已保存的绑定。")
                .foregroundStyle(Ink.color(Ink.dangerText))
            Button("重新读取绑定") { cloud.retryRestore() }
        } else if !cloud.isBound {
            Button("配对网页档案") { showsPairing = true }
        } else {
            Text(cloud.mode == .e2ee ? "端到端加密 · 独立练习计划版本" : "标准 · 独立练习计划版本")
                .font(.caption).foregroundStyle(Ink.color(Ink.muted))
            if cloud.requiresPairing {
                Button("授权已失效，重新配对") { showsPairing = true }
            } else if !cloud.canWritePractice {
                Text("当前授权无法上传本机计划。可预览云端内容，上传需重新配对并授予写入权限。")
                    .font(.footnote)
                Button("重新配对并授予写入权限") { showsPairing = true }
            } else {
                Button("更换配对授权") { showsPairing = true }
            }
            if cloud.mode == .e2ee {
                Button(cloud.needsKey ? "补充解密密钥" : "更新解密密钥") { showsKey = true }
                    .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private func previewContent(_ preview: PracticeSyncPreview) -> some View {
        Section("同步预览 · revision \(preview.plan.revision)") {
            Text("本机将更新 \(preview.localChanges.count) 个字段，云端将更新 \(preview.uploadChanges.count) 个字段。")
            Text("未匹配的本机计划 \(preview.plan.unmappedLocalCount) 张，云端计划 \(preview.plan.unmappedRemoteCount) 张。云端未匹配内容随版本保留，本机未匹配内容继续待同步。")
                .font(.footnote).foregroundStyle(Ink.color(Ink.muted))
            if cloud.practiceNeedsFetch {
                Text("此预览需要重新读取后才能确认。")
                    .foregroundStyle(Ink.color(Ink.dangerText))
            }
            Button(preview.plan.requiresUpload ? "确认合并并上传…" : "确认应用到本机…") { showsConfirmation = true }
                .frame(minHeight: 44)
                .disabled(!cloud.canConfirmPractice)
        }
        if !preview.conflicts.isEmpty {
            Section("请选择每项冲突的保留内容") {
                ForEach(preview.conflicts) { conflict in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(preview.title(chartID: conflict.chartID)).font(.headline)
                        Text(conflict.field == .favorite ? "收藏" : "目标")
                        Text("网页 ID \(conflict.webChartID)")
                            .font(.caption).textSelection(.enabled)
                        conflictOption(conflict, choice: .local, value: conflict.localValue, preview: preview)
                        conflictOption(conflict, choice: .remote, value: conflict.remoteValue, preview: preview)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        if !preview.localChanges.isEmpty {
            Section("本机变更") {
                ForEach(preview.localChanges) { change in changeRow(change, preview: preview) }
            }
        }
        if !preview.uploadChanges.isEmpty {
            Section("云端变更") {
                ForEach(preview.uploadChanges) { change in changeRow(change, preview: preview) }
            }
        }
    }

    private func conflictOption(
        _ conflict: PracticeConflict, choice: PracticeConflictChoice, value: PracticeJSON, preview: PracticeSyncPreview
    ) -> some View {
        Button {
            cloud.resolvePracticeConflict(id: conflict.id, choice: choice)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: preview.resolutions[conflict.id] == choice ? "checkmark.circle.fill" : "circle")
                VStack(alignment: .leading, spacing: 4) {
                    Text(choice == .local ? "保留本机" : "采用云端").font(.subheadline.weight(.semibold))
                    Text(PracticeSyncPreview.valueText(value, field: conflict.field))
                        .font(.subheadline).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(busy || cloud.practiceNeedsFetch)
    }

    private func changeRow(_ change: PracticeSyncChange, preview: PracticeSyncPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(preview.title(chartID: change.chartID)).font(.headline)
            Text(change.field == .favorite ? "收藏" : "目标").font(.caption)
            Text("原值 \(PracticeSyncPreview.valueText(change.before, field: change.field))")
            Text("确认后 \(PracticeSyncPreview.valueText(change.after, field: change.field))")
        }
        .font(.subheadline)
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }

    private var keySheet: some View {
        NavigationStack {
            Form {
                SecureField("43 位 Base64URL 密钥", text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .privacySensitive()
                if let message = cloud.errorMessage { Text(message).foregroundStyle(Ink.color(Ink.dangerText)) }
                Button("保存密钥") {
                    if cloud.updateKey(key) { key = ""; showsKey = false }
                }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .navigationTitle("解密密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { showsKey = false } } }
        }
    }

    private func fetch() {
        operation?.cancel()
        operation = Task { await cloud.fetchPractice(store: store) }
    }

    private func cancel() {
        operation?.cancel()
        operation = nil
        showsConfirmation = false
        cloud.cancelPractice()
    }
}
