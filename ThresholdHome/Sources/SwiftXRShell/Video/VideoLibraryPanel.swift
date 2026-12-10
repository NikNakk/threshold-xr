import AppKit
import Foundation
import SwiftUI

@MainActor
enum VideoPanelMode: Equatable {
    case files
    /// The depth tracks on disk, with their sizes, to delete.
    case depthTracks
    case youtube
    case loading
    case controls
}

struct VideoFileEntry: Identifiable, Hashable {
    let path: String
    let name: String
    let isDirectory: Bool
    var id: String { path }
}

@MainActor
final class VideoLibraryModel: ObservableObject {
    @Published var mode: VideoPanelMode = .files
    @Published var currentDirectory = ""
    @Published var entries: [VideoFileEntry] = []
    @Published var selectionIndex = 0
    @Published var pageOffset = 0
    @Published var loadingText = "Opening media…"
    @Published var errorText: String?
    @Published var youtubeSnapshot: NSImage?
    @Published var youtubeStatus = "Loading YouTube VR…"
    @Published var depthPageOffset = 0
    /// The depth track whose Delete was pressed once; a second press deletes it.
    @Published var armedDepthDelete: String?
    private var disarmTask: Task<Void, Never>?

    let pageSize = 6
    var openMedia: ((String) -> Void)?
    var openYouTube: (() -> Void)?
    var requestHome: (() -> Void)?

    var visibleEntries: [VideoFileEntry] {
        guard !entries.isEmpty else { return [] }
        let start = min(max(pageOffset, 0), max(entries.count - 1, 0))
        let end = min(start + pageSize, entries.count)
        return Array(entries[start..<end])
    }

    func openInitialDirectory() {
        let fm = FileManager.default
        var start = fm.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: start.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            start = fm.homeDirectoryForCurrentUser
        }
        loadDirectory(start.path)
        mode = .files
    }

    func showFiles() {
        if currentDirectory.isEmpty { openInitialDirectory() }
        else { mode = .files; errorText = nil }
    }

    func showDepthTracks() {
        INSVDepthLibrary.shared.reloadTracks()
        depthPageOffset = 0
        armedDepthDelete = nil
        errorText = nil
        mode = .depthTracks
    }

    func pageDepthTracks(_ delta: Int) {
        let count = INSVDepthLibrary.shared.tracks.count
        depthPageOffset = min(max(depthPageOffset + delta * pageSize, 0), max(count - 1, 0) / pageSize * pageSize)
    }

    func deleteDepthTrack(_ hash: String) {
        disarmTask?.cancel()
        if armedDepthDelete == hash {
            armedDepthDelete = nil
            Task { await INSVDepthLibrary.shared.delete(hash: hash) }
        } else {
            armedDepthDelete = hash
            disarmTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self, self.armedDepthDelete == hash else { return }
                self.armedDepthDelete = nil
            }
        }
    }

    func showYouTube() {
        errorText = nil
        mode = .youtube
        openYouTube?()
    }

    func showLoading(_ text: String) { loadingText = text; errorText = nil; mode = .loading }
    func showControls() { errorText = nil; mode = .controls }
    func showError(_ message: String) { errorText = message; mode = .files }
    func setYouTubeSnapshot(_ image: NSImage?) { youtubeSnapshot = image }
    func setYouTubeStatus(_ value: String) { youtubeStatus = value }

    func loadDirectory(_ path: String) {
        let fm = FileManager.default
        let expanded = NSString(string: path).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue else {
            showError("Folder is not available: \(expanded)")
            return
        }

        do {
            let names = try fm.contentsOfDirectory(atPath: expanded)
            var directories: [VideoFileEntry] = []
            var files: [VideoFileEntry] = []

            for name in names where !name.hasPrefix(".") {
                let fullPath = URL(fileURLWithPath: expanded).appendingPathComponent(name).path
                var childIsDirectory: ObjCBool = false
                guard fm.fileExists(atPath: fullPath, isDirectory: &childIsDirectory) else { continue }

                if childIsDirectory.boolValue {
                    directories.append(.init(path: fullPath, name: name, isDirectory: true))
                } else {
                    let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
                    if ["mp4", "m4v", "mov", "insv"].contains(ext) {
                        files.append(.init(path: fullPath, name: name, isDirectory: false))
                    }
                }
            }

            let comparison: (VideoFileEntry, VideoFileEntry) -> Bool = {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            directories.sort(by: comparison)
            files.sort(by: comparison)

            var result: [VideoFileEntry] = []
            let url = URL(fileURLWithPath: expanded)
            let parent = url.deletingLastPathComponent().path
            if parent != expanded && !parent.isEmpty {
                result.append(.init(path: parent, name: "..", isDirectory: true))
            }
            result.append(contentsOf: directories)
            result.append(contentsOf: files)

            currentDirectory = expanded
            entries = result
            INSVDepthLibrary.shared.refresh(files.map(\.path))
            selectionIndex = 0
            pageOffset = 0
            errorText = nil
        } catch {
            showError("Could not read \(expanded): \(error.localizedDescription)")
        }
    }

    func activate(_ entry: VideoFileEntry) {
        if entry.isDirectory { loadDirectory(entry.path) }
        else { openMedia?(entry.path) }
    }

    func activateSelection() {
        guard entries.indices.contains(selectionIndex) else { return }
        activate(entries[selectionIndex])
    }

    func select(_ entry: VideoFileEntry) {
        if let index = entries.firstIndex(of: entry), index != selectionIndex {
            selectionIndex = index
            ensureSelectionVisible()
        }
    }

    func moveSelection(_ delta: Int) {
        guard !entries.isEmpty else { return }
        selectionIndex = min(max(selectionIndex + delta, 0), entries.count - 1)
        ensureSelectionVisible()
    }

    func page(_ delta: Int) {
        guard !entries.isEmpty else { return }
        selectionIndex = min(max(selectionIndex + delta * pageSize, 0), entries.count - 1)
        ensureSelectionVisible()
    }

    func openDrives() { loadDirectory("/Volumes") }

    private func ensureSelectionVisible() {
        if selectionIndex < pageOffset { pageOffset = selectionIndex }
        else if selectionIndex >= pageOffset + pageSize {
            pageOffset = max(selectionIndex - pageSize + 1, 0)
        }
    }
}

@MainActor
struct VideoPlayerRootView: View {
    @ObservedObject var library: VideoLibraryModel
    @ObservedObject var controls: VideoControlsModel

    var body: some View {
        Group {
            switch library.mode {
            case .files: VideoFileBrowserView(model: library)
            case .depthTracks: VideoDepthTracksView(model: library)
            case .youtube: VideoYouTubeBrowserView(model: library)
            case .loading: VideoLoadingView(model: library)
            case .controls: VideoControlsView(model: controls)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }
}

@MainActor
private struct VideoFileBrowserView: View {
    @ObservedObject var model: VideoLibraryModel
    @ObservedObject private var depth = INSVDepthLibrary.shared

    /// Background depth for A1 originals: its state, and a button to queue a clip without playing it.
    @ViewBuilder private func depthControl(_ entry: VideoFileEntry) -> some View {
        if !entry.isDirectory, depth.isAvailable, INSVDepthLibrary.isDepthCandidate(entry.path) {
            let state = depth.state(for: entry.path)
            let canQueue = { switch state { case .none, .paused, .failed: true; default: false } }()
            Button { depth.enqueue(entry.path) } label: {
                Label(state == .none ? "Make depth" : { if case .paused = state { "Resume depth" } else { state.label ?? "" } }(),
                      systemImage: state == .ready ? "cube.fill" : canQueue ? "cube" : "hourglass")
                    .font(.system(size: 15, weight: .medium))
                    .frame(minWidth: 150, minHeight: 46)
            }
            .buttonStyle(.bordered)
            .tint(state == .ready ? .green : { if case .failed = state { Color.red } else { Color.white } }())
            .disabled(!canQueue)
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.black.opacity(0.90))
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(.white.opacity(0.18), lineWidth: 1.5)

            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Button { model.requestHome?() } label: {
                        Label("Home", systemImage: "house.fill")
                    }
                    .buttonStyle(.bordered)
                    Image(systemName: "folder.fill").foregroundStyle(.blue)
                    Text(URL(fileURLWithPath: model.currentDirectory).lastPathComponent.isEmpty
                         ? model.currentDirectory
                         : URL(fileURLWithPath: model.currentDirectory).lastPathComponent)
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                    Spacer()
                    Text(model.currentDirectory)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .frame(maxWidth: 460, alignment: .trailing)
                }

                if let errorText = model.errorText {
                    Text(errorText)
                        .foregroundStyle(.red)
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                VStack(spacing: 6) {
                    ForEach(model.visibleEntries) { entry in
                        let selected = model.entries.indices.contains(model.selectionIndex)
                            && model.entries[model.selectionIndex] == entry
                        Button {
                            model.select(entry)
                            model.activate(entry)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: entry.isDirectory
                                      ? (entry.name == ".." ? "arrow.uturn.left" : "folder.fill")
                                      : "film.fill")
                                    .frame(width: 28)
                                Text(entry.name).lineLimit(1)
                                Spacer()
                            }
                            .font(.system(size: 20, weight: .medium))
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(selected ? Color.accentColor.opacity(0.75) : .white.opacity(0.07))
                            )
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in if hovering { model.select(entry) } }
                        .overlay(alignment: .trailing) { depthControl(entry).padding(.trailing, 4) }
                    }

                    if model.visibleEntries.isEmpty {
                        Text("No supported videos in this folder")
                            .foregroundStyle(.white.opacity(0.65))
                            .font(.system(size: 20, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                }

                HStack(spacing: 10) {
                    Button { model.page(-1) } label: { Label("Page up", systemImage: "chevron.up") }
                    Button { model.page(1) } label: { Label("Page down", systemImage: "chevron.down") }
                    Button { model.openDrives() } label: { Label("Drives", systemImage: "externaldrive.fill") }
                    Button { model.showDepthTracks() } label: {
                        Label(depth.tracks.isEmpty ? "Depth tracks" : "Depth tracks (\(depth.totalBytes.depthSizeLabel))",
                              systemImage: "cube.fill")
                    }
                    Spacer()
                    Button { model.showYouTube() } label: { Label("YouTube", systemImage: "play.rectangle.fill") }
                        .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
            }
            .foregroundStyle(.white)
            .padding(24)
        }
        .padding(6)
    }
}

/// Every depth track on disk: its clip, how much is made, its size, and Delete (pressed twice).
@MainActor
private struct VideoDepthTracksView: View {
    @ObservedObject var model: VideoLibraryModel
    @ObservedObject private var depth = INSVDepthLibrary.shared

    var body: some View {
        let tracks = depth.tracks
        let start = min(model.depthPageOffset, max(tracks.count - 1, 0))
        let visible = tracks.isEmpty ? [] : Array(tracks[start..<min(start + model.pageSize, tracks.count)])
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.black.opacity(0.90))
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(.white.opacity(0.18), lineWidth: 1.5)

            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Button { model.showFiles() } label: { Label("Files", systemImage: "chevron.left") }
                        .buttonStyle(.bordered)
                    Image(systemName: "cube.fill").foregroundStyle(.blue)
                    Text("Depth tracks")
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                    Spacer()
                    Text("\(tracks.count) \(tracks.count == 1 ? "track" : "tracks") · \(depth.totalBytes.depthSizeLabel)")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))
                }

                VStack(spacing: 6) {
                    ForEach(visible) { track in row(track) }
                    if tracks.isEmpty {
                        Text("No depth tracks yet. Play an A1 clip and choose Generate depth.")
                            .foregroundStyle(.white.opacity(0.65))
                            .font(.system(size: 20, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                }

                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    Button { model.pageDepthTracks(-1) } label: { Label("Page up", systemImage: "chevron.up") }
                        .disabled(start == 0)
                    Button { model.pageDepthTracks(1) } label: { Label("Page down", systemImage: "chevron.down") }
                        .disabled(start + model.pageSize >= tracks.count)
                    Spacer()
                }
                .controlSize(.large)
            }
            .foregroundStyle(.white)
            .padding(24)
        }
        .padding(6)
    }

    private func row(_ track: INSVDepthLibrary.Track) -> some View {
        let state = track.clipPath.map { depth.state(for: $0) } ?? .none
        let armed = model.armedDepthDelete == track.hash
        return HStack(spacing: 12) {
            Image(systemName: track.complete ? "cube.fill" : "cube")
                .foregroundStyle(track.complete ? .green : .white)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name).lineLimit(1)
                    .font(.system(size: 20, weight: .medium))
                Text(status(track, state))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Spacer()
            Text(track.bytes.depthSizeLabel)
                .font(.system(size: 17, weight: .medium))
                .monospacedDigit()
            if case .paused = state, let clip = track.clipPath, track.clipAvailable {
                Button { depth.enqueue(clip) } label: { Label("Resume", systemImage: "play.fill") }
                    .buttonStyle(.bordered)
            } else if case .generating = state, let clip = track.clipPath {
                Button { depth.pause(clip) } label: { Label("Pause", systemImage: "pause.fill") }
                    .buttonStyle(.bordered)
            }
            Button(role: .destructive) { model.deleteDepthTrack(track.hash) } label: {
                Label(armed ? "Confirm delete" : "Delete", systemImage: "trash")
                    .frame(minWidth: 150)
            }
            .buttonStyle(.borderedProminent)
            .tint(armed ? .red : .gray)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.07)))
    }

    private func status(_ track: INSVDepthLibrary.Track, _ state: INSVDepthLibrary.State) -> String {
        var parts: [String] = []
        switch state {
        case let .generating(fraction, left):
            parts.append(String(format: "Generating %.0f%%", fraction * 100))
            if let left { parts.append("\(depthDurationLabel(left)) left") }
        case .queued, .hashing:
            parts.append("Queued")
        default:
            if track.complete { parts.append("Complete") }
            else { parts.append("Partial" + (track.fraction.map { String(format: " %.0f%%", $0 * 100) } ?? "")) }
        }
        if track.clipPath != nil, !track.clipAvailable { parts.append("clip not available") }
        else if let path = track.clipPath { parts.append(URL(fileURLWithPath: path).deletingLastPathComponent().path) }
        return parts.joined(separator: " · ")
    }
}

@MainActor
private struct VideoYouTubeBrowserView: View {
    @ObservedObject var model: VideoLibraryModel

    var body: some View {
        ZStack {
            Color.black
            if let snapshot = model.youtubeSnapshot {
                Image(nsImage: snapshot)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(red: 0.06, green: 0.06, blue: 0.06))
            } else {
                VStack(spacing: 16) {
                    ProgressView().controlSize(.large)
                    Text(model.youtubeStatus).font(.system(size: 26, weight: .semibold))
                }
                .foregroundStyle(.white)
            }

            VStack {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                        Text("Files")
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(.black.opacity(0.78), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 1))

                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                        Text("Back")
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(.black.opacity(0.78), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 1))

                    Spacer()
                }
                .font(.system(size: 15, weight: .semibold))
                .padding(.leading, 14)
                .padding(.top, 10)

                Spacer()

                HStack {
                    Spacer()
                    Text("Scroll / right stick • Click / Cross • Circle back")
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(.black.opacity(0.68), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 1))
                }
                .padding(.trailing, 14)
                .padding(.bottom, 10)
            }
            .foregroundStyle(.white)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        )
    }
}

@MainActor
private struct VideoLoadingView: View {
    @ObservedObject var model: VideoLibraryModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.black.opacity(0.92))
            VStack(spacing: 18) {
                ProgressView().controlSize(.large)
                Text(model.loadingText).font(.system(size: 28, weight: .semibold, design: .rounded))
                Text("The headset remains live while media is resolved and prepared.")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .foregroundStyle(.white)
        }
        .padding(6)
    }
}
