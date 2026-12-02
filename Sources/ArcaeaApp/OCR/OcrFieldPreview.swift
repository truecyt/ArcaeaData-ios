import ArcaeaCore
import SwiftUI
import UIKit

struct OcrFieldPreviewRequest: Identifiable, Sendable {
    let id = UUID()
    let sessionID: UUID
    let batchID: UUID?
    let itemID: UUID?
    let fileURL: URL
    let field: OcrRegionKind
    let box: OcrRegionBox
    let usesNativeRegion: Bool
}

@MainActor
struct OcrFieldPreview: View {
    let request: OcrFieldPreviewRequest
    let isCurrent: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ScrollView {
                    VStack(spacing: 8) {
                        Text(request.usesNativeRegion ? "本次原生识别框" : "当前五框预览")
                            .font(.headline)
                        Text("自动识别的 WASM 动态框未导出。此处供对照校对，可返回调整识别框或查看完整原图。")
                            .font(.subheadline)
                            .foregroundStyle(Ink.color(Ink.muted))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxHeight: 160)
                Group {
                    if let image {
                        OcrZoomableImage(image: image)
                    } else if failed {
                        Text("无法读取截图局部，请关闭后重试或查看完整原图。")
                    } else {
                        ProgressView("正在读取截图局部…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
            }
            .padding(16)
            .foregroundStyle(Ink.color(Ink.text))
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("\(request.field.label)截图局部")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .task(id: request.id) {
            image = nil
            failed = false
            do {
                let crop = try await Self.load(request)
                try Task.checkCancellation()
                guard isCurrent() else { return }
                image = UIImage(cgImage: crop)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled && isCurrent() { failed = true }
            }
        }
        .onDisappear { image = nil }
    }

    nonisolated static func load(_ request: OcrFieldPreviewRequest) async throws -> CGImage {
        try await OcrFieldPreviewLoader.shared.load(request)
    }
}

private actor OcrFieldPreviewLoader {
    static let shared = OcrFieldPreviewLoader()

    func load(_ request: OcrFieldPreviewRequest) throws -> CGImage {
        try autoreleasepool {
            try Task.checkCancellation()
            guard let image = OcrImageNormalizer().decodeDisplayCGImage(from: request.fileURL) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try Task.checkCancellation()
            guard let crop = OcrVisionRecognizer.boundedCrop(image, box: request.box) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try Task.checkCancellation()
            return crop
        }
    }
}

@MainActor
struct OcrFieldReviewNotice: View {
    let evidence: OcrReviewEvidence?
    let draft: ScoreDraft?

    private var formulaConflict: Bool {
        guard let draft else { return false }
        do {
            _ = try draft.validatedScore()
            return false
        } catch let error as ScoreDraft.ValidationError {
            switch error {
            case .scoreJudgmentsMismatch, .shinyScoreMismatch, .storedJudgmentsNeedReview: return true
            default: return false
            }
        } catch { return false }
    }

    var body: some View {
        if let issues = evidence?.blockingIssues {
            if formulaConflict || !issues.isEmpty {
                Section("需要核对") {
                    if formulaConflict, !issues.contains(.formula) {
                        Text(OcrReviewIssue.formula.description)
                    }
                    ForEach(issues, id: \.self) { issue in Text(issue.description) }
                }
                .listRowBackground(Ink.color(Ink.surface))
            }
        } else if formulaConflict || evidence?.isSufficient == false || evidence?.reviewFields.isEmpty == false {
            Section("需要核对") {
                if formulaConflict {
                    Label("分数、Far、Lost 存在公式冲突，请共同核对。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(Ink.color(Ink.dangerText))
                }
                if let evidence {
                    if !evidence.reviewFields.isEmpty {
                        Text("识别时需复核的字段为 \(evidence.reviewFields.map(\.label).joined(separator: "、"))。")
                    }
                    ForEach(Array(evidence.reasons.enumerated()), id: \.offset) { _, reason in
                        Text(reason).font(.subheadline)
                    }
                }
            }
            .listRowBackground(Ink.color(Ink.surface))
        }
    }
}
