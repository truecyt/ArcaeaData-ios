import ArcaeaCore
import SwiftUI
import UIKit

extension Ink {
    /// Converts an `0xRRGGBB` or `0xAARRGGBB` color token into a SwiftUI `Color`.
    static func color(_ hex: UInt32) -> Color {
        if hex > 0x00FF_FFFF {
            return argb(hex)
        }
        return rgb(hex)
    }

    /// Converts an `0xRRGGBB` token with an explicit opacity into a SwiftUI `Color`.
    static func rgb(_ value: UInt32, alpha: Double = 1.0) -> Color {
        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// Converts an `0xAARRGGBB` token into a SwiftUI `Color`.
    static func argb(_ value: UInt32) -> Color {
        let alpha = Double((value >> 24) & 0xFF) / 255.0
        return rgb(value & 0x00FF_FFFF, alpha: alpha)
    }
}

extension Difficulty {
    var color: Color { Ink.color(tintHex) }
}

extension PackPalette {
    static func gradient(for pack: String) -> LinearGradient {
        LinearGradient(
            colors: [Ink.color(colors(for: pack).gradientHex), Ink.color(Ink.surface)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func accent(for pack: String) -> Color {
        Ink.color(colors(for: pack).accentHex)
    }
}

extension Chart {
    func displayTitle(in song: Song) -> String { variant?.title ?? song.title }
    func displayArtist(in song: Song) -> String { variant?.artist ?? song.artist }
    func displayPack(in song: Song) -> String { variant?.pack ?? song.pack }

    var difficultyLabel: String { "\(difficulty.rawValue) \(level)" }
}

func formattedScore(_ score: Int) -> String {
    score.formatted(.number)
}

struct GradeIcon: View {
    let score: Int

    private static let images: [String: UIImage] = {
        let suffixes = ["EX+": "ex_plus", "EX": "ex", "AA": "aa", "A": "a", "B": "b", "C": "c", "D": "d"]
        return suffixes.compactMapValues { suffix in
            guard let url = Bundle.main.url(forResource: "grade_\(suffix)", withExtension: "png",
                                            subdirectory: "GradeIcons") else { return nil }
            return UIImage(contentsOfFile: url.path)
        }
    }()

    var body: some View {
        let grade = Potential.grade(score: score)
        if let icon = Self.images[grade] {
            Image(uiImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 21 * icon.size.width / icon.size.height, height: 21)
                .accessibilityLabel(Text("评级 \(grade)"))
        } else {
            Text(grade)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Ink.color(Ink.primary))
                .accessibilityLabel(Text("评级 \(grade)"))
        }
    }
}

struct JudgmentLabelsView: View {
    let judgments: Judgments?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { labels }
            VStack(alignment: .leading, spacing: 4) { labels }
        }
        .font(.subheadline.monospacedDigit())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: Text {
        if let judgments {
            return Text("Pure \(judgments.pure)，小 Pure \(judgments.smallPure)，Far \(judgments.far)，Lost \(judgments.lost)")
        }
        return Text("无判定记录")
    }

    private var labels: some View {
        let values = judgmentLabels(judgments)
        let colors = [JudgmentColors.pure, JudgmentColors.far, JudgmentColors.lost]
        return ForEach(values.indices, id: \.self) { index in
            Text(values[index])
                .foregroundStyle(Ink.color(colors[index]))
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

extension View {
    func catalogCard() -> some View {
        self.padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.color(Ink.surface), in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Ink.color(Ink.line), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}
