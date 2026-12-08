@preconcurrency import AVFoundation
import AppKit
import Combine
import CoreMedia
import Foundation
import QuartzCore
import SwiftXR
import simd

@MainActor
final class ShellVideoMode {
    var onStatusChanged: (() -> Void)?
    var mouseCaptureEnabled = true {
        didSet { if !mouseCaptureEnabled { pointerCapture.stop() } }
    }
    var statusTitle: String {
        switch libraryModel.mode {
        case .files: return "Video library"
        case .depthTracks: return "Depth tracks"
        case .youtube: return "YouTube"
        case .loading: return "Opening video…"
        case .controls: return controlsModel.title
        }
    }
    var statusError: String? { libraryModel.errorText }

    private let session: XRSession
    private let swapchain: XRSwapchain
    private let onRequestHome: () -> Void
    private let trackedInput: ShellTrackedInput
    private var libraryObservation: AnyCancellable?

    private var mediaOpenTask: Task<Void, Never>?
    private var mediaOpenGeneration = 0
    private var depthAttachTask: Task<Void, Never>?
    private var depthObservations: [AnyCancellable] = []
    /// The library sidecar playback is using, so deleting it can detach it first.
    private var attachedLibrarySidecar: URL?
    /// Waits again for the playing clip's sidecar (after its track was deleted, to pick up a new one).
    private var reattachLibraryDepth: (() -> Void)?
    private var depthDeleteDisarm: Task<Void, Never>?

    private var source: VideoSource?
    private let insvPerformance = INSVPerformance()
    private var renderer: VideoRenderer?
    private var controller: VideoControllerInput
    private var ambisonic: AmbisonicAudio?

    private let controlsModel: VideoControlsModel
    private let libraryModel: VideoLibraryModel
    private let panel: XRSwiftUIPanel<VideoPlayerRootView>
    private let panelRenderer: VideoControlPanelRenderer
    private let pointerCapture: XRMacPointerCapture
    private let youtubeBrowser: YouTubeBrowserController

    private var panelVisible = true
    private var lastPanelActivity = Date()
    private let panelAutoHideSeconds: TimeInterval = 4
    private var lastYouTubeControllerUpdate = Date()
    private var playbackStarted = false
    private var lastControlsUpdate = Date.distantPast

    init(
        session: XRSession,
        swapchain: XRSwapchain,
        trackedInput: ShellTrackedInput,
        onRequestHome: @escaping () -> Void
    ) throws {
        self.session = session
        self.swapchain = swapchain
        self.trackedInput = trackedInput
        self.onRequestHome = onRequestHome
        controller = VideoControllerInput()

        let controls = VideoControlsModel(
            title: "SwiftXR Shell Video",
            projectionMode: .flat,
            stereoLayout: .mono
        )
        let library = VideoLibraryModel()
        let youtube = YouTubeBrowserController()

        let panel = try XRSwiftUIPanel(
            device: session.device,
            pointSize: CGSize(
                width: YouTubeBrowserController.width,
                height: YouTubeBrowserController.height
            ),
            scale: 1,
            interactionHandler: { _ in }
        ) {
            VideoPlayerRootView(library: library, controls: controls)
        }
        let panelRenderer = try VideoControlPanelRenderer(
            device: session.device,
            swapchain: swapchain,
            panelTexture: panel.texture
        )
        let pointerCapture = XRMacPointerCapture(panel: panel)

        self.controlsModel = controls
        self.libraryModel = library
        self.youtubeBrowser = youtube
        self.panel = panel
        self.panelRenderer = panelRenderer
        self.pointerCapture = pointerCapture
        panel.refreshesOnPointerMovement = false
        libraryObservation = library.objectWillChange.sink { [weak self, weak panel] _ in
            DispatchQueue.main.async { panel?.invalidate(); self?.onStatusChanged?() }
        }

        let depthLibrary = INSVDepthLibrary.shared
        depthObservations.append(depthLibrary.objectWillChange.sink { [weak panel] _ in
            DispatchQueue.main.async { panel?.invalidate() }
        })
        depthObservations.append(depthLibrary.willDelete.sink { [weak self] url in
            MainActor.assumeIsolated { self?.libraryDepthWillDelete(url) }
        })

        controls.commandHandler = { [weak self] command in
            guard let self else { return }
            do { try self.handle(command) }
            catch { self.showError(error) }
        }

        library.openMedia = { [weak self] input in self?.beginOpenMedia(input) }
        library.openYouTube = { [weak self] in self?.enterYouTubeBrowser() }
        library.requestHome = { [weak self] in self?.onRequestHome() }

        youtube.onSnapshot = { [weak self] image in
            self?.libraryModel.setYouTubeSnapshot(image)
            self?.panel.invalidate()
        }
        youtube.onStatus = { [weak self] status in
            self?.libraryModel.setYouTubeStatus(status)
            self?.panel.invalidate()
        }
        youtube.onLaunchURL = { [weak self] url in self?.beginOpenMedia(url) }

        panel.interaction.handler = { [weak self] event in
            self?.handlePanelInteraction(event)
        }
    }

    func activate() throws {
        libraryModel.openInitialDirectory()
        panelVisible = true
        panelRenderer.recenter()
        panel.interaction.movePointer(to: SIMD2<Float>(0.5, 0.5))
        panel.invalidate()
        try startPointerCaptureIfReady()
        print("[shell] Video active — Home button or Escape returns to launcher")
    }

    func deactivate() {
        mediaOpenGeneration += 1
        mediaOpenTask?.cancel()
        mediaOpenTask = nil
        youtubeBrowser.close()
        pointerCapture.stop()
        trackedInput.reset(interaction: panel.interaction)
        source?.pause()
        ambisonic?.pause()
        playbackStarted = false
    }

    func shutdown() {
        deactivate()
        youtubeBrowser.shutdown()
    }

    func renderFrame() throws {
        FrameTrace.shared?.entry = CACurrentMediaTime()
        if session.state != .focused {
            trackedInput.suspend(interaction: panel.interaction)
            pointerCapture.stop()
        }
        if pointerCapture.escapeRequested {
            onRequestHome()
            return
        }

        if source != nil && !playbackStarted && libraryModel.mode != .loading {
            try startPlayback()
            playbackStarted = true
        }

        if let failure = source?.failureDescription {
            source?.pause()
            source = nil
            renderer = nil
            ambisonic?.pause()
            ambisonic = nil
            libraryModel.showError(failure)
            panelVisible = true
            panel.invalidate()
        }

        if libraryModel.mode == .youtube {
            youtubeBrowser.tick()
        }

        updatePanelVisibility()
        updateControlsModelIfNeeded()
        let refreshStarted = CACurrentMediaTime()
        let refreshed = try panel.refreshIfNeeded()
        ShellDiagnostics.shared.recordPanelUpdate(seconds: CACurrentMediaTime() - refreshStarted, refreshed: refreshed)

        let videoFrame = try source?.latestFrame()
        let insv = source?.insv
        let insvFrame = insv?.latestFrame()
        let bodyRotation = insvFrame.flatMap { insv?.bodyRotation(for: $0.time) } ?? INSVMotion.identity
        let calibration = insv?.calibration
        let showSeams = insv?.seamOverlay ?? false
        let currentRenderer = renderer
        let presentation = panelPresentation(for: libraryModel.mode)
        var trackedCommands = TrackedPanelCommands()

        let frameStarted = CACurrentMediaTime()
        FrameTrace.shared?.beforeXR = frameStarted
        let xrFrame = try session.renderFrame(to: swapchain) {
            frame,
            texture,
            commandBuffer in

            FrameTrace.shared?.encodeStart = CACurrentMediaTime()
            ShellStageAnchor.shared.updateIfNeeded(from: frame)
            trackedCommands = try trackedInput.update(
                frame: frame, interaction: panel.interaction,
                model: ShellStageAnchor.shared.modelMatrix(
                    worldWidth: presentation.width,
                    textureAspect: Float(panel.texture.width) / Float(panel.texture.height),
                    distance: presentation.distance, verticalOffset: presentation.verticalOffset
                ),
                pointerEnabled: libraryModel.mode != .controls || panelVisible,
                faceButtonsSelect: libraryModel.mode != .controls,
                scrollEnabled: libraryModel.mode == .youtube
            )
            if trackedCommands.usesControllers || !trackedInput.isFocused {
                pointerCapture.stop()
            } else {
                try startPointerCaptureIfReady()
                pointerCapture.poll()
            }
            if trackedCommands.hasActivity && !trackedCommands.menu && !trackedCommands.home { notePanelActivity(redraw: false) }

            if let currentRenderer {
                try currentRenderer.encode(
                    frame: frame,
                    swapchainTexture: texture,
                    videoTexture: videoFrame?.texture,
                    insvFrame: insvFrame,
                    calibration: calibration,
                    bodyRotation: bodyRotation,
                    showSeams: showSeams,
                    seekGeneration: insv?.seekGeneration ?? 0,
                    commandBuffer: commandBuffer
                )
            }

            if insv != nil { insvPerformance.track(commandBuffer) }
            FrameTrace.shared?.gpu(commandBuffer)
            if libraryModel.mode != .controls || panelVisible {
                try panelRenderer.encode(
                    frame: frame,
                    swapchainTexture: texture,
                    panelTexture: panel.texture,
                    pointerPosition: panel.interaction.pointerPosition,
                    commandBuffer: commandBuffer,
                    clearBeforePanel: currentRenderer == nil,
                    worldWidth: presentation.width,
                    distance: presentation.distance,
                    verticalOffset: presentation.verticalOffset
                )
            }
            FrameTrace.shared?.encodeEnd = CACurrentMediaTime()
        }

        if let trace = FrameTrace.shared {
            trace.finish(frame: xrFrame, playing: insv?.isPlaying ?? false,
                         depth: xrFrame.shouldRender && (currentRenderer?.renderedINSVDepth ?? false))
        }
        if let insv {
            insvPerformance.record(startedAt: frameStarted, frame: xrFrame, decoder: insv.decoder,
                                   usedDepth: xrFrame.shouldRender && (currentRenderer?.renderedINSVDepth ?? false))
        }
        if trackedInput.isFocused {
            if trackedCommands.usesControllers { try applyTrackedCommands(trackedCommands) }
            else { try applyController(controller.poll()) }
        }

        if let ambisonic,
           xrFrame.trackingState.orientationValid,
           let view = xrFrame.views.first {
            ambisonic.updateHeadOrientation(
                from: view,
                sceneAnchor: renderer?.sceneAnchor
            )
        }
    }

    #if canImport(DepthReprojectionCore)
    /// Library depth for an opened A1 clip: attach its sidecar as soon as one exists, whether made
    /// earlier or started from the controls while it plays (within a few seconds of starting). Nothing
    /// starts by itself. Until then, and for frames not yet generated, playback shows direct video.
    private func attachLibraryDepth(_ insv: INSVPlayback, path: String, renderer: VideoRenderer, generation: Int) {
        let library = INSVDepthLibrary.shared
        guard INSVDepthLibrary.isDepthCandidate(path) else { return }
        library.noteOpened(path, duration: insv.duration.seconds)
        controlsModel.depthClip = path
        controlsModel.depthEstimate = INSVDepthLibrary.estimate(duration: insv.duration.seconds, frameInterval: insv.frameInterval)
        reattachLibraryDepth = { [weak self, weak insv, weak renderer] in
            guard let self, let insv, let renderer else { return }
            self.attachLibraryDepth(insv, path: path, renderer: renderer, generation: generation)
        }
        let device = session.device, format = swapchain.pixelFormat
        depthAttachTask?.cancel()
        depthAttachTask = Task { @MainActor [weak self, weak renderer] in
            guard let directory = try? await library.sidecarURL(forClip: path) else { return }
            let manifest = directory.appendingPathComponent("manifest.json")
            while !Task.isCancelled {
                guard let self, let renderer, generation == self.mediaOpenGeneration else { return }
                if FileManager.default.fileExists(atPath: manifest.path) {
                    do {
                        renderer.insvReprojection = try await INSVReprojectionPlayback.open(
                            directory: directory, source: insv, device: device, destinationFormat: format)
                        self.attachedLibrarySidecar = directory
                        print("[INSV] Attached background depth \(directory.lastPathComponent)")
                        return
                    } catch {
                        print("[INSV] Background depth not attached yet: \(error)")
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    #endif

    private func libraryDepthWillDelete(_ url: URL) {
        guard let attached = attachedLibrarySidecar, attached.standardizedFileURL == url.standardizedFileURL else { return }
        #if canImport(DepthReprojectionCore)
        renderer?.insvReprojection = nil
        #endif
        attachedLibrarySidecar = nil
        print("[INSV] Detached deleted depth \(url.lastPathComponent)")
        reattachLibraryDepth?()
    }

    func beginOpenMedia(_ input: String) {
        mediaOpenGeneration += 1
        let generation = mediaOpenGeneration
        mediaOpenTask?.cancel()
        depthAttachTask?.cancel()
        attachedLibrarySidecar = nil
        reattachLibraryDepth = nil
        controlsModel.depthClip = nil
        controlsModel.depthEstimate = nil
        controlsModel.depthDeleteArmed = false

        libraryModel.showLoading(input.hasPrefix("http") ? "Resolving YouTube video…" : "Opening video…")
        panelVisible = true
        panel.invalidate()
        youtubeBrowser.close()
        source?.pause()
        ambisonic?.pause()
        playbackStarted = false

        mediaOpenTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let progress: MediaInputProgressHandler = { [weak self] message in
                    Task { @MainActor [weak self] in
                        guard let self, generation == self.mediaOpenGeneration else { return }
                        self.libraryModel.showLoading(message)
                        self.panel.invalidate()
                    }
                }

                let resolved = try await Task.detached(priority: .userInitiated) {
                    try MediaInputResolver.resolve(input, progress: progress)
                }.value
                try Task.checkCancellation()
                guard generation == self.mediaOpenGeneration else { return }

                self.libraryModel.showLoading("Preparing playback…")
                self.panel.invalidate()

                let spherical = resolved.url.pathExtension.lowercased() == "insv"
                    ? nil : SphericalVideoMetadata.read(url: resolved.url)
                if let spherical, spherical.pose != .zero {
                    print("[video] Ignoring spherical pose (yaw, pitch, roll) \(spherical.pose)°")
                }
                let projectionMode = VideoProjectionMode.resolve(
                    inputPath: resolved.url.path,
                    youtubeEACHint: resolved.youtubeEACHint,
                    spherical: spherical
                )
                let newSource = try await VideoSource.open(
                    url: resolved.url,
                    device: self.session.device
                )
                try await newSource.waitUntilReady()
                try Task.checkCancellation()
                guard generation == self.mediaOpenGeneration else { return }

                let stereoLayout = VideoStereoLayout.resolve(
                    inputPath: resolved.url.path,
                    projectionMode: projectionMode,
                    displaySize: newSource.displaySize,
                    spherical: spherical
                )
                _ = VideoAudioRouting.routeToPSVR2(newSource.player)

                var newAmbisonic: AmbisonicAudio?
                if newSource.insv == nil, let sidecar = resolved.ambisonicURL {
                    do {
                        let spatial = try AmbisonicAudio(sidecarURL: sidecar)
                        spatial.setVolume(newSource.volume)
                        newSource.player.isMuted = true
                        newSource.player.automaticallyWaitsToMinimizeStalling = false
                        newAmbisonic = spatial
                    } catch {
                        fputs("[audio] AmbiX unavailable (\(error)); using stereo audio\n", stderr)
                        newSource.player.isMuted = false
                    }
                }

                let newRenderer = try VideoRenderer(
                    device: self.session.device,
                    swapchain: self.swapchain,
                    displaySize: newSource.displaySize,
                    projectionMode: projectionMode,
                    stereoLayout: stereoLayout
                )

                #if canImport(DepthReprojectionCore)
                if let insv = newSource.insv {
                    do {
                        newRenderer.insvReprojection = try await INSVReprojectionPlayback.openIfRequested(
                            source: insv, device: self.session.device, destinationFormat: self.swapchain.pixelFormat)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        print("[INSV] Shared reprojection unavailable: \(error)")
                    }
                    try Task.checkCancellation()
                    guard generation == self.mediaOpenGeneration else { return }
                    if newRenderer.insvReprojection == nil {
                        self.attachLibraryDepth(insv, path: resolved.url.path, renderer: newRenderer, generation: generation)
                    }
                }
                #endif

                self.source = newSource
                self.ambisonic = newAmbisonic
                self.renderer = newRenderer
                self.playbackStarted = false

                self.controlsModel.insvModes = newSource.insv?.availableModes ?? []
                self.controlsModel.insvStabilization = newSource.insv?.stabilization ?? .off
                self.controlsModel.insvSeamOverlay = false
                if let insv = newSource.insv, INSVPerformance.enabled { print(insv.metadata.report) }
                self.controlsModel.title = resolved.url.deletingPathExtension().lastPathComponent
                self.onStatusChanged?()
                _ = self.controlsModel.update(
                    isPlaying: false,
                    currentTime: 0,
                    duration: newSource.durationSeconds ?? 0,
                    volume: newSource.volume,
                    projectionMode: projectionMode,
                    stereoLayout: stereoLayout,
                    spatialAudioEnabled: newAmbisonic != nil
                )

                self.libraryModel.showControls()
                self.panelVisible = true
                self.lastPanelActivity = Date()
                self.panelRenderer.recenter()
                self.panel.interaction.movePointer(to: SIMD2<Float>(0.5, 0.5))
                self.panel.invalidate()

                try self.startPlayback()
                self.playbackStarted = true
            } catch is CancellationError {
                return
            } catch {
                guard generation == self.mediaOpenGeneration else { return }
                self.playbackStarted = self.source != nil
                self.libraryModel.showError((error as? LocalizedError)?.errorDescription ?? String(describing: error))
                self.panelVisible = true
                self.panelRenderer.recenter()
                self.panel.invalidate()
            }
        }
    }

    private func panelPresentation(for mode: VideoPanelMode) -> (
        width: Float,
        distance: Float,
        verticalOffset: Float
    ) {
        switch mode {
        case .youtube: return (2.85, 1.50, -0.03)
        case .files, .depthTracks: return (2.15, 1.50, -0.08)
        case .loading: return (2.00, 1.50, -0.08)
        case .controls: return (2.00, 1.50, -0.14)
        }
    }

    private func enterYouTubeBrowser() {
        libraryModel.mode = .youtube
        panelVisible = true
        lastPanelActivity = Date()
        panelRenderer.recenter()
        panel.interaction.movePointer(to: SIMD2<Float>(0.5, 0.5))
        panel.invalidate()
        youtubeBrowser.open()
    }

    private func leaveYouTubeToFiles() {
        youtubeBrowser.close()
        libraryModel.showFiles()
        panelVisible = true
        panelRenderer.recenter()
        panel.invalidate()
    }

    private func handlePanelInteraction(_ event: XRPanelInteractionEvent) {
        switch event {
        case .pointerMoved, .pointerMovedBy, .pointerExited:
            if !trackedInput.usesControllers { notePanelActivity(redraw: false) }
        default: notePanelActivity()
        }
        guard libraryModel.mode == .youtube else { return }

        switch event {
        case .pointerMoved, .pointerMovedBy:
            youtubeBrowser.pointerMoved()
        case .pointerUp(.primary):
            guard let point = panel.interaction.pointerPosition else { return }
            if point.y <= 0.075 && point.x <= 0.08 {
                leaveYouTubeToFiles()
            } else if point.y <= 0.075 && point.x <= 0.15 {
                if !youtubeBrowser.back() { leaveYouTubeToFiles() }
            } else {
                youtubeBrowser.click(at: point)
            }
        case let .scroll(delta): youtubeBrowser.scroll(delta)
        case .back:
            if !youtubeBrowser.back() { leaveYouTubeToFiles() }
        default: break
        }
    }

    private func startPlayback() throws {
        guard let source else { return }
        if let ambisonic {
            try ambisonic.startSynchronized(
                videoPlayer: source.player,
                mediaTimeSeconds: source.currentTimeSeconds
            )
        } else {
            source.play()
        }
    }

    private func handle(_ command: VideoControlCommand) throws {
        notePanelActivity()

        switch command {
        case .home:
            onRequestHome()
            return
        case .showFiles:
            youtubeBrowser.close()
            libraryModel.showFiles()
            panelVisible = true
            panelRenderer.recenter()
            panel.invalidate()
            return
        case .showYouTube:
            enterYouTubeBrowser()
            return
        case .generateDepth:
            if let clip = controlsModel.depthClip { INSVDepthLibrary.shared.enqueue(clip, first: true) }
            return
        case .pauseDepth:
            if let clip = controlsModel.depthClip { INSVDepthLibrary.shared.pause(clip) }
            return
        case .deleteDepth:
            guard let clip = controlsModel.depthClip else { return }
            depthDeleteDisarm?.cancel()
            if controlsModel.depthDeleteArmed {
                controlsModel.depthDeleteArmed = false
                Task { await INSVDepthLibrary.shared.delete(clip: clip) }
            } else {
                controlsModel.depthDeleteArmed = true
                depthDeleteDisarm = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled, let self else { return }
                    self.controlsModel.depthDeleteArmed = false
                    self.panel.invalidate()
                }
            }
            panel.invalidate()
            return
        default:
            break
        }

        guard let source, let renderer else { return }

        switch command {
        case .togglePlayback:
            if source.isPlaying {
                source.pause()
                ambisonic?.pause()
            } else {
                try startPlayback()
            }
        case let .seekBy(delta):
            try seek(to: source.currentTimeSeconds + delta)
        case let .seekTo(target):
            try seek(to: target)
        case let .setVolume(value):
            source.setVolume(value)
            ambisonic?.setVolume(value)
        case .recenter:
            ShellStageAnchor.shared.requestRecenter()
            renderer.recenter()
            panelRenderer.recenter()
        case let .setProjection(mode):
            renderer.setProjectionMode(mode)
            controlsModel.projectionMode = renderer.projectionMode
            controlsModel.stereoLayout = renderer.stereoLayout
            panel.invalidate()
        case let .setStabilization(mode):
            guard let insv = source.insv, insv.availableModes.contains(mode) else { return }
            insv.stabilization = mode
            controlsModel.insvStabilization = mode
            panel.invalidate()
        case .toggleINSVSeamOverlay:
            guard let insv = source.insv else { return }
            insv.seamOverlay.toggle()
            controlsModel.insvSeamOverlay = insv.seamOverlay
            panel.invalidate()
        case let .setStereoLayout(layout):
            renderer.setStereoLayout(layout)
            controlsModel.stereoLayout = renderer.stereoLayout
            panel.invalidate()
        case .showFiles, .showYouTube, .home, .generateDepth, .pauseDepth, .deleteDepth:
            break
        }
    }

    private func seek(to requestedTime: Double) throws {
        guard let source else { return }
        var target = max(0, requestedTime)
        if let duration = source.durationSeconds { target = min(target, duration) }

        if let ambisonic, source.isPlaying {
            try ambisonic.startSynchronized(
                videoPlayer: source.player,
                mediaTimeSeconds: target
            )
        } else {
            source.seek(to: target)
        }
    }

    private func applyController(_ controls: VideoControllerSnapshot) throws {
        switch libraryModel.mode {
        case .files:
            if controls.navY != 0 { libraryModel.moveSelection(controls.navY); panel.invalidate() }
            if controls.navX != 0 { libraryModel.page(controls.navX); panel.invalidate() }
            if controls.select { libraryModel.activateSelection(); panel.invalidate() }
            if controls.back || controls.menu { onRequestHome() }

        case .depthTracks:
            if controls.navX != 0 { libraryModel.pageDepthTracks(controls.navX); panel.invalidate() }
            if controls.back { libraryModel.showFiles(); panel.invalidate() }
            if controls.menu { onRequestHome() }

        case .youtube:
            let now = Date()
            let dt = min(max(now.timeIntervalSince(lastYouTubeControllerUpdate), 0), 0.05)
            lastYouTubeControllerUpdate = now
            let lx = controls.leftX
            let ly = controls.leftY
            let magnitude = sqrt(lx * lx + ly * ly)
            let deadZone: Float = 0.16
            if magnitude > deadZone && dt > 0 {
                let response = (min(magnitude, 1) - deadZone) / (1 - deadZone)
                let curved = pow(response, 1.45)
                let speed = Float(0.80 * dt) * curved
                panel.interaction.movePointer(
                    by: SIMD2(lx / magnitude * speed, -ly / magnitude * speed)
                )
            }
            if controls.navX != 0 || controls.navY != 0 {
                panel.interaction.movePointer(
                    by: SIMD2(Float(controls.navX) * 0.075, Float(controls.navY) * 0.10)
                )
            }
            if abs(controls.rightY) > 0.18, dt > 0 {
                youtubeBrowser.scroll(SIMD2(0, controls.rightY * Float(dt) * 4.0))
            }
            if controls.select, let point = panel.interaction.pointerPosition {
                youtubeBrowser.click(at: point)
            }
            if controls.back {
                if !youtubeBrowser.back() { leaveYouTubeToFiles() }
            }
            if controls.menu { onRequestHome() }

        case .loading:
            if controls.back || controls.menu { onRequestHome() }

        case .controls:
            if controls.menu {
                panelVisible.toggle()
                lastPanelActivity = Date()
                if panelVisible { panelRenderer.recenter() }
                panel.invalidate()
            }
            if controls.back { onRequestHome() }
            if controls.togglePlay { try handle(.togglePlayback) }
            if controls.seekSteps != 0 { try handle(.seekBy(Double(controls.seekSteps) * 10)) }
            if controls.volumeSteps != 0, let source {
                try handle(.setVolume(source.volume + Float(controls.volumeSteps) * 0.05))
            }
            if controls.recenter { try handle(.recenter) }

            let stickX = stickAfterDeadZone(controls.rightX)
            let stickY = stickAfterDeadZone(controls.rightY)
            if stickX != 0 || stickY != 0 {
                renderer?.tilt(
                    yawRadians: stickX * abs(stickX) * 0.010,
                    pitchRadians: -stickY * abs(stickY) * 0.010
                )
            }
        }
    }

    private func updateControlsModelIfNeeded() {
        guard
            Date().timeIntervalSince(lastControlsUpdate) >= 0.20,
            let source,
            let renderer
        else { return }

        lastControlsUpdate = Date()
        let changed = controlsModel.update(
            isPlaying: source.isPlaying,
            currentTime: source.currentTimeSeconds,
            duration: source.durationSeconds ?? 0,
            volume: source.volume,
            projectionMode: renderer.projectionMode,
            stereoLayout: renderer.stereoLayout,
            spatialAudioEnabled: ambisonic != nil
        )
        if changed, libraryModel.mode == .controls, panelVisible { panel.invalidate() }
    }

    private func applyTrackedCommands(_ commands: TrackedPanelCommands) throws {
        if commands.seekSteps != 0 { try handle(.seekBy(Double(commands.seekSteps) * 10)) }
        if commands.togglePlay && libraryModel.mode == .controls { try handle(.togglePlayback) }
        if commands.recenter {
            ShellStageAnchor.shared.requestRecenter()
            if renderer != nil { try handle(.recenter) }
        }
        if commands.back {
            if libraryModel.mode == .youtube {
                if !youtubeBrowser.back() { leaveYouTubeToFiles() }
            } else { onRequestHome() }
        }
        // PS (either Sense controller) leaves Video for Home, as it leaves
        // Desktop and Browser. Menu (Create) toggles the playback controls.
        if commands.home { onRequestHome() }
        if commands.menu {
            if libraryModel.mode == .controls {
                panelVisible.toggle()
                lastPanelActivity = Date()
                panel.invalidate()
            } else { onRequestHome() }
        }
    }

    private func notePanelActivity(redraw: Bool = true) {
        lastPanelActivity = Date()
        let wasVisible = panelVisible
        if libraryModel.mode == .controls { panelVisible = true }
        if redraw || !wasVisible { panel.invalidate() }
    }

    private func updatePanelVisibility() {
        guard libraryModel.mode == .controls else {
            panelVisible = true
            return
        }
        guard panelVisible, !controlsModel.isScrubbing else { return }
        if Date().timeIntervalSince(lastPanelActivity) >= panelAutoHideSeconds {
            panelVisible = false
        }
    }

    private func startPointerCaptureIfReady() throws {
        guard
            NSApplication.shared.isActive,
            mouseCaptureEnabled,
            !trackedInput.usesControllers,
            trackedInput.isFocused,
            session.isRunning,
            !pointerCapture.isCaptureRequested
        else { return }

        try pointerCapture.start()
        guard pointerCapture.isCaptured else {
            throw XRMacPointerCaptureError.applicationNotActive
        }
    }

    private func showError(_ error: Error) {
        fputs("swiftxr-shell video: \(error)\n", stderr)
        libraryModel.showError((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        panelVisible = true
        panel.invalidate()
    }

    private func stickAfterDeadZone(_ value: Float) -> Float {
        let deadZone: Float = 0.18
        guard abs(value) > deadZone else { return 0 }
        let scaled = (abs(value) - deadZone) / (1 - deadZone)
        return value.sign == .minus ? -scaled : scaled
    }
}
