import Foundation

/// Persists ScreeningReports as JSON files in the user's Application Support
/// directory. Each report is stored as `{UUID}.json` so files are independent
/// and can be deleted individually.
///
/// Thread-safety: all FileManager operations are safe to call from any thread.
/// The class itself is stateless after init (directory is immutable), so it
/// is marked Sendable.
public final class ReportStore: Sendable {
    public static let shared = ReportStore()

    private let directory: URL

    public init() {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        directory = base.appendingPathComponent("CrewUp/reports", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
    }

    public func save(_ report: ScreeningReport) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        let url = directory.appendingPathComponent("\(report.id.uuidString).json")
        try data.write(to: url, options: .atomic)
    }

    /// Returns all saved reports sorted newest-first. Never throws — returns []
    /// if the directory is unreadable or all files are corrupt.
    public func loadAll() -> [ScreeningReport] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(ScreeningReport.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func delete(_ report: ScreeningReport) throws {
        let url = directory.appendingPathComponent("\(report.id.uuidString).json")
        try FileManager.default.removeItem(at: url)
    }
}
