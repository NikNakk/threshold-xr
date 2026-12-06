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

    private struct Usage: LocalizedError {
        var errorDescription: String? {
            "Usage: threshold-xr-service status | headset | headset-120 | developer | restore-headset | simulator [--rotate] [--pitch DEG] [--yaw DEG] [--size WxH] | dev --help"
        }
    }
}
