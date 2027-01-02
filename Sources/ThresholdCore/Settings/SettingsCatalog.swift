import Foundation

/// The settings Threshold XR exposes. Monado entries are real options read by
/// the installed service (defaults from the Monado fork's source); the app
/// also checks each variable against the installed binary.
public enum SettingsCatalog {
    /// Every refresh rate a known headset offers. The Headset page lists only the connected one's.
    private static let refreshRates = Set(HeadsetModel.known.flatMap(\.refreshRates)).sorted()

    public static let monado: [SettingDescriptor] = [
        service(
            id: "monado.wireless",
            title: "Play over Wi-Fi",
            detail: "For a headset that runs the ALVR app, version 20.14.1, such as a Pico Neo 3 or a Quest. Your Mac sends it the picture. While this is on, headsets plugged into your Mac are not used.",
            group: "Wi-Fi",
            variable: "ALVR_ENABLE",
            type: .toggle,
            defaultValue: .bool(false)
        ),
        service(
            id: "monado.wirelessHeadsets",
            title: "Headsets that may connect",
            detail: "Their names in ALVR, with commas between them. If your Mac can't find one, add its address, as in 1234.client=192.168.1.5.",
            group: "Wi-Fi",
            variable: "ALVR_HEADSETS",
            type: .text,
            defaultValue: nil,
            isAdvanced: true,
            feature: .wireless
        ),
        service(
            id: "monado.wirelessRefreshRate",
            title: "Refresh rate",
            detail: "How many pictures a second your Mac sends. Faster is smoother but harder for games to keep up with. A headset without this rate uses its nearest.",
            group: "Wi-Fi Picture",
            variable: "ALVR_REFRESH_RATE",
            type: .choice(HeadsetModel.wireless.refreshRates.map { SettingChoice(.integer($0), "\($0) Hz") }),
            defaultValue: .integer(72),
            feature: .wireless
        ),
        service(
            id: "monado.wirelessBitrate",
            title: "Video quality",
            detail: "How much data each second of video may use. More looks better. Lower it if the picture stutters or breaks up.",
            group: "Wi-Fi Picture",
            variable: "ALVR_BITRATE_MBPS",
            type: .integer(range: 5...500, unit: "Mbit/s"),
            defaultValue: .integer(80),
            feature: .wireless
        ),
        service(
            id: "monado.wirelessWidth",
            title: "Picture width",
            detail: "For each eye.",
            group: "Wi-Fi Picture",
            variable: "ALVR_VIEW_WIDTH",
            type: .integer(range: 512...4096, unit: "pixels"),
            defaultValue: .integer(1824),
            isDeveloper: true,
            feature: .wireless
        ),
        service(
            id: "monado.wirelessHeight",
            title: "Picture height",
            detail: "For each eye.",
            group: "Wi-Fi Picture",
            variable: "ALVR_VIEW_HEIGHT",
            type: .integer(range: 512...4096, unit: "pixels"),
            defaultValue: .integer(1920),
            isDeveloper: true,
            feature: .wireless
        ),
        service(
            id: "monado.refreshRate",
            title: "Refresh rate",
            detail: "How many times a second the headset display updates. Faster is smoother but harder for games to keep up with.",
            group: "Display",
            variable: "XRT_MACOS_REFRESH_RATE_HZ",
            type: .choice([SettingChoice(.integer(0), "Headset default")] + refreshRates.map { SettingChoice(.integer($0), "\($0) Hz") }),
            defaultValue: .integer(0),
            feature: .display
        ),
        service(
            id: "monado.brightness",
            title: "Brightness",
            detail: "How bright the headset display is.",
            group: "Display",
            variable: "PSVR2_DEFAULT_BRIGHTNESS",
            type: .fraction(range: 0.1...1),
            defaultValue: .decimal(1),
            feature: .brightness
        ),
        service(
            id: "monado.renderScale",
            title: "Render resolution",
            detail: "How much detail Monado asks games to draw, compared with the display. Lower it if games struggle. Games started already keep the old value.",
            group: "Display",
            variable: "XRT_COMPOSITOR_SCALE_PERCENTAGE",
            type: .integer(range: 50...200, unit: "%"),
            defaultValue: .integer(140),
            isAdvanced: true
        ),
        service(
            id: "monado.tenBit",
            title: "10-bit colour",
            detail: "Send the headset more shades of each colour. Experimental.",
            group: "Display",
            variable: "XRT_MACOS_10BIT",
            type: .toggle,
            defaultValue: .bool(false),
            isAdvanced: true,
            feature: .display
        ),
        service(
            id: "monado.preventDisplaySleep",
            title: "Keep the Mac's display awake in VR",
            detail: "Stops macOS putting displays to sleep while a game is running in VR.",
            group: "Display",
            variable: "XRT_MACOS_PREVENT_DISPLAY_SLEEP",
            type: .toggle,
            defaultValue: .bool(true),
            isAdvanced: true
        ),
        service(
            id: "monado.passthroughBrightness",
            title: "Passthrough brightness",
            detail: "How bright the camera view is.",
            group: "Passthrough",
            variable: "XRT_MACOS_PASSTHROUGH_BRIGHTNESS_PERCENT",
            type: .integer(range: 50...300, unit: "%"),
            defaultValue: .integer(160),
            isAdvanced: true,
            feature: .passthrough
        ),
        service(
            id: "monado.playArea",
            title: "Show the play-area boundary",
            detail: "Shows the edge of your play area when you get close to it. Needs passthrough.",
            group: "Play Area",
            variable: "XRT_MACOS_PLAY_AREA",
            type: .toggle,
            defaultValue: .bool(false),
            feature: .playArea
        ),
        service(
            id: "monado.roomScanLive",
            title: "Show the room scan while setting up",
            detail: "Draws the surfaces the cameras find over passthrough while you set up the play area.",
            group: "Play Area",
            variable: "XRT_MACOS_ROOM_SCAN_LIVE",
            type: .toggle,
            defaultValue: .bool(false),
            isAdvanced: true,
            feature: .playArea
        ),
        service(
            id: "monado.floorEyeHeight",
            title: "Your eye height",
            detail: "Your standing eye height, about 11 cm less than your height. It sets the floor level when you start a game standing up. 0 turns this off.",
            group: "Floor & Recentring",
            variable: "XRT_FLOOR_EYE_HEIGHT_M",
            type: .decimal(range: 0...2.5, step: 0.01, unit: "m"),
            defaultValue: .decimal(0)
        ),
        service(
            id: "monado.floorAlign",
            title: "Centre on you when setting the floor",
            detail: "Also moves the middle of your play space to where you are, facing the way you face.",
            group: "Floor & Recentring",
            variable: "XRT_FLOOR_ALIGN",
            type: .toggle,
            defaultValue: .bool(true)
        ),
        service(
            id: "monado.stageRecenter",
            title: "Hold Options to recentre",
            detail: "Hold the right controller's Options button to recentre and set the floor again.",
            group: "Floor & Recentring",
            variable: "XRT_PSSENSE_STAGE_RECENTER",
            type: .toggle,
            defaultValue: .bool(true),
            feature: .trackedControllers
        ),
        service(
            id: "monado.stageRecenterHold",
            title: "Recentre hold time",
            detail: "How long to hold Options.",
            group: "Floor & Recentring",
            variable: "XRT_PSSENSE_STAGE_RECENTER_HOLD_MS",
            type: .integer(range: 200...5000, unit: "ms"),
            defaultValue: .integer(1000),
            isAdvanced: true,
            feature: .trackedControllers
        ),
        service(
            id: "monado.exitWhenIdle",
            title: "Stop when idle",
            detail: "Stops the VR service and releases the headset once every game has closed. It starts again by itself.",
            group: "VR Service",
            variable: "IPC_EXIT_WHEN_IDLE",
            type: .toggle,
            defaultValue: .bool(false),
            isAdvanced: true,
            page: .settings
        ),
        service(
            id: "monado.exitWhenIdleDelay",
            title: "Idle delay",
            detail: "How long the service waits with no games before it stops.",
            group: "VR Service",
            variable: "IPC_EXIT_WHEN_IDLE_DELAY_MS",
            type: .integer(range: 0...3_600_000, unit: "ms"),
            defaultValue: .integer(1_800_000),
            isAdvanced: true,
            page: .settings
        ),
        service(
            id: "monado.exitOnDisplayLoss",
            title: "Stop when the headset display disconnects",
            detail: "Stops the service when the headset's display goes away, so that it does not keep hold of the headset.",
            group: "VR Service",
            variable: "XRT_MACOS_EXIT_ON_DISPLAY_LOSS",
            type: .toggle,
            defaultValue: .bool(true),
            isAdvanced: true,
            page: .settings
        ),
        service(
            id: "monado.sense6DoF",
            title: "Track where the controllers are",
            detail: "Off, games only know which way the controllers point.",
            group: "Controllers",
            variable: "PSVR2_SENSE_6DOF",
            type: .toggle,
            defaultValue: .bool(false),
            isAdvanced: true,
            feature: .trackedControllers
        ),
        service(
            id: "monado.sense6DoFCalibration",
            title: "Controller calibration file",
            detail: "Unset uses this headset's calibration if there is one, else the starting calibration that comes with Monado.",
            group: "Controllers",
            variable: "PSVR2_SENSE_6DOF_CALIBRATION",
            type: .filePath(allowedExtensions: ["json"]),
            defaultValue: nil,
            isAdvanced: true,
            feature: .trackedControllers
        ),
        service(
            id: "monado.psvr2CameraStreams",
            title: "Headset camera streams",
            detail: "Part of Passthrough. The play area needs it too.",
            group: "Parts of combined settings",
            variable: "PSVR2_CAMERA_STREAMS",
            type: .toggle,
            defaultValue: .bool(false),
            isDeveloper: true,
            page: .settings,
            feature: .passthrough
        ),
        service(
            id: "monado.wsiPassthrough",
            title: "Camera view composition",
            detail: "Part of Passthrough. The play area needs it too.",
            group: "Parts of combined settings",
            variable: "XRT_MACOS_WSI_PASSTHROUGH",
            type: .toggle,
            defaultValue: .bool(false),
            isDeveloper: true,
            page: .settings,
            feature: .passthrough
        ),
        service(
            id: "monado.systemPassthrough",
            title: "Function-button passthrough",
            detail: "Part of Passthrough. Double-press the headset's function button for the camera view.",
            group: "Parts of combined settings",
            variable: "XRT_MACOS_SYSTEM_PASSTHROUGH",
            type: .toggle,
            defaultValue: .bool(false),
            isDeveloper: true,
            page: .settings,
            feature: .passthrough
        ),
        service(
            id: "monado.aswMode",
            title: "Half-rate mode",
            detail: "Part of Smooth motion. Automatic asks games for half the refresh rate only while they miss it.",
            group: "Parts of combined settings",
            variable: "U_PACING_APP_ASW_MODE",
            type: .choice([SettingChoice(.text("off"), "Off"), SettingChoice(.text("auto"), "Automatic"), SettingChoice(.text("force"), "Always")]),
            defaultValue: .text("off"),
            isDeveloper: true,
            page: .settings
        ),
        service(
            id: "monado.aswMotion",
            title: "Generated frames",
            detail: "Part of Smooth motion. Fills in the frames between a game's own from the movement in them.",
            group: "Parts of combined settings",
            variable: "XRT_COMPOSITOR_ASW_MOTION",
            type: .toggle,
            defaultValue: .bool(false),
            isDeveloper: true,
            page: .settings
        ),
        service(
            id: "monado.timingTrace",
            title: "Timing traces",
            detail: "Writes a record of every frame for diagnosis. Uses disk space during sessions.",
            group: "Diagnostics",
            variable: "PSVR2_TIMING_TRACE",
            type: .toggle,
            defaultValue: .bool(false),
            isDeveloper: true,
            page: .settings
        ),
    ]

    /// Settings that only work together, offered as one switch.
    public static let switches: [SettingSwitch] = [
        SettingSwitch(
            id: "smoothMotion",
            title: "Smooth motion when a game can't keep up",
            detail: "When a game misses the refresh rate, it runs at half and the frames between are filled in. This can cause faint smearing around moving things. Also called ASW.",
            group: "Display",
            feature: nil,
            on: ["monado.aswMode": .text("auto"), "monado.aswMotion": .bool(true)],
            off: ["monado.aswMode": .text("off"), "monado.aswMotion": .bool(false)]
        ),
        SettingSwitch(
            id: "wirelessSharper",
            title: "Sharper picture",
            detail: "Sends a bigger picture, which needs more from your Mac and your headset.",
            group: "Wi-Fi Picture",
            feature: .wireless,
            on: ["monado.wirelessWidth": .integer(2144), "monado.wirelessHeight": .integer(2240)],
            off: ["monado.wirelessWidth": .integer(1824), "monado.wirelessHeight": .integer(1920)]
        ),
        SettingSwitch(
            id: "passthrough",
            title: "Passthrough",
            detail: "Double-press the headset's function button to see your room through its cameras. Turning this off also hides the play-area boundary.",
            group: "Passthrough",
            feature: .passthrough,
            on: ["monado.psvr2CameraStreams": .bool(true), "monado.wsiPassthrough": .bool(true), "monado.systemPassthrough": .bool(true)],
            off: ["monado.psvr2CameraStreams": .bool(false), "monado.wsiPassthrough": .bool(false),
                  "monado.systemPassthrough": .bool(false), "monado.playArea": .bool(false)]
        ),
    ]

    private static func service(
        id: String, title: String, detail: String, group: String, variable: String, type: SettingType,
        defaultValue: SettingValue?, isAdvanced: Bool = false, isDeveloper: Bool = false,
        page: SettingPage = .headset, feature: HeadsetModel.Feature? = nil
    ) -> SettingDescriptor {
        SettingDescriptor(
            id: id, title: title, detail: detail, group: group, owner: .component(.monado),
            storage: .monadoServiceEnvironment(variable: variable), type: type, defaultValue: defaultValue,
            applyMode: .serviceReload, isAdvanced: isAdvanced, isDeveloper: isDeveloper, page: page, feature: feature)
    }

    public static let app: [SettingDescriptor] = [
        SettingDescriptor(
            id: AppPreferences.Key.automaticRuntimeQueries,
            title: "Follow what the VR service is doing",
            detail: "Reads the running games and devices while something is connected. Headset audio needs it to switch by itself.",
            group: "Monitoring",
            owner: .thresholdXR,
            storage: .appPreferences(key: AppPreferences.Key.automaticRuntimeQueries),
            type: .toggle,
            defaultValue: .bool(true),
            applyMode: .live
        ),
        SettingDescriptor(
            id: AppPreferences.Key.refreshInterval,
            title: "Status refresh interval",
            detail: "How often service status is checked while Threshold XR is open.",
            group: "Monitoring",
            owner: .thresholdXR,
            storage: .appPreferences(key: AppPreferences.Key.refreshInterval),
            type: .integer(range: 1...60, unit: "s"),
            defaultValue: .integer(3),
            applyMode: .live
        ),
        SettingDescriptor(
            id: AppPreferences.Key.workspaceRoot,
            title: "Developer workspace",
            detail: "Folder containing source checkouts and development builds, used to find components that are not installed elsewhere.",
            group: "Component discovery",
            owner: .thresholdXR,
            storage: .appPreferences(key: AppPreferences.Key.workspaceRoot),
            type: .directoryPath,
            defaultValue: .text("~/Code"),
            applyMode: .live,
            isDeveloper: true
        ),
        SettingDescriptor(
            id: AppPreferences.Key.windowsRigRoot,
            title: "Windows compatibility folder",
            detail: "Folder containing the Windows game runner, prefixes and Windows OpenVR runtimes.",
            group: "Component discovery",
            owner: .thresholdXR,
            storage: .appPreferences(key: AppPreferences.Key.windowsRigRoot),
            type: .directoryPath,
            defaultValue: .text("~/Windows"),
            applyMode: .live,
            isDeveloper: true
        ),
    ]

    public static var all: [SettingDescriptor] { app + monado }

    public static func descriptor(id: String) -> SettingDescriptor? { all.first { $0.id == id } }
}
