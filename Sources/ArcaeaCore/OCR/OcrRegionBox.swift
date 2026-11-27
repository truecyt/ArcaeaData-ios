import Foundation

public enum OcrRegionKind: String, CaseIterable, Codable, Sendable {
    case title
    case difficulty
    case score
    case far
    case lost

    public var label: String {
        switch self {
        case .title: return "曲名"
        case .difficulty: return "等级"
        case .score: return "分数"
        case .far: return "Far"
        case .lost: return "Lost"
        }
    }

    public var colorHex: UInt32 {
        switch self {
        case .title: return RegionColors.title
        case .difficulty: return RegionColors.level
        case .score: return RegionColors.score
        case .far: return RegionColors.far
        case .lost: return RegionColors.lost
        }
    }
}

public struct OcrRegionBox: Equatable, Codable, Sendable {
    public static let minW: Float = 0.03
    public static let minH: Float = 0.025

    public let x: Float
    public let y: Float
    public let w: Float
    public let h: Float

    public init(x: Float, y: Float, w: Float, h: Float) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public func clamped() -> OcrRegionBox {
        let width = min(1, max(Self.minW, w.isNaN ? Self.minW : w))
        let height = min(1, max(Self.minH, h.isNaN ? Self.minH : h))
        let left = min(1 - width, max(0, x.isNaN ? 0 : x))
        let top = min(1 - height, max(0, y.isNaN ? 0 : y))
        return OcrRegionBox(x: left, y: top, w: width, h: height)
    }

    public static func defaultBoxes(width: Int, height: Int) -> [OcrRegionKind: OcrRegionBox] {
        let imageWidth = Float(max(1, width))
        let imageHeight = Float(max(1, height))
        let unit = min(imageHeight * 1.125, imageWidth / 1.58)
        let centerX = imageWidth / 2
        let centerY = imageHeight / 2
        let pixelBoxes: [OcrRegionKind: OcrRegionBox] = [
            .title: OcrRegionBox(x: centerX - 0.34 * unit, y: centerY - 0.365 * unit,
                                 w: 0.68 * unit, h: 0.095 * unit),
            .difficulty: OcrRegionBox(x: centerX - 0.78 * unit, y: centerY - 0.23 * unit,
                                      w: 0.30 * unit, h: 0.105 * unit),
            .score: OcrRegionBox(x: centerX - 0.215 * unit, y: centerY - 0.115 * unit,
                                 w: 0.44 * unit, h: 0.098 * unit),
            .far: OcrRegionBox(x: centerX - 0.004 * unit, y: centerY + 0.240 * unit,
                               w: 0.098 * unit, h: 0.048 * unit),
            .lost: OcrRegionBox(x: centerX - 0.004 * unit, y: centerY + 0.288 * unit,
                                w: 0.098 * unit, h: 0.048 * unit),
        ]
        return pixelBoxes.mapValues { box in
            OcrRegionBox(x: box.x / imageWidth, y: box.y / imageHeight,
                         w: box.w / imageWidth, h: box.h / imageHeight).clamped()
        }
    }

    public static func aspectRatioBucket(width: Int, height: Int) -> String {
        guard width > 0, height > 0,
              let bucket = Int(exactly: (Double(width) * 20 / Double(height)).rounded()) else {
            return "ratio_0"
        }
        return "ratio_\(bucket)"
    }

    public func toJson() -> [String: Any] {
        ["x": x, "y": y, "w": w, "h": h]
    }

    public static func toJson(_ boxes: [OcrRegionKind: OcrRegionBox]) -> [String: Any] {
        var json: [String: Any] = [:]
        for kind in OcrRegionKind.allCases {
            if let box = boxes[kind] {
                json[kind.rawValue] = box.clamped().toJson()
            }
        }
        return json
    }
}
