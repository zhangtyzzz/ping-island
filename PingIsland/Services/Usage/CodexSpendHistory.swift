import Foundation
import libzstd

struct CodexSpendDay: Sendable {
    var totals = AgentUsageTokenTotals()
    var estimatedUSD = 0.0
    var sessionTotals: [String: AgentUsageTokenTotals] = [:]
    var sessionSpend: [String: Double] = [:]

    nonisolated mutating func record(_ tokens: AgentUsageTokenTotals, usd: Double, sessionID: String) {
        totals.add(tokens)
        estimatedUSD += usd
        sessionTotals[sessionID, default: AgentUsageTokenTotals()].add(tokens)
        sessionSpend[sessionID, default: 0] += usd
    }
}

struct CodexSpendHistory: Sendable {
    var days: [String: CodexSpendDay] = [:]
    var sessionIDs: Set<String> = []
}

/// Reconstructs spend from timestamped requests. Quota snapshots are cumulative
/// and can span midnight, parent histories, and several models in one session.
actor CodexSpendHistoryLoader {
    static let shared = CodexSpendHistoryLoader()

    private struct Revision: Equatable, Sendable {
        let size: Int
        let modified: Date
    }

    private struct CachedFile: Sendable {
        let revision: Revision
        let rollout: Rollout
    }

    private var cache: [URL: CachedFile] = [:]
    private let home: URL

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")) {
        self.home = home
    }

    func load(now: Date = .now, calendar: Calendar = .current, dayCount: Int = 30) -> CodexSpendHistory? {
        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: 1 - max(1, dayCount), to: today) else { return nil }
        let files = recentRollouts(since: start)
        let paths = Set(files.map(\.0))
        cache = cache.filter { paths.contains($0.key) }
        for (file, revision) in files {
            if Task.isCancelled { return nil }
            if cache[file]?.revision != revision,
               let rollout = Self.readRollout(file) {
                cache[file] = CachedFile(revision: revision, rollout: rollout)
            }
        }

        // Archives and active logs can briefly contain the same session.
        var rollouts: [String: Rollout] = [:]
        for (file, _) in files.reversed() {
            guard let rollout = cache[file]?.rollout else { continue }
            if rollout.events.count >= (rollouts[rollout.id]?.events.count ?? 0) {
                rollouts[rollout.id] = rollout
            }
        }
        guard !rollouts.isEmpty else { return nil }

        var history = CodexSpendHistory()
        var countedResponses = Set<String>()
        var ancestorRecords: [String: Set<LegacyKey>] = [:]
        for id in Set(rollouts.values.compactMap(\.parentID)) {
            ancestorRecords[id] = Set(rollouts[id]?.events.map(\.legacyKey) ?? [])
        }
        // Mark ownership based on the parent history even if the parent itself
        // does not contribute to the selected dates.
        for rollout in rollouts.values.sorted(by: { $0.id < $1.id }) {
            history.sessionIDs.insert(rollout.id)
            let inherited = rollout.parentID.flatMap { ancestorRecords[$0] } ?? []
            for event in rollout.events where event.date >= start && event.date <= now {
                if inherited.contains(event.legacyKey) { continue }
                if let id = event.responseID, !countedResponses.insert(id).inserted { continue }
                let day = AgentUsageStore.dayKey(for: event.date, calendar: calendar)
                let totals = event.usage.totals
                let usd = AgentUsageCostEstimator.codexUSD(for: totals, model: event.model)
                history.days[day, default: CodexSpendDay()].record(totals, usd: usd, sessionID: rollout.id)
            }
        }
        return history
    }

    private func recentRollouts(since start: Date) -> [(URL, Revision)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let roots = ["sessions", "archived_sessions"].map { home.appendingPathComponent($0) }
        return roots.flatMap { root -> [(URL, Revision)] in
            guard let files = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            ) else { return [] }
            return files.compactMap { item in
                guard let file = item as? URL, file.lastPathComponent.hasPrefix("rollout-"),
                      file.lastPathComponent.hasSuffix(".jsonl") || file.lastPathComponent.hasSuffix(".jsonl.zst"),
                      let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                      let modified = values.contentModificationDate, modified >= start,
                      let size = values.fileSize, size > 0 else { return nil }
                return (file, Revision(size: size, modified: modified))
            }
        }.sorted { $0.1.modified > $1.1.modified }
    }

    private struct Rollout: Sendable {
        let id: String
        let parentID: String?
        let events: [Event]
    }

    private struct Event: Sendable {
        let date: Date
        let usage: CodexTokenUsage
        var model: String
        let responseID: String?
        let mirror: CounterPair?
        nonisolated var legacyKey: LegacyKey { LegacyKey(date: date, mirror: mirror) }
    }

    private struct LegacyKey: Hashable, Sendable {
        let date: Date
        let mirror: CounterPair?
    }

    private struct CounterPair: Hashable, Sendable {
        let total: CodexTokenUsage
        let last: CodexTokenUsage
    }

    private nonisolated static let trackedTypes = [
        "session_meta", "token_usage_record", "token_count", "turn_context", "task_started"
    ].map { Data($0.utf8) }

    private nonisolated static func isUsageLine(_ line: Data) -> Bool {
        let header = line.prefix(512)
        return trackedTypes.contains { header.range(of: $0) != nil }
    }

    private nonisolated static func readRollout(_ file: URL) -> Rollout? {
        let name = file.lastPathComponent
            .replacingOccurrences(of: ".jsonl.zst", with: "")
            .replacingOccurrences(of: ".jsonl", with: "")
        let idFromPath = String(name.suffix(36)).lowercased()
        var id = UUID(uuidString: idFromPath).map { $0.uuidString.lowercased() }
        var parent: String?
        var model = ""
        var responseRows: [Event] = []
        var legacyRows: [Event] = []
        var seenResponses = Set<String>()
        var allResponseMirrors = Set<CounterPair>()
        var pendingMirrors: [(usage: CodexTokenUsage, responseIndex: Int?)] = []
        var previousLegacyTotal: CodexTokenUsage?
        let dateParser = ISO8601DateFormatter()
        dateParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeSeconds = ISO8601DateFormatter()

        let complete = readLines(file) { line in
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { return }
            switch object["type"] as? String {
            case "session_meta":
                id = (payload["id"] as? String)?.lowercased() ?? id
                let source = payload["source"] as? [String: Any]
                let subagent = source?["subagent"] as? [String: Any]
                let spawn = subagent?["thread_spawn"] as? [String: Any]
                parent = (payload["forked_from_id"] as? String
                    ?? payload["parent_thread_id"] as? String
                    ?? spawn?["parent_thread_id"] as? String)?.lowercased()
                model = (payload["model"] as? String) ?? model
            case "turn_context":
                model = (payload["model"] as? String) ?? model
            case "token_usage_record", "event_msg":
                let modern = object["type"] as? String == "token_usage_record"
                if !modern, payload["type"] as? String == "task_started" {
                    pendingMirrors.removeAll(keepingCapacity: true)
                    return
                }
                if !modern, payload["type"] as? String != "token_count" { return }
                guard let stamp = object["timestamp"] as? String,
                      let date = dateParser.date(from: stamp) ?? wholeSeconds.date(from: stamp) else { return }
                let legacy = payload["info"] as? [String: Any]
                guard let usage = Self.usage(modern ? payload["usage"] : legacy?["last_token_usage"]),
                      usage.inputTokens <= 100_000_000,
                      usage.outputTokens <= 100_000_000 else { return }
                let total = Self.usage(modern ? payload["thread_token_usage"] : legacy?["total_token_usage"])
                let mirror = total.map { CounterPair(total: $0, last: usage) }
                let responseID = modern ? (payload["response_id"] as? String) : nil
                let limits = payload["rate_limits"] as? [String: Any]
                let reserve = [limits?["limit_name"], limits?["limit_id"]].contains {
                    ["gpt-reserve", "codex_reserve"].contains(($0 as? String ?? "").lowercased())
                }
                let event = Event(date: date, usage: usage,
                    model: reserve ? "gpt-reserve" : (payload["model"] as? String) ?? model,
                    responseID: responseID, mirror: mirror)
                if modern {
                    if let responseID, !seenResponses.insert(responseID).inserted { return }
                    if let mirror { allResponseMirrors.insert(mirror) }
                    let owner = (payload["thread_id"] as? String)?.lowercased()
                    let belongsToRollout = owner == nil || id == nil || owner == id
                    pendingMirrors.append((usage, belongsToRollout ? responseRows.count : nil))
                    if belongsToRollout { responseRows.append(event) }
                } else {
                    let repeated = total != nil && total == previousLegacyTotal
                    previousLegacyTotal = total
                    // The same request can have different cumulative counters in the
                    // two schemas, especially after a fork. Match its request counters
                    // within the current task before consulting the full snapshot key.
                    if let index = pendingMirrors.firstIndex(where: { $0.usage == usage }) {
                        let responseIndex = pendingMirrors.remove(at: index).responseIndex
                        if reserve, let responseIndex { responseRows[responseIndex].model = "gpt-reserve" }
                    } else if !repeated {
                        legacyRows.append(event)
                    }
                }
            default: break
            }
        }
        guard complete, let id else { return nil }
        return Rollout(id: id, parentID: parent, events: responseRows + legacyRows.filter { row in
            row.mirror.map { !allResponseMirrors.contains($0) } ?? true
        })
    }

    private nonisolated static func usage(_ value: Any?) -> CodexTokenUsage? {
        guard let tokens = value as? [String: Any],
              let input = tokens["input_tokens"] as? Int, (0...Int.max / 2).contains(input),
              let output = tokens["output_tokens"] as? Int, (0...Int.max / 2).contains(output),
              input > 0 || output > 0 else { return nil }
        return CodexTokenUsage(inputTokens: input, outputTokens: output,
            totalTokens: input + output, cachedInputTokens: tokens["cached_input_tokens"] as? Int ?? 0)
    }

    /// Do not decode chat content, and hold at most one modest rollout line.
    private nonisolated static func readLines(_ file: URL, onLine: (Data) -> Void) -> Bool {
        func consume(_ read: () throws -> Data) rethrows -> Bool {
            var partial = Data()
            var oversized = false
            let newline = Data([10])
            while !Task.isCancelled {
                let chunk = try read()
                if chunk.isEmpty { return true }
                var start = chunk.startIndex
                while start < chunk.endIndex {
                    let end = chunk.range(of: newline, in: start..<chunk.endIndex)?.lowerBound ?? chunk.endIndex
                    let bytes = chunk[start..<end]
                    if partial.count + bytes.count > 1_048_576 {
                        partial.removeAll(keepingCapacity: true)
                        oversized = true
                    } else if !oversized {
                        if start == chunk.startIndex, !partial.isEmpty {
                            partial.append(bytes)
                        } else if end == chunk.endIndex {
                            partial = bytes
                        } else if isUsageLine(bytes) {
                            autoreleasepool { onLine(bytes) }
                        }
                    }
                    if end == chunk.endIndex { break }
                    if !oversized, !partial.isEmpty, isUsageLine(partial) {
                        autoreleasepool { onLine(partial) }
                    }
                    oversized = false
                    partial.removeAll(keepingCapacity: true)
                    start = end + 1
                }
            }
            return false
        }

        if file.pathExtension == "zst" {
            guard var archive = CodexCompressedRollout(file) else { return false }
            defer { archive.close() }
            return (try? consume { try archive.read() }) ?? false
        }
        guard let fileHandle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? fileHandle.close() }
        return (try? consume { try fileHandle.read(upToCount: 256 * 1024) ?? Data() }) ?? false
    }
}

private struct CodexCompressedRollout {
    private let file: FileHandle
    private let decoder: OpaquePointer
    private var input = Data()
    private var offset = 0
    private var frameRemaining = 0
    private let chunkSize = 256 * 1024

    nonisolated init?(_ url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        guard let decoder = ZSTD_createDStream() else {
            try? file.close()
            return nil
        }
        guard ZSTD_isError(ZSTD_initDStream(decoder)) == 0,
              ZSTD_isError(ZSTD_DCtx_setParameter(decoder, ZSTD_d_windowLogMax, 27)) == 0 else {
            ZSTD_freeDStream(decoder)
            try? file.close()
            return nil
        }
        self.file = file
        self.decoder = decoder
    }

    nonisolated mutating func read() throws -> Data {
        var data = Data(count: chunkSize)
        var written = 0
        while written == 0 {
            if offset == input.count {
                input = try file.read(upToCount: chunkSize) ?? Data()
                offset = 0
                if input.isEmpty, frameRemaining == 0 { return Data() }
            }
            let available = input.count
            let position = offset
            let result = input.withUnsafeBytes { source in
                data.withUnsafeMutableBytes { output in
                    var inputBuffer = ZSTD_inBuffer(src: source.baseAddress, size: available, pos: position)
                    var outputBuffer = ZSTD_outBuffer(dst: output.baseAddress, size: output.count, pos: 0)
                    let status = ZSTD_decompressStream(decoder, &outputBuffer, &inputBuffer)
                    return (status, inputBuffer.pos, outputBuffer.pos)
                }
            }
            guard ZSTD_isError(result.0) == 0 else { throw CocoaError(.fileReadCorruptFile) }
            (frameRemaining, offset, written) = result
            if input.isEmpty, written == 0 {
                guard frameRemaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
                return Data()
            }
        }
        data.count = written
        return data
    }

    nonisolated func close() {
        ZSTD_freeDStream(decoder)
        try? file.close()
    }
}
