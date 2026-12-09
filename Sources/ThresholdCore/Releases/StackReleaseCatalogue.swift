import Foundation

/// A tested stack published as a release of the threshold-xr repository (design §5.9).
/// The release carries only the stack file; component archives stay on their forks.
public struct PublishedStack: Identifiable, Sendable {
    public enum Channel: String, CaseIterable, Sendable {
        case stable, experimental
        public var title: String { self == .stable ? "Stable" : "Experimental" }
    }

    public var stack: ReleaseStack
    public var channel: Channel
    public var publishedAt: String?
    public var id: String { stack.id }
    public var tag: String { stack.id }
    /// The variant an experimental stack names, such as `foveation`; `nil` for a stack the channel follows.
    public var variant: String? {
        StackReleaseCatalogue.variant(stack.id, channel: channel).flatMap { $0.isEmpty ? nil : $0 }
    }
    public var page: URL { URL(string: "https://github.com/\(StackReleaseCatalogue.repository)/releases/tag/\(tag)")! }
}

public struct StackReleaseCheck: Sendable {
    public var channel: PublishedStack.Channel
    public var stack: PublishedStack?
    /// A failure, or a warning that a newer release was skipped because it was invalid.
    public var error: String?
}

/// Recent stacks on a channel, variants included, newest first.
public struct RecentStacks: Sendable {
    public var channel: PublishedStack.Channel
    public var stacks: [PublishedStack]
    /// Releases that were skipped because they were invalid, or why the listing failed.
    public var error: String?
}

public struct StackReleaseCatalogue: Sendable {
    public static let repository = "NikNakk/threshold-xr"
    static let assetName = "threshold-stack.json"

    private let downloader: any ReleaseDownloading
    public init(downloader: any ReleaseDownloading = GitHubReleaseDownloader(timeoutInterval: 30)) {
        self.downloader = downloader
    }

    /// `stack-<channel>-<yyyymmdd>`, optionally `-<n>` for a second release on the same day.
    /// These are the stacks a channel follows.
    static func isStackTag(_ tag: String, channel: PublishedStack.Channel) -> Bool {
        variant(tag, channel: channel) == ""
    }

    /// An experimental tag may name a variant before the date, `stack-experimental-foveation-20261209`:
    /// a lowercase letter, then up to 23 lowercase letters or digits. Variants are offered but never followed.
    /// Returns the variant, `""` for a plain tag, or `nil` for a tag outside the channel's pattern.
    static func variant(_ tag: String, channel: PublishedStack.Channel) -> String? {
        let prefix = "stack-\(channel.rawValue)-"
        guard tag.hasPrefix(prefix), ReleaseRepository.token(tag) else { return nil }
        var parts = tag.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
        let digits: (Substring) -> Bool = { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
        var variant = ""
        if channel == .experimental, let first = parts.first, let lead = first.utf8.first, (97...122).contains(lead) {
            guard first.count <= 24, first.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }) else {
                return nil
            }
            variant = String(first)
            parts.removeFirst()
        }
        guard (parts.count == 1 || parts.count == 2), parts[0].count == 8, parts.allSatisfy(digits) else { return nil }
        return variant
    }

    static func assetURL(tag: String) -> URL {
        URL(string: "https://github.com/\(repository)/releases/download/\(tag)/\(assetName)")!
    }

    /// The newest valid stack on a channel. Stable stacks must be full releases with recorded evidence.
    public func latest(_ channel: PublishedStack.Channel) async -> StackReleaseCheck {
        do {
            var failures: [String] = []
            for candidate in try await published(channel, variants: false).prefix(3) {
                do {
                    let stack = try await load(candidate, channel: channel)
                    return StackReleaseCheck(channel: channel,
                        stack: PublishedStack(stack: stack, channel: channel, publishedAt: candidate.publishedAt),
                        error: failures.isEmpty ? nil : "A newer stack release was skipped: " + failures.joined(separator: "; "))
                } catch { failures.append("\(candidate.tagName): \(error.localizedDescription)") }
            }
            return StackReleaseCheck(channel: channel, stack: nil,
                                     error: failures.isEmpty ? nil : failures.joined(separator: "; "))
        } catch {
            return StackReleaseCheck(channel: channel, stack: nil, error: error.localizedDescription)
        }
    }

    /// The newest valid stacks on a channel, variants included, to choose from.
    public func recent(_ channel: PublishedStack.Channel, limit: Int = 8) async -> RecentStacks {
        let candidates: [GitHubPublishedRelease]
        do { candidates = Array(try await published(channel, variants: true).prefix(limit)) } catch {
            return RecentStacks(channel: channel, stacks: [], error: error.localizedDescription)
        }
        let loaded = await withTaskGroup(of: (Int, Result<ReleaseStack, Error>).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    do { return (index, .success(try await load(candidate, channel: channel))) }
                    catch { return (index, .failure(error)) }
                }
            }
            return await group.reduce(into: [Int: Result<ReleaseStack, Error>]()) { $0[$1.0] = $1.1 }
        }
        var stacks: [PublishedStack] = []
        var failures: [String] = []
        for (index, candidate) in candidates.enumerated() {
            switch loaded[index] {
            case .success(let stack)?:
                stacks.append(PublishedStack(stack: stack, channel: channel, publishedAt: candidate.publishedAt))
            case .failure(let error)?: failures.append("\(candidate.tagName): \(error.localizedDescription)")
            case nil: break
            }
        }
        return RecentStacks(channel: channel, stacks: stacks,
                            error: failures.isEmpty ? nil : "Skipped: " + failures.joined(separator: "; "))
    }

    /// Published releases with this channel's tags, newest first. Stable stacks must be full releases.
    private func published(_ channel: PublishedStack.Channel, variants: Bool) async throws -> [GitHubPublishedRelease] {
        let listing = URL(string: "https://api.github.com/repos/\(Self.repository)/releases?per_page=30")!
        let releases = try JSONDecoder().decode([GitHubPublishedRelease].self,
                                                from: try await bytes(listing, limit: 4 * 1024 * 1024))
        return releases.filter {
            guard !$0.draft, let variant = Self.variant($0.tagName, channel: channel) else { return false }
            return (variants || variant.isEmpty) && (channel == .experimental || $0.prerelease != true)
        }.sorted { ($0.publishedAt ?? "") > ($1.publishedAt ?? "") }
    }

    private func load(_ release: GitHubPublishedRelease, channel: PublishedStack.Channel) async throws -> ReleaseStack {
        let data = try await bytes(Self.assetURL(tag: release.tagName), limit: 256 * 1024)
        let assets = release.assets.filter { $0.name == Self.assetName }
        guard assets.count == 1, let asset = assets.first, asset.state == "uploaded", asset.size == Int64(data.count),
              asset.digest == nil || asset.digest == "sha256:" + ReleaseRepository.digest(data) else {
            throw ReleaseError.invalid("The stack file is missing or does not match the release.")
        }
        let stack = try JSONDecoder().decode(ReleaseStack.self, from: data)
        try stack.validate()
        guard stack.id == release.tagName, stack.channel == channel.rawValue else {
            throw ReleaseError.invalid("The stack's ID or channel does not match its release tag.")
        }
        if channel == .stable {
            guard let evidence = stack.verified?.evidence, !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ReleaseError.invalid("A stable stack must record its hardware evidence.")
            }
        }
        return stack
    }

    private func bytes(_ url: URL, limit: Int64) async throws -> Data {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "threshold-stack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await downloader.download(url, to: temporary, maximumSize: limit)
        return try Data(contentsOf: temporary)
    }
}
