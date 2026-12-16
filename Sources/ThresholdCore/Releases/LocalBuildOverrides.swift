import Foundation
import MachO

/// Live build paths layered over the selected native stack.
public struct LocalBuildOverrides: Sendable {
    public enum Component: String, CaseIterable, Sendable {
        case monado, kosmickrisp, xrizer, questHost, alyxHost, zink, openXRLoader, vulkanLoader

        public var title: String {
            switch self {
            case .monado: "Monado"
            case .kosmickrisp: "KosmicKrisp"
            case .xrizer: "xrizer"
            case .questHost: "Quest host"
            case .alyxHost: "Alyx host"
            case .zink: "Zink"
            case .openXRLoader: "OpenXR loader"
            case .vulkanLoader: "Vulkan loader"
            }
        }

        public var choosesDirectory: Bool { self == .monado || self == .zink }

        public var prompt: String {
            switch self {
            case .monado: "Choose the Monado install prefix containing bin/monado-service and share/openxr/1/openxr_monado.json."
            case .kosmickrisp: "Choose the KosmicKrisp ICD JSON referencing the compiled Vulkan driver."
            case .xrizer: "Choose the compiled libxrizer.dylib."
            case .questHost: "Choose the compiled quest_host executable."
            case .alyxHost: "Choose the compiled alyx_host executable."
            case .zink: "Choose the Zink build directory containing src/egl/libEGL.dylib."
            case .openXRLoader: "Choose the compiled OpenXR loader dylib."
            case .vulkanLoader: "Choose the compiled Vulkan loader dylib."
            }
        }
    }

    static let key = "local_build_overrides"
    static let driverKey = "local_build_driver_environment"
    static let baseKey = "local_build_base"
    public typealias WindowsRole = NotProtonComponentStore.Role
    public internal(set) var windows: [WindowsRole: URL] = [:]
    public let baseID: String
    public let paths: [Component: URL]

    init(stack: LaunchStack) {
        baseID = stack.id
        guard case let .object(values)? = stack.extra[Self.key] else {
            paths = [:]
            return
        }
        paths = Dictionary(uniqueKeysWithValues: values.compactMap { name, value in
            guard let component = Component(rawValue: name), case let .string(path) = value else { return nil }
            return (component, URL(fileURLWithPath: path))
        })
    }

    static func baseStack(_ current: LaunchStack) throws -> LaunchStack {
        guard let saved = current.extra[baseKey] else { return current }
        return try JSONDecoder().decode(LaunchStack.self, from: JSONEncoder().encode(saved))
    }

    static func apply(_ paths: [Component: URL], to current: LaunchStack) throws -> LaunchStack {
        let base = try baseStack(current)
        if paths.isEmpty { return base }

        var stack = base
        for (component, url) in paths {
            let path = url.standardizedFileURL.path
            switch component {
            case .monado:
                let service = url.appending(path: "bin/monado-service")
                let manifest = url.appending(path: "share/openxr/1/openxr_monado.json")
                guard FileProbe.isExecutableFile(service),
                      let tag = try MonadoInstallation.embeddedBuildTag(binary: service, cpu: CPU_TYPE_ARM64, role: "Monado service") else {
                    throw ReleaseError.invalid(component.prompt)
                }
                stack.monadoBuildTag = tag
                stack.native.runtimeJSON = manifest.path
                stack.native.setSharedComponent("monado_client_manifest", path: manifest.path)
                stack.artifacts["monado/macos-arm64"] = path
                stack.extra["monado_service_snapshot"] = nil
                if tag != base.monadoBuildTag {
                    stack.extra["windows_xr"] = nil
                    stack.extra["steam_play"] = nil
                }
            case .kosmickrisp:
                guard StackActivation.usableVulkanICD(path) else { throw ReleaseError.invalid(component.prompt) }
                stack.native.setSharedComponent("kk_icd", path: path)
            case .questHost, .alyxHost:
                guard FileProbe.isExecutableFile(url) else { throw ReleaseError.invalid(component.prompt) }
                stack.native.guestComponents[component == .questHost ? "android" : "linux", default: [:]]["host"] = path
            case .zink:
                guard FileProbe.exists(url.appending(path: "src/egl/libEGL.dylib")) else { throw ReleaseError.invalid(component.prompt) }
                stack.native.guestComponents["android", default: [:]]["zink"] = path
            case .xrizer, .openXRLoader, .vulkanLoader:
                guard url.pathExtension == "dylib", FileManager.default.isReadableFile(atPath: path),
                      !FileProbe.isDirectory(url) else { throw ReleaseError.invalid(component.prompt) }
                let slot = switch component {
                case .xrizer: "xrizer"
                case .openXRLoader: "openxr_loader"
                default: "vulkan_loader"
                }
                if component == .xrizer, stack.native.guestComponents["linux"]?[slot] != nil {
                    stack.native.guestComponents["linux"]?[slot] = path
                } else {
                    stack.native.setSharedComponent(slot, path: path)
                }
            }
        }
        stack.extra[key] = .object(Dictionary(uniqueKeysWithValues: paths.map { ($0.key.rawValue, .string($0.value.standardizedFileURL.path)) }))
        stack.extra[driverKey] = current.extra[driverKey]
        stack.extra[baseKey] = try JSONDecoder().decode(StackJSON.self, from: JSONEncoder().encode(base))
        return stack
    }
}

private extension LaunchStack.Native {
    mutating func setSharedComponent(_ slot: String, path: String) {
        components[slot] = path
        for guest in Array(guestComponents.keys) where guestComponents[guest]?[slot] != nil {
            guestComponents[guest]?[slot] = path
        }
    }
}

extension LocalBuildOverrides {
    /// Probe known output layouts only. Recursing through source trees also finds
    /// debug symbols, archived installs and binaries for other architectures.
    public static func candidates(in context: DiscoveryContext) -> [Component: [URL]] {
        var results: [Component: [URL]] = [:]
        func add(_ component: Component, _ url: URL) {
            guard FileProbe.exists(url), !FileProbe.isDirectory(url) else { return }
            results[component, default: []].append(url)
        }
        let roots = ["threshold-runtime/build", "alyx-native/build", "alyx-native/workspace",
                     "mesa-fork/build", "monado-2/build", "OpenXR-SDK/build"].map(context.workspace)
        var outputs = roots + roots.flatMap(FileProbe.directoryContents).filter(FileProbe.isDirectory)
        outputs += ["xrizer/target", "xrizer/target/aarch64-apple-darwin"].map(context.workspace)
        let prefixes = FileProbe.directoryContents(context.home(".local")).filter { $0.lastPathComponent.hasPrefix("monado") }
        for dir in outputs + prefixes {
            if FileProbe.isExecutableFile(dir.appending(path: "bin/monado-service")),
               FileProbe.isExecutableFile(dir.appending(path: "bin/monado-service-xpc-control")),
               FileProbe.exists(dir.appending(path: "share/openxr/1/openxr_monado.json")) {
                results[.monado, default: []].append(dir)
            }
            for name in ["quest_host", "quest/quest_host", "quest-host/quest_host", "quest-package/quest_host", "bin/quest_host"] {
                let host = dir.appending(path: name)
                if FileProbe.isExecutableFile(host) { add(.questHost, host) }
            }
            for name in ["alyx_host", "bin/alyx_host"] {
                let host = dir.appending(path: name)
                if FileProbe.isExecutableFile(host) { add(.alyxHost, host) }
            }
            for mode in ["release", "debug"] {
                add(.xrizer, dir.appending(path: "\(mode)/libxrizer.dylib"))
            }
            for prefix in ["", "kk/", "kk-build/", "kk-alyx/"] {
                let icd = dir.appending(path: prefix + "src/kosmickrisp/vulkan/kosmickrisp_mesa_devenv_icd.aarch64.json")
                if StackActivation.usableVulkanICD(icd.path) { add(.kosmickrisp, icd) }
            }
            for zink in [dir, dir.appending(path: "zink"), dir.appending(path: "zink-build")] {
                if FileProbe.exists(zink.appending(path: "src/egl/libEGL.dylib")) {
                    results[.zink, default: []].append(zink)
                }
            }
            add(.openXRLoader, dir.appending(path: "src/loader/libopenxr_loader.dylib"))
            add(.openXRLoader, dir.appending(path: "lib/libopenxr_loader.dylib"))
            add(.vulkanLoader, dir.appending(path: "lib/libvulkan.1.dylib"))
        }
        return results.mapValues { urls in
            let dated: [(URL, Date)] = Set(urls).map { ($0, FileProbe.modificationDate($0) ?? Date.distantPast) }
            return dated.sorted { lhs, rhs in
                if lhs.1 == rhs.1 { return lhs.0.path < rhs.0.path }
                return lhs.1 > rhs.1
            }.map { $0.0 }
        }
    }
}
