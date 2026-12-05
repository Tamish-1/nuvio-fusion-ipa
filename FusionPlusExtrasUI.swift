import SwiftUI
import UIKit
import AVKit
import AVFoundation

// MARK: - Models

public enum FusionVideoCategory: String, CaseIterable, Identifiable {
    case trailers = "Trailers"
    case teasers = "Teasers"
    case featurettes = "Featurettes & Behind the Scenes"
    case bonus = "Bonus Content & Clips"

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .trailers: return "film"
        case .teasers: return "sparkles.tv"
        case .featurettes: return "video.badge.waveform"
        case .bonus: return "star.square.on.square"
        }
    }
}

public struct FusionVideoItem: Identifiable, Hashable {
    public let id: String
    public let key: String
    public let name: String
    public let type: String
    public let category: FusionVideoCategory
    public let official: Bool
    public let language: String

    public var thumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(key)/hqdefault.jpg")
    }
}

public struct FusionParentsGuideCategory: Identifiable, Hashable {
    public let id: String
    public let title: String
    public let severity: String // None, Mild, Moderate, Severe, Unknown
    public let items: [FusionParentsGuideNote]
}

public struct FusionParentsGuideNote: Identifiable, Hashable {
    public let id: String
    public let text: String
    public let isSpoiler: Bool
}

public struct FusionParentsGuideData: Equatable {
    public let certificate: String?
    public let categories: [FusionParentsGuideCategory]
}

public struct FusionReviewItem: Identifiable, Hashable {
    public let id: String
    public let author: String
    public let title: String?
    public let content: String
    public let rating: Double?
    public let dateText: String?
    public let isSpoiler: Bool
    public let source: String // "IMDb" or "TMDB"
}

public struct FusionStudioTitleItem: Identifiable, Hashable {
    public let id: Int
    public let mediaType: String
    public let title: String
    public let year: String?
    public let rating: Double?
    public let posterURL: URL?
    public let backdropURL: URL?
    public let overview: String?
}

// MARK: - Live Data & In-App Video Resolver

public enum FusionPlusDataService {
    private static var session: URLSession { FusionPlusURLProtocol.bypassSession }

    // MARK: 1. Videos (Classified into Trailers / Teasers / Featurettes / Bonus)

    public static func fetchClassifiedVideos(tmdbId: Int, mediaType: String) async -> [FusionVideoCategory: [FusionVideoItem]] {
        guard let req = FusionPlusTitleTracker.shared.buildTmdbRequest(
            path: "/\(mediaType)/\(tmdbId)/videos",
            queryItems: [URLQueryItem(name: "include_video_language", value: "en,null")]
        ) else {
            return [:]
        }

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            return [:]
        }

        var seenKeys = Set<String>()
        var grouped: [FusionVideoCategory: [FusionVideoItem]] = [:]

        for raw in results {
            guard let site = raw["site"] as? String, site.caseInsensitiveCompare("YouTube") == .orderedSame,
                  let key = raw["key"] as? String, !key.isEmpty,
                  !seenKeys.contains(key) else { continue }

            let lang = (raw["iso_639_1"] as? String ?? "en").lowercased()
            if lang != "en" && !lang.isEmpty { continue }

            seenKeys.insert(key)
            let name = (raw["name"] as? String) ?? "Video"
            let rawType = (raw["type"] as? String) ?? "Clip"
            let official = (raw["official"] as? Bool) ?? false
            let category = classifyVideo(type: rawType, name: name)

            let item = FusionVideoItem(
                id: (raw["id"] as? String) ?? key,
                key: key,
                name: name,
                type: rawType,
                category: category,
                official: official,
                language: lang
            )
            grouped[category, default: []].append(item)
        }

        for cat in grouped.keys {
            grouped[cat]?.sort { lhs, rhs in
                if lhs.official != rhs.official { return lhs.official && !rhs.official }
                return lhs.name < rhs.name
            }
        }
        return grouped
    }

    private static func classifyVideo(type: String, name: String) -> FusionVideoCategory {
        let t = type.lowercased()
        let n = name.lowercased()
        if t == "teaser" || n.contains("teaser") {
            return .teasers
        }
        if t == "trailer" {
            return .trailers
        }
        if t == "featurette" || t == "behind the scenes" || n.contains("featurette") || n.contains("behind the scenes") || n.contains("making of") {
            return .featurettes
        }
        return .bonus
    }

    // MARK: 2. Max-Quality English In-App YouTube Stream Resolver (Innertube)

    public static func resolvePlayableStreamURL(youtubeKey: String) async -> URL? {
        let clients: [(clientName: String, clientVersion: String, userAgent: String, extraContext: [String: Any])] = [
            (
                "IOS",
                "20.10.4",
                "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
                ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82", "hl": "en", "gl": "US"]
            ),
            (
                "TVHTML5_SIMPLY_EMBEDDED_PLAYER",
                "2.0",
                "Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/76.0.3809.146 TV Safari/537.36",
                ["hl": "en", "gl": "US"]
            ),
            (
                "ANDROID_VR",
                "1.60.19",
                "com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
                ["deviceMake": "Oculus", "deviceModel": "Quest 3", "osName": "Android", "osVersion": "12L", "hl": "en", "gl": "US"]
            )
        ]

        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else { return nil }

        for client in clients {
            var clientObj: [String: Any] = [
                "clientName": client.clientName,
                "clientVersion": client.clientVersion
            ]
            for (k, v) in client.extraContext { clientObj[k] = v }

            let body: [String: Any] = [
                "videoId": youtubeKey,
                "contentCheckOk": true,
                "racyCheckOk": true,
                "context": [
                    "client": clientObj,
                    "thirdParty": ["embedUrl": "https://www.youtube.com/"]
                ]
            ]

            guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { continue }
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.httpBody = bodyData
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")

            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let streaming = json["streamingData"] as? [String: Any] else {
                continue
            }

            // 1. Prefer HLS Manifest (native AVPlayer adaptive 1080p/4K + English audio track selection!)
            if let hls = streaming["hlsManifestUrl"] as? String, let hlsURL = URL(string: hls) {
                return hlsURL
            }

            // 2. Fallback to highest-resolution progressive MP4 with audio (preferring English audio track)
            if let formats = streaming["formats"] as? [[String: Any]] {
                let playable = formats.compactMap { fmt -> (url: URL, height: Int, isEnglish: Bool)? in
                    guard let urlStr = fmt["url"] as? String, let url = URL(string: urlStr) else { return nil }
                    let mime = (fmt["mimeType"] as? String ?? "").lowercased()
                    guard mime.contains("video/mp4") else { return nil }
                    let height = (fmt["height"] as? Int) ?? 0
                    let audioTrack = fmt["audioTrack"] as? [String: Any]
                    let audioId = (audioTrack?["id"] as? String ?? "").lowercased()
                    let isEn = audioId.isEmpty || audioId.hasPrefix("en") || (audioTrack?["audioIsDefault"] as? Bool == true)
                    return (url, height, isEn)
                }
                if let best = playable.sorted(by: {
                    if $0.isEnglish != $1.isEnglish { return $0.isEnglish && !$1.isEnglish }
                    return $0.height > $1.height
                }).first {
                    return best.url
                }
            }
        }
        return nil
    }

    // MARK: 3. Parents Guide (Live api.tiffara.com)

    public static func fetchParentsGuide(imdbId: String?) async -> FusionParentsGuideData? {
        guard let imdbId, imdbId.hasPrefix("tt") else { return nil }

        async let guideTask = fetchJSON(urlString: "https://api.tiffara.com/titles/\(imdbId)/parentsGuide")
        async let certsTask = fetchJSON(urlString: "https://api.tiffara.com/titles/\(imdbId)/certificates")

        let guideJSON = await guideTask
        let certsJSON = await certsTask

        var certificate: String?
        if let certs = certsJSON?["certificates"] as? [[String: Any]] {
            if let us = certs.first(where: { (($0["country"] as? [String: Any])?["code"] as? String) == "US" }),
               let rating = us["rating"] as? String, !rating.isEmpty {
                certificate = rating
            } else if let first = certs.first?["rating"] as? String, !first.isEmpty {
                certificate = first
            }
        }

        let order: [(key: String, label: String)] = [
            ("SEXUAL_CONTENT", "Sex & Nudity"),
            ("VIOLENCE", "Violence & Gore"),
            ("PROFANITY", "Profanity"),
            ("ALCOHOL_DRUGS", "Alcohol, Drugs & Smoking"),
            ("FRIGHTENING_INTENSE_SCENES", "Frightening & Intense Scenes")
        ]

        var categories: [FusionParentsGuideCategory] = []
        if let rawGuides = guideJSON?["parentsGuide"] as? [[String: Any]] {
            var byKey: [String: [String: Any]] = [:]
            for g in rawGuides {
                if let cat = g["category"] as? String {
                    byKey[cat.uppercased()] = g
                }
            }
            for entry in order {
                let g = byKey[entry.key]
                let severity = formatSeverity(g)
                var notes: [FusionParentsGuideNote] = []
                if let reviews = g?["reviews"] as? [[String: Any]] {
                    for (idx, r) in reviews.enumerated() {
                        if let text = r["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let spoiler = (r["isSpoiler"] as? Bool) ?? false
                            notes.append(FusionParentsGuideNote(id: "\(entry.key)-\(idx)", text: text, isSpoiler: spoiler))
                        }
                    }
                }
                categories.append(FusionParentsGuideCategory(
                    id: entry.key,
                    title: entry.label,
                    severity: severity,
                    items: notes
                ))
            }
        }

        if certificate == nil && categories.isEmpty { return nil }
        return FusionParentsGuideData(certificate: certificate, categories: categories)
    }

    private static func formatSeverity(_ raw: [String: Any]?) -> String {
        guard let raw else { return "None" }
        if let breakdowns = raw["severityBreakdowns"] as? [[String: Any]], !breakdowns.isEmpty {
            let best = breakdowns.max { ($0["voteCount"] as? Int ?? 0) < ($1["voteCount"] as? Int ?? 0) }
            if let level = best?["severityLevel"] as? String {
                return level.capitalized
            }
        }
        if let sev = raw["severity"] as? String, !sev.isEmpty {
            return sev.capitalized
        }
        return "None"
    }

    // MARK: 4. IMDb Reviews (IMDb GraphQL -> __NEXT_DATA__ -> TMDB /reviews fallback)

    public static func fetchReviews(imdbId: String?, tmdbId: Int, mediaType: String) async -> [FusionReviewItem] {
        if let imdbId, imdbId.hasPrefix("tt") {
            let gqlReviews = await fetchImdbGraphQLReviews(imdbId: imdbId)
            if !gqlReviews.isEmpty { return gqlReviews }

            let htmlReviews = await fetchImdbPageFeaturedReviews(imdbId: imdbId)
            if !htmlReviews.isEmpty { return htmlReviews }
        }
        return await fetchTmdbReviews(tmdbId: tmdbId, mediaType: mediaType)
    }

    private static func fetchImdbGraphQLReviews(imdbId: String) async -> [FusionReviewItem] {
        guard let url = URL(string: "https://graphql.imdb.com/") else { return [] }
        let query = """
        query($id: ID!) {
          title(id: $id) {
            reviews(first: 15, sort: { by: HELPFULNESS_SCORE, order: DESC }) {
              edges {
                node {
                  id
                  author { nickName }
                  authorRating
                  submissionDate
                  spoiler
                  summary { originalText }
                  text { originalText { plainText } }
                }
              }
            }
          }
        }
        """
        let payload: [String: Any] = ["query": query, "variables": ["id": imdbId]]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return [] }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any],
              let titleObj = dataObj["title"] as? [String: Any],
              let reviewsObj = titleObj["reviews"] as? [String: Any],
              let edges = reviewsObj["edges"] as? [[String: Any]] else {
            return []
        }

        return edges.compactMap { edge -> FusionReviewItem? in
            guard let node = edge["node"] as? [String: Any],
                  let textObj = node["text"] as? [String: Any],
                  let orig = textObj["originalText"] as? [String: Any],
                  let plain = orig["plainText"] as? String, !plain.isEmpty else { return nil }
            let id = (node["id"] as? String) ?? UUID().uuidString
            let author = ((node["author"] as? [String: Any])?["nickName"] as? String) ?? "IMDb User"
            let summary = (node["summary"] as? [String: Any])?["originalText"] as? String
            let rating = (node["authorRating"] as? Double) ?? (node["authorRating"] as? Int).map(Double.init)
            let date = node["submissionDate"] as? String
            let spoiler = (node["spoiler"] as? Bool) ?? false
            return FusionReviewItem(
                id: id,
                author: author,
                title: summary,
                content: plain,
                rating: rating,
                dateText: date,
                isSpoiler: spoiler,
                source: "IMDb"
            )
        }
    }

    private static func fetchImdbPageFeaturedReviews(imdbId: String) async -> [FusionReviewItem] {
        guard let url = URL(string: "https://www.imdb.com/title/\(imdbId)/") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8),
              let startRange = html.range(of: "<script id=\"__NEXT_DATA__\" type=\"application/json\">"),
              let endRange = html.range(of: "</script>", range: startRange.upperBound..<html.endIndex) else {
            return []
        }

        let jsonStr = String(html[startRange.upperBound..<endRange.lowerBound])
        guard let jsonData = jsonStr.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let props = root["props"] as? [String: Any],
              let pageProps = props["pageProps"] as? [String: Any],
              let mainColumn = pageProps["mainColumnData"] as? [String: Any],
              let featured = mainColumn["featuredReviews"] as? [String: Any],
              let edges = featured["edges"] as? [[String: Any]] else {
            return []
        }

        return edges.compactMap { edge -> FusionReviewItem? in
            guard let node = edge["node"] as? [String: Any],
                  let textObj = node["text"] as? [String: Any],
                  let orig = textObj["originalText"] as? [String: Any],
                  let plain = orig["plainText"] as? String, !plain.isEmpty else { return nil }
            let id = (node["id"] as? String) ?? UUID().uuidString
            let author = ((node["author"] as? [String: Any])?["nickName"] as? String) ?? "IMDb User"
            let summary = (node["summary"] as? [String: Any])?["originalText"] as? String
            let rating = (node["authorRating"] as? Double) ?? (node["authorRating"] as? Int).map(Double.init)
            return FusionReviewItem(
                id: id,
                author: author,
                title: summary,
                content: plain,
                rating: rating,
                dateText: node["submissionDate"] as? String,
                isSpoiler: (node["spoiler"] as? Bool) ?? false,
                source: "IMDb"
            )
        }
    }

    private static func fetchTmdbReviews(tmdbId: Int, mediaType: String) async -> [FusionReviewItem] {
        guard let req = FusionPlusTitleTracker.shared.buildTmdbRequest(path: "/\(mediaType)/\(tmdbId)/reviews"),
              let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            return []
        }

        return results.compactMap { item -> FusionReviewItem? in
            guard let content = item["content"] as? String, !content.isEmpty else { return nil }
            let authorDetails = item["author_details"] as? [String: Any]
            let rating = (authorDetails?["rating"] as? Double) ?? (authorDetails?["rating"] as? Int).map(Double.init)
            let created = (item["created_at"] as? String).map { String($0.prefix(10)) }
            return FusionReviewItem(
                id: (item["id"] as? String) ?? UUID().uuidString,
                author: (item["author"] as? String) ?? "Reviewer",
                title: nil,
                content: content,
                rating: rating,
                dateText: created,
                isSpoiler: false,
                source: "TMDB"
            )
        }
    }

    // MARK: 5. Studio Catalog (TMDB /discover/movie & /discover/tv)

    public static func fetchStudioCatalog(companyId: Int) async -> [FusionStudioTitleItem] {
        async let moviesTask = fetchDiscover(mediaType: "movie", paramName: "with_companies", id: companyId)
        async let tvCompaniesTask = fetchDiscover(mediaType: "tv", paramName: "with_companies", id: companyId)
        async let tvNetworksTask = fetchDiscover(mediaType: "tv", paramName: "with_networks", id: companyId)

        let movies = await moviesTask
        let tvCo = await tvCompaniesTask
        let tvNet = await tvNetworksTask

        var seen = Set<String>()
        var combined: [FusionStudioTitleItem] = []
        for item in (movies + tvCo + tvNet) {
            let key = "\(item.mediaType):\(item.id)"
            if !seen.contains(key) {
                seen.insert(key)
                combined.append(item)
            }
        }
        return combined.sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
    }

    private static func fetchDiscover(mediaType: String, paramName: String, id: Int) async -> [FusionStudioTitleItem] {
        guard let req = FusionPlusTitleTracker.shared.buildTmdbRequest(
            path: "/discover/\(mediaType)",
            queryItems: [
                URLQueryItem(name: paramName, value: "\(id)"),
                URLQueryItem(name: "sort_by", value: "popularity.desc"),
                URLQueryItem(name: "vote_count.gte", value: "20")
            ]
        ) else {
            return []
        }

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            return []
        }

        return results.compactMap { raw -> FusionStudioTitleItem? in
            guard let itemId = raw["id"] as? Int else { return nil }
            let title = (raw["title"] as? String) ?? (raw["name"] as? String) ?? ""
            guard !title.isEmpty else { return nil }
            let dateStr = (raw["release_date"] as? String) ?? (raw["first_air_date"] as? String)
            let year = dateStr.map { String($0.prefix(4)) }
            let rating = raw["vote_average"] as? Double
            let poster = (raw["poster_path"] as? String).flatMap { URL(string: "https://image.tmdb.org/t/p/w342\($0)") }
            let backdrop = (raw["backdrop_path"] as? String).flatMap { URL(string: "https://image.tmdb.org/t/p/w1280\($0)") }
            return FusionStudioTitleItem(
                id: itemId,
                mediaType: mediaType,
                title: title,
                year: year,
                rating: rating,
                posterURL: poster,
                backdropURL: backdrop,
                overview: raw["overview"] as? String
            )
        }
    }

    public static func resolveFullTitle(tmdbId: Int, mediaType: String) async -> FusionTrackedTitle? {
        guard let req = FusionPlusTitleTracker.shared.buildTmdbRequest(
            path: "/\(mediaType)/\(tmdbId)",
            queryItems: [URLQueryItem(name: "append_to_response", value: "external_ids")]
        ) else { return nil }

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let name = (json["title"] as? String) ?? (json["name"] as? String) ?? ""
        guard !name.isEmpty else { return nil }
        let releaseDate = (json["release_date"] as? String) ?? (json["first_air_date"] as? String)
        let year = releaseDate.map { String($0.prefix(4)) }
        let overview = json["overview"] as? String
        let backdropURL = (json["backdrop_path"] as? String).flatMap { URL(string: "https://image.tmdb.org/t/p/w1280\($0)") }
        var imdbId = json["imdb_id"] as? String
        if imdbId == nil, let ext = json["external_ids"] as? [String: Any] {
            imdbId = ext["imdb_id"] as? String
        }
        var companies: [FusionTrackedCompany] = []
        if let rawCos = json["production_companies"] as? [[String: Any]] {
            for c in rawCos {
                if let cid = c["id"] as? Int, let cname = c["name"] as? String {
                    companies.append(FusionTrackedCompany(id: cid, name: cname, logoPath: c["logo_path"] as? String))
                }
            }
        }
        return FusionTrackedTitle(
            tmdbId: tmdbId,
            mediaType: mediaType,
            title: name,
            year: year,
            overview: overview,
            backdropURL: backdropURL,
            imdbId: imdbId,
            companies: companies
        )
    }

    private static func fetchJSON(urlString: String) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

// MARK: - Overlay Presenter (Presents Liquid Glass Sheet + Native Fullscreen AVPlayer)

@MainActor
public final class FusionPlusOverlayPresenter {
    public static let shared = FusionPlusOverlayPresenter()
    private weak var presentedHost: UIViewController?

    public func presentExtrasForCurrentTitle() {
        guard let topVC = topMostViewController() else { return }
        if let existing = presentedHost, existing.presentingViewController != nil {
            existing.dismiss(animated: true)
            presentedHost = nil
            return
        }

        let current = FusionPlusTitleTracker.shared.currentTitle
        let rootView = FusionPlusExtrasRootView(
            initialTitle: current,
            onPlayStream: { [weak self] streamURL in
                self?.presentNativePlayer(url: streamURL)
            },
            onDismiss: { [weak self] in
                self?.presentedHost?.dismiss(animated: true)
                self?.presentedHost = nil
            }
        )

        let hosting = UIHostingController(rootView: rootView)
        hosting.modalPresentationStyle = .fullScreen
        hosting.view.backgroundColor = UIColor(red: 0.03, green: 0.03, blue: 0.04, alpha: 0.96)
        presentedHost = hosting
        topVC.present(hosting, animated: true)
    }

    public func presentNativePlayer(url: URL) {
        guard let topVC = topMostViewController() else { return }
        let player = AVPlayer(url: url)
        let playerVC = AVPlayerViewController()
        playerVC.player = player
        playerVC.modalPresentationStyle = .fullScreen
        topVC.present(playerVC, animated: true) {
            player.play()
        }
    }

    private func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

// MARK: - Fusion Liquid Glass SwiftUI Overlay

private struct FusionPlusExtrasRootView: View {
    @State private var activeTitle: FusionTrackedTitle?
    @State private var titleStack: [FusionTrackedTitle] = []
    @State private var videosByCategory: [FusionVideoCategory: [FusionVideoItem]] = [:]
    @State private var parentsGuide: FusionParentsGuideData?
    @State private var reviews: [FusionReviewItem] = []
    @State private var isLoading = false

    @State private var resolvingVideoId: String?
    @State private var playbackError: String?
    @State private var selectedStudio: FusionTrackedCompany?
    @State private var selectedReview: FusionReviewItem?
    @State private var showSpoilers = false
    @State private var expandedGuideCategory: String?

    let onPlayStream: (URL) -> Void
    let onDismiss: () -> Void

    init(initialTitle: FusionTrackedTitle?, onPlayStream: @escaping (URL) -> Void, onDismiss: @escaping () -> Void) {
        _activeTitle = State(initialValue: initialTitle)
        self.onPlayStream = onPlayStream
        self.onDismiss = onDismiss
    }

    var body: some View {
        ZStack {
            backdropLayer

            if let title = activeTitle {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 46) {
                        headerBar(for: title)

                        if isLoading {
                            loadingBanner
                        }

                        if let playbackError {
                            Text(playbackError)
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 12)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }

                        // #4 Classified Videos (Trailers, Teasers, Featurettes, Bonus)
                        ForEach(FusionVideoCategory.allCases) { category in
                            if let list = videosByCategory[category], !list.isEmpty {
                                videoShelf(category: category, items: list)
                            }
                        }

                        // #6 Clickable Production Studios
                        if !title.companies.isEmpty {
                            studiosSection(companies: title.companies)
                        }

                        // #5 Parents Guide
                        if let guide = parentsGuide {
                            parentsGuideSection(guide: guide)
                        }

                        // #7 IMDb Reviews
                        if !reviews.isEmpty {
                            reviewsSection(items: reviews)
                        }
                    }
                    .padding(.horizontal, 72)
                    .padding(.vertical, 52)
                }
                .task(id: "\(title.mediaType):\(title.tmdbId)") {
                    await loadAllExtras(for: title)
                }
            } else {
                emptyStateView
            }
        }
        .sheet(item: $selectedStudio) { studio in
            FusionStudioCatalogSheet(
                studio: studio,
                onSelectTitle: { item in
                    selectedStudio = nil
                    Task {
                        if let resolved = await FusionPlusDataService.resolveFullTitle(tmdbId: item.id, mediaType: item.mediaType) {
                            if let current = activeTitle { titleStack.append(current) }
                            activeTitle = resolved
                        }
                    }
                },
                onClose: { selectedStudio = nil }
            )
        }
        .sheet(item: $selectedReview) { review in
            FusionReviewReaderSheet(review: review, onClose: { selectedReview = nil })
        }
    }

    // MARK: Backdrop

    private var backdropLayer: some View {
        ZStack {
            Color(red: 0.03, green: 0.03, blue: 0.045).ignoresSafeArea()
            if let backdropURL = activeTitle?.backdropURL {
                AsyncImage(url: backdropURL) { phase in
                    if case .success(let image) = phase {
                        image
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 36)
                            .opacity(0.26)
                            .ignoresSafeArea()
                    }
                }
            }
            LinearGradient(
                colors: [Color.black.opacity(0.45), Color(red: 0.03, green: 0.03, blue: 0.045).opacity(0.94)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
    }

    // MARK: Header

    private func headerBar(for title: FusionTrackedTitle) -> some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Text("FUSION+ EXTRAS")
                        .font(.caption.weight(.bold))
                        .tracking(1.6)
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())

                    if let cert = parentsGuide?.certificate {
                        Text(cert)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if let year = title.year {
                        Text(year)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white.opacity(0.68))
                    }
                }

                Text(title.title)
                    .font(.system(size: 46, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

            Spacer()

            if !titleStack.isEmpty {
                Button {
                    activeTitle = titleStack.popLast()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
            }

            Button {
                onDismiss()
            } label: {
                Label("Close", systemImage: "xmark")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var loadingBanner: some View {
        HStack(spacing: 16) {
            ProgressView()
            Text("Loading Trailers, Parents Guide, Studios & IMDb Reviews...")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.82))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: #4 Classified Video Shelves

    private func videoShelf(category: FusionVideoCategory, items: [FusionVideoItem]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: category.icon)
                    .foregroundStyle(.white.opacity(0.85))
                Text(category.rawValue)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text("\(items.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 28) {
                    ForEach(items) { video in
                        Button {
                            playInApp(video: video)
                        } label: {
                            VStack(alignment: .leading, spacing: 12) {
                                ZStack {
                                    AsyncImage(url: video.thumbnailURL) { phase in
                                        switch phase {
                                        case .success(let image):
                                            image.resizable().scaledToFill()
                                        default:
                                            Color.white.opacity(0.08)
                                        }
                                    }
                                    .frame(width: 380, height: 214)
                                    .clipped()

                                    Color.black.opacity(0.22)

                                    if resolvingVideoId == video.id {
                                        ProgressView()
                                            .scaleEffect(1.3)
                                    } else {
                                        Image(systemName: "play.fill")
                                            .font(.title2)
                                            .foregroundStyle(.white)
                                            .padding(18)
                                            .background(.ultraThinMaterial, in: Circle())
                                    }
                                }
                                .frame(width: 380, height: 214)
                                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                                )

                                Text(video.name)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .frame(width: 380, alignment: .leading)

                                Text(video.official ? "Official · \(video.type) · HD English" : "\(video.type) · HD English")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                        }
                        .buttonStyle(.card)
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 6)
            }
        }
    }

    private func playInApp(video: FusionVideoItem) {
        playbackError = nil
        resolvingVideoId = video.id
        Task {
            let url = await FusionPlusDataService.resolvePlayableStreamURL(youtubeKey: video.key)
            await MainActor.run {
                resolvingVideoId = nil
                if let url {
                    onPlayStream(url)
                } else {
                    playbackError = "Could not resolve an in-app stream for \"\(video.name)\". Try another clip."
                }
            }
        }
    }

    // MARK: #6 Clickable Production Studios

    private func studiosSection(companies: [FusionTrackedCompany]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "building.2")
                    .foregroundStyle(.white.opacity(0.85))
                Text("Production Studios")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text("Select a studio to browse its catalog")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    ForEach(companies) { company in
                        Button {
                            selectedStudio = company
                        } label: {
                            HStack(spacing: 14) {
                                if let logoURL = company.logoURL {
                                    AsyncImage(url: logoURL) { phase in
                                        if case .success(let img) = phase {
                                            img.resizable()
                                                .scaledToFit()
                                                .frame(maxWidth: 96, maxHeight: 40)
                                                .colorInvert()
                                        }
                                    }
                                }
                                Text(company.name)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.white)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            .padding(.horizontal, 24)
                            .padding(.vertical, 18)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.white.opacity(0.16), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: #5 Parents Guide

    private func parentsGuideSection(guide: FusionParentsGuideData) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(.white.opacity(0.85))
                Text("Parents Guide")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)

                if let cert = guide.certificate {
                    Text("Rated \(cert)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.15), in: Capsule())
                }

                Spacer()

                Button {
                    showSpoilers.toggle()
                } label: {
                    Label(showSpoilers ? "Hide Spoilers" : "Show Spoilers", systemImage: showSpoilers ? "eye.slash" : "eye")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 20), GridItem(.flexible(), spacing: 20), GridItem(.flexible(), spacing: 20)], spacing: 20) {
                ForEach(guide.categories) { cat in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            expandedGuideCategory = (expandedGuideCategory == cat.id) ? nil : cat.id
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(cat.title)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Spacer()
                                Text(cat.severity)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(severityColor(cat.severity))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(severityColor(cat.severity).opacity(0.18), in: Capsule())
                            }

                            let visibleNotes = cat.items.filter { showSpoilers || !$0.isSpoiler }
                            if let first = visibleNotes.first {
                                Text(first.text)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.74))
                                    .lineLimit(expandedGuideCategory == cat.id ? 10 : 2)
                                    .multilineTextAlignment(.leading)
                            } else {
                                Text("No viewer advisories listed.")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                        }
                        .padding(22)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func severityColor(_ severity: String) -> Color {
        switch severity.lowercased() {
        case "severe": return .red
        case "moderate": return .orange
        case "mild": return .yellow
        default: return .green
        }
    }

    // MARK: #7 IMDb Reviews

    private func reviewsSection(items: [FusionReviewItem]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "text.quote")
                    .foregroundStyle(.white.opacity(0.85))
                Text(items.first?.source == "IMDb" ? "IMDb User Reviews" : "User Reviews")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text("\(items.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 26) {
                    ForEach(items) { review in
                        Button {
                            selectedReview = review
                        } label: {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text(review.author)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Spacer()
                                    if let rating = review.rating {
                                        HStack(spacing: 4) {
                                            Image(systemName: "star.fill")
                                                .foregroundStyle(.yellow)
                                            Text(String(format: "%.0f/10", rating))
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .background(Color.white.opacity(0.12), in: Capsule())
                                    }
                                }

                                if let heading = review.title, !heading.isEmpty {
                                    Text(heading)
                                        .font(.callout.weight(.bold))
                                        .foregroundStyle(.white.opacity(0.95))
                                        .lineLimit(1)
                                }

                                Text(review.isSpoiler && !showSpoilers ? "Spoiler warning — select to read full review." : review.content)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.74))
                                    .lineLimit(5)
                                    .multilineTextAlignment(.leading)

                                Spacer(minLength: 0)

                                HStack {
                                    Text(review.source)
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white.opacity(0.55))
                                    Spacer()
                                    if let date = review.dateText {
                                        Text(date)
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.5))
                                    }
                                }
                            }
                            .padding(24)
                            .frame(width: 480, height: 245, alignment: .topLeading)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: Empty State (Opened before viewing a title)

    private var emptyStateView: some View {
        VStack(spacing: 28) {
            Image(systemName: "sparkles.tv")
                .font(.system(size: 64))
                .foregroundStyle(.white)
            Text("Fusion+ Tweak Active")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(.white)
            Text("Open any Movie or TV Show inside Fusion first, then hold Play/Pause on your Siri Remote to open classified Trailers & Bonus videos, Parents Guide, Clickable Studios, and IMDb Reviews.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.78))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 880)

            HStack(spacing: 18) {
                statusPill("PublicMetaDB Ratings Fix", active: true)
                statusPill("Skip Intro Fallback", active: true)
                statusPill("Full Subtitle Filenames", active: true)
            }

            Button("Back to Fusion") {
                onDismiss()
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 12)
        }
        .padding(56)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private func statusPill(_ text: String, active: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(active ? Color.green : Color.gray)
                .frame(width: 10, height: 10)
            Text(text)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.1), in: Capsule())
    }

    // MARK: Data Loader

    private func loadAllExtras(for title: FusionTrackedTitle) async {
        isLoading = true
        videosByCategory = [:]
        parentsGuide = nil
        reviews = []

        var resolvedImdb = title.imdbId
        if resolvedImdb == nil {
            resolvedImdb = await FusionPlusURLProtocol.resolveImdbId(tmdbId: title.tmdbId, mediaType: title.mediaType)
        }

        async let videosTask = FusionPlusDataService.fetchClassifiedVideos(tmdbId: title.tmdbId, mediaType: title.mediaType)
        async let guideTask = FusionPlusDataService.fetchParentsGuide(imdbId: resolvedImdb)
        async let reviewsTask = FusionPlusDataService.fetchReviews(imdbId: resolvedImdb, tmdbId: title.tmdbId, mediaType: title.mediaType)

        let (vids, guide, revs) = await (videosTask, guideTask, reviewsTask)
        videosByCategory = vids
        parentsGuide = guide
        reviews = revs
        isLoading = false
    }
}

// MARK: - Studio Catalog Sheet

private struct FusionStudioCatalogSheet: View {
    let studio: FusionTrackedCompany
    let onSelectTitle: (FusionStudioTitleItem) -> Void
    let onClose: () -> Void

    @State private var items: [FusionStudioTitleItem] = []
    @State private var isLoading = true

    private let columns = [GridItem(.adaptive(minimum: 220, maximum: 250), spacing: 28)]

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.03, blue: 0.045).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("PRODUCTION STUDIO CATALOG")
                            .font(.caption.weight(.bold))
                            .tracking(1.4)
                            .foregroundStyle(.white.opacity(0.6))
                        Text(studio.name)
                            .font(.largeTitle.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Button("Close", action: onClose)
                        .buttonStyle(.borderedProminent)
                }

                if isLoading {
                    Spacer()
                    HStack {
                        Spacer()
                        ProgressView("Loading \(studio.name) titles...")
                        Spacer()
                    }
                    Spacer()
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVGrid(columns: columns, spacing: 32) {
                            ForEach(items) { item in
                                Button {
                                    onSelectTitle(item)
                                } label: {
                                    VStack(alignment: .leading, spacing: 10) {
                                        AsyncImage(url: item.posterURL) { phase in
                                            switch phase {
                                            case .success(let image):
                                                image.resizable().scaledToFill()
                                            default:
                                                Color.white.opacity(0.08)
                                            }
                                        }
                                        .frame(width: 220, height: 330)
                                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                                        Text(item.title)
                                            .font(.callout.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .frame(width: 220, alignment: .leading)

                                        HStack(spacing: 8) {
                                            if let year = item.year {
                                                Text(year).font(.caption).foregroundStyle(.white.opacity(0.6))
                                            }
                                            if let rating = item.rating, rating > 0 {
                                                Text(String(format: "★ %.1f", rating))
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.yellow)
                                            }
                                        }
                                    }
                                }
                                .buttonStyle(.card)
                            }
                        }
                        .padding(.vertical, 16)
                    }
                }
            }
            .padding(60)
        }
        .task {
            items = await FusionPlusDataService.fetchStudioCatalog(companyId: studio.id)
            isLoading = false
        }
    }
}

// MARK: - Full Review Reader Sheet

private struct FusionReviewReaderSheet: View {
    let review: FusionReviewItem
    let onClose: () -> Void

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.03, blue: 0.045).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(review.source) REVIEW · \(review.author)")
                            .font(.caption.weight(.bold))
                            .tracking(1.3)
                            .foregroundStyle(.white.opacity(0.65))
                        Text(review.title ?? "User Review")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    if let rating = review.rating {
                        Text(String(format: "★ %.0f / 10", rating))
                            .font(.headline)
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.12), in: Capsule())
                    }
                    Button("Close", action: onClose)
                        .buttonStyle(.borderedProminent)
                }

                ScrollView(.vertical) {
                    Text(review.content)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineSpacing(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(32)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
            }
            .padding(64)
        }
    }
}
