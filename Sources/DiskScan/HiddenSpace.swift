import Darwin
import Foundation

/// Space a scan of a whole volume can't account for: what the volume reports as used, minus what the
/// scan found in its files. On a Mac's startup disk that is mostly the other volumes sharing the APFS
/// container (the sealed system, Preboot, Recovery, swap), plus local snapshots, folders the scan
/// couldn't read, and the file system's own records.
public struct HiddenSpace: Sendable, Equatable {
    public struct Part: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable { case volume, remainder, server }
        public var id: String { title }
        public let title: String
        public let detail: String
        public let bytes: UInt64
        public var kind: Kind = .volume
    }

    /// Used space as Finder reports it (for APFS: the whole container).
    public let usedBytes: UInt64
    public let scannedBytes: UInt64
    /// Where the difference goes, largest first; empty when there is nothing worth showing.
    public let parts: [Part]
    /// Space macOS frees by itself when it needs room (snapshots, caches, downloaded iCloud files).
    /// Counted as used; some of it sits in scanned files, so it overlaps the scan.
    public let purgeableBytes: UInt64?
    /// Local (Time Machine or other) snapshots of the scanned volume, when known.
    public let snapshotCount: Int?

    public var bytes: UInt64 { usedBytes > scannedBytes ? usedBytes - scannedBytes : 0 }

    /// Differences smaller than this are noise (metadata, files changing while scanning).
    public static let threshold: UInt64 = 100_000_000

    /// Measures it for a scan of `root`, which must be a volume's mount point; nil for any other
    /// folder, or when the difference is too small to mention. Runs `diskutil`, so call it off the
    /// main thread.
    public static func measure(root: String, scannedBytes: UInt64) -> HiddenSpace? {
        var fs = statfs()
        guard statfs(root, &fs) == 0 else { return nil }
        let mountPoint = withUnsafeBytes(of: fs.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let device = withUnsafeBytes(of: fs.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let type = withUnsafeBytes(of: fs.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        guard mountPoint == root else { return nil }

        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey, .volumeIsLocalKey]
        guard let values = try? URL(fileURLWithPath: root).resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, let available = values.volumeAvailableCapacity else { return nil }
        let used = UInt64(max(0, total - available))
        guard used > scannedBytes, used - scannedBytes >= threshold else { return nil }
        let hidden = used - scannedBytes
        let important = values.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
        let purgeable = important.map { $0 > UInt64(available) ? $0 - UInt64(available) : 0 }

        if values.volumeIsLocal == false {
            return HiddenSpace(usedBytes: used, scannedBytes: scannedBytes, parts: [
                Part(title: "Elsewhere on the server",
                     detail: "The server counts other shares, its snapshots and other people’s files as used.",
                     bytes: hidden, kind: .server),
            ], purgeableBytes: nil, snapshotCount: nil)
        }

        var others: [Part] = []
        var snapshots: Int?
        if type == "apfs", let volume = volumeIdentifier(device: device) {
            if let list = run("/usr/sbin/diskutil", ["apfs", "list", "-plist"]) {
                others = otherVolumes(apfsList: list, sharingContainerWith: volume)
            }
            if let list = run("/usr/sbin/diskutil", ["apfs", "listSnapshots", volume, "-plist"]) {
                snapshots = snapshotCount(listSnapshots: list)
            }
        }
        return HiddenSpace(usedBytes: used, scannedBytes: scannedBytes,
                           parts: split(hidden, others: others, snapshots: snapshots),
                           purgeableBytes: purgeable, snapshotCount: snapshots)
    }

    /// The other volumes first (their sizes are known exactly), then the rest of the difference.
    static func split(_ hidden: UInt64, others: [Part], snapshots: Int?) -> [Part] {
        var parts: [Part] = []
        var left = hidden
        for part in others.sorted(by: { $0.bytes > $1.bytes }) where part.bytes > 0 && part.bytes <= left {
            parts.append(part)
            left -= part.bytes
        }
        guard left >= threshold else { return parts }
        if let snapshots, snapshots > 0 {
            let count = snapshots == 1 ? "1 local snapshot" : "\(snapshots) local snapshots"
            parts.append(Part(title: "Snapshots, unreadable folders and overhead",
                              detail: "Data kept by \(count) (deleted files they still hold come back when they "
                                  + "expire), folders the scan couldn’t read, and the file system’s own records.",
                              bytes: left, kind: .remainder))
        } else {
            parts.append(Part(title: "Unreadable folders and file-system overhead",
                              detail: "Folders the scan couldn’t read, and space the file system keeps for its own records.",
                              bytes: left, kind: .remainder))
        }
        return parts
    }

    /// `disk3s5` from `/dev/disk3s5`, and the volume (`disk3s1`) of a mounted snapshot (`/dev/disk3s1s1`).
    static func volumeIdentifier(device: String) -> String? {
        guard device.hasPrefix("/dev/disk") else { return nil }
        let name = device.dropFirst("/dev/".count)
        let pieces = name.dropFirst("disk".count).split(separator: "s", omittingEmptySubsequences: false)
        guard pieces.count >= 2, pieces.prefix(2).allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        return "disk\(pieces[0])s\(pieces[1])"
    }

    /// The other volumes in the APFS container that holds `volume`, from `diskutil apfs list -plist`.
    static func otherVolumes(apfsList: Data, sharingContainerWith volume: String) -> [Part] {
        guard let root = try? PropertyListSerialization.propertyList(from: apfsList, format: nil) as? [String: Any],
              let containers = root["Containers"] as? [[String: Any]] else { return [] }
        for container in containers {
            let volumes = container["Volumes"] as? [[String: Any]] ?? []
            guard volumes.contains(where: { $0["DeviceIdentifier"] as? String == volume }) else { continue }
            return volumes.compactMap { v -> Part? in
                guard let id = v["DeviceIdentifier"] as? String, id != volume,
                      let bytes = (v["CapacityInUse"] as? NSNumber)?.uint64Value else { return nil }
                let name = v["Name"] as? String ?? id
                let role = (v["Roles"] as? [String])?.first
                let (title, detail) = describe(role: role, name: name)
                return Part(title: title, detail: detail, bytes: bytes)
            }
        }
        return []
    }

    static func describe(role: String?, name: String) -> (String, String) {
        switch role {
        case "System": ("macOS", "The sealed, read-only system volume (\(name)). Its files appear under /System, but live here.")
        case "Preboot": ("Startup support", "Files the Mac needs before macOS starts (the Preboot volume).")
        case "Recovery": ("Recovery", "macOS Recovery, used to repair or reinstall macOS.")
        case "Update": ("Software updates", "Staging space for macOS updates.")
        case "VM": ("Swap", "Virtual memory: memory contents macOS moved to disk, and the sleep image.")
        default: (name, "Another volume sharing this disk’s space.")
        }
    }

    static func snapshotCount(listSnapshots: Data) -> Int? {
        guard let root = try? PropertyListSerialization.propertyList(from: listSnapshots, format: nil) as? [String: Any],
              let snapshots = root["Snapshots"] as? [Any] else { return nil }
        return snapshots.count
    }

    /// Output of a short-lived command, or nil if it fails.
    static func run(_ tool: String, _ arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
