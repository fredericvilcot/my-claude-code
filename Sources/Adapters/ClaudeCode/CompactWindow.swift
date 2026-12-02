import Foundation

/// The point at which Claude Code auto-compacts a session, read from its configuration instead of assumed.
/// Mirrors Claude Code's resolution of the auto-compact window, highest priority first:
///   1. CLAUDE_CODE_AUTO_COMPACT_WINDOW (process environment, then the `env` block of the settings files);
///   2. settings files (managed, project local, project, user): `modelSettings.<model>.autoCompactWindow`,
///      then the top-level `autoCompactWindow`; "auto" falls through;
///   3. "auto": the window Anthropic tunes per model (feature `tengu_glimmering_blanket`, cached in ~/.claude.json);
///   4. the model's whole context window.
/// Claude Code compacts a fixed reserve before that window (about 367K on a 400K window, 967K on 1M), and reads
/// `modelSettings` only when a session starts: a session keeps the window it started with until it is relaunched.
/// Loaded once per scan: every lookup after that is in memory.
struct CompactWindows {
    private static let minimum = 100_000
    /// Tokens Claude Code keeps free below the window: compaction runs at window − reserve.
    static let reserve = 33_000
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let envValue: Int?
    private let managedURL = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")
    private let userURL: URL
    private let managed: [String: Any]?
    private let user: [String: Any]?
    private let autoWindows: [String: Int]
    /// Start of the running Claude Code process of each live session (ms since 1970), from ~/.claude/sessions.
    private let starts: [String: Double]
    /// Windows already resolved for a session's process, kept while that process runs (survives app restarts).
    private var frozen: [String: Frozen]
    private var frozenChanged = false
    private var projectSources: [String: (settings: [[String: Any]], changed: Date)] = [:]

    private struct Frozen: Codable { let startedAt: Double; let window: Int; var seen: Double }
    private static var frozenURL: URL { PlanUsage.directory.appendingPathComponent("compact-windows.json") }

    init() {
        userURL = home.appendingPathComponent(".claude/settings.json")
        managed = Self.json(managedURL)
        user = Self.json(userURL)
        envValue = ProcessInfo.processInfo.environment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"].flatMap(Self.tokens)
        let config = Self.json(home.appendingPathComponent(".claude.json")) ?? [:]
        var auto: [String: Int] = [:]
        for key in ["cachedFeatureFlags", "cachedGrowthBookFeatures"] {   // GrowthBook last: it wins
            let windows = ((config[key] as? [String: Any])?["tengu_glimmering_blanket"] as? [String: Any])?["windows"] as? [String: Any]
            for (model, value) in windows ?? [:] { if let n = Self.tokens(value) { auto[Self.canonical(model)] = n } }
        }
        autoWindows = auto
        var starts: [String: Double] = [:]
        let dir = home.appendingPathComponent(".claude/sessions")
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            guard let s = Self.json(url), let sid = s["sessionId"] as? String,
                  let pid = (s["pid"] as? NSNumber)?.int32Value, let ms = (s["startedAt"] as? NSNumber)?.doubleValue,
                  LiveSessions.isSameProcess(pid, startedAt: ms) else { continue }
            starts[sid] = max(starts[sid] ?? 0, ms)
        }
        self.starts = starts
        frozen = (try? Data(contentsOf: Self.frozenURL)).flatMap { try? JSONDecoder().decode([String: Frozen].self, from: $0) } ?? [:]
    }

    /// Tokens at which Claude Code compacts `model` in session `session` of `project` (never above `modelWindow`).
    mutating func threshold(session: String, model: String, project: String, modelWindow: Int) -> Int {
        max(Self.minimum - Self.reserve, window(session: session, model: model, project: project, modelWindow: modelWindow) - Self.reserve)
    }

    /// The auto-compact window of `model` in a session: the one its running process read when it started.
    private mutating func window(session: String, model: String, project: String, modelWindow: Int) -> Int {
        let key = session + "|" + Self.canonical(model)
        let current = resolve(model: model, project: project, modelWindow: modelWindow)
        guard let started = starts[session] else { return frozen[key]?.window ?? current }   // no process: last known
        if var f = frozen[key], f.startedAt == started {
            if Date().timeIntervalSince1970 - f.seen > 3600 { f.seen = Date().timeIntervalSince1970; frozen[key] = f; frozenChanged = true }
            return f.window
        }
        // Settings untouched since the process started: what we read now is what it read.
        // Changed since and never seen before: unknown, the current value is the best guess (not frozen).
        if sources(for: project).changed.timeIntervalSince1970 * 1000 <= started {
            frozen[key] = Frozen(startedAt: started, window: current, seen: Date().timeIntervalSince1970)
            frozenChanged = true
        }
        return current
    }

    /// Keeps the frozen windows for the next scans; forgets sessions unseen for a week.
    mutating func save() {
        let now = Date().timeIntervalSince1970
        let before = frozen.count
        frozen = frozen.filter { now - $0.value.seen < 7 * 86400 }
        guard frozenChanged || frozen.count != before, let data = try? JSONEncoder().encode(frozen) else { return }
        try? data.write(to: Self.frozenURL, options: .atomic)
        frozenChanged = false
    }

    private mutating func resolve(model: String, project: String, modelWindow: Int) -> Int {
        let key = Self.canonical(model)
        let sources = sources(for: project).settings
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

    /// Settings files by precedence (managed, project local, project, user), and when the latest of them changed.
    private mutating func sources(for project: String) -> (settings: [[String: Any]], changed: Date) {
        if let cached = projectSources[project] { return cached }
        var urls = [managedURL]
        if !project.isEmpty {
            let dir = URL(fileURLWithPath: project).appendingPathComponent(".claude")
            urls += [dir.appendingPathComponent("settings.local.json"), dir.appendingPathComponent("settings.json")]
        }
        urls.append(userURL)
        let settings = urls.compactMap { url -> [String: Any]? in
            url == managedURL ? managed : url == userURL ? user : Self.json(url)
        }
        let changed = urls.compactMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
            .max() ?? .distantPast
        projectSources[project] = (settings, changed)
        return (settings, changed)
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

    /// A window in tokens: 400000, "400000", "400k", "1m". A bare number is tokens, as Claude Code reads it, and a
    /// window under 100K is raised to 100K. "auto" or invalid → nil.
    static func tokens(_ value: Any) -> Int? {
        var n: Double?
        if let v = value as? NSNumber { n = v.doubleValue }
        else if let s = (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "_", with: "") {
            if s.hasSuffix("k"), let v = Double(s.dropLast()) { n = v * 1_000 }
            else if s.hasSuffix("m"), let v = Double(s.dropLast()) { n = v * 1_000_000 }
            else { n = Double(s) }
        }
        guard let n, n.isFinite, n > 0 else { return nil }
        return max(minimum, Int(n))
    }

    private static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
