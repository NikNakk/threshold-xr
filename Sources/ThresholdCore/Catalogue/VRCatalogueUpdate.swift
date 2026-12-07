import CryptoKit
import Foundation

/// Keeps the VR catalogue current without a new app version: the app can download
/// `catalogue/catalogue.json` from the Threshold XR repository's `main` branch, where
/// every change has been reviewed in a pull request.
///
/// A small pointer on GitHub Pages (`catalogue/latest.json`, published by the
/// vr-catalogue-pages workflow) names the commit that last changed the catalogue, with
/// the file's SHA-256 and size. Neither request uses GitHub's rate-limited API. The
/// catalogue is downloaded at that commit from raw.githubusercontent.com and used only
/// if its hash and size match the pointer and it decodes as the catalogue schema with a
/// plausible number of games; otherwise the copy the app shipped with stays in use. No identifiers are sent. Of the two copies, the one from
/// the later commit is used, so an app update with a newer catalogue is never hidden
/// by an older download.
///
/// If the catalogue ever drives downloads or installs (the reserved `install` recipes),
/// a downloaded copy must be signed and checked first: until then it only changes what
/// the page shows.
public enum VRCatalogueUpdate {
    public static let repository = "NikNakk/threshold-xr"
    /// Published by .github/workflows/vr-catalogue-pages.yml.
    public static let pointerURL = URL(string: "https://niknakk.github.io/threshold-xr/catalogue/latest.json")!
    static let pointerSchema = "threshold-xr/vr-catalogue-pointer-1"
    public static let branch = "main"
    public static let path = "catalogue/catalogue.json"
    /// The catalogue is under 1 MB; anything far larger is not one.
    public static let maxBytes = 16 * 1024 * 1024
    /// A catalogue with fewer games than this is taken to be truncated or broken.
    public static let minimumGames = 100
    /// How often the page checks by itself.
    public static let checkInterval: TimeInterval = 24 * 60 * 60

    /// The commit a catalogue copy comes from.
    public struct Version: Codable, Sendable, Hashable {
        public var commit: String
        /// ISO 8601, as git and GitHub give it.
        public var date: String

        public init(commit: String, date: String) {
            self.commit = commit
            self.date = date
        }

        public var parsedDate: Date? { ISO8601DateFormatter().date(from: date) }

        /// `2026-12-07`, for showing.
        public var day: String { parsedDate.map { CompatibilityRecord.day($0) } ?? String(date.prefix(10)) }

        public var shortCommit: String { String(commit.prefix(7)) }
    }

    /// Where the page's catalogue comes from.
    public enum Source: Sendable, Hashable {
        /// `THRESHOLD_VR_CATALOGUE`: never replaced by a download.
        case override(URL)
        case builtIn(URL, Version?)
        case downloaded(URL, Version)

        public var url: URL {
            switch self {
            case .override(let url), .builtIn(let url, _), .downloaded(let url, _): url
            }
        }

        public var version: Version? {
            switch self {
            case .override: nil
            case .builtIn(_, let version): version
            case .downloaded(_, let version): version
            }
        }
    }

    /// What `check` did.
    public enum Outcome: Sendable, Hashable {
        /// The catalogue in use is already the latest.
        case upToDate(Version)
        case updated(Version)
    }

    public struct UpdateError: LocalizedError {
        public var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Downloads over https. Tests replace it.
    public protocol Fetching: Sendable {
        func get(_ url: URL, accept: String) async throws -> Data
    }

    public struct URLSessionFetcher: Fetching {
        public init() {}

        public func get(_ url: URL, accept: String) async throws -> Data {
            guard url.scheme == "https" else { throw UpdateError("Only https downloads are allowed.") }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.setValue("ThresholdXR", forHTTPHeaderField: "User-Agent")
            request.setValue(accept, forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw UpdateError("GitHub did not answer.") }
            guard http.statusCode == 200 else {
                if http.statusCode == 403 || http.statusCode == 429 {
                    throw UpdateError("GitHub is limiting requests from this network. Try again later.")
                }
                if http.statusCode == 404, url == VRCatalogueUpdate.pointerURL {
                    throw UpdateError("No catalogue has been published for updates yet.")
                }
                throw UpdateError("GitHub answered with status \(http.statusCode).")
            }
            guard data.count <= VRCatalogueUpdate.maxBytes else { throw UpdateError("The download is too large to be the catalogue.") }
            return data
        }
    }

    // MARK: Files

    public static func downloadedURL(context: DiscoveryContext) -> URL {
        context.support("VR Catalogue/catalogue.json")
    }

    static func stateURL(context: DiscoveryContext) -> URL {
        context.support("VR Catalogue/catalogue-update.json")
    }

    /// The downloaded copy's commit and when the page last checked.
    struct State: Codable {
        var version: Version?
        var checked: Date?
    }

    static func state(context: DiscoveryContext) -> State {
        guard let data = try? Data(contentsOf: stateURL(context: context)) else { return State() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(State.self, from: data)) ?? State()
    }

    static func save(_ state: State, context: DiscoveryContext) throws {
        let url = stateURL(context: context)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
    }

    /// The commit the app's own copy comes from (`vr-catalogue-version.json`, written by
    /// scripts/make-app.zsh); nil for a build from uncommitted changes.
    public static func builtInVersion(bundle: Bundle = .main) -> Version? {
        guard let url = bundle.url(forResource: "vr-catalogue-version", withExtension: "json"),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(Version.self, from: data)
    }

    /// The catalogue to show: the override, else the newer of the download and the built-in copy.
    public static func source(context: DiscoveryContext, bundle: Bundle = .main) -> Source? {
        if let path = context.environment["THRESHOLD_VR_CATALOGUE"], !path.isEmpty {
            return .override(context.expand(path))
        }
        let builtIn = bundle.url(forResource: "vr-catalogue", withExtension: "json")
        let builtInVersion = builtInVersion(bundle: bundle)
        let downloaded = downloadedURL(context: context)
        if let version = state(context: context).version,
           FileManager.default.fileExists(atPath: downloaded.path),
           builtIn == nil || isNewer(version, than: builtInVersion) {
            return .downloaded(downloaded, version)
        }
        return builtIn.map { .builtIn($0, builtInVersion) }
    }

    /// Whether `candidate` is a later commit than `current`. A build from uncommitted
    /// changes (no version) is a developer's own catalogue and is not replaced.
    static func isNewer(_ candidate: Version, than current: Version?) -> Bool {
        guard let current else { return false }
        guard candidate.commit != current.commit else { return false }
        guard let new = candidate.parsedDate, let old = current.parsedDate else { return false }
        return new > old
    }

    /// Whether the page should check by itself now.
    public static func isDue(context: DiscoveryContext, now: Date = Date()) -> Bool {
        guard let checked = state(context: context).checked else { return true }
        return now.timeIntervalSince(checked) >= checkInterval || checked > now
    }

    // MARK: Checking

    /// Reads the published pointer and, if it names a newer commit than the catalogue in
    /// use, downloads that commit's copy, checks it against the pointer and keeps it. Throws, leaving everything as it was, when anything fails.
    public static func check(context: DiscoveryContext, bundle: Bundle = .main,
                             fetcher: Fetching = URLSessionFetcher(), now: Date = Date()) async throws -> Outcome {
        let inUse = source(context: context, bundle: bundle)
        switch inUse {
        case .override:
            throw UpdateError("THRESHOLD_VR_CATALOGUE is set, so the catalogue is not updated.")
        case .builtIn(_, nil):
            throw UpdateError("This build's catalogue has uncommitted changes, so it is not replaced.")
        default: break
        }
        var state = state(context: context)
        let pointer = try await latestPointer(fetcher: fetcher)
        let latest = pointer.version
        state.checked = now
        let current = inUse?.version
        // No catalogue at all (a build without one) takes any valid download.
        guard current == nil || isNewer(latest, than: current) else {
            try? save(state, context: context)
            return .upToDate(current ?? latest)
        }
        let data = try await fetcher.get(rawURL(commit: latest.commit), accept: "application/json")
        guard data.count == pointer.bytes, sha256(data) == pointer.sha256 else {
            throw UpdateError("The downloaded catalogue does not match the published one, so it was not used.")
        }
        _ = try validate(data)
        let destination = downloadedURL(context: context)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        state.version = latest
        try save(state, context: context)
        return .updated(latest)
    }

    /// Stops using a downloaded copy.
    public static func useBuiltIn(context: DiscoveryContext) throws {
        for url in [downloadedURL(context: context), stateURL(context: context)]
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    static func rawURL(commit: String) -> URL {
        URL(string: "https://raw.githubusercontent.com/\(repository)/\(commit)/\(path)")!
    }

    /// What `catalogue/latest.json` says.
    struct Pointer {
        var version: Version
        var sha256: String
        var bytes: Int
    }

    static func latestPointer(fetcher: Fetching) async throws -> Pointer {
        let data = try await fetcher.get(pointerURL, accept: "application/json")
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["schema"] as? String == pointerSchema
        else { throw UpdateError("The published catalogue pointer is not in a form this version of Threshold XR reads.") }
        guard object["catalogue_schema"] as? String == VRCatalogue.schema else {
            throw UpdateError("The latest catalogue needs a newer version of Threshold XR.")
        }
        guard object["path"] as? String == path,
              let commit = object["commit"] as? String, matches(commit, "^[0-9a-f]{40}$"),
              let date = object["date"] as? String, ISO8601DateFormatter().date(from: date) != nil,
              let hash = object["sha256"] as? String, matches(hash, "^[0-9a-f]{64}$"),
              let bytes = object["bytes"] as? Int, bytes > 0, bytes <= maxBytes
        else { throw UpdateError("The published catalogue pointer is incomplete.") }
        return Pointer(version: Version(commit: commit, date: date), sha256: hash, bytes: bytes)
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The download must be a catalogue this app reads, with a plausible number of games.
    static func validate(_ data: Data) throws -> VRCatalogue {
        let catalogue: VRCatalogue
        do {
            catalogue = try JSONDecoder().decode(VRCatalogue.self, from: data)
        } catch {
            throw UpdateError("The downloaded catalogue is not one this version of Threshold XR reads. Update the app to get newer catalogues.")
        }
        guard catalogue.games.count >= minimumGames else {
            throw UpdateError("The downloaded catalogue lists only \(catalogue.games.count) games, so it was not used.")
        }
        return catalogue
    }
}
