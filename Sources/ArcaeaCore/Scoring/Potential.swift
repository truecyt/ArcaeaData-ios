import Foundation

public enum Potential {
    public static func playRating(constant: Double, score: Int64, cleared: Bool?) -> Double {
        let modifier: Double
        if score >= 10_000_000 {
            modifier = 2
        } else if score >= 9_800_000 {
            modifier = 1 + Double(score - 9_800_000) / 200_000
        } else {
            let (difference, overflow) = score.subtractingReportingOverflow(9_500_000)
            let offset = overflow ? Double(score) - 9_500_000 : Double(difference)
            modifier = offset / 300_000
        }
        let bonus = cleared == true ? 0.2 : 0
        let rating = max(constant + modifier, 0) + bonus
        return (rating * 1e10).rounded(.toNearestOrEven) / 1e10
    }

    public static func grade(score: Int) -> String {
        switch score {
        case 9_900_000...: return "EX+"
        case 9_800_000...: return "EX"
        case 9_500_000...: return "AA"
        case 9_200_000...: return "A"
        case 8_900_000...: return "B"
        case 8_600_000...: return "C"
        default: return "D"
        }
    }

    public static func estimate(ratings: [Double]) -> Double {
        let best = ratings.sorted(by: >).prefix(50)
        return (best.reduce(0, +) + best.prefix(10).reduce(0, +)) / 60
    }
}

public func formatEstimatedPtt(_ value: Double) -> String {
    let locale = Locale(identifier: "en_US_POSIX")
    guard value.isFinite else { return "—" }

    // Round the magnitude so .down truncates toward zero for either sign.
    // Tiny Doubles can underflow Decimal's exponent range and display as zero.
    guard var magnitude = Decimal(string: String(abs(value)), locale: locale) else {
        return abs(value) < 0.001 ? "0.000" : "—"
    }
    var rounded = Decimal()
    NSDecimalRound(&rounded, &magnitude, 10, .plain)
    var truncated = Decimal()
    NSDecimalRound(&truncated, &rounded, 3, .down)
    if value < 0, truncated != 0 {
        truncated = -truncated
    }

    let formatter = NumberFormatter()
    formatter.locale = locale
    formatter.numberStyle = .decimal
    formatter.usesGroupingSeparator = false
    formatter.minimumFractionDigits = 3
    formatter.maximumFractionDigits = 3
    return formatter.string(from: NSDecimalNumber(decimal: truncated)) ?? "—"
}
