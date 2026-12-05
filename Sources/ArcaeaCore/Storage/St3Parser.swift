import Foundation

public struct St3ScoreRow: Sendable {
    public let chart: Chart
    public let play: ScorePlay
}

public struct St3ClearRow: Sendable {
    public let chart: Chart
    public let clearType: ClearType
}

public struct St3Report: Sendable {
    public internal(set) var scores: [St3ScoreRow] = []
    public internal(set) var clears: [St3ClearRow] = []
    public internal(set) var scoreCount = 0
    public internal(set) var clearCount = 0
    public internal(set) var unmatchedCount = 0
    public internal(set) var invalidCount = 0
    public internal(set) var issues: [String] = []

    fileprivate mutating func note(_ message: String) {
        if issues.count < 50 { issues.append(message) }
    }
}

enum St3Error: LocalizedError, Equatable {
    case tooLarge, invalidHeader, missingTables, empty, invalidColumns(String), tooManyRows, missingCatalog

    var errorDescription: String? {
        switch self {
        case .tooLarge: return "st3 文件超过 64 MB。"
        case .invalidHeader: return "请选择 SQLite 格式的 Arcaea st3 数据库。"
        case .missingTables: return "数据库缺少 scores 或 cleartypes 数据表。"
        case .empty: return "数据库为空，没有成绩或历史通关记录。"
        case let .invalidColumns(table): return "\(table) 缺少曲目标识、难度或成绩字段。"
        case .tooManyRows: return "st3 单张表超过 50,000 行。"
        case .missingCatalog: return "缺少游戏曲目标识对照，请重新加载曲库。"
        }
    }
}

public enum St3Parser {
    static let maximumBytes = 64 * 1_024 * 1_024
    private static let magic = Data("SQLite format 3\0".utf8)

    public static func parse(fileURL: URL, catalog: CatalogSnapshot) async throws -> St3Report {
        let attributes = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard attributes.isRegularFile == true else { throw St3Error.invalidHeader }
        if let size = attributes.fileSize, size > maximumBytes { throw St3Error.tooLarge }
        let file = try FileHandle(forReadingFrom: fileURL)
        defer { try? file.close() }
        var data = Data()
        while let chunk = try file.read(upToCount: min(1_048_576, maximumBytes + 1 - data.count)), !chunk.isEmpty {
            try Task.checkCancellation()
            data.append(chunk)
            guard data.count <= maximumBytes else { throw St3Error.tooLarge }
            if data.count >= magic.count, !data.starts(with: magic) { throw St3Error.invalidHeader }
        }
        return try read(data, catalog: catalog)
    }

    public static func parse(data: Data, catalog: CatalogSnapshot) async throws -> St3Report {
        try read(data, catalog: catalog)
    }

    private static func read(_ data: Data, catalog: CatalogSnapshot) throws -> St3Report {
        guard data.count <= maximumBytes else { throw St3Error.tooLarge }
        guard data.starts(with: magic) else { throw St3Error.invalidHeader }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("database")
        try data.write(to: copy)
        return try readDatabase(at: copy, catalog: catalog)
    }

    private static func readDatabase(at url: URL, catalog: CatalogSnapshot) throws -> St3Report {
        let db = try SQLiteDatabase(path: url.path, readOnly: true)
        try db.execute("PRAGMA trusted_schema = OFF")
        let tables = try db.query("""
            SELECT lower(name) AS name FROM pragma_table_list WHERE schema = 'main' AND type = 'table'
            AND lower(name) IN ('scores', 'cleartypes')
            """) { $0.string("name") }
        guard !tables.isEmpty else { throw St3Error.missingTables }
        let index = try St3ChartIndex(catalog: catalog)
        var report = St3Report()
        let timestamp = Int64(Date().timeIntervalSince1970 * 1_000)
        for table in ["scores", "cleartypes"] where tables.contains(table) {
            let scoreTable = table == "scores"
            let fields = try projection(for: table, database: db)
            var count = 0
            _ = try db.query("SELECT \(fields) FROM \(table) LIMIT 50001") { row in
                count += 1
                guard count <= 50_000 else { throw St3Error.tooManyRows }
                if count % 256 == 0 { try Task.checkCancellation() }
                let label = "\(table) 第 \(count) 行"
                guard let songID = row.string("songId")?.trimmingCharacters(in: .whitespacesAndNewlines), !songID.isEmpty,
                      let difficulty = ratingClass(row) else {
                    report.invalidCount += 1
                    report.note("\(label) 缺少曲目标识或难度。")
                    return
                }
                guard let chart = index.chart(songID: songID, ratingClass: difficulty) else {
                    report.unmatchedCount += 1
                    report.note("\(label) 未匹配 \(songID.prefix(80))（难度 \(difficulty)）。")
                    return
                }
                if scoreTable {
                    if let play = scorePlay(row, chart: chart, timestamp: timestamp, label: label, report: &report) {
                        report.scores.append(St3ScoreRow(chart: chart, play: play))
                    } else {
                        report.invalidCount += 1
                        report.note("\(label) 的分数超出该谱面范围或格式无效。")
                    }
                } else if let value = integer(row, "clearType"), let clearType = historicalTypes[value] {
                    report.clears.append(St3ClearRow(chart: chart, clearType: clearType))
                } else {
                    report.invalidCount += 1
                    report.note("\(label) 的历史通关类型无效。")
                }
            }
            if scoreTable { report.scoreCount = count } else { report.clearCount = count }
        }
        guard report.scoreCount + report.clearCount > 0 else { throw St3Error.empty }
        return report
    }

    private static func projection(for table: String, database: SQLiteDatabase) throws -> String {
        let columns = Set(try database.query("SELECT lower(name) AS name FROM pragma_table_xinfo(?) WHERE hidden = 0",
                                             bindings: [.text(table)]) { $0.string("name") ?? "" })
        let keyFields = [["songId"], ["songDifficulty", "ratingClass", "difficulty"]]
        let required = keyFields + (table == "scores" ? [["score"]] : [["clearType"]])
        let optional = [["perfectCount", "pure"], ["shinyPerfectCount", "shinyPure"], ["nearCount", "far"],
                        ["missCount", "lost"], ["modifier"], ["health"]]
        return try (required + (table == "scores" ? optional : [])).map { aliases -> String in
            let present = aliases.filter { columns.contains($0.lowercased()) }
            if present.isEmpty && required.contains(aliases) { throw St3Error.invalidColumns(table) }
            let expression = present.count > 1 ? "COALESCE(\(present.joined(separator: ",")))" : (present.first ?? "NULL")
            return "\(expression) AS \(aliases[0])"
        }.joined(separator: ", ")
    }

    private static let historicalTypes: [Int: ClearType] = [0: .trackLost, 1: .clear, 2: .fullRecall,
                                                           3: .pureMemory, 4: .clear, 5: .clear]

    private static func integer(_ row: SQLiteRow, _ name: String) -> Int? {
        row.int(name) ?? row.double(name).flatMap { Int(exactly: $0) }
            ?? row.string(name).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private static func ratingClass(_ row: SQLiteRow) -> Int? {
        if let numeric = integer(row, "songDifficulty") { return numeric }
        switch row.string("songDifficulty")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "pst", "past": return 0
        case "prs", "present": return 1
        case "ftr", "future": return 2
        case "byd", "beyond": return 3
        case "etr", "eternal": return 4
        case "ins", "inscribed": return 5
        default: return nil
        }
    }

    private static func scorePlay(_ row: SQLiteRow, chart: Chart, timestamp: Int64,
                                  label: String, report: inout St3Report) -> ScorePlay? {
        let notes = chart.notes
        guard notes > 0, let score = integer(row, "score"), score >= 0, score - 10_000_000 <= notes else { return nil }
        var pure = integer(row, "perfectCount")
        var shiny = integer(row, "shinyPerfectCount")
        var far = integer(row, "nearCount")
        var lost = integer(row, "missCount")
        for name in ["perfectCount", "shinyPerfectCount", "nearCount", "missCount"]
        where integer(row, name) == nil && (row.string(name) != nil || row.double(name) != nil) {
            report.note("\(label) 的 \(name) 格式无效，已忽略该项判定。")
        }
        let values = [pure, shiny, far, lost].compactMap { $0 }
        let validRange = values.allSatisfy { (0...notes).contains($0) }
        let remaining = validRange ? notes - (far ?? 0) - (lost ?? 0) : -1
        let validCounts = remaining >= 0 && (pure ?? shiny ?? 0) <= remaining && (shiny ?? 0) <= (pure ?? notes)
            && (pure == nil || far == nil || lost == nil || pure == remaining)
        if !validRange || !validCounts {
            report.note("\(label) 的判定与曲库物量不符，已忽略判定。")
            pure = nil
            shiny = nil
            far = nil
            lost = nil
        }
        let type: ClearType
        let cleared: Bool?
        switch (integer(row, "modifier"), integer(row, "health")) {
        case (0?, let health?), (1?, let health?): cleared = health >= 70
        case (2?, let health?): cleared = health > 0
        default: cleared = nil
        }
        if cleared == true, pure != nil, let far, lost == 0, pure == notes - far {
            type = far == 0 ? .pureMemory : .fullRecall
        } else {
            type = ClearType(cleared: cleared)
        }
        return ScorePlay(score: score, updatedAt: timestamp, pure: pure, shinyPure: shiny, far: far, lost: lost, clearType: type)
    }
}
