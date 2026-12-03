import Foundation

/// Artwork and a short description for a Steam app, for showing games in the app.
///
/// Artwork comes from Steam's own library cache (`appcache/librarycache/<appid>`) when
/// Steam has it, otherwise from Steam's public CDN. The description comes from the Steam
/// store's public `appdetails` endpoint and is cached in Threshold XR's data folder, so
/// each game is looked up once.
public struct SteamStoreInfo: Codable, Sendable, Hashable {
    public var appID: UInt32
    public var shortDescription: String?

    /// Steam's 460×215 header capsule: the local cached copy, else the CDN.
    public static func headerImage(appID: UInt32, context: DiscoveryContext) -> URL {
        let local = SteamLibrary.root(context: context)
            .appending(path: "appcache/librarycache/\(appID)/header.jpg")
        if FileProbe.exists(local) { return local }
        return URL(string: "https://cdn.akamai.steamstatic.com/steam/apps/\(appID)/header.jpg")!
    }

    static func cacheFile(appID: UInt32, context: DiscoveryContext) -> URL {
        context.home(SupportFolderMigration.folder).appending(path: "Cache/steam-store/\(appID).json")
    }

    /// The cached description, without touching the network.
    public static func cached(appID: UInt32, context: DiscoveryContext) -> SteamStoreInfo? {
        guard let data = try? Data(contentsOf: cacheFile(appID: appID, context: context)) else { return nil }
        return try? JSONDecoder().decode(SteamStoreInfo.self, from: data)
    }

    /// The cached description, or one fetched from the Steam store and cached.
    /// Returns nil when the store is unreachable; a later call tries again.
    public static func load(appID: UInt32, context: DiscoveryContext,
                            session: URLSession = .shared) async -> SteamStoreInfo? {
        if let cached = cached(appID: appID, context: context) { return cached }
        var components = URLComponents(string: "https://store.steampowered.com/api/appdetails")!
        components.queryItems = [URLQueryItem(name: "appids", value: String(appID)),
                                 URLQueryItem(name: "filters", value: "basic")]
        var request = URLRequest(url: components.url!, timeoutInterval: 15)
        request.setValue("ThresholdXR", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        let info = SteamStoreInfo(appID: appID, shortDescription: parseShortDescription(data, appID: appID))
        let file = cacheFile(appID: appID, context: context)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(info).write(to: file, options: .atomic)
        return info
    }

    /// `{"<appid>": {"success": true, "data": {"short_description": "…"}}}`. An app the
    /// store does not list (`success: false`) has no description.
    static func parseShortDescription(_ data: Data, appID: UInt32) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = root[String(appID)] as? [String: Any],
              entry["success"] as? Bool == true,
              let details = entry["data"] as? [String: Any],
              let text = details["short_description"] as? String
        else { return nil }
        let plain = decodeEntities(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? nil : plain
    }

    /// The store returns HTML-escaped text such as `&quot;` and `&amp;`.
    static func decodeEntities(_ text: String) -> String {
        var result = text
        for (entity, character) in [("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"),
                                    ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }
}
