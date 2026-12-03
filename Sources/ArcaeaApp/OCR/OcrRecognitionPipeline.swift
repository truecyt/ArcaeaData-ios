import ArcaeaCore
import Foundation
import UIKit

enum OcrRecognitionPipeline {
    @MainActor
    static func run(imported: OcrImportedImage, snapshot: CatalogSnapshot,
                    regions: [OcrRegionKind: OcrRegionBox]?, theme: String, japanese: Bool,
                    window: UIWindow, runner: OcrWebRunner, progress: @escaping (String) -> Void) async throws -> OcrRunOutput {
        let start = Date()
        let boxes = regions ?? OcrRegionBox.defaultBoxes(width: imported.pixelWidth, height: imported.pixelHeight)
        progress("正在用 Apple Vision 识别截图局部…")
        let native: OcrReading
        do {
            native = try await OcrVisionRecognizer().run(imported: imported, snapshot: snapshot, regions: boxes, japanese: japanese)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            native = OcrCandidateFusion.resolve(candidates: [], regions: boxes, songs: snapshot.songs,
                cleared: nil, debugLog: "[Apple Vision] unavailable \(error.localizedDescription)")
        }
        try Task.checkCancellation()
        if regions != nil, native.cleared != nil, native.evidence?.isSufficient == true {
            return OcrRunOutput(reading: native, consoleLines: [], elapsedMs: Int64(Date().timeIntervalSince(start) * 1000))
        }
        progress("正在用备用引擎复核与匹配曲绘…")
        do {
            let output = try await runner.run(imported: imported, snapshot: snapshot, regions: regions, theme: theme,
                japanese: japanese, window: window, progress: progress)
            try Task.checkCancellation()
            let reading = OcrCandidateFusion.fuse(native: native, fallback: output.reading,
                songs: snapshot.songs, automatic: regions == nil)
            return OcrRunOutput(reading: reading, consoleLines: output.consoleLines,
                elapsedMs: Int64(Date().timeIntervalSince(start) * 1000))
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            let evidence = native.evidence
            var issues = evidence?.blockingIssues ?? [.legacy]
            if native.chart != nil, evidence?.reviewFields.contains(.title) == true { issues.append(.chartConflict) }
            let reading = OcrReading(chart: native.chart, score: native.score, pure: native.pure,
                shinyPure: native.shinyPure, far: native.far, lost: native.lost, cleared: native.cleared, clearType: native.clearType,
                verification: "partial",
                debugLog: OcrDiagnostics.clampLog(native.debugLog + "\n[WASM fallback] " + error.localizedDescription),
                evidence: OcrReviewEvidence(engine: "Apple Vision (fallback incomplete)", regions: boxes,
                    candidates: evidence?.candidates ?? [], reviewFields: evidence?.reviewFields ?? OcrRegionKind.allCases,
                    reasons: issues.map(\.description), isSufficient: false, blockingIssues: issues))
            return OcrRunOutput(reading: reading, consoleLines: (error as? OcrRunFailure)?.consoleLines ?? [],
                elapsedMs: Int64(Date().timeIntervalSince(start) * 1000))
        }
    }
}
