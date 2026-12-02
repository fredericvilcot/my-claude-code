import Foundation

/// The auto-compact window Claude Code applies to a model, read from its configuration instead of assumed.
/// Mirrors Claude Code's resolution, highest priority first:
///   1. CLAUDE_CODE_AUTO_COMPACT_WINDOW (process environment, then the `env` block of the settings files);
///   2. settings files (managed, project local, project, user): `modelSettings.<model>.autoCompactWindow`,
///      then the top-level `autoCompactWindow`; "auto" falls through;
///   3. "auto": the window Anthropic tunes per model (feature `tengu_glimmering_blanket`, cached in ~/.claude.json);
///   4. the model's whole context window.
/// Loaded once per scan: every lookup after that is in memory.
struct CompactWindows {
    private static let minimum = 100_000
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let envValue: Int?
    private let managed: [String: Any]?
    private let user: [String: Any]?
    private let autoWindows: [String: Int]
    private var projectSources: [String: [[String: Any]]] = [:]

    init() {
        managed = Self.json(URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json"))
        user = Self.json(home.appendingPathComponent(".claude/settings.json"))
        envValue = ProcessInfo.processInfo.environment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"].flatMap(Self.tokens)
        let config = Self.json(home.appendingPathComponent(".claude.json")) ?? [:]
        var auto: [String: Int] = [:]
        for key in ["cachedFeatureFlags", "cachedGrowthBookFeatures"] {   // GrowthBook last: it wins
            let windows = ((config[key] as? [String: Any])?["tengu_glimmering_blanket"] as? [String: Any])?["windows"] as? [String: Any]
            for (model, value) in windows ?? [:] { if let n = Self.tokens(value) { auto[Self.canonical(model)] = n } }
        }
        autoWindows = auto
    }

    /// Tokens at which Claude Code compacts `model` in `project`, never above `modelWindow`.
    mutating func window(model: String, project: String, modelWindow: Int) -> Int {
        let key = Self.canonical(model)
        let sources = sources(for: project)
        if let n = envValue ?? sources.lazy.compactMap({ ($0["env"] as? [String: Any])?["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] }).first.flatMap(Self.tokens) {
            return min(modelWindow, n)
        }
        for s in sources {
            if let perModel = s["modelSettings"] as? [String: Any],
               let entry = perModel.first(where: { Self.canonical($0.key) == key })?.value as? [String: Any],
               let value = entry["autoCompactWindow"] {
                if let n = Self.tokens(value) { return min(modelWindow, n) }
                break   // "auto" for this model
            }
            if let value = s["autoCompactWindow"] {
                if let n = Self.tokens(value) { return min(modelWindow, n) }
                break
            }
        }
        if let n = autoWindows[key] { return min(modelWindow, n) }
        return modelWindow
    }

    /// Settings files by precedence: managed, project local, project, user.
    private mutating func sources(for project: String) -> [[String: Any]] {
        if let cached = projectSources[project] { return cached }
        var files: [[String: Any]?] = [managed]
        if !project.isEmpty {
            let dir = URL(fileURLWithPath: project).appendingPathComponent(".claude")
            files += [Self.json(dir.appendingPathComponent("settings.local.json")), Self.json(dir.appendingPathComponent("settings.json"))]
        }
        let all = (files + [user]).compactMap { $0 }
        projectSources[project] = all
        return all
    }

    /// "claude-opus-5-5[1m]", "claude-haiku-4-5-20251001", "us.anthropic.claude-…-v1:0" → their canonical name.
    static func canonical(_ model: String) -> String {
        var m = model.lowercased()
        if let r = m.range(of: "[1m]") { m.removeSubrange(r) }
        if let dot = m.range(of: "anthropic.") { m = String(m[dot.upperBound...]) }
        if let r = m.range(of: #"(-v\d+(:\d+)?)$"#, options: .regularExpression) { m.removeSubrange(r) }
        if let r = m.range(of: #"[-@]\d{8}$"#, options: .regularExpression) { m.removeSubrange(r) }
        return m
    }

    /// A window in tokens: 400000, "400000", "400k", "1m", "400" (thousands shorthand). "auto" or invalid → nil.
    static func tokens(_ value: Any) -> Int? {
        var n: Double?
        if let v = value as? NSNumber { n = v.doubleValue }
        else if let s = (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "_", with: "") {
            if s.hasSuffix("k"), let v = Double(s.dropLast()) { n = v * 1_000 }
            else if s.hasSuffix("m"), let v = Double(s.dropLast()) { n = v * 1_000_000 }
            else if let v = Double(s) { n = v < 1_000 ? v * 1_000 : v }
        }
        guard let n, n.isFinite, Int(n) >= minimum else { return nil }
        return Int(n)
    }

    private static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
