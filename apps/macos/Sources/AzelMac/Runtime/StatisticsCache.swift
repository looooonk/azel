import Foundation

/// The helper indexes individual files. Keep only its small, display-ready aggregates here.
struct StatisticsCache: Codable, Equatable {
    struct Report: Codable, Equatable {
        let rows: [DailyTokens]
        let skipped: Int
    }

    private var timeZone = TimeZone.current.identifier
    private var roots = ProcessInfo.processInfo.environment.filter {
        ["HOME", "CODEX_HOME", "CLAUDE_CONFIG_DIR"].contains($0.key)
    }
    var reports: [Harness: Report] = [:]

    static func read(from file: URL) async -> Self? {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: file),
                  let cache = try? JSONDecoder().decode(Self.self, from: data),
                  cache.matchesEnvironment, !cache.reports.isEmpty else { return nil }
            for (harness, report) in cache.reports {
                // Bound the timeline before the chart starts enumerating its months.
                guard report.rows.allSatisfy({ row in
                    row.harness == harness && row.tokens >= 0 && row.day >= Date.distantPast && row.day <= Date.distantFuture
                }) else { return nil }
            }
            return cache
        }.value
    }

    var matchesEnvironment: Bool {
        let current = Self()
        return timeZone == current.timeZone && roots == current.roots
    }

    func save(to file: URL) async {
        await Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(self).write(to: file, options: .atomic)
            } catch {
                // The live report remains usable in a read-only workspace.
            }
        }.value
    }
}
