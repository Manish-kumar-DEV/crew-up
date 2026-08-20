import Foundation

/// Resolves config values (notably `ANTHROPIC_API_KEY`) for both `swift run` and
/// a bundled `.app`. Lookup order, first hit wins:
///   1. Process environment — `ANTHROPIC_API_KEY=… swift run`
///   2. `.env` in the current directory or any parent (dev via `swift run`)
///   3. `~/.crewup/.env` — works for the bundled app, whose cwd is `/` and
///      which can't see the launching shell's environment.
///
/// `.env` format is `KEY=VALUE` per line; `#` comments and surrounding quotes are
/// handled. Secrets must never be committed — `.env` is gitignored.
public enum DotEnv {
    public static func value(forKey key: String) -> String? {
        if let v = ProcessInfo.processInfo.environment[key], !v.isEmpty { return v }
        for url in candidateFiles() {
            if let v = parse(url)?[key], !v.isEmpty { return v }
        }
        return nil
    }

    private static func candidateFiles() -> [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        var dir = URL(fileURLWithPath: fm.currentDirectoryPath)
        for _ in 0..<6 {
            urls.append(dir.appendingPathComponent(".env"))
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        urls.append(fm.homeDirectoryForCurrentUser.appendingPathComponent(".crewup/.env"))
        return urls
    }

    private static func parse(_ url: URL) -> [String: String]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var dict: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if v.count >= 2,
               (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
                v = String(v.dropFirst().dropLast())
            }
            if !k.isEmpty { dict[k] = v }
        }
        return dict
    }
}
