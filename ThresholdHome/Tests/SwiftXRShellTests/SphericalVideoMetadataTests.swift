import CoreGraphics
import Foundation
import Testing
@testable import SwiftXRShell

struct SphericalVideoMetadataTests {
    private func box(_ type: String, _ body: Data) -> Data {
        var data = Data()
        withUnsafeBytes(of: UInt32(body.count + 8).bigEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: Array(type.utf8))
        return data + body
    }

    private func u32(_ values: UInt32...) -> Data {
        var data = Data()
        for value in values { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        return data
    }

    private func videoTrack(entry: Data, trackBoxes: Data = Data()) -> Data {
        let handler = box("hdlr", u32(0, 0) + Data("vide".utf8) + u32(0, 0, 0) + Data([0]))
        let sampleEntry = box("hvc1", Data(count: 78) + entry)
        let stsd = box("stsd", u32(0, 1) + sampleEntry)
        let mdia = box("mdia", handler + box("minf", box("stbl", stsd)))
        return box("trak", mdia + trackBoxes)
    }

    private func equi(left: UInt32, right: UInt32) -> Data {
        box("sv3d", box("svhd", u32(0) + Data([0]))
            + box("proj", box("prhd", u32(0, 0, 0, 0)) + box("equi", u32(0, 0, 0, left, right))))
    }

    @Test func readsMonoEquirectangularV2() {
        let moov = videoTrack(entry: box("st3d", u32(0) + Data([0])) + equi(left: 0, right: 0))
        let metadata = SphericalVideoMetadata.parse(moov: moov)
        #expect(metadata.projectionMode == .equirect360)
        #expect(metadata.stereo == .mono)
        #expect(VideoProjectionMode.resolve(inputPath: "/clips/VID_00_001.mp4", youtubeEACHint: false,
                                            spherical: metadata) == .equirect360)
        #expect(VideoStereoLayout.resolve(inputPath: "/clips/VID_00_001.mp4", projectionMode: .equirect360,
                                          displaySize: CGSize(width: 7680, height: 3840), spherical: metadata) == .mono)
    }

    @Test func readsCroppedHalfSphereAsVR180() {
        let quarter = UInt32(1) << 30
        let moov = videoTrack(entry: box("st3d", u32(0) + Data([2])) + equi(left: quarter, right: quarter))
        let metadata = SphericalVideoMetadata.parse(moov: moov)
        #expect(metadata.projectionMode == .vr180Equirect)
        #expect(metadata.stereo == .sideBySide)
    }

    @Test func readsVersionOneXMP() {
        let uuid = Data([0xFF, 0xCC, 0x82, 0x63, 0xF8, 0x55, 0x4A, 0x93, 0x88, 0x14, 0x58, 0x7A, 0x02, 0x52, 0x1F, 0xDD])
        let xml = """
        <rdf:SphericalVideo><GSpherical:Spherical>true</GSpherical:Spherical>
        <GSpherical:ProjectionType>equirectangular</GSpherical:ProjectionType>
        <GSpherical:StereoMode>top-bottom</GSpherical:StereoMode></rdf:SphericalVideo>
        """
        let moov = videoTrack(entry: Data(), trackBoxes: box("uuid", uuid + Data(xml.utf8)))
        let metadata = SphericalVideoMetadata.parse(moov: moov)
        #expect(metadata.projectionMode == .equirect360)
        #expect(metadata.stereo == .topBottom)
    }

    @Test func leavesUnlabelledVideoToFilenameRules() {
        let metadata = SphericalVideoMetadata.parse(moov: videoTrack(entry: Data()))
        #expect(metadata.isEmpty)
        #expect(VideoProjectionMode.resolve(inputPath: "/clips/holiday.mp4", youtubeEACHint: false,
                                            spherical: metadata) == .flat)
    }

    @Test func detectsUnlabelledStereoFromAspect() {
        let size = CGSize(width: 5760, height: 5760)
        #expect(VideoStereoLayout.resolve(inputPath: "/a.mp4", projectionMode: .equirect360, displaySize: size) == .topBottom)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: "/tmp/threshold-validation-a1-full.mp4")))
    func readsInsta360StudioExport() throws {
        let url = URL(fileURLWithPath: "/tmp/threshold-validation-a1-full.mp4")
        let metadata = try #require(SphericalVideoMetadata.read(url: url))
        #expect(metadata.projectionMode == .equirect360)
        #expect(metadata.stereo == .mono)
        #expect(metadata.pose == .zero)
    }
}
