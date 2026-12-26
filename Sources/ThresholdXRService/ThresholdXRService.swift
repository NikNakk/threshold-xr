import Darwin
import Foundation
import ThresholdCore

@main
enum ThresholdXRService {
    static func main() async {
        do {
            let service = MonadoServicePresets(context: .current())
            var args = Array(CommandLine.arguments.dropFirst())
            guard !args.isEmpty else { throw Usage() }
            let action = args.removeFirst()
            if action == "dev" {
                exit(try await DeveloperCommands.run(args))
            }
            if action == "notproton" {
                exit(try await notProton(args))
            }
            if action == "native" {
                exit(try await native(args))
            }
            if action == "headset-audio" {
                exit(try headsetAudio(args))
            }
            if action == "status" && args.isEmpty {
                print(try service.current().title)
                return
            }
            if action == "restore-headset" && args.isEmpty {
                if let backup = try await service.exitSimulator() { print("Backup: \(backup.path)") }
                print(try service.current().title)
                return
            }
            guard let preset = MonadoServicePresets.Preset(rawValue: action),
                  preset == .simulator || args.isEmpty else { throw Usage() }
            var simulation = MonadoServicePresets.Simulation()
            while !args.isEmpty {
                let option = args.removeFirst()
                if option == "--rotate" {
                    simulation.rotate = true
                    continue
                }
                guard !args.isEmpty else { throw Usage() }
                let value = args.removeFirst()
                switch option {
                case "--pitch", "--yaw":
                    guard let angle = Double(value) else { throw Usage() }
                    if option == "--pitch" { simulation.pitch = angle }
                    else { simulation.yaw = angle }
                case "--size":
                    let size = value.split(separator: "x").compactMap { Int($0) }
                    guard size.count == 2 else { throw Usage() }
                    simulation.width = size[0]
                    simulation.height = size[1]
                default: throw Usage()
                }
            }
            if let backup = try await service.apply(preset, simulation: simulation) { print("Backup: \(backup.path)") }
            print(preset.title)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    /// Headset sound, through the running app.
    private static func headsetAudio(_ args: [String]) throws -> Int32 {
        if args == ["--help"] || args == ["-h"] {
            print(HeadsetAudioCommand.usage)
            return 0
        }
        let command = try HeadsetAudioCommand.parse(args)
        let report = try command.run(directory: DiscoveryContext.current().support("Headset Audio"))
        print(report.summary)
        guard let failure = command.failure(in: report) else { return 0 }
        FileHandle.standardError.write(Data((failure + "\n").utf8))
        return 1
    }

    /// Local Build Overrides → native components (the Monado service and its driver), without the app.
    private static func native(_ args: [String]) async throws -> Int32 {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let command: NativeOverrideCommand
        do {
            command = try NativeOverrideCommand.parse(args, directory: cwd, home: home)
        } catch let error as NativeOverrideCommand.UsageError where error.message == NativeOverrideCommand.usage {
            print(error.message)
            return args.contains("--help") || args.contains("-h") ? 0 : 2
        }
        let context = command.options.home.map {
            DiscoveryContext(homeDirectory: $0, userID: getuid(), environment: ProcessInfo.processInfo.environment)
        } ?? .current()
        return try await command.run(context: context, output: { text in
            FileHandle.standardOutput.write(Data(text.utf8))
        }, log: { text in
            FileHandle.standardError.write(Data(text.utf8))
        })
    }

    /// Local Build Overrides → Windows · NotProton, without the app.
    private static func notProton(_ args: [String]) async throws -> Int32 {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let command: NotProtonOverrideCommand
        do {
            command = try NotProtonOverrideCommand.parse(args, directory: cwd, home: home)
        } catch let error as NotProtonOverrideCommand.UsageError where error.message == NotProtonOverrideCommand.usage {
            print(error.message)
            return args.contains("--help") || args.contains("-h") ? 0 : 2
        }
        let context = command.options.home.map {
            DiscoveryContext(homeDirectory: $0, userID: getuid(), environment: ProcessInfo.processInfo.environment)
        } ?? .current()
        return try await command.run(context: context, output: { text in
            FileHandle.standardOutput.write(Data(text.utf8))
        }, log: { text in
            FileHandle.standardError.write(Data(text.utf8))
        })
    }

    private struct Usage: LocalizedError {
        var errorDescription: String? {
            "Usage: threshold-xr-service status | headset | headset-120 | developer | restore-headset | simulator [--rotate] [--pitch DEG] [--yaw DEG] [--size WxH] | headset-audio --help | native --help | notproton --help | dev --help"
        }
    }
}
