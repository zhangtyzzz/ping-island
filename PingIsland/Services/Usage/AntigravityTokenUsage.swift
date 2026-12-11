import Foundation
import SQLite3

struct AntigravityTokenTotals: Equatable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var reasoning = 0

    nonisolated var processed: Int { input + output + cacheRead + reasoning }

    nonisolated mutating func add(_ totals: Self) {
        input += totals.input
        output += totals.output
        cacheRead += totals.cacheRead
        reasoning += totals.reasoning
    }
}

struct AntigravityTokenSummary: Equatable, Sendable {
    var today = AntigravityTokenTotals()
    var week = AntigravityTokenTotals()
    var month = AntigravityTokenTotals()
    var todayCost = AntigravityCostEstimate()
    var weekCost = AntigravityCostEstimate()
    var monthCost = AntigravityCostEstimate()
}

struct AntigravityCostEstimate: Equatable, Sendable {
    var usd = 0.0
    var pricedTokens = 0
    var unpricedTokens = 0

    nonisolated mutating func add(_ estimate: Self) {
        usd += estimate.usd
        pricedTokens += estimate.pricedTokens
        unpricedTokens += estimate.unpricedTokens
    }
}

/// Account quota arrives from agy. Token activity is read separately from the
/// local conversation databases so the two metrics never stand in for each other.
actor AntigravityTokenUsageLoader {
    static let shared = AntigravityTokenUsageLoader()

    private struct FileRevision: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        nonisolated init?(file: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value,
                  let modified = attrs[.modificationDate] as? Date else { return nil }
            self.inode = inode
            self.size = size
            self.modified = modified
        }
    }

    private struct CachedFile {
        let revision: FileRevision
        let wal: FileRevision?
        let session: SessionTokens
    }

    private struct SessionTokens {
        let id: String
        let latest: Date
        let days: [Date: DailyUsage]
    }

    private struct DailyUsage {
        var tokens = AntigravityTokenTotals()
        var cost = AntigravityCostEstimate()

        nonisolated mutating func record(_ tokens: AntigravityTokenTotals, model: String) {
            self.tokens.add(tokens)
            if let usd = AgentUsageCostEstimator.antigravityUSD(for: tokens, model: model) {
                cost.usd += usd
                cost.pricedTokens += tokens.processed
            } else {
                cost.unpricedTokens += tokens.processed
            }
        }
    }

    private var cache: [URL: CachedFile] = [:]
    private var timeZone: TimeZone?

    func summary(now: Date = .now, calendar: Calendar = .current) -> AntigravityTokenSummary? {
        if timeZone != calendar.timeZone {
            cache.removeAll()
            timeZone = calendar.timeZone
        }
        let files = Self.conversationDatabases()
        guard !Task.isCancelled else { return nil }
        cache = cache.filter { files.contains($0.key) }
        for file in files {
            guard !Task.isCancelled else { return nil }
            guard let revision = FileRevision(file: file) else { continue }
            let wal = FileRevision(file: URL(fileURLWithPath: file.path + "-wal"))
            if let previous = cache[file], previous.revision == revision, previous.wal == wal { continue }
            if let session = Self.readDatabase(file, calendar: calendar) {
                cache[file] = CachedFile(revision: revision, wal: wal, session: session)
            }
        }
        var sessions: [String: SessionTokens] = [:]
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard let tokens = cache[file]?.session else { continue }
            if let previous = sessions[tokens.id],
               previous.latest > tokens.latest || (previous.latest == tokens.latest && previous.days.count >= tokens.days.count) {
                continue
            }
            sessions[tokens.id] = tokens
        }
        guard !sessions.isEmpty else { return nil }
        let today = calendar.startOfDay(for: now)
        let daysSinceMonday = (calendar.component(.weekday, from: today) + 5) % 7
        let week = calendar.date(byAdding: .day, value: -daysSinceMonday, to: today) ?? today
        let month = calendar.dateInterval(of: .month, for: today)?.start ?? today
        var summary = AntigravityTokenSummary()
        for session in sessions.values {
            for (day, usage) in session.days where day <= today {
                if day == today {
                    summary.today.add(usage.tokens)
                    summary.todayCost.add(usage.cost)
                }
                if day >= week {
                    summary.week.add(usage.tokens)
                    summary.weekCost.add(usage.cost)
                }
                if day >= month {
                    summary.month.add(usage.tokens)
                    summary.monthCost.add(usage.cost)
                }
            }
        }
        return summary
    }

    private nonisolated static func conversationDatabases() -> Set<URL> {
        let gemini = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
        return Set(["antigravity-cli", "antigravity", "antigravity-ide"].flatMap { client -> [URL] in
            let root = gemini.appendingPathComponent(client).appendingPathComponent("conversations")
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
            return entries.compactMap { entry in
                guard let file = entry as? URL, file.pathExtension == "db",
                      file.lastPathComponent != "conversation_summaries.db",
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
                return file.resolvingSymlinksInPath()
            }
        })
    }

    private nonisolated static func readDatabase(_ url: URL, calendar: Calendar) -> SessionTokens? {
        var database: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard status == SQLITE_OK, let database else { return nil }
        sqlite3_busy_timeout(database, 300)
        guard sqlite3_exec(database, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
        var ids: [String] = []
        readRows(database, "SELECT DISTINCT cascade_id FROM trajectory_meta WHERE cascade_id IS NOT NULL LIMIT 2") { stmt in
            if let value = blob(stmt, at: 0), let id = String(data: value, encoding: .utf8), !id.isEmpty {
                ids.append(id)
            }
        }
        let sessionID = ids.count == 1 ? ids[0] : url.deletingPathExtension().lastPathComponent

        var stepDates: [UInt64: UInt64] = [:]
        readRows(database, "SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL") { row in
            if let metadata = blob(row, at: 1), let date = ProtoFields(metadata)?.message(1)?.number(1),
               let index = UInt64(exactly: sqlite3_column_int64(row, 0)) {
                stepDates[index] = date
            }
        }

        var latest = Date.distantPast
        var days: [Date: DailyUsage] = [:]
        let complete = readRows(database, "SELECT data FROM gen_metadata") { row in
            guard let data = blob(row, at: 0) else { return }
            for (date, totals, model) in decodeGenerations(data, stepDates: stepDates) {
                latest = max(latest, date)
                days[calendar.startOfDay(for: date), default: DailyUsage()].record(totals, model: model)
            }
        }
        guard complete else { return nil }
        return SessionTokens(id: sessionID, latest: latest, days: days)
    }

    @discardableResult
    private nonisolated static func readRows(_ db: OpaquePointer, _ query: String, row: (OpaquePointer) -> Void) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        while !Task.isCancelled {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return true
            default: return false
            }
        }
        return false
    }

    private nonisolated static func blob(_ statement: OpaquePointer, at column: Int32) -> Data? {
        let size = Int(sqlite3_column_bytes(statement, column))
        guard size > 0, size <= 16 * 1024 * 1024, let bytes = sqlite3_column_blob(statement, column) else {
            return nil
        }
        return Data(bytes: bytes, count: size)
    }

    /// The generation metadata stores replies and reasoning separately on newer
    /// clients. Older records contain a combined output count.
    nonisolated static func decodeGenerationRow(_ data: Data, stepDates: [UInt64: UInt64] = [:])
        -> [(Date, AntigravityTokenTotals)] {
        decodeGenerations(data, stepDates: stepDates).map { ($0.0, $0.1) }
    }

    private nonisolated static func decodeGenerations(_ data: Data, stepDates: [UInt64: UInt64])
        -> [(Date, AntigravityTokenTotals, String)] {
        guard let row = ProtoFields(data) else { return [] }
        let fallback = row.data(2).lazy.flatMap { packed in
            var cursor = ProtoCursor(bytes: packed)
            var values: [UInt64] = []
            while let value = cursor.varint() { values.append(value) }
            return values
        }.compactMap { stepDates[$0] }.first(where: isTimestamp)
        return row.data(1).compactMap { payload in
            guard let record = ProtoFields(payload), let tokens = record.message(4) else { return nil }
            let start = record.message(9)?.message(4)?.number(1)
            guard let seconds = [start, fallback].compactMap({ $0 }).first(where: isTimestamp) else { return nil }
            let input = tokens.number(2) ?? 0
            let output = tokens.number(3) ?? 0
            let cache = tokens.number(5) ?? 0
            let reasoning = tokens.number(9) ?? 0
            let reply = tokens.number(10) ?? (output > reasoning ? output - reasoning : 0)
            guard [input, output, cache, reasoning, reply].allSatisfy({ $0 <= 100_000_000 }) else { return nil }
            let model = record.data(19).last.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return (Date(timeIntervalSince1970: Double(seconds)), AntigravityTokenTotals(
                input: Int(input), output: Int(reply), cacheRead: Int(cache), reasoning: Int(reasoning)
            ), model)
        }
    }

    private nonisolated static func isTimestamp(_ seconds: UInt64) -> Bool {
        (1_577_836_800...(1 << 34)).contains(seconds)
    }
}

private struct ProtoCursor {
    let bytes: Data
    var offset: Int

    nonisolated init(bytes: Data) {
        self.bytes = bytes
        offset = bytes.startIndex
    }

    nonisolated mutating func varint() -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard offset < bytes.endIndex else { return nil }
            let byte = bytes[offset]
            offset += 1
            guard shift < 63 || byte <= 1 else { return nil }
            value |= UInt64(byte & 0x7f) << shift
            if byte < 0x80 { return value }
        }
        return nil
    }

    nonisolated mutating func take(_ length: UInt64) -> Data? {
        guard length <= UInt64(bytes.endIndex - offset) else { return nil }
        let start = offset
        offset += Int(length)
        return bytes[start..<offset]
    }
}

private struct ProtoFields {
    private var numbers: [UInt64: UInt64] = [:]
    private var payloads: [UInt64: [Data]] = [:]

    nonisolated init?(_ bytes: Data) {
        var cursor = ProtoCursor(bytes: bytes)
        while cursor.offset < bytes.endIndex {
            guard let key = cursor.varint(), key >> 3 > 0 else { return nil }
            switch key & 7 {
            case 0:
                guard let value = cursor.varint() else { return nil }
                numbers[key >> 3] = value
            case 1, 5:
                guard cursor.take(key & 7 == 1 ? 8 : 4) != nil else { return nil }
            case 2:
                guard let length = cursor.varint(), let data = cursor.take(length) else { return nil }
                payloads[key >> 3, default: []].append(data)
            default:
                return nil
            }
        }
    }

    nonisolated func number(_ field: UInt64) -> UInt64? { numbers[field] }
    nonisolated func data(_ field: UInt64) -> [Data] { payloads[field] ?? [] }
    nonisolated func message(_ field: UInt64) -> Self? { data(field).last.flatMap(Self.init) }
}
