import Foundation
import Testing
@testable import DiskScan

@Suite struct HiddenSpaceTests {
    /// Trimmed `diskutil apfs list -plist` output: an internal-disk container and an unrelated one.
    static let apfsList = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>Containers</key><array>
      <dict><key>Volumes</key><array>
        <dict><key>DeviceIdentifier</key><string>disk1s1</string><key>Name</key><string>iSCPreboot</string>
              <key>CapacityInUse</key><integer>6127616</integer><key>Roles</key><array/></dict>
      </array></dict>
      <dict><key>Volumes</key><array>
        <dict><key>DeviceIdentifier</key><string>disk3s1</string><key>Name</key><string>Macintosh HD</string>
              <key>CapacityInUse</key><integer>13760552960</integer><key>Roles</key><array><string>System</string></array></dict>
        <dict><key>DeviceIdentifier</key><string>disk3s2</string><key>Name</key><string>Preboot</string>
              <key>CapacityInUse</key><integer>9680121856</integer><key>Roles</key><array><string>Preboot</string></array></dict>
        <dict><key>DeviceIdentifier</key><string>disk3s5</string><key>Name</key><string>Data</string>
              <key>CapacityInUse</key><integer>1904186380288</integer><key>Roles</key><array><string>Data</string></array></dict>
        <dict><key>DeviceIdentifier</key><string>disk3s6</string><key>Name</key><string>VM</string>
              <key>CapacityInUse</key><integer>24576</integer><key>Roles</key><array><string>VM</string></array></dict>
      </array></dict>
    </array></dict></plist>
    """.utf8)

    @Test func findsTheOtherVolumesInTheSameContainer() {
        let parts = HiddenSpace.otherVolumes(apfsList: Self.apfsList, sharingContainerWith: "disk3s5")
        #expect(parts.map(\.title) == ["macOS", "Startup support", "Swap"])   // not iSCPreboot: another container
        #expect(parts.map(\.bytes) == [13_760_552_960, 9_680_121_856, 24_576])
        #expect(HiddenSpace.otherVolumes(apfsList: Self.apfsList, sharingContainerWith: "disk9s1").isEmpty)
        #expect(HiddenSpace.otherVolumes(apfsList: Data("not a plist".utf8), sharingContainerWith: "disk3s5").isEmpty)
    }

    @Test func volumeIdentifiers() {
        #expect(HiddenSpace.volumeIdentifier(device: "/dev/disk3s5") == "disk3s5")
        #expect(HiddenSpace.volumeIdentifier(device: "/dev/disk3s1s1") == "disk3s1")   // sealed system snapshot
        #expect(HiddenSpace.volumeIdentifier(device: "/dev/disk3") == nil)
        #expect(HiddenSpace.volumeIdentifier(device: "//user@server/share") == nil)
    }

    @Test func splitsKnownVolumesFirstThenTheRest() {
        let gb: UInt64 = 1_000_000_000
        let others = [HiddenSpace.Part(title: "Swap", detail: "", bytes: 24_576),
                      HiddenSpace.Part(title: "macOS", detail: "", bytes: 14 * gb)]
        let parts = HiddenSpace.split(50 * gb, others: others, snapshots: 2)
        #expect(parts.map(\.title) == ["macOS", "Swap", "Snapshots, unreadable folders and overhead"])
        #expect(parts.reduce(0) { $0 + $1.bytes } == 50 * gb)
        #expect(parts.last?.detail.contains("2 local snapshots") == true)
        // A volume bigger than what's left isn't listed (the numbers wouldn't add up); no tiny remainder.
        let small = HiddenSpace.split(10 * gb, others: others, snapshots: 0)
        #expect(small.map(\.title) == ["Swap", "Unreadable folders and file-system overhead"])
    }

    @Test func onlyForVolumeRoots() throws {
        let fx = try Fixture()
        #expect(HiddenSpace.measure(root: fx.root, scannedBytes: 0) == nil)   // a folder, not a volume
        let data = "/System/Volumes/Data"
        guard FileManager.default.fileExists(atPath: data) else { return }
        let space = try #require(HiddenSpace.measure(root: data, scannedBytes: 0))
        #expect(space.bytes == space.usedBytes)
        #expect(space.parts.contains { $0.title == "macOS" })   // the system volume shares the container
        #expect(space.parts.reduce(0) { $0 + $1.bytes } <= space.bytes)
    }
}
