import Foundation
import Testing
@testable import ThresholdCore

@Suite("Setting descriptors")
struct SettingDescriptorTests {
    let eyeHeight = SettingsCatalog.monado.first { $0.id == "monado.floorEyeHeight" }!
    let refresh = SettingsCatalog.monado.first { $0.id == "monado.refreshRate" }!
    let align = SettingsCatalog.monado.first { $0.id == "monado.floorAlign" }!

    @Test func catalogMetadataIsComplete() {
        let ids = SettingsCatalog.all.map(\.id)
        #expect(Set(ids).count == ids.count, "setting ids are unique")
        for descriptor in SettingsCatalog.monado {
            #expect(descriptor.owner == .component(.monado))
            #expect(descriptor.environmentVariable != nil)
            #expect(descriptor.requiresServiceRestart, "Monado reads its environment once at startup")
            #expect(!descriptor.canChangeLive)
        }
        for descriptor in SettingsCatalog.app {
            #expect(descriptor.owner == .thresholdXR)
            #expect(descriptor.canChangeLive)
        }
    }

    @Test func validatesRangesAndChoices() {
        #expect(eyeHeight.validate(.decimal(1.72)) == nil)
        #expect(eyeHeight.validate(.decimal(3.5)) != nil)
        #expect(refresh.validate(.integer(120)) == nil)
        #expect(refresh.validate(.integer(75)) != nil)
        #expect(align.validate(.integer(1)) != nil)
    }

    @Test func encodesForMonadoEnvironmentParsers() {
        #expect(align.encodeForEnvironment(.bool(true)) == "1")
        #expect(align.encodeForEnvironment(.bool(false)) == "0")
        #expect(eyeHeight.encodeForEnvironment(.decimal(1.72)) == "1.72")
        #expect(eyeHeight.encodeForEnvironment(.decimal(2)) == "2")
        #expect(refresh.encodeForEnvironment(.integer(90)) == "90")
    }

    @Test func decodesEnvironmentValues() {
        #expect(align.decodeFromEnvironment("1") == .bool(true))
        #expect(align.decodeFromEnvironment("false") == .bool(false))
        #expect(align.decodeFromEnvironment("maybe") == nil)
        #expect(eyeHeight.decodeFromEnvironment("1.72") == .decimal(1.72))
        #expect(refresh.decodeFromEnvironment("120") == .integer(120))
    }
}

@Suite("Headset pages and combined settings")
struct HeadsetSettingsTests {
    /// The groups HeadsetView lists. A setting in any other group would not be shown anywhere.
    @Test func everyHeadsetSettingHasAPlace() {
        let shown: Set<String> = ["Display", "Passthrough", "Play Area", "Floor & Recentring", "Controllers", "Wi-Fi", "Wi-Fi Picture"]
        let groups = SettingsCatalog.monado.filter { $0.page == .headset }.map(\.group) + SettingsCatalog.switches.map(\.group)
        #expect(Set(groups).subtracting(shown).isEmpty)
    }

    @Test func switchesUseRealSettingsAndTheirValues() throws {
        for item in SettingsCatalog.switches {
            for (id, value) in item.on.merging(item.off, uniquingKeysWith: { on, _ in on }) {
                #expect(try #require(SettingsCatalog.descriptor(id: id)).validate(value) == nil)
            }
            #expect(Set(item.on.keys).isSubset(of: item.off.keys), "turning it off undoes everything turning it on did")
            #expect(item.state { item.on[$0] } == .on)
            #expect(item.state { item.off[$0] } == .off)
        }
        let passthrough = try #require(SettingsCatalog.switches.first { $0.id == "passthrough" })
        #expect(passthrough.state { .bool($0 == "monado.wsiPassthrough") } == .partly)
        #expect(passthrough.off["monado.playArea"] == .bool(false), "the boundary needs the cameras")
    }

    @Test func fractionsAreSavedAsMonadoReadsThem() throws {
        let brightness = try #require(SettingsCatalog.descriptor(id: "monado.brightness"))
        #expect(brightness.encodeForEnvironment(.decimal(0.65)) == "0.65")
        #expect(brightness.decodeFromEnvironment("0.65") == .decimal(0.65))
        #expect(brightness.validate(.decimal(0)) != nil, "a black display looks broken")
        #expect(brightness.validate(.decimal(1)) == nil)
    }

    @Test func aHeadsetWithoutAFeatureHidesItsSettings() throws {
        var plain = HeadsetModel.psvr2
        plain.features = []
        let passthrough = try #require(SettingsCatalog.switches.first { $0.id == "passthrough" })
        #expect(HeadsetModel.psvr2.has(passthrough.feature) && !plain.has(passthrough.feature))
        #expect(plain.has(nil), "settings every headset has stay")
        let brightness = try #require(SettingsCatalog.descriptor(id: "monado.brightness"))
        #expect(!HeadsetModel.picoNeo3Link.has(brightness.feature), "only the PS VR2's driver sets it")
        #expect(HeadsetModel.known.allSatisfy { !$0.refreshRates.isEmpty && !$0.usbProductIDs.isEmpty })
    }

    @Test func aHeadsetOverWiFiHasItsOwnPictureSettings() throws {
        let offer = try #require(SettingsCatalog.descriptor(id: "monado.wireless"))
        #expect(HeadsetModel.known.allSatisfy { $0.has(offer.feature) }, "anyone can turn it on")
        let usb = try #require(SettingsCatalog.descriptor(id: "monado.refreshRate"))
        let wireless = try #require(SettingsCatalog.descriptor(id: "monado.wirelessRefreshRate"))
        #expect(HeadsetModel.known.allSatisfy { $0.has(usb.feature) && !$0.has(wireless.feature) })
        #expect(!HeadsetModel.wireless.has(usb.feature) && HeadsetModel.wireless.has(wireless.feature))
        #expect(wireless.encodeForEnvironment(.integer(90)) == "90")
    }

    @Test func listsTheHeadsetsThatMayConnect() {
        var headsets = WirelessHeadsets(" 1234.client=192.168.1.5, 5678.client,")
        #expect(headsets.entries == ["1234.client=192.168.1.5", "5678.client"])
        #expect(headsets.allows("1234.client") && !headsets.allows("1234"))
        headsets.allow("5678.client")
        headsets.allow("9999.client")
        #expect(headsets.text == "1234.client=192.168.1.5,5678.client,9999.client")
        headsets.remove("1234.client=192.168.1.5")
        #expect(headsets.text == "5678.client,9999.client")
        for name in ["", "a,b.client", "a.client=10.0.0.1", "a b", "a\nb", "é.client", String(repeating: "a", count: 64)] {
            headsets.allow(name)
        }
        #expect(headsets.entries.count == 2, "a name from the network can't add anything else")
        #expect(WirelessHeadsets(nil).entries.isEmpty)
    }
}

@Suite("Monado settings store")
struct MonadoSettingsStoreTests {
    @Test func readsCurrentValuesAndInstalledSupport() throws {
        let home = try TemporaryDirectory()
        let agent = try makeMonadoInstall(in: home, environment: ["XRT_FLOOR_EYE_HEIGHT_M": "1.72", "XRT_FLOOR_ALIGN": "1"])
        let store = MonadoSettingsStore(agentURL: agent, backupDirectory: home.url.appending(path: "backups"))
        let install = MonadoInstallation.discover(context: home.context())
        let values = try store.read(loadedEnvironment: ["XRT_FLOOR_EYE_HEIGHT_M": "1.60", "XRT_FLOOR_ALIGN": "1"],
                                    serviceExecutable: install.serviceExecutable)

        let eye = try #require(values.first { $0.descriptor.id == "monado.floorEyeHeight" })
        #expect(eye.value == .decimal(1.72))
        #expect(eye.isPendingReload, "saved 1.72 but running with 1.60")
        #expect(eye.recognisedByInstalledService == true)

        let align = try #require(values.first { $0.descriptor.id == "monado.floorAlign" })
        #expect(!align.isPendingReload)

        let refresh = try #require(values.first { $0.descriptor.id == "monado.refreshRate" })
        #expect(!refresh.isSet)
        #expect(refresh.effectiveValue == .integer(0))
        #expect(refresh.recognisedByInstalledService == false, "the fake binary does not mention this variable")
    }

    @Test func writesOnlyChangedVariablesAndBacksUp() throws {
        let home = try TemporaryDirectory()
        let agent = try makeMonadoInstall(in: home, environment: [
            "XRT_FLOOR_EYE_HEIGHT_M": "1.72", "PSVR2_TIMING_TRACE": "1", "SOME_OTHER_TUNING": "keep-me",
        ])
        let original = try Data(contentsOf: agent)
        let store = MonadoSettingsStore(agentURL: agent, backupDirectory: home.url.appending(path: "backups"))

        var changes: [String: SettingValue?] = [
            "monado.floorEyeHeight": .decimal(1.8),
            "monado.refreshRate": .integer(120),
        ]
        changes["monado.timingTrace"] = .some(nil)  // reset → remove the variable
        let backup = try store.write(changes)

        #expect(try Data(contentsOf: backup) == original, "backup is the untouched original")
        let written = try LaunchAgentDefinition.load(from: agent)
        #expect(written.environment == ["XRT_FLOOR_EYE_HEIGHT_M": "1.8", "XRT_MACOS_REFRESH_RATE_HZ": "120", "SOME_OTHER_TUNING": "keep-me"])
        // Everything outside EnvironmentVariables is preserved.
        #expect(written.label == MonadoInstallation.serviceLabel)
        #expect(written.machServices == [MonadoInstallation.machServiceName])
        #expect(written.raw["CustomUnknownKey"] == .dictionary(["nested": .integer(42)]))
        #expect(written.raw["RunAtLoad"] == .bool(false))
    }

    @Test func rejectsInvalidValuesWithoutWriting() throws {
        let home = try TemporaryDirectory()
        let agent = try makeMonadoInstall(in: home, environment: ["XRT_FLOOR_EYE_HEIGHT_M": "1.72"])
        let original = try Data(contentsOf: agent)
        let store = MonadoSettingsStore(agentURL: agent, backupDirectory: home.url.appending(path: "backups"))
        #expect(throws: SettingsError.self) {
            try store.write(["monado.floorEyeHeight": .decimal(9)])
        }
        #expect(try Data(contentsOf: agent) == original)
    }

    @Test func refusesWhenFileChangedSinceRead() throws {
        let home = try TemporaryDirectory()
        let agent = try makeMonadoInstall(in: home)
        let store = MonadoSettingsStore(agentURL: agent, backupDirectory: home.url.appending(path: "backups"))
        #expect(throws: SettingsError.agentChangedOnDisk) {
            try store.write(["monado.floorAlign": .bool(false)], expectedModificationDate: Date(timeIntervalSince1970: 0))
        }
    }

    @Test func reportsMissingAgent() {
        let store = MonadoSettingsStore(agentURL: URL(fileURLWithPath: "/nonexistent/agent.plist"),
                                        backupDirectory: URL(fileURLWithPath: "/tmp"))
        #expect(throws: SettingsError.self) { try store.read() }
    }
}

@Suite("App preferences")
struct AppPreferencesTests {
    func makeDefaults() -> UserDefaults {
        temporaryDefaults()
    }

    @Test func usesDefaultsUntilSet() throws {
        let prefs = AppPreferences(defaults: makeDefaults())
        #expect(prefs.automaticRuntimeQueries)
        #expect(prefs.refreshInterval == 3)
        #expect(prefs.workspaceRoot == "~/Code")

        let interval = SettingsCatalog.app.first { $0.id == AppPreferences.Key.refreshInterval }!
        try prefs.set(.integer(10), for: interval)
        #expect(prefs.refreshInterval == 10)
        #expect(throws: SettingsError.self) { try prefs.set(.integer(0), for: interval) }
        try prefs.set(nil, for: interval)
        #expect(prefs.refreshInterval == 3)
    }

    @Test func storesPathOverrides() {
        let prefs = AppPreferences(defaults: makeDefaults())
        prefs.setPathOverride("~/builds/kk.json", for: .kosmicKrisp)
        prefs.setPathOverride("   ", for: .xrizer)
        #expect(prefs.pathOverrides == ["kosmickrisp": "~/builds/kk.json"])
        prefs.setPathOverride(nil, for: .kosmicKrisp)
        #expect(prefs.pathOverrides.isEmpty)
    }

    @Test func savesExternalComponentReferencesWithoutChangingTheBuild() throws {
        let home = try TemporaryDirectory()
        let binary = try home.write("dev/libxrizer.dylib", "developer build")
        let alias = home.url.appending(path: "xrizer.dylib")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: binary)
        let detected = ComponentStatus(id: .xrizer, state: .detected, version: "dev-42", location: alias.path)
        let registration = try #require(ExternalComponentRegistration(detected: detected, context: home.context()))
        let defaults = makeDefaults()
        let prefs = AppPreferences(defaults: defaults)
        #expect(prefs.externalComponentRegistrations.isEmpty)
        try prefs.setExternalComponentRegistrations([registration])

        let restored = try #require(AppPreferences(defaults: defaults).externalComponentRegistrations.first)
        #expect(restored.version == "dev-42")
        #expect(restored.path == binary.resolvingSymlinksInPath().path)
        #expect(restored.isAvailable)
        try prefs.setExternalComponentRegistrations([])
        #expect(prefs.externalComponentRegistrations.isEmpty)
        #expect(try String(contentsOf: binary, encoding: .utf8) == "developer build")
        try FileManager.default.removeItem(at: binary)
        #expect(!restored.isAvailable)
    }

    @Test func managedComponentsCannotBeRegisteredThroughAnAlias() throws {
        let home = try TemporaryDirectory()
        let binary = try home.write("Library/Application Support/Threshold XR/Components/xrizer/test/libxrizer.dylib", "managed")
        let alias = home.url.appending(path: "xrizer.dylib")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: binary)
        let detected = ComponentStatus(id: .xrizer, state: .detected, version: "test", location: alias.path)
        #expect(ExternalComponentRegistration(detected: detected, context: home.context()) == nil)
    }

    @Test func canRegisterMonadoBeforeItsLaunchAgentIsConfigured() throws {
        let home = try TemporaryDirectory()
        let service = try home.write("dev/monado/bin/monado-service", "build", executable: true)
        let prefix = home.url.appending(path: "dev/monado")
        var detected = ComponentStatus(id: .monado, state: .partial, version: "dev", location: prefix.path)
        #expect(ExternalComponentRegistration(detected: detected, context: home.context()) == nil)
        detected.artifacts = [.init(role: "Service", kind: .executable, url: service, source: .workspace)]
        #expect(ExternalComponentRegistration(detected: detected, context: home.context())?.path == prefix.resolvingSymlinksInPath().path)
    }

    @Test func monadoSettingsAreNotStoredInAppPreferences() {
        let prefs = AppPreferences(defaults: makeDefaults())
        #expect(throws: SettingsError.self) {
            try prefs.set(.bool(true), for: SettingsCatalog.monado[0])
        }
    }
}
