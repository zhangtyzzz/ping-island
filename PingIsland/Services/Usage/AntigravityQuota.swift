import Foundation
import CoreFoundation

struct AntigravityQuotaSnapshot: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let id: String
        let group: String
        let cadence: String
        let remaining: Double
        let resetsAt: Date?
    }

    let observedAt: Date
    let windows: [Window]

    nonisolated func currentWindows(at now: Date) -> [Window] {
        guard now.timeIntervalSince(observedAt) < 15 * 60 else { return [] }
        return windows.filter { $0.resetsAt.map { $0 > now } ?? true }
    }
}

actor AntigravityQuotaLoader {
    static let shared = AntigravityQuotaLoader()

    private var lastAttempt: ContinuousClock.Instant?
    private var latest: AntigravityQuotaSnapshot?

    func refresh() async -> AntigravityQuotaSnapshot? {
        let now = ContinuousClock.now
        if let lastAttempt, now - lastAttempt < .seconds(5 * 60) { return latest }
        lastAttempt = now

        guard let executable = Self.locateCLI() else { return latest }
        let version = await ProcessExecutor.shared.runWithResult(executable, arguments: ["--version"], timeout: 3)
        guard case .success(let result) = version,
              let arguments = Self.usageArguments(for: result.output) else { return latest }

        let reply = await ProcessExecutor.shared.runWithResult(executable, arguments: arguments, timeout: 22)
        if case .success(let result) = reply, let snapshot = Self.decode(result.output) {
            latest = snapshot
        }
        return latest
    }

    nonisolated static func usageArguments(for versionOutput: String) -> [String]? {
        let text = versionOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).last
        let numbers = text?.drop(while: { $0 == "v" }).split(separator: ".")
        guard let numbers, numbers.count >= 3,
              let major = Int(numbers[0]), let minor = Int(numbers[1]),
              let patch = Int(numbers[2].prefix(while: \.isNumber)) else { return nil }
        if (major, minor, patch) >= (1, 5, 22) {
            return ["--log-file", "/dev/null", "usage", "--json"]
        }
        guard (major, minor, patch) >= (1, 3, 3) else { return nil }
        return ["-p", "/usage", "--disable-slash-commands=false", "--print-timeout", "10s",
                "--output-format", "json", "--log-file", "/dev/null"]
    }

    nonisolated static func decode(_ output: String, now: Date = .now) -> AntigravityQuotaSnapshot? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
            return nil
        }
        let payload: [String: Any]
        if let command = object["command"] as? [String: Any] {
            guard object["status"] as? String == "SUCCESS", object["num_turns"] as? Int == 0,
                  command["name"] as? String == "usage", let data = command["data"] as? [String: Any] else {
                return nil
            }
            payload = data
        } else {
            payload = object
        }
        guard let groups = payload["groups"] as? [[String: Any]] else { return nil }
        let iso = ISO8601DateFormatter()
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var ids = Set<String>()
        var windows: [AntigravityQuotaSnapshot.Window] = []
        for group in groups {
            guard let name = (group["name"] ?? group["displayName"]) as? String,
                  !name.isEmpty, name.count <= 80, let buckets = group["buckets"] as? [[String: Any]] else {
                continue
            }
            for bucket in buckets {
                guard let id = (bucket["id"] ?? bucket["bucketId"]) as? String, !id.isEmpty,
                      id.count <= 80, let period = bucket["window"] as? String,
                      period == "weekly" || period == "5h",
                      let number = (bucket["remaining_fraction"] ?? bucket["remainingFraction"]) as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      case let fraction = number.doubleValue,
                      (0...1).contains(fraction), ids.insert(id).inserted else { continue }
                let reset = ((bucket["reset_time"] ?? bucket["resetTime"]) as? String).flatMap {
                    iso.date(from: $0) ?? fractionalISO.date(from: $0)
                }
                windows.append(.init(id: id, group: name, cadence: period == "weekly" ? "7d" : "5h",
                                     remaining: fraction * 100, resetsAt: reset))
            }
        }
        return windows.isEmpty ? nil : AntigravityQuotaSnapshot(observedAt: now, windows: windows)
    }

    private nonisolated static func locateCLI() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let usualLocations = [home.appendingPathComponent(".local/bin/agy").path,
                              "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        let environmentLocations = Foundation.ProcessInfo.processInfo.environment["PATH"]?
            .split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/agy" } ?? []
        return (usualLocations + environmentLocations).first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
