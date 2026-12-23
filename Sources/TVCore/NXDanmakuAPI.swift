import Foundation

/// A danmaku match returned by the Android-style search (`NXDanmakuAPI`), carrying the direct XML/JSON URL.
public struct NXDanmakuSearchResult: Sendable, Hashable {
    public let name: String
    public let url: String
    public let source: String
    public init(name: String, url: String, source: String) {
        self.name = name; self.url = url; self.source = source
    }
}

/// Port of the Android build's `DanmakuApi` (`shared/source/.../player/danmu/DanmakuApi.kt`).
///
/// The bundled danmaku nodes speak three protocols that the Dandanplay-v2-only `CatalogDanmakuClient` never
/// understood, which is why automatic matching and manual search came back empty:
///   1. Direct search: `POST {api}` with form `name` + `episode`, returning `[{"name","url"}]` (e.g. /dm, /wenjian).
///   2. LogVar search: `GET {base}/api/v2/search/episodes?anime=…&episode=…`, returning `animes[].episodes[]`.
///   3. Search endpoints with `{name}` / `{episode}` placeholders or ending in `/danmaku`.
/// Search gathers candidates from every enabled server concurrently, then probes them in order and returns the
/// first one that actually carries comments, so an empty first catalog no longer kills the match.
public enum NXDanmakuAPI {
    private static let maxCandidates = 3
    private static let sourceTimeout: TimeInterval = 8
    private static let probeTimeout: TimeInterval = 20
    private static let builtinTimeout: TimeInterval = 20
    private static let userAgent = "NXJiexi (danmaku; https://www.getmegaportal.com)"

    // MARK: - Public

    /// Automatic matching: concurrent candidate discovery across servers, then probe in order until comments are found.
    /// Returns the raw XML text (or JSON that `NXDanmakuAPI.xml(from:)` can convert) ready for `CatalogDanmakuParser`.
    public static func search(name: String?, episode: String?, servers: [String]) async -> String? {
        let apis = enabledApis(servers)
        guard !apis.isEmpty else { return nil }
        let queryName = normalizeTitle(name)
        let queryEpisode = normalizeEpisode(episode)
        let candidateLists = await withTaskGroup(of: [String].self) { group in
            for (_, api) in apis {
                group.addTask { await candidateURLs(api, name: queryName, episode: queryEpisode) }
            }
            var merged: [String] = []
            for list in group {
                for url in list where !url.isEmpty && !merged.contains(url) {
                    merged.append(url)
                    if merged.count >= maxCandidates { break }
                }
                if merged.count >= maxCandidates { break }
            }
            return merged
        }
        for url in candidateLists {
            guard let text = try? await fetchText(url, timeout: probeTimeout), countComments(text) > 0 else { continue }
            return xml(from: text)
        }
        return nil
    }

    /// Manual search: results from all servers, merged by URL and ranked by episode number.
    public static func searchList(name: String?, episode: String?, servers: [String]) async -> [NXDanmakuSearchResult] {
        let apis = enabledApis(servers)
        guard !apis.isEmpty else { return [] }
        let queryName = normalizeTitle(name)
        let queryEpisode = normalizeEpisode(episode)
        let lists = await withTaskGroup(of: [(String, [NXDanmakuSearchResult])].self) { group in
            for (label, api) in apis {
                group.addTask {
                    let results = await searchResults(api, name: queryName, episode: queryEpisode, label: label)
                    return (label, results)
                }
            }
            var all: [(String, [NXDanmakuSearchResult])] = []
            for entry in group { all.append(entry) }
            return all
        }
        var merged: [NXDanmakuSearchResult] = []
        var seen = Set<String>()
        for (label, list) in lists {
            for item in list where !item.url.isEmpty && seen.insert(item.url).inserted {
                merged.append(NXDanmakuSearchResult(name: item.name, url: item.url, source: item.source.isEmpty ? label : item.source))
            }
        }
        return rankByEpisode(merged, episode: queryEpisode)
    }

    /// Loads a result URL. Returns XML for the parser, converting the JSON comment format when needed.
    public static func load(_ url: String) async throws -> String {
        guard let text = try? await fetchText(url, timeout: builtinTimeout) else {
            throw TVError.unsupported(L10n.text("The danmaku service could not complete this request. Try another server."))
        }
        let xmlText = xml(from: text)
        guard countComments(xmlText) > 0 else {
            throw TVError.unsupported(L10n.text("No danmaku found. Try another title or server."))
        }
        return xmlText
    }

    /// Parses XML or Dandanplay-compatible JSON comment text into `CatalogDanmakuComment`.
    public static func parse(_ text: String) throws -> [CatalogDanmakuComment] {
        try CatalogDanmakuParser.parse(Data(xml(from: text).utf8))
    }

    // MARK: - Candidate discovery

    private static func enabledApis(_ servers: [String]) -> [(String, String)] {
        // The official Dandanplay endpoint is handled by the signed Dandanplay-v2 resolvers; it has no
        // direct-search or /87654321 LogVar endpoint, so skip it here to avoid wasted requests.
        servers.map { ($0, $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.1.isEmpty && $0.1 != CatalogDanmakuClient.defaultServer }
    }

    private static func candidateURLs(_ api: String, name: String, episode: String) async -> [String] {
        if hasPlaceholder(api) || isDanmakuSearchAPI(api) {
            return await searchRemote(api, name: name, episode: episode).map { [$0] } ?? []
        }
        if prefersDirectSearch(api) {
            let direct = await searchResults(api, name: name, episode: episode, label: "").map(\.url)
            if !direct.isEmpty { return Array(direct.prefix(maxCandidates)) }
        }
        return await builtinCandidates(api, name: name, episode: episode)
    }

    private static func builtinCandidates(_ api: String, name: String, episode: String) async -> [String] {
        let base = normalizeBase(api)
        let episodeQuery = episodeQueryNumber(episode)
        var query = [URLQueryItem(name: "anime", value: name)]
        if !episodeQuery.isEmpty { query.append(URLQueryItem(name: "episode", value: episodeQuery)) }
        guard let body = try? await fetchJSON(base + "/api/v2/search/episodes", query: query, timeout: builtinTimeout) else {
            return await searchBuiltinAnime(base, name: name, episode: episode).map { [$0] } ?? []
        }
        let results = parseBuiltinSearchList(body, base: base, episode: episode).map(\.url)
        if !results.isEmpty { return Array(results.prefix(maxCandidates)) }
        return await searchBuiltinAnime(base, name: name, episode: episode).map { [$0] } ?? []
    }

    private static func searchBuiltinAnime(_ base: String, name: String, episode: String) async -> String? {
        guard let body = try? await fetchJSON(base + "/api/v2/search/anime", query: [URLQueryItem(name: "keyword", value: name)], timeout: builtinTimeout),
              let animeID = findAnimeID(body) else { return nil }
        guard let bangumi = try? await fetchJSON(base + "/api/v2/bangumi/" + animeID, timeout: builtinTimeout),
              let match = findEpisode(bangumi, episode: episode) else { return nil }
        return base + "/api/v2/comment/" + match.id + "?format=xml"
    }

    private static func searchRemote(_ api: String, name: String, episode: String) async -> String? {
        let url: String
        if hasPlaceholder(api) {
            url = api.replacingOccurrences(of: "{name}", with: formEncode(name))
                .replacingOccurrences(of: "{episode}", with: formEncode(episode))
        } else {
            url = api
        }
        guard let body = url == api ? try? await postForm(api, name: name, episode: episode) : try? await fetchText(url, timeout: builtinTimeout) else { return nil }
        return parseURL(body)
    }

    private static func searchResults(_ api: String, name: String, episode: String, label: String) async -> [NXDanmakuSearchResult] {
        guard let body = try? await postForm(api, name: name, episode: episode) else { return [] }
        return parseSearchList(body, source: label)
    }

    // MARK: - HTTP

    private static func makeRequest(_ url: String, timeout: TimeInterval) throws -> URLRequest {
        guard let resolved = WebAddress.resolve(url) else { throw TVError.invalidURL }
        var request = URLRequest(url: resolved, timeoutInterval: timeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func fetchText(_ url: String, timeout: TimeInterval) async throws -> String {
        guard let data = try? await fetchData(url, timeout: timeout) else { throw TVError.invalidURL }
        return String(decoding: data, as: UTF8.self)
    }

    private static func fetchJSON(_ url: String, query: [URLQueryItem] = [], timeout: TimeInterval) async throws -> [String: Any] {
        var final = url
        if !query.isEmpty, var parts = URLComponents(string: url) {
            parts.queryItems = (parts.queryItems ?? []) + query
            if let composed = parts.url { final = composed.absoluteString }
        }
        let data = try await fetchData(final, timeout: timeout)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TVError.invalidConfiguration }
        return root
    }

    private static func fetchData(_ url: String, timeout: TimeInterval) async throws -> Data {
        let request = try makeRequest(url, timeout: timeout)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= CatalogDanmakuParser.maximumBytes else { throw TVError.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        return data
    }

    private static func postForm(_ url: String, name: String, episode: String) async throws -> String {
        let request = try makeRequest(url, timeout: sourceTimeout)
        var post = request
        post.httpMethod = "POST"
        post.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        post.httpBody = Data(("name=" + formEncode(name) + "&episode=" + formEncode(episode)).utf8)
        let (data, response) = try await URLSession.shared.data(for: post)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= CatalogDanmakuParser.maximumBytes else { throw TVError.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Parsing

    private static func parseSearchList(_ body: String, source: String) -> [NXDanmakuSearchResult] {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [[String: Any]] = []
        if text.hasPrefix("["), let array = jsonArray(text) {
            rows = array.compactMap { $0 as? [String: Any] }
        } else if text.hasPrefix("{"), let obj = jsonObject(text) {
            if let items = obj["data"] as? [[String: Any]] ?? obj["list"] as? [[String: Any]] ?? obj["results"] as? [[String: Any]] {
                rows = items
            } else if let url = (obj["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                return [NXDanmakuSearchResult(name: firstString(obj, "name", "title"), url: url, source: source)]
            }
        }
        return rows.compactMap { row in
            guard let url = (row["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else { return nil }
            return NXDanmakuSearchResult(name: firstString(row, "name", "title", "episode", "vod_name"), url: url, source: source)
        }
    }

    private static func parseBuiltinSearchList(_ root: [String: Any], base: String, episode: String) -> [NXDanmakuSearchResult] {
        var results: [NXDanmakuSearchResult] = []
        if let rows = root["episodes"] as? [[String: Any]] {
            appendBuiltin(&results, base: base, rows: rows, animeName: "", episode: episode)
        }
        if let bangumi = root["bangumi"] as? [String: Any], let rows = bangumi["episodes"] as? [[String: Any]] {
            appendBuiltin(&results, base: base, rows: rows, animeName: firstString(bangumi, "animeTitle", "title", "name"), episode: episode)
        }
        let animes = root["animes"] as? [[String: Any]] ?? root["anime"] as? [[String: Any]] ?? root["data"] as? [[String: Any]] ?? []
        for anime in animes {
            let title = firstString(anime, "animeTitle", "title", "name")
            if let rows = anime["episodes"] as? [[String: Any]] { appendBuiltin(&results, base: base, rows: rows, animeName: title, episode: episode) }
            if let bangumi = anime["bangumi"] as? [String: Any], let rows = bangumi["episodes"] as? [[String: Any]] {
                appendBuiltin(&results, base: base, rows: rows, animeName: title, episode: episode)
            }
        }
        return results
    }

    private static func appendBuiltin(_ results: inout [NXDanmakuSearchResult], base: String, rows: [[String: Any]], animeName: String, episode: String) {
        let target = extractNumber(episode)
        for row in rows {
            guard let id = firstString(row, "episodeId", "id") else { continue }
            let epName = firstString(row, "episodeTitle", "title", "name")
            let name = animeName.isEmpty ? epName : animeName + " " + epName
            let display = name.isEmpty ? id : name
            if target > 0, let number = episodeNumberOf(display), number != target { continue }
            results.append(NXDanmakuSearchResult(name: display, url: base + "/api/v2/comment/" + id + "?format=xml", source: ""))
        }
    }

    private static func findAnimeID(_ root: [String: Any]) -> String? {
        let array = root["animes"] as? [[String: Any]] ?? root["anime"] as? [[String: Any]] ?? root["data"] as? [[String: Any]]
        guard let first = array?.first else { return nil }
        return firstString(first, "animeId", "id")
    }

    private struct EpisodeMatch {
        let id: String
        let title: String
        let number: Int
    }

    private static func findEpisode(_ root: [String: Any], episode: String) -> EpisodeMatch? {
        let rows: [[String: Any]]
        if let direct = root["episodes"] as? [[String: Any]] { rows = direct }
        else if let bangumi = root["bangumi"] as? [String: Any], let direct = bangumi["episodes"] as? [[String: Any]] { rows = direct }
        else {
            let animes = root["animes"] as? [[String: Any]] ?? root["anime"] as? [[String: Any]] ?? root["data"] as? [[String: Any]] ?? []
            rows = animes.compactMap { $0["episodes"] as? [[String: Any]] }.first ?? []
        }
        let target = extractNumber(episode)
        var first: EpisodeMatch?
        var firstMandarin: EpisodeMatch?
        for row in rows {
            guard let id = firstString(row, "episodeId", "id") else { continue }
            let title = firstString(row, "episodeTitle", "title", "name")
            let numberText = firstString(row, "episodeNumber", "number", "sort") ?? ""
            let number = Int(numberText) ?? extractNumber(numberText)
            let match = EpisodeMatch(id: id, title: title, number: number)
            if first == nil { first = match }
            if firstMandarin == nil, title.contains("国语") || title.contains("普通话") { firstMandarin = match }
            if !episode.isEmpty, !title.isEmpty, title.contains(episode) { return match }
            if target > 0, number == target || extractNumber(title) == target { return match }
        }
        if episode.isEmpty { return first }
        let isMovie = (root["type"] as? String) == "电影" || (root["typeDescription"] as? String) == "电影"
        if isMovie { return firstMandarin ?? first }
        return nil
    }

    private static func parseURL(_ body: String) -> String? {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("["), let array = jsonArray(text) {
            for case let row as [String: Any] in array {
                if let url = (row["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty { return url }
            }
        } else if text.hasPrefix("{"), let obj = jsonObject(text) {
            if let url = (obj["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty { return url }
        } else if text.hasPrefix("http") || text.hasPrefix("file") {
            return text
        }
        return nil
    }

    /// Converts Dandanplay-style JSON comments to the XML that `CatalogDanmakuParser` expects.
    private static func xml(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") { return text }
        guard trimmed.hasPrefix("{"), let obj = jsonObject(trimmed),
              let rows = obj["comments"] as? [[String: Any]] ?? obj["data"] as? [[String: Any]], !rows.isEmpty else { return text }
        var out = "<i>"
        for row in rows {
            guard let p = row["p"] as? String, !p.isEmpty,
                  let m = (row["m"] as? String) ?? (row["text"] as? String), !m.isEmpty else { continue }
            out += "<d p=\"" + escapeXML(normalizeParam(p)) + "\">" + escapeXML(m) + "</d>"
        }
        return out + "</i>"
    }

    /// JSON `p` omits the font size (`time,mode,color,[source]`); XML needs 4 fields `time,mode,size,color`.
    private static func normalizeParam(_ param: String) -> String {
        let fields = param.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard fields.count >= 4 else { return param }
        let time = fields[0], mode = fields[1]
        var size = fields[2], color = fields[3]
        if isColor(size) { color = size; size = "25" }
        else if !isColor(color) { color = "16777215" }
        return time + "," + mode + "," + size + "," + normalizeColor(color)
    }

    private static func isColor(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") || text.lowercased().hasPrefix("0x") { return true }
        guard let number = Int64(text) else { return false }
        return number >= 0 && number <= 0xffffff
    }

    private static func normalizeColor(_ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#"), let hex = Int64(String(text.dropFirst()), radix: 16) { return String(hex) }
        if text.lowercased().hasPrefix("0x"), let hex = Int64(String(text.dropFirst(2)), radix: 16) { return String(hex) }
        return text
    }

    private static func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "<", with: "&lt;")
    }

    private static func countComments(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return matches(text, "<d[\\s>]").count
    }

    // MARK: - Normalization & ranking

    /// Strips quality tags, years, bracket labels and episode suffixes from a video title.
    public static func normalizeTitle(_ raw: String?) -> String {
        var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty else { return "" }
        value = replace(value, "\\[[^\\[\\]]{0,24}\\]|【[^【】]{0,24}】", with: " ")
        value = replace(value, "(?i)(?<![a-z0-9])(4k|8k|2160p|1080p|720p|480p|hdr10|hdr|hevc|h\\.?265|h\\.?264|web-?dl|webrip|bluray|remux)(?![a-z0-9])", with: " ")
        value = replace(value, "(?<![0-9])(19|20)[0-9]{2}(?![0-9])", with: " ")
        value = replace(value, "\\s*第?\\s*[0-9]{1,4}\\s*[集话期]\\s*$", with: " ")
        value = replace(value, "[._]+", with: " ")
        value = replace(value, "\\s+", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : value
    }

    /// Extracts a normalized `第N集` label, avoiding years and video resolutions.
    public static func normalizeEpisode(_ raw: String?) -> String {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty else { return "" }
        for pattern in ["(?i)s[0-9]{1,2}\\s*[._-]?\\s*e([0-9]{1,4})", "第\\s*([0-9]{1,4})\\s*[集话]", "(?i)(?:^|[\\s._-])(?:ep?|episode)[\\s._-]*([0-9]{1,4})(?![0-9])", "([0-9]{1,4})\\s*[集话期]"] {
            if let number = firstCapture(value, pattern).flatMap(Int.init), number > 0 { return "第" + String(number) + "集" }
        }
        let bare = value.trimmingCharacters(in: CharacterSet(charactersIn: ".。-_ "))
        for pattern in ["^\\s*([0-9]{1,4})\\s*[集话]\\s*$", "^\\s*([0-9]{1,4})\\s*$"] {
            if let number = firstCapture(bare, pattern).flatMap(Int.init), number > 0 { return "第" + String(number) + "集" }
        }
        for match in matches(value, "(?<![0-9])([0-9]{1,4})(?![0-9])") {
            guard let number = Int(match), number > 0, !(1900...2099).contains(number) else { continue }
            if [264, 265, 480, 576, 720, 1080, 2160].contains(number) { continue }
            return "第" + String(number) + "集"
        }
        return ""
    }

    private static func rankByEpisode(_ results: [NXDanmakuSearchResult], episode: String) -> [NXDanmakuSearchResult] {
        guard results.count > 1 else { return results }
        let target = extractNumber(episode)
        guard target > 0 else { return results }
        let numbered = results.map { ($0, episodeNumberOf($0.name)) }
        let hasExplicit = numbered.contains { $0.1 != nil }
        let candidates = hasExplicit ? numbered.filter { $0.1 == nil || $0.1 == target }.map(\.0) : results
        return candidates.sorted { lhs, rhs in
            scoreEpisode(lhs.name, target: target, episode: episode) > scoreEpisode(rhs.name, target: target, episode: episode)
        }
    }

    private static func episodeNumberOf(_ name: String) -> Int? {
        for pattern in ["第\\s*([0-9]+)\\s*[话集期]", "(?i)(?:ep?|episode)[\\s._-]*([0-9]{1,4})(?![0-9])", "^\\s*([0-9]{1,4})\\s*[集话]\\s*$", "^\\s*([0-9]{1,4})\\s*$"] {
            if let number = firstCapture(name, pattern).flatMap(Int.init) { return number }
        }
        return nil
    }

    private static func scoreEpisode(_ name: String, target: Int, episode: String) -> Int {
        var score = 0
        if let matched = episodeNumberOf(name) { score += matched == target ? 100 : -40 }
        if !episode.isEmpty, name.contains(episode) || name.contains(String(target)) { score += 30 }
        if ["预告", "花絮", "解说", "手语"].contains(where: { name.contains($0) }) { score -= 20 }
        return score
    }

    private static func episodeQueryNumber(_ episode: String) -> String {
        let number = extractNumber(episode)
        return number > 0 ? String(number) : ""
    }

    private static func extractNumber(_ text: String?) -> Int {
        guard let text else { return -1 }
        let digits = text.filter(\.isNumber)
        return digits.isEmpty ? -1 : (Int(digits) ?? -1)
    }

    private static func hasPlaceholder(_ api: String) -> Bool {
        api.contains("{name}") || api.contains("{episode}")
    }

    private static func isDanmakuSearchAPI(_ api: String) -> Bool {
        api.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased().hasSuffix("/danmaku")
    }

    /// A letter in the last path segment (/dm, /wenjian) marks a direct-search endpoint; pure numeric tokens (/87654321) are LogVar nodes.
    private static func prefersDirectSearch(_ api: String) -> Bool {
        let last = api.trimmingCharacters(in: CharacterSet(charactersIn: "/")).split(separator: "/").last ?? ""
        return last.contains { $0.isLetter }
    }

    private static func normalizeBase(_ api: String) -> String {
        var url = api.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if url.hasSuffix("/87654321") { url = String(url.dropLast(9)) }
        return url
    }

    private static func firstString(_ obj: [String: Any], _ keys: String...) -> String {
        for key in keys {
            if let value = obj[key], !(value is NSNull) {
                let text = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        return ""
    }

    private static func formEncode(_ text: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+=&?/ ")
        return text.addingPercentEncoding(withAllowedCharacters: allowed)?.replacingOccurrences(of: "+", with: "%20") ?? text
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func jsonArray(_ text: String) -> [Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [Any]
    }

    private static func matches(_ text: String, _ pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let r = Range(match.range, in: text) else { return nil }
            return String(text[r])
        }
    }

    private static func firstCapture(_ text: String, _ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func replace(_ text: String, _ pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
