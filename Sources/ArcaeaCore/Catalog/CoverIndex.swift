import Foundation

public struct CoverIndex: Sendable {
    public static let defaultBaseUrl = CatalogOrigin.defaultCoversBase
    public static let empty = CoverIndex(urls: [:], chartIDs: [], baseUrl: defaultBaseUrl)
    public let baseUrl: String

    private static let filenameCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._*"
    )

    private let urls: [Int: String]
    private let chartIDs: [Int]

    private init(urls: [Int: String], chartIDs: [Int], baseUrl: String) {
        self.urls = urls
        self.chartIDs = chartIDs
        self.baseUrl = baseUrl
    }

    public static func read(lines: [String], baseUrl: String = defaultBaseUrl) throws -> CoverIndex {
        let prefix = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        var urls: [Int: String] = [:]
        var chartIDs: [Int] = []
        for (offset, line) in lines.enumerated() {
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }

            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 2,
                  let chartID = Int(fields[0]),
                  chartID > 0,
                  urls[chartID] == nil else {
                throw InvalidLine(number: offset + 1)
            }

            let filename = String(fields[1])
            guard filename.lowercased().hasSuffix(".webp"),
                  filename.count > ".webp".count,
                  !filename.contains("/"),
                  !filename.contains("\\"),
                  filename.rangeOfCharacter(from: .controlCharacters) == nil,
                  let encoded = filename.addingPercentEncoding(withAllowedCharacters: filenameCharacters) else {
                throw InvalidLine(number: offset + 1)
            }
            urls[chartID] = prefix + encoded
            chartIDs.append(chartID)
        }
        return CoverIndex(urls: urls, chartIDs: chartIDs, baseUrl: prefix)
    }

    public func url(for chartId: Int) -> String? {
        urls[chartId]
    }

    public func allUrls() -> [String] {
        var seen = Set<String>()
        return chartIDs.compactMap { urls[$0] }.filter { seen.insert($0).inserted }
    }

    private struct InvalidLine: LocalizedError {
        let number: Int

        var errorDescription: String? { "Invalid cover index entry on line \(number)." }
    }
}
