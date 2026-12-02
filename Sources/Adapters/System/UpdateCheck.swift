import Foundation

/// Asks GitHub for the latest published release of the app, to tell the user when a newer one is out.
enum UpdateCheck {
    struct Release { let version: String; let url: URL }

    static let releasesPage = URL(string: "https://github.com/fredericvilcot/my-claude-code/releases")!
    private static let latestAPI = URL(string: "https://api.github.com/repos/fredericvilcot/my-claude-code/releases/latest")!

    /// The running app's version (CFBundleShortVersionString), e.g. "1.0.1".
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// Calls back on the main queue with the latest release, or nil (offline, no release, rate limited…).
    static func latest(completion: @escaping (Release?) -> Void) {
        var request = URLRequest(url: latestAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MyClaudeCode", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            var release: Release?
            if (response as? HTTPURLResponse)?.statusCode == 200, let data,
               let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let tag = root["tag_name"] as? String, root["draft"] as? Bool != true, root["prerelease"] as? Bool != true {
                let url = (root["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage
                release = Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, url: url)
            }
            DispatchQueue.main.async { completion(release) }
        }.resume()
    }

    /// "1.0.10" > "1.0.9": numeric comparison, part by part.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }, pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
