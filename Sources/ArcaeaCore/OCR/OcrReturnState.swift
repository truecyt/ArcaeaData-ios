import Foundation

public enum OcrReturnState: Equatable, Sendable {
    case review(reading: OcrReading)
    case editScore(chartId: Int, reading: OcrReading?, reviewTitle: String?, scoreText: String,
                   farText: String, lostText: String, shinyText: String, clearedIndex: Int)
    case failure(message: String)
    case options

    public func toJson() -> [String: Any] {
        switch self {
        case let .review(reading):
            return ["kind": "review", "reading": reading.toJson()]
        case let .editScore(chartId, reading, reviewTitle, scoreText, farText, lostText, shinyText, clearedIndex):
            var json: [String: Any] = [
                "kind": "edit_score", "chartId": chartId, "scoreText": scoreText,
                "farText": farText, "lostText": lostText, "shinyText": shinyText, "clearedIndex": clearedIndex,
            ]
            if let reading { json["reading"] = reading.toJson() }
            if let reviewTitle { json["reviewTitle"] = reviewTitle }
            return json
        case let .failure(message):
            return ["kind": "failure", "message": message]
        case .options:
            return ["kind": "options"]
        }
    }

    public static func fromJson(_ raw: String?) -> OcrReturnState? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do {
            guard let json = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return nil }
            switch json["kind"] as? String {
            case "review":
                guard let reading = json["reading"] as? [String: Any] else { return nil }
                return .review(reading: try OcrReading.read(json: reading))
            case "edit_score":
                guard let chartId = integer(json["chartId"]), chartId != 0 else { return nil }
                let reading = try (json["reading"] as? [String: Any]).map(OcrReading.read(json:))
                let reviewTitle: String?
                if let value = json["reviewTitle"], !(value is NSNull) {
                    guard let title = value as? String else { return nil }
                    reviewTitle = title
                } else {
                    reviewTitle = nil
                }
                return .editScore(chartId: chartId, reading: reading, reviewTitle: reviewTitle,
                                  scoreText: OcrReading.optionalString(json["scoreText"]),
                                  farText: OcrReading.optionalString(json["farText"]),
                                  lostText: OcrReading.optionalString(json["lostText"]),
                                  shinyText: OcrReading.optionalString(json["shinyText"]),
                                  clearedIndex: integer(json["clearedIndex"]) ?? 0)
            case "failure":
                return .failure(message: OcrReading.optionalString(json["message"]))
            case "options":
                return .options
            default:
                return nil
            }
        } catch {
            return nil
        }
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = OcrReading.number(value) { return number }
        guard let string = value as? String, let number = Double(string), number.isFinite else { return nil }
        return Int(exactly: number.rounded(.towardZero))
    }
}
