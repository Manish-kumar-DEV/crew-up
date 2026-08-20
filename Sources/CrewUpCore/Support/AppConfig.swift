import Foundation

/// Resolves runtime configuration (the Anthropic API key) from, in order:
///   1. In-app setting (UserDefaults) — set via the Settings field
///   2. Process environment — `ANTHROPIC_API_KEY=… swift run`
///   3. `.env` files — project root or `~/.crewup/.env` (see `DotEnv`)
///
/// The in-app setting wins so the bundled `.app` (whose cwd is `/` and which
/// can't see your shell env or the project `.env`) has a reliable, GUI path.
///
/// > Security: UserDefaults stores the key in a local plist. Fine for dev; for a
/// > shipping product move this to the Keychain.
public enum AppConfig {
    static let apiKeyDefaultsKey = "ANTHROPIC_API_KEY"

    public static var apiKey: String? {
        get {
            if let v = UserDefaults.standard.string(forKey: apiKeyDefaultsKey),
               !v.trimmingCharacters(in: .whitespaces).isEmpty {
                return v
            }
            return DotEnv.value(forKey: "ANTHROPIC_API_KEY")
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespaces)
            if let trimmed, !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: apiKeyDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: apiKeyDefaultsKey)
            }
        }
    }

    public static var isCloudConfigured: Bool { apiKey?.isEmpty == false }

    /// Human-readable source of the active key, for the Settings UI.
    public static var keySource: String {
        if let v = UserDefaults.standard.string(forKey: apiKeyDefaultsKey), !v.isEmpty { return "in-app settings" }
        if ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] != nil { return "environment" }
        if DotEnv.value(forKey: "ANTHROPIC_API_KEY") != nil { return ".env file" }
        return "not set"
    }
}

/// Observable wrapper so SwiftUI views react when the key changes.
@MainActor
public final class SettingsStore: ObservableObject {
    @Published public var apiKey: String {
        didSet { AppConfig.apiKey = apiKey }
    }

    public init() {
        self.apiKey = AppConfig.apiKey ?? ""
    }

    public var isCloudConfigured: Bool {
        !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
