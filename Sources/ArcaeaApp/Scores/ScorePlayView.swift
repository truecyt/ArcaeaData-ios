import ArcaeaCore
import SwiftUI
import UIKit

extension ClearType {
    var displayName: String {
        switch self {
        case .pureMemory: return "Pure Memory"
        case .fullRecall: return "Full Recall"
        case .clear: return "Clear · 已通关"
        case .trackLost: return "Track Lost · 未通关"
        case .unknown: return "通关状态未知"
        }
    }
}

struct ClearBadge: View {
    let type: ClearType

    static let images: [ClearType: UIImage] = {
        let files: [ClearType: String] = [.pureMemory: "pm", .fullRecall: "full-recall", .clear: "clear", .trackLost: "track-lost"]
        return files.compactMapValues { name in
            Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "ClearIcons").flatMap { UIImage(contentsOfFile: $0.path) }
        }
    }()

    var body: some View {
        HStack(spacing: 6) {
            if let image = Self.images[type] {
                Image(uiImage: image).renderingMode(.original).resizable().scaledToFit().frame(width: 25, height: 25)
                    .accessibilityHidden(true)
            }
            Text(type.displayName)
        }
        .font(.subheadline)
    }
}

struct HistoricalClearView: View {
    let clear: HistoricalClear

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("历史最佳通关").font(.subheadline.weight(.semibold))
            ClearBadge(type: clear.clearType)
            Text("该局分数未知").font(.subheadline)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ScorePlayView: View {
    let title: String
    let play: ScorePlay

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            HStack {
                Text(formattedScore(play.score)).font(.title3.bold().monospacedDigit())
                GradeIcon(score: play.score)
            }
            ClearBadge(type: play.clearType)
            Text("Pure \(number(play.pure)) · 大 Pure \(number(play.shinyPure))")
            Text("Far \(number(play.far)) · Lost \(number(play.lost))")
        }
        .font(.subheadline.monospacedDigit())
        .accessibilityElement(children: .combine)
    }

    private func number(_ value: Int?) -> String { value.map(String.init) ?? "未记录" }
}
