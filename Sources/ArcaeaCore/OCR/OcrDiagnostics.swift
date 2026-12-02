import Foundation

public enum OcrDiagnostics {
    public static let maxLogChars = 12_000

    public static func clampLog(_ log: String) -> String {
        guard log.utf16.count > maxLogChars else { return log }
        let suffix = "\n…(truncated)"
        var prefix = log.utf16.prefix(maxLogChars - suffix.utf16.count)
        if let last = prefix.last, (0xD800...0xDBFF).contains(last) { prefix = prefix.dropLast() }
        return String(decoding: prefix, as: UTF16.self) + suffix
    }

    public static func buildReport(
        appVersion: String,
        osVersion: String,
        deviceModel: String,
        mode: String,
        theme: String,
        japanese: Bool,
        fileName: String,
        fileBytes: Int64,
        dimensions: (width: Int, height: Int)?,
        elapsedMs: Int64,
        outcome: String,
        jsLog: String,
        consoleLines: [String] = []
    ) -> String {
        let dimensionsText = dimensions.map { "\($0.width)x\($0.height)" } ?? "unknown"
        var lines = [
            "[Arcaea OCR Log]",
            "app=v\(appVersion) ios=\(osVersion) device=\(deviceModel)",
            "mode=\(mode) theme=\(theme) jpn=\(japanese) elapsed=\(elapsedMs)ms outcome=\(outcome)",
            "image=\(fileName) \(dimensionsText) \(fileBytes)B",
        ]
        let engineLog = jsLog.trimmingCharacters(in: .whitespacesAndNewlines)
        if !engineLog.isEmpty {
            lines += ["", "[OCR Engine]", engineLog]
        }
        if !consoleLines.isEmpty {
            lines += ["", "[WebView Console]"] + consoleLines
        }
        return clampLog(lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func appendLocalMapping(
        baseLog: String,
        catalogVersion: String,
        catalogSynced: Bool,
        reading: OcrReading,
        matched: (song: Song, chart: Chart)?,
        verified: LocalScore?
    ) -> String {
        let version = catalogVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "?" : catalogVersion
        let source = catalogSynced ? "synced" : "bundled"
        var lines = ["[iOS Mapping]", "catalog=\(version) (\(source))"]
        if let matched {
            let title = matched.chart.variant?.title ?? matched.song.title
            lines.append("localMatch=#\(matched.chart.id) \(title) [\(matched.chart.difficulty.rawValue) \(matched.chart.level), n=\(matched.chart.notes)]")
        } else {
            let title = reading.chart?.title ?? "null"
            let difficulty = reading.chart?.difficulty ?? "null"
            let pack = reading.chart?.pack ?? "null"
            lines.append("localMatch=NONE (webChart=\(title) / \(difficulty) / pack=\(pack) / n=\(nullable(reading.chart?.notes)))")
        }
        if let verified {
            let judgments = verified.judgments
            lines.append("verifiedScore=OK score=\(verified.value) P=\(nullable(judgments?.pure))(SP=\(nullable(judgments?.shinyPure))) F=\(nullable(judgments?.far)) L=\(nullable(judgments?.lost)) cleared=\(nullable(verified.cleared))")
        } else {
            lines.append("verifiedScore=NULL verify=\(reading.verification) webNotes=\(nullable(reading.chart?.notes)) localNotes=\(nullable(matched?.chart.notes))")
        }
        let section = lines.joined(separator: "\n")
        let combined = baseLog.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? section : baseLog + "\n\n" + section
        return clampLog(combined)
    }

    private static func nullable<Value>(_ value: Value?) -> String {
        value.map { String(describing: $0) } ?? "null"
    }
}
