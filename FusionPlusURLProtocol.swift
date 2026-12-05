import Foundation
import UIKit

// MARK: - Tracked Active Title & TMDB Credentials

public struct FusionTrackedCompany: Identifiable, Hashable {
    public let id: Int
    public let name: String
    public let logoPath: String?

    public var logoURL: URL? {
        guard let logoPath, !logoPath.isEmpty else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/w300\(logoPath)")
    }
}

public struct FusionTrackedTitle: Equatable {
    public let tmdbId: Int
    public let mediaType: String   // "movie" or "tv"
    public let title: String
    public let year: String?
    public let overview: String?
    public let backdropURL: URL?
    public let imdbId: String?
    public let companies: [FusionTrackedCompany]
}

public final class FusionPlusTitleTracker: @unchecked Sendable {
    public static let shared = FusionPlusTitleTracker()
    private let lock = NSLock()

    private var _currentTitle: FusionTrackedTitle?
    private var _tmdbApiKey: String?
    private var _tmdbBearerToken: String?
    private var _imdbByTmdb: [String: String] = [:]

    public var currentTitle: FusionTrackedTitle? {
        lock.lock(); defer { lock.unlock() }
        return _currentTitle
    }

    public var tmdbApiKey: String? {
        lock.lock(); defer { lock.unlock() }
        return _tmdbApiKey
    }

    public var tmdbBearerToken: String? {
        lock.lock(); defer { lock.unlock() }
        return _tmdbBearerToken
    }

    public func recordTmdbAuth(apiKey: String?, bearer: String?) {
        lock.lock(); defer { lock.unlock() }
        if let apiKey, !apiKey.isEmpty { _tmdbApiKey = apiKey }
        if let bearer, !bearer.isEmpty { _tmdbBearerToken = bearer }
    }

    public func recordTitle(_ title: FusionTrackedTitle) {
        lock.lock(); defer { lock.unlock() }
        _currentTitle = title
        if let imdb = title.imdbId, !imdb.isEmpty {
            _imdbByTmdb["\(title.mediaType):\(title.tmdbId)"] = imdb
        }
    }

    public func cachedImdbId(tmdbId: Int, mediaType: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return _imdbByTmdb["\(mediaType):\(tmdbId)"]
    }

    public func cacheImdbId(_ imdbId: String, tmdbId: Int, mediaType: String) {
        lock.lock(); defer { lock.unlock() }
        _imdbByTmdb["\(mediaType):\(tmdbId)"] = imdbId
    }

    public func buildTmdbRequest(path: String, queryItems: [URLQueryItem] = []) -> URLRequest? {
        var components = URLComponents(string: "https://api.themoviedb.org/3\(path)")
        var items = queryItems
        if let apiKey = tmdbApiKey, !apiKey.isEmpty {
            items.append(URLQueryItem(name: "api_key", value: apiKey))
        }
        components?.queryItems = items.isEmpty ? nil : items
        guard let url = components?.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer = tmdbBearerToken, !bearer.isEmpty {
            req.setValue(bearer.hasPrefix("Bearer ") ? bearer : "Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        return req
    }
}

// MARK: - Objective-C Bridge for FusionPlusLoader.m

@objc(FusionPlusBridge)
public final class FusionPlusBridge: NSObject {
    @objc public static func bootstrap() {
        URLProtocol.registerClass(FusionPlusURLProtocol.self)
    }

    @objc public static func urlProtocolClass() -> AnyClass {
        FusionPlusURLProtocol.self
    }

    @objc public static func handleOpenExtrasShortcut() {
        Task { @MainActor in
            FusionPlusOverlayPresenter.shared.presentExtrasForCurrentTitle()
        }
    }
}

// MARK: - FusionPlusURLProtocol (Ratings Fix + Skip Intro Fix + Subtitle Filenames + Title Tracker)

public final class FusionPlusURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handledHeader = "X-FusionPlus-Handled"

    /// Dedicated bypass session with empty protocolClasses so our outgoing requests never recurse.
    public static let bypassSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = []
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        return URLSession(configuration: cfg)
    }()

    private var activeTask: Task<Void, Never>?

    public override class func canInit(with request: URLRequest) -> Bool {
        if request.value(forHTTPHeaderField: handledHeader) != nil {
            return false
        }
        guard let url = request.url, let host = url.host?.lowercased() else {
            return false
        }
        let path = url.path.lowercased()

        // 1. Track TMDB movie/tv details & capture Fusion's TMDB API key
        if host == "api.themoviedb.org",
           (path.hasPrefix("/3/movie/") || path.hasPrefix("/3/tv/")) {
            return true
        }
        // 2. PublicMetaDB community ratings (#1 fix) & skips (#3 fix)
        if host.contains("publicmetadb.com"),
           (path.contains("/api/external/ratings") || path.contains("/api/external/skips")) {
            return true
        }
        // 3. IntroDB skip intro (#3 fix)
        if host.contains("introdb.app"), path.contains("/intro") {
            return true
        }
        // 4. Third-party Stremio/addon subtitles (#9 full filename fix)
        if path.contains("/subtitles/") && path.hasSuffix(".json") {
            return true
        }
        return false
    }

    public override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    public override func startLoading() {
        var mutable = request
        mutable.setValue("1", forHTTPHeaderField: Self.handledHeader)
        let forwardedRequest = mutable

        activeTask = Task { [weak self] in
            guard let self else { return }
            guard let url = forwardedRequest.url else {
                self.finishWithError(URLError(.badURL))
                return
            }
            let host = url.host?.lowercased() ?? ""
            let path = url.path.lowercased()

            // Capture TMDB auth immediately from Fusion's own requests
            if host == "api.themoviedb.org" {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let key = comps?.queryItems?.first(where: { $0.name == "api_key" })?.value
                let auth = forwardedRequest.value(forHTTPHeaderField: "Authorization")
                FusionPlusTitleTracker.shared.recordTmdbAuth(apiKey: key, bearer: auth)
            }

            do {
                let (origData, origResponse) = try await Self.bypassSession.data(for: forwardedRequest)
                guard !Task.isCancelled else { return }

                let http = origResponse as? HTTPURLResponse
                let status = http?.statusCode ?? 200

                var finalData = origData
                var finalResponse = origResponse

                if host == "api.themoviedb.org", (200..<300).contains(status) {
                    Self.observeTmdbDetails(url: url, data: origData)
                } else if host.contains("publicmetadb.com"), path.contains("/api/external/ratings") {
                    if let patched = await Self.backfillPublicMetaDBRatings(url: url, origStatus: status, origData: origData) {
                        finalData = patched
                        finalResponse = Self.makeJSONResponse(url: url, data: patched)
                    }
                } else if host.contains("introdb.app"), path.contains("/intro") {
                    if let patched = await Self.backfillIntroDB(url: url, origStatus: status, origData: origData) {
                        finalData = patched
                        finalResponse = Self.makeJSONResponse(url: url, data: patched)
                    }
                } else if host.contains("publicmetadb.com"), path.contains("/api/external/skips") {
                    if let patched = await Self.backfillPublicMetaDBSkips(url: url, origStatus: status, origData: origData) {
                        finalData = patched
                        finalResponse = Self.makeJSONResponse(url: url, data: patched)
                    }
                } else if path.contains("/subtitles/") && path.hasSuffix(".json"), (200..<300).contains(status) {
                    if let patched = Self.enrichAddonSubtitleFilenames(origData: origData) {
                        finalData = patched
                        finalResponse = Self.makeJSONResponse(url: url, data: patched)
                    }
                }

                guard !Task.isCancelled else { return }
                self.client?.urlProtocol(self, didReceive: finalResponse, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: finalData)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !Task.isCancelled else { return }
                // Even if IntroDB threw a network error, try fallback skip sources
                if host.contains("introdb.app"), path.contains("/intro"),
                   let patched = await Self.backfillIntroDB(url: url, origStatus: 500, origData: Data()) {
                    let resp = Self.makeJSONResponse(url: url, data: patched)
                    self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: patched)
                    self.client?.urlProtocolDidFinishLoading(self)
                    return
                }
                self.finishWithError(error)
            }
        }
    }

    public override func stopLoading() {
        activeTask?.cancel()
        activeTask = nil
    }

    private func finishWithError(_ error: Error) {
        client?.urlProtocol(self, didFailWithError: error)
    }

    private static func makeJSONResponse(url: URL, data: Data) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Length": "\(data.count)"
            ]
        )!
    }

    // MARK: - 1. Passively Observe Current Title From TMDB Detail Responses

    private static func observeTmdbDetails(url: URL, data: Data) {
        let parts = url.path.split(separator: "/").map(String.init)
        // Match /3/movie/{id} or /3/tv/{id} (exact 3 path segments, or external_ids)
        guard parts.count >= 3, parts[0] == "3",
              (parts[1] == "movie" || parts[1] == "tv"),
              let tmdbId = Int(parts[2]), tmdbId > 0 else { return }
        let mediaType = parts[1]

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if parts.count == 4 && parts[3] == "external_ids" {
            if let imdb = json["imdb_id"] as? String, imdb.hasPrefix("tt") {
                FusionPlusTitleTracker.shared.cacheImdbId(imdb, tmdbId: tmdbId, mediaType: mediaType)
            }
            return
        }

        guard parts.count == 3 else { return }

        let name = (json["title"] as? String) ?? (json["name"] as? String) ?? ""
        guard !name.isEmpty else { return }
        let releaseDate = (json["release_date"] as? String) ?? (json["first_air_date"] as? String)
        let year = releaseDate.map { String($0.prefix(4)) }
        let overview = json["overview"] as? String
        let backdropPath = json["backdrop_path"] as? String
        let backdropURL = backdropPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w1280\($0)") }

        var imdbId = json["imdb_id"] as? String
        if imdbId == nil, let ext = json["external_ids"] as? [String: Any] {
            imdbId = ext["imdb_id"] as? String
        }

        var companies: [FusionTrackedCompany] = []
        if let rawCos = json["production_companies"] as? [[String: Any]] {
            for c in rawCos {
                if let cid = c["id"] as? Int, let cname = c["name"] as? String, !cname.isEmpty {
                    companies.append(FusionTrackedCompany(id: cid, name: cname, logoPath: c["logo_path"] as? String))
                }
            }
        }
        if let rawNets = json["networks"] as? [[String: Any]] {
            let existing = Set(companies.map(\.id))
            for n in rawNets {
                if let nid = n["id"] as? Int, !existing.contains(nid), let nname = n["name"] as? String, !nname.isEmpty {
                    companies.append(FusionTrackedCompany(id: nid, name: nname, logoPath: n["logo_path"] as? String))
                }
            }
        }

        let tracked = FusionTrackedTitle(
            tmdbId: tmdbId,
            mediaType: mediaType,
            title: name,
            year: year,
            overview: overview,
            backdropURL: backdropURL,
            imdbId: imdbId,
            companies: companies
        )
        FusionPlusTitleTracker.shared.recordTitle(tracked)
    }

    // MARK: - 2. Feature #1: Backfill Missing PublicMetaDB Ratings (e.g. The Dark Knight 2008)

    private static func backfillPublicMetaDBRatings(url: URL, origStatus: Int, origData: Data) async -> Data? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let tmdbStr = comps.queryItems?.first(where: { $0.name == "tmdb_id" })?.value,
              let tmdbId = Int(tmdbStr), tmdbId > 0 else { return nil }
        let mediaType = comps.queryItems?.first(where: { $0.name == "media_type" })?.value ?? "movie"

        var root: [String: Any]
        if (200..<300).contains(origStatus),
           let parsed = try? JSONSerialization.jsonObject(with: origData) as? [String: Any] {
            root = parsed
        } else {
            root = ["ratings": []]
        }

        var ratings = (root["ratings"] as? [[String: Any]]) ?? []
        let existingLabels = Set(ratings.compactMap { ($0["label"] as? String)?.uppercased() })

        let needsIMDb = !existingLabels.contains(where: { $0 == "IM" || $0.contains("IMDB") })
        let needsMetacritic = !existingLabels.contains(where: { $0 == "MC" || $0.contains("META") })
        guard needsIMDb || needsMetacritic else { return nil }

        guard let imdbId = await resolveImdbId(tmdbId: tmdbId, mediaType: mediaType),
              let tiffara = await fetchTiffaraScores(imdbId: imdbId) else {
            return nil
        }

        var added = false
        if needsIMDb, let imdbScore = tiffara.imdbRating, imdbScore > 0 {
            ratings.append([
                "id": "fp-imdb-\(tmdbId)",
                "tmdb_id": tmdbId,
                "media_type": mediaType,
                "label": "IMDb",
                "score": Int((imdbScore * 10.0).rounded())
            ])
            added = true
        }
        if needsMetacritic, let mc = tiffara.metacriticScore, mc > 0 {
            ratings.append([
                "id": "fp-mc-\(tmdbId)",
                "tmdb_id": tmdbId,
                "media_type": mediaType,
                "label": "Metacritic",
                "score": mc
            ])
            added = true
        }

        guard added else { return nil }
        root["ratings"] = ratings
        root["total"] = ratings.count
        let scores = ratings.compactMap { ($0["score"] as? Double) ?? ($0["score"] as? Int).map(Double.init) }
        if !scores.isEmpty && root["average"] == nil {
            root["average"] = Int((scores.reduce(0, +) / Double(scores.count)).rounded())
        }
        return try? JSONSerialization.data(withJSONObject: root)
    }

    private struct TiffaraScores {
        let imdbRating: Double?
        let metacriticScore: Int?
    }

    private static func fetchTiffaraScores(imdbId: String) async -> TiffaraScores? {
        guard let url = URL(string: "https://api.tiffara.com/titles/\(imdbId)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 7
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await bypassSession.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let ratingObj = json["rating"] as? [String: Any]
        let imdb = (ratingObj?["aggregateRating"] as? Double) ?? (ratingObj?["aggregateRating"] as? Int).map(Double.init)
        let mcObj = json["metacritic"] as? [String: Any]
        let mc = (mcObj?["score"] as? Int) ?? (mcObj?["score"] as? Double).map { Int($0.rounded()) }
        return TiffaraScores(imdbRating: imdb, metacriticScore: mc)
    }

    public static func resolveImdbId(tmdbId: Int, mediaType: String) async -> String? {
        if let cached = FusionPlusTitleTracker.shared.cachedImdbId(tmdbId: tmdbId, mediaType: mediaType) {
            return cached
        }
        guard let req = FusionPlusTitleTracker.shared.buildTmdbRequest(path: "/\(mediaType)/\(tmdbId)/external_ids") else {
            return nil
        }
        guard let (data, resp) = try? await bypassSession.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let imdb = json["imdb_id"] as? String, imdb.hasPrefix("tt") else {
            return nil
        }
        FusionPlusTitleTracker.shared.cacheImdbId(imdb, tmdbId: tmdbId, mediaType: mediaType)
        return imdb
    }

    // MARK: - 3. Feature #3: Skip Intro Fallback (IntroDB /segments + TheIntroDB)

    private static func backfillIntroDB(url: URL, origStatus: Int, origData: Data) async -> Data? {
        // If IntroDB already returned valid start_ms/end_ms, keep it untouched
        if (200..<300).contains(origStatus),
           let json = try? JSONSerialization.jsonObject(with: origData) as? [String: Any],
           let startMs = json["start_ms"] as? Int,
           let endMs = json["end_ms"] as? Int,
           endMs > startMs {
            return nil
        }

        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let imdbId = comps.queryItems?.first(where: { $0.name == "imdb_id" })?.value,
              let seasonStr = comps.queryItems?.first(where: { $0.name == "season" })?.value,
              let episodeStr = comps.queryItems?.first(where: { $0.name == "episode" })?.value,
              let season = Int(seasonStr), let episode = Int(episodeStr) else {
            return nil
        }

        guard let seg = await fetchFallbackIntroSegment(imdbId: imdbId, tmdbId: nil, season: season, episode: episode) else {
            return nil
        }

        let payload: [String: Any] = [
            "imdb_id": imdbId,
            "season": season,
            "episode": episode,
            "start_ms": seg.introStartMs,
            "end_ms": seg.introEndMs,
            "confidence": 1.0,
            "submission_count": 5
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    private static func backfillPublicMetaDBSkips(url: URL, origStatus: Int, origData: Data) async -> Data? {
        if (200..<300).contains(origStatus),
           let json = try? JSONSerialization.jsonObject(with: origData) as? [String: Any] {
            let items = (json["items"] as? [[String: Any]]) ?? (json["skips"] as? [[String: Any]]) ?? []
            if items.contains(where: { ($0["intro_end_ms"] as? Int ?? 0) > ($0["intro_start_ms"] as? Int ?? 0) }) {
                return nil
            }
        }

        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let tmdbStr = comps.queryItems?.first(where: { $0.name == "tmdb_id" })?.value,
              let tmdbId = Int(tmdbStr),
              let seasonStr = comps.queryItems?.first(where: { $0.name == "season" })?.value,
              let episodeStr = comps.queryItems?.first(where: { $0.name == "episode" })?.value,
              let season = Int(seasonStr), let episode = Int(episodeStr) else {
            return nil
        }

        let imdbId = await resolveImdbId(tmdbId: tmdbId, mediaType: "tv")
        guard let seg = await fetchFallbackIntroSegment(imdbId: imdbId, tmdbId: tmdbId, season: season, episode: episode) else {
            return nil
        }

        var skipItem: [String: Any] = [
            "id": "fp-skip-\(tmdbId)-s\(season)e\(episode)",
            "tmdb_id": tmdbId,
            "media_type": "tv",
            "season": season,
            "episode": episode,
            "source": "streaming",
            "intro_start_ms": seg.introStartMs,
            "intro_end_ms": seg.introEndMs
        ]
        if let cs = seg.creditsStartMs, let ce = seg.creditsEndMs, ce > cs {
            skipItem["credits_start_ms"] = cs
            skipItem["credits_end_ms"] = ce
        }

        let payload: [String: Any] = [
            "items": [skipItem],
            "skips": [skipItem],
            "total": 1
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    private struct FallbackSkipSegment {
        let introStartMs: Int
        let introEndMs: Int
        let creditsStartMs: Int?
        let creditsEndMs: Int?
    }

    private static func fetchFallbackIntroSegment(imdbId: String?, tmdbId: Int?, season: Int, episode: Int) async -> FallbackSkipSegment? {
        // Source A: IntroDB /segments (returns intro, recap, outro)
        if let imdbId, !imdbId.isEmpty,
           let url = URL(string: "https://api.introdb.app/segments?imdb_id=\(imdbId)&season=\(season)&episode=\(episode)") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 6
            if let (data, resp) = try? await bypassSession.data(for: req),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let intro = json["intro"] as? [String: Any],
                   let s = intro["start_ms"] as? Int, let e = intro["end_ms"] as? Int, e > s {
                    let outro = json["outro"] as? [String: Any]
                    return FallbackSkipSegment(
                        introStartMs: s,
                        introEndMs: e,
                        creditsStartMs: outro?["start_ms"] as? Int,
                        creditsEndMs: outro?["end_ms"] as? Int
                    )
                }
            }
        }

        // Source B: TheIntroDB (api.theintrodb.org/v1/media)
        var tidbParams: [String] = ["season=\(season)", "episode=\(episode)"]
        if let tmdbId, tmdbId > 0 {
            tidbParams.insert("tmdb_id=\(tmdbId)", at: 0)
        } else if let imdbId, !imdbId.isEmpty {
            tidbParams.insert("imdb_id=\(imdbId)", at: 0)
        } else {
            return nil
        }
        if let url = URL(string: "https://api.theintrodb.org/v1/media?\(tidbParams.joined(separator: "&"))") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 6
            if let (data, resp) = try? await bypassSession.data(for: req),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let introArr = json["intro"] as? [[String: Any]]
                let firstIntro = introArr?.first
                if let s = firstIntro?["start_ms"] as? Int, let e = firstIntro?["end_ms"] as? Int, e > s {
                    let creditsArr = json["credits"] as? [[String: Any]]
                    let firstCredits = creditsArr?.first
                    return FallbackSkipSegment(
                        introStartMs: s,
                        introEndMs: e,
                        creditsStartMs: firstCredits?["start_ms"] as? Int,
                        creditsEndMs: firstCredits?["end_ms"] as? Int
                    )
                }
            }
        }

        return nil
    }

    // MARK: - 4. Feature #9 (Partial): Full Third-Party Addon Subtitle Filenames

    private static func enrichAddonSubtitleFilenames(origData: Data) -> Data? {
        guard var root = try? JSONSerialization.jsonObject(with: origData) as? [String: Any],
              var subs = root["subtitles"] as? [[String: Any]], !subs.isEmpty else {
            return nil
        }

        var modified = false
        for idx in subs.indices {
            var item = subs[idx]
            let candidates: [String?] = [
                item["filename"] as? String,
                item["fileName"] as? String,
                item["file_name"] as? String,
                item["release"] as? String,
                item["releaseName"] as? String,
                item["title"] as? String,
                item["name"] as? String,
                item["label"] as? String,
                extractFilenameFromURL(item["url"] as? String)
            ]
            let bestFilename = candidates
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && $0.count >= 4 }

            if let bestFilename {
                let existingTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let existingName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if existingTitle.count < bestFilename.count {
                    item["title"] = bestFilename
                    modified = true
                }
                if existingName.count < bestFilename.count {
                    item["name"] = bestFilename
                    modified = true
                }
                item["label"] = bestFilename
                subs[idx] = item
            }
        }

        guard modified else { return nil }
        root["subtitles"] = subs
        return try? JSONSerialization.data(withJSONObject: root)
    }

    private static func extractFilenameFromURL(_ raw: String?) -> String? {
        guard let raw, let url = URL(string: raw) else { return nil }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = comps.queryItems {
            for key in ["filename", "file", "name", "release", "title"] {
                if let val = items.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame })?.value?
                    .removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
                   val.count >= 4 {
                    return val
                }
            }
        }
        let last = url.lastPathComponent.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = last.lowercased()
        if lower.hasSuffix(".srt") || lower.hasSuffix(".ass") || lower.hasSuffix(".vtt") || lower.hasSuffix(".ssa") {
            return last
        }
        return nil
    }
}
