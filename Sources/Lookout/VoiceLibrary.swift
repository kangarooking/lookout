import Foundation

/// Signed sample URLs belong to the current catalogue only. Persist the voice ID, not this object.
struct VoiceOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let gender: String
    let detail: String
    let isPrivate: Bool
    let sampleURL: URL?
}

enum VoiceLibrary {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// The catalogue receives a bearer token, but listening to a sample never does.
    /// Do not forward either the token or a signed sample URL through a redirect.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    static func load(key: String, isPrivate: Bool) async throws -> [VoiceOption] {
        let session = session()
        defer { session.invalidateAndCancel() }
        return try await load(key: key, isPrivate: isPrivate, session: session)
    }

    static func search(key: String, query: String, isPrivate: Bool = false) async throws -> [VoiceOption] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let session = session()
        defer { session.invalidateAndCancel() }
        return try await load(key: key, isPrivate: isPrivate, query: term, session: session)
    }

    static func sample(_ url: URL) async throws -> Data {
        let session = session()
        defer { session.invalidateAndCancel() }
        return try await sample(url, session: session)
    }

    // The session overloads allow tests to supply an in-memory URLProtocol.
    static func load(key: String, isPrivate: Bool, query: String = "", session: URLSession) async throws -> [VoiceOption] {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Failure("请先在「语音」中设置有效的 MOSS API Key。")
        }
        let scope = isPrivate ? "private" : "public"
        let endpoint = "https://api.mosi.cn/v1/audio/voices/" + scope
        var seen = Set<String>(), cursors = Set<String>()
        var voices = [VoiceOption]()
        var after = "", restarted = false
        let invalid = Failure("MOSS 音色列表格式异常，请刷新后重试。")
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard query.utf8.count <= 512, let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: unreserved)
        else { throw Failure("请缩短音色搜索词。") }
        let keyword = query.isEmpty ? "" : "&keyword=" + encodedQuery
        var limit = query.isEmpty ? 75 : 20
        func reset() {
            voices.removeAll()
            seen.removeAll()
            cursors.removeAll()
            after = ""
        }
        // A corrupt server response must not start an infinite cursor loop.
        for _ in 0..<128 {
            try Task.checkCancellation()
            guard let url = URL(string: endpoint + "?limit=\(limit)" + keyword + after) else { throw invalid }
            var request = URLRequest(url: url)
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            // A browse preview can still be useful after a later page fails.
            // Do not quietly treat partial account or search results as complete.
            let preview = !isPrivate && query.isEmpty && !voices.isEmpty
            let code: Int, data: Data
            do {
                (code, data) = try await fetch(request, session: session, limit: 4 * 1024 * 1024)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if preview { return voices }
                throw error
            }
            // Some gateways reject larger pages. A cursor belongs to one page size only.
            if (502...504).contains(code), limit > 20, after.isEmpty {
                limit = 20
                continue
            }
            let page = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if code == 400, !after.isEmpty, !restarted,
               ((page?["error"] as? [String: Any])?["code"] as? String ?? page?["code"] as? String) == "cursor_invalid" {
                reset()
                restarted = true
                continue
            }
            switch code {
            case 401, 403: throw Failure("无法读取音色库，请检查 MOSS API Key 和访问权限。")
            case 429 where preview, 500...599 where preview: return voices
            case 429: throw Failure("音色库访问过于频繁，请稍后刷新。")
            case 200: break
            default: throw Failure("音色库暂时不可用（HTTP \(code)）。")
            }
            guard let rows = page?["data"] as? [[String: Any]], let more = page?["has_more"] as? Bool else { throw invalid }
            for row in rows {
                guard let option = option(row, isPrivate: isPrivate) else { throw invalid }
                if seen.insert(option.id).inserted { voices.append(option) }
            }
            if !more { return voices }
            // Public browsing starts with up to four pages. Search covers the full catalogue.
            if !isPrivate, query.isEmpty, cursors.count >= 3 { return voices }
            guard let next = page?["next_cursor"] as? String, !next.isEmpty, next.utf8.count <= 8192,
                  cursors.insert(next).inserted, let encoded = next.addingPercentEncoding(withAllowedCharacters: unreserved)
            else { throw invalid }
            after = "&after=" + encoded
        }
        throw Failure("分页异常，请使用音色名或 ID 搜索。")
    }

    private static func option(_ row: [String: Any], isPrivate: Bool) -> VoiceOption? {
        func string(_ value: Any?) -> String? {
            guard let raw = value as? String else { return nil }
            let clean = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return clean.isEmpty ? nil : clean
        }
        guard let id = string(row["id"]) ?? string(row["voice_id"]), id.utf8.count <= 256 else { return nil }
        let name = string(row["name"]) ?? string(row["voice_name"]) ?? "未命名 · " + id.prefix(8)
        let features = row["characteristics"] as? [String: Any]
        func feature(_ field: String) -> String? { string(row[field]) ?? string(features?[field]) }
        let gender: String
        switch feature("gender")?.lowercased() {
        case "female", "女", "女声", "女性": gender = "女"
        case "male", "男", "男声", "男性": gender = "男"
        default: gender = ""
        }
        let tags = row["voice_tags"] as? [[String: Any]] ?? []
        let assets = row["display_assets"] as? [String: Any]
        let sample = [row["preview_audio_url"], assets?["preview_audio_url"], row["audio_sample_url"], assets?["audio_sample_url"]]
            .compactMap { $0 as? String }.compactMap { URL(string: $0) }.first(where: validSample)
        var attributes = [String]()
        func add(_ text: String?) {
            if let text, !attributes.contains(text), text != name { attributes.append(text) }
        }
        // Prefer localized labels for display and natural language matching.
        for tag in tags { add(string(tag["label_zh"]) ?? string(tag["label"])) }
        for tag in row["tags"] as? [String] ?? [] { add(string(tag)) }
        if let language = feature("language"), !tags.contains(where: { $0["taxonomy_key"] as? String == "language" }) {
            add(language == "zh-CN" ? "中文" : Locale(identifier: "zh-Hans").localizedString(forIdentifier: language) ?? language)
        }
        if !tags.contains(where: { $0["taxonomy_key"] as? String == "tone" }) { add(feature("tone")) }
        for item in string(row["description"])?.components(separatedBy: " · ") ?? [] {
            if gender.isEmpty || item != gender + "声" { add(item) }
        }
        return VoiceOption(id: id, name: String(name.prefix(128)), gender: gender,
                           detail: String(attributes.joined(separator: " · ").prefix(512)),
                           isPrivate: isPrivate, sampleURL: sample)
    }

    private static func validSample(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host.hasSuffix(".moss.cn") || host.hasSuffix(".mosi.cn")
    }

    static func sample(_ url: URL, session: URLSession) async throws -> Data {
        guard validSample(url) else { throw Failure("没有可用的试听地址，请刷新音色库。") }
        var request = URLRequest(url: url)
        request.setValue("audio/*, application/octet-stream", forHTTPHeaderField: "Accept")
        let (code, data) = try await fetch(request, session: session, limit: 12 * 1024 * 1024)
        guard code == 200, !data.isEmpty else { throw Failure("试听样本暂不可用或链接过期，请刷新音色库。") }
        return data
    }

    private static func fetch(_ request: URLRequest, session: URLSession, limit: Int) async throws -> (Int, Data) {
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw Failure("无法读取音色资源。") }
            let oversize = Failure("音色资源过大，已停止下载。")
            guard response.expectedContentLength <= limit else { throw oversize }
            var result = Data()
            result.reserveCapacity(Int(max(0, response.expectedContentLength)))
            for try await byte in bytes {
                if result.count >= limit { throw oversize }
                if result.count % 16384 == 0 { try Task.checkCancellation() }
                result.append(byte)
            }
            try Task.checkCancellation()
            return (http.statusCode, result)
        } catch let failure as Failure { throw failure }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            // URL errors may include a temporary signed link. Never surface them verbatim.
            throw Failure("读取音色资源失败，请检查网络后重试。")
        }
    }
}
