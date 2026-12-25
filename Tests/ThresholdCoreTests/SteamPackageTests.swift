import Foundation
import Testing
@testable import ThresholdCore

/// Writes Steam's `appcache/packageinfo.vdf`.
enum SteamPackages {
    static func file(_ packages: [(id: UInt32, billing: Int32, apps: [UInt32])], magic: UInt32 = 0x0656_5528) -> Data {
        func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
        func key(_ kind: UInt8, _ name: String) -> [UInt8] { [kind] + Array(name.utf8) + [0] }
        var bytes = le(magic) + le(UInt32(1))
        for package in packages {
            bytes += le(package.id) + [UInt8](repeating: 0xAB, count: magic == 0x0656_5528 ? 32 : 24)
            bytes += key(0, String(package.id)) + key(2, "packageid") + le(package.id) + key(2, "billingtype") + le(package.billing)
            bytes += key(0, "extended") + key(1, "note") + Array("text".utf8) + [0] + key(7, "token") + le(UInt64(9)) + [8]
            bytes += key(0, "appids")
            for (index, app) in package.apps.enumerated() { bytes += key(2, String(index)) + le(app) }
            bytes += [8, 8, 8]
        }
        return Data(bytes + le(UInt32.max))
    }
}

struct SteamPackageTests {
    static let steam = "Library/Application Support/Steam"

    @Test(arguments: [UInt32(0x0656_5527), 0x0656_5528])
    func readsTheAppsInEachPackage(magic: UInt32) throws {
        let data = SteamPackages.file([(10, 1, [220, 400]), (11, 10, []), (12, 12, [570])], magic: magic)
        #expect(try KeyValues.packageApps(data) == [10: [220, 400], 11: [], 12: [570]])
    }

    /// Package 17906 has hundreds of games with a dedicated server, for anyone to download.
    @Test func leavesOutPackagesEveryoneHas() throws {
        let data = SteamPackages.file([(0, 0, [7]), (17906, 0, [730, 108600]), (10, 1, [220])])
        #expect(try KeyValues.packageApps(data) == [10: [220]])
    }

    @Test func refusesFilesItCannotRead() {
        let data = SteamPackages.file([(10, 1, [220])])
        #expect(throws: KeyValueError.unsupportedPackageInfo(0x0656_5529)) {
            try KeyValues.packageApps(SteamPackages.file([], magic: 0x0656_5529))
        }
        for length in 0 ..< data.count { #expect(throws: (any Error).self) { try KeyValues.packageApps(data.prefix(length)) } }
    }

    @Test func addsBoughtGamesToTheLibraryAndSurvivesADamagedFile() throws {
        let home = try TemporaryDirectory()
        _ = try home.mkdir("\(Self.steam)/appcache/librarycache/220")
        let file = home.context().homeDirectory.appending(path: "\(Self.steam)/appcache/packageinfo.vdf")
        func library() -> SteamLibrary.LibraryAppIDs { SteamLibrary.libraryAppIDs(steam: SteamLibrary.root(context: home.context())) }
        #expect(library().all == [220])

        try SteamPackages.file([(10, 1, [620]), (17906, 0, [730])]).write(to: file)
        #expect(library().licensed == [620] && library().all == [220, 620])
        // Only a package names it and Steam says nothing about it, so it may be DLC.
        #expect(SteamLibrary.libraryApps(context: home.context()).map(\.appID) == [220])

        try Data("damaged".utf8).write(to: file)
        #expect(library().all == [220])
    }
}
