import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct Best50RenderOutput: Equatable, Sendable {
    public let fileURL: URL
    public let missingCoverURLs: [String]
}

public enum Best50Renderer {
    public static func generatePNG(
        best: LocalBest, covers: CoverIndex, coverCache: CoverImageCache,
        gradeIconProvider: (String) -> CGImage?, outputDirectory: URL, now: Date,
        friendID: String = "", hideFriendID: Bool = false
    ) async throws -> URL {
        try await generatePNGWithReport(
            best: best, covers: covers, coverCache: coverCache, gradeIconProvider: gradeIconProvider,
            outputDirectory: outputDirectory, now: now, friendID: friendID, hideFriendID: hideFriendID
        ).fileURL
    }

    public static func generatePNGWithReport(
        best: LocalBest, covers: CoverIndex, coverCache: CoverImageCache,
        gradeIconProvider: (String) -> CGImage?, outputDirectory: URL, now: Date,
        friendID: String = "", hideFriendID: Bool = false
    ) async throws -> Best50RenderOutput {
        let files = FileManager.default
        try files.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        guard let context = topLeftBitmap(width: Poster.width, height: Poster.height) else {
            throw RenderError.bitmap
        }
        let poster = Poster(context: context)
        poster.drawHeader(best, friendID: hideFriendID ? nil : formattedFriendID(friendID))
        var missingCoverURLs: [String] = []
        var seenMissing = Set<String>()
        func drawCard(_ entry: RankedScore?, rank: Int, bounds: CGRect) async throws {
            try Task.checkCancellation()
            var image: CGImage?
            var gradeIcon: CGImage?
            if let entry {
                if let url = covers.url(for: entry.chart.id) {
                    image = await coverCache.cachedCGImage(for: url)
                    if image == nil, seenMissing.insert(url).inserted {
                        missingCoverURLs.append(url)
                    }
                }
                gradeIcon = gradeIconProvider(Potential.grade(score: entry.record.value))
            }
            poster.drawCard(entry, rank: rank, bounds: bounds, cover: image, gradeIcon: gradeIcon)
        }
        try await drawCard(best.entries.first, rank: 1, bounds: Poster.featuredCard)
        for index in 0..<50 {
            let entry = index < best.entries.count ? best.entries[index] : nil
            try await drawCard(entry, rank: index + 1, bounds: Poster.gridCard(at: index))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        poster.drawFooter(date: formatter.string(from: now))
        guard let image = context.makeImage() else { throw RenderError.bitmap }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw RenderError.encoding
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw RenderError.encoding }
        try Task.checkCancellation()
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let name = "Arcaea-B50-\(formatter.string(from: now))-\(UUID().uuidString).png"
        let file = outputDirectory.appendingPathComponent(name)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let expiry = now.addingTimeInterval(-24 * 3600)
        let contents = try files.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: Array(keys),
                                                    options: .skipsHiddenFiles)
        for item in contents {
            guard let values = try? item.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let date = values.contentModificationDate, date < expiry else { continue }
            try? files.removeItem(at: item)
        }
        try (data as Data).write(to: file, options: .atomic)
        return Best50RenderOutput(fileURL: file, missingCoverURLs: missingCoverURLs)
    }

    static func formattedFriendID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.utf8.count == 9, compact.utf8.allSatisfy({ (48...57).contains($0) }) else { return trimmed }
        return "\(compact.prefix(3)) \(compact.dropFirst(3).prefix(3)) \(compact.suffix(3))"
    }

    static func scoreText(_ score: Int) -> String {
        let digits = String(format: "%08lld", Int64(score))
        return "\(digits.prefix(2))'\(digits.dropFirst(2).prefix(3))'\(digits.suffix(3))"
    }

    private enum RenderError: LocalizedError {
        case bitmap, encoding
        var errorDescription: String? {
            switch self {
            case .bitmap: return "无法创建 Best 50 海报画布。"
            case .encoding: return "无法生成 Best 50 PNG 图片。"
            }
        }
    }
}

private struct Poster {
    static let width = 2200
    static let height = 1814
    static let featuredCard = CGRect(x: 1570, y: 190, width: 580, height: 124)
    let context: CGContext

    static func gridCard(at index: Int) -> CGRect {
        CGRect(x: 50 + index % 5 * (404 + 20), y: 336 + index / 5 * (124 + 18), width: 404, height: 124)
    }

    func drawHeader(_ best: LocalBest, friendID: String?) {
        let colors = [Ink.cgColor(0x111329), Ink.cgColor(0x263455), Ink.cgColor(0x13182B)] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors,
                                     locations: [0, 0.4, 1]) {
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: Self.width, y: Self.height), options: [])
        }
        var random = StarRandom(seed: 50)
        for _ in 0..<220 {
            context.setFillColor(Ink.cgColor(0xC5D5FF, alpha: random.alpha() / 255))
            let x = random.unit() * CGFloat(Self.width)
            let y = random.unit() * CGFloat(Self.height)
            let radius = 1 + random.unit() * 1.7
            context.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
        }
        text("ARCAEA  /  本地查分", 50, 66, 26, Ink.aqua, font: .bold)
        if let friendID {
            text("ID : \(friendID)", 2150, 66, 26, Ink.muted, font: .mono, alignment: .right, maxWidth: 800)
        }
        text("Best 50", 50, 160, 82, Ink.text, font: .bold)
        text("\(best.entries.count) 张上榜谱面  /  \(best.recordedCount) 张已录谱面", 54, 205, 25, Ink.muted)
        let stats = [("Max · 表格估算 PTT", best.estimateText),
                     ("B50", best.entries.isEmpty ? "—" : formatEstimatedPtt(best.b50)),
                     ("B10", best.entries.isEmpty ? "—" : formatEstimatedPtt(best.b10))]
        for (i, stat) in stats.enumerated() {
            let x = CGFloat(50 + i * 342)
            panel(CGRect(x: x, y: 230, width: 324, height: 84), radius: 15, fill: Ink.surface, outline: Ink.line)
            text(stat.0, x + 20, 260, 22, Ink.muted)
            text(stat.1, x + 20, 301, 37, i == 0 ? Ink.primary : Ink.text, font: .mono)
        }
        text("最高单曲评级", 1570, 170, 25, Ink.primary, font: .bold)
    }

    func drawCard(_ entry: RankedScore?, rank: Int, bounds: CGRect, cover: CGImage?, gradeIcon: CGImage?) {
        let x = bounds.minX, y = bounds.minY, edge = bounds.maxX
        let labelX = x + 126
        panel(bounds, radius: 16, fill: 0x171E33, outline: entry != nil && rank <= 10 ? 0x727CB0 : Ink.line)
        let art = CGRect(x: x + 10, y: y + 10, width: 104, height: 104)
        text("#\(rank)", edge - 14, y + 29, 20, Ink.muted, font: .bold, alignment: .right)
        guard let entry else {
            panel(art, radius: 12, fill: 0x202943)
            text("–", art.midX, y + 73, 30, 0x8794B6, font: .mono, alignment: .center)
            text("暂无成绩", labelX, y + 71, 22, 0x8794B6)
            return
        }

        let chart = entry.chart
        let title = chart.variant?.title ?? entry.song.title
        if let cover {
            context.saveGState()
            context.addPath(CGPath(roundedRect: art, cornerWidth: 12, cornerHeight: 12, transform: nil))
            context.clip()
            let scale = max(art.width / CGFloat(cover.width), art.height / CGFloat(cover.height))
            let w = CGFloat(cover.width) * scale, h = CGFloat(cover.height) * scale
            image(cover, in: CGRect(x: art.midX - w / 2, y: art.midY - h / 2, width: w, height: h))
            context.restoreGState()
        } else {
            ArtworkPlaceholder.draw(in: context, rect: art, title: title, pack: chart.variant?.pack ?? entry.song.pack)
        }
        text(title, labelX, y + 29, 23, Ink.text, font: .bold, maxWidth: edge - 66 - labelX)
        text(Best50Renderer.scoreText(entry.record.value), labelX, y + 61, 30, Ink.text, font: .mono,
             maxWidth: edge - 72 - labelX)
        if let gradeIcon {
            let width = 27 * CGFloat(gradeIcon.width) / CGFloat(gradeIcon.height)
            image(gradeIcon, in: CGRect(x: edge - 14 - width, y: y + 38, width: width, height: 27))
        } else {
            text(Potential.grade(score: entry.record.value), edge - 14, y + 59, 20, Ink.primary,
                 font: .bold, alignment: .right)
        }
        text("\(chart.difficulty.rawValue) \(chart.level)", labelX, y + 85, 19, chart.difficulty.tintHex, font: .bold)
        let values = String(format: "%.1f → %.4f", locale: Locale(identifier: "en_US_POSIX"), chart.constant, entry.rating)
        text(values, edge - 14, y + 85, 19, Ink.muted, alignment: .right)
        let labels = judgmentLabels(entry.record.judgments)
        text(labels[0], labelX, y + 110, 18, JudgmentColors.pure)
        text(labels[1], edge - 86, y + 110, 18, JudgmentColors.far, alignment: .right)
        text(labels[2], edge - 14, y + 110, 18, JudgmentColors.lost, alignment: .right)
    }

    func drawFooter(date: String) {
        let y = CGFloat(Self.height - 30)
        text(date, 50, y, 22, Ink.muted)
        text("Arcaea 谱面档案", 2150, y, 22, Ink.muted, alignment: .right)
    }

    private func panel(_ rect: CGRect, radius: CGFloat, fill: UInt32, outline: UInt32? = nil) {
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.setFillColor(Ink.cgColor(fill))
        context.addPath(path)
        context.fillPath()
        if let outline {
            context.setLineWidth(2)
            context.setStrokeColor(Ink.cgColor(outline))
            context.addPath(path)
            context.strokePath()
        }
    }

    private func image(_ image: CGImage, in rect: CGRect) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    private enum Font: String {
        case normal = "HelveticaNeue", bold = "HelveticaNeue-Bold", mono = "Menlo-Bold"
    }
    private enum Alignment: CGFloat { case left = 0, center = 0.5, right = 1 }

    private func text(_ value: String, _ x: CGFloat, _ baseline: CGFloat, _ size: CGFloat, _ color: UInt32,
                      font: Font = .normal, alignment: Alignment = .left, maxWidth: CGFloat? = nil) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font.rawValue as CFString, size, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): Ink.cgColor(color)
        ]
        func line(_ string: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes) as CFAttributedString)
        }
        var label = line(value)
        if let maxWidth, CTLineGetTypographicBounds(label, nil, nil, nil) > Double(maxWidth),
           let truncated = CTLineCreateTruncatedLine(label, Double(maxWidth), .end, line("…")) {
            label = truncated
        }
        let offset = CGFloat(CTLineGetTypographicBounds(label, nil, nil, nil)) * alignment.rawValue
        context.saveGState()
        context.translateBy(x: x - offset, y: baseline)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(label, context)
        context.restoreGState()
    }
}

/// XORWOW with Kotlin Random(Int)'s seed expansion and 64 discarded initial values.
private struct StarRandom {
    private var x: UInt32
    private var y: UInt32 = 0, z: UInt32 = 0, w: UInt32 = 0
    private var v: UInt32
    private var counter: UInt32

    init(seed: UInt32) {
        x = seed
        v = ~seed
        counter = seed << 10
        for _ in 0..<64 { _ = next() }
    }

    private mutating func next() -> UInt32 {
        let t = x ^ (x >> 2)
        x = y
        y = z
        z = w
        w = v
        v = t ^ (t << 1) ^ v ^ (v << 4)
        counter &+= 362437
        return v &+ counter
    }

    mutating func alpha() -> CGFloat {
        var bits: UInt32
        repeat { bits = next() >> 1 } while bits >= 2_147_483_600
        return CGFloat(30 + bits % 100)
    }

    mutating func unit() -> CGFloat {
        CGFloat(next() >> 8) / 16_777_216
    }
}
