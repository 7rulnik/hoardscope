import DiskScan
import Foundation

let usage = """
usage: dscan [path] [options]

  -j, --threads N     worker threads (default: \(ScanOptions.defaultThreads))
  -d, --depth N       tree depth to print (default: 1)
  -w, --width N       children shown per directory (default: 12)
  -n, --top N         largest files to list (default: 20)
  -r, --reclaimable   also measure bytes freed on delete (clone/snapshot aware)
  -x, --cross-mounts  descend into other mounted volumes
  -q, --quiet         print stats only
      --save FILE     write the scan to FILE (timed)
      --load FILE     read a saved scan instead of scanning (timed)
      --watch         print file-system events under path until interrupted
      --search TEXT   find names containing TEXT (timed), largest first
      --regenerable   list regenerable folders (node_modules, build output, caches) with totals
"""

var path = "."
var options = ScanOptions()
var depth = 1, width = 12, top = 20, quiet = false
var saveFile: String?, loadFile: String?, watch = false, searchText: String?, regenerable = false

var args = CommandLine.arguments.dropFirst()
@MainActor func intArg(_ flag: String) -> Int {
    guard let v = args.popFirst(), let n = Int(v) else { fail("\(flag) needs a number") }
    return n
}
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dscan: \(message)\n\n\(usage)\n".utf8))
    exit(2)
}
while let arg = args.popFirst() {
    switch arg {
    case "-j", "--threads": options.threads = intArg(arg)
    case "-d", "--depth": depth = intArg(arg)
    case "-w", "--width": width = intArg(arg)
    case "-n", "--top": top = intArg(arg)
    case "-r", "--reclaimable": options.reclaimableSizes = true
    case "-x", "--cross-mounts": options.crossMountPoints = true
    case "-q", "--quiet": quiet = true
    case "--save": saveFile = args.popFirst() ?? { fail("--save needs a file") }()
    case "--load": loadFile = args.popFirst() ?? { fail("--load needs a file") }()
    case "--watch": watch = true
    case "--regenerable": regenerable = true
    case "--search": searchText = args.popFirst() ?? { fail("--search needs text") }()
    case "-h", "--help": print(usage); exit(0)
    default:
        if arg.hasPrefix("-") { fail("unknown option \(arg)") }
        path = arg
    }
}

func bytes(_ b: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file) }
func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
func pad(_ s: String, _ n: Int) -> String { String(repeating: " ", count: max(0, n - s.count)) + s }

if watch {
    let root = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    print("watching \(root) (events since now; Ctrl-C to stop)")
    let watcher = TreeWatcher(path: root) { event in
        switch event {
        case .changed(let changes, let upTo):
            for c in changes { print("  \(c.recursive ? "recursive " : "")\(c.path)  (id \(upTo))") }
        case .historyDone: print("  [history done]")
        case .rescanNeeded: print("  [rescan needed]")
        }
        fflush(stdout)
    }
    if watcher == nil { fail("could not watch \(root)") }
    withExtendedLifetime(watcher) { dispatchMain() }
}

// Live progress on stderr while the scan runs.
let progress = ScanProgress()
let ticker: DispatchSourceTimer? = isatty(STDERR_FILENO) != 0 ? {
    let t = DispatchSource.makeTimerSource(queue: .global())
    t.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
    t.setEventHandler {
        let line = "\r\u{1B}[K  scanning… \(progress.entries.formatted()) entries, \(bytes(progress.bytes))"
        FileHandle.standardError.write(Data(line.utf8))
    }
    t.resume()
    return t
}() : nil

let tree: FileTree
do {
    if let loadFile {
        let started = ContinuousClock.now
        tree = try FileTree.read(from: URL(fileURLWithPath: loadFile))
        FileHandle.standardError.write(Data("loaded in \(ContinuousClock.now - started)\n".utf8))
    } else {
        tree = try Scanner.scan(path, options: options, progress: progress)
    }
    if let saveFile {
        let started = ContinuousClock.now
        try tree.write(to: URL(fileURLWithPath: saveFile))
        let size = (try? FileManager.default.attributesOfItem(atPath: saveFile)[.size] as? Int) ?? 0
        FileHandle.standardError.write(Data("saved \(bytes(UInt64(size))) in \(ContinuousClock.now - started)\n".utf8))
    }
} catch {
    ticker?.cancel()
    FileHandle.standardError.write(Data("\r\u{1B}[Kdscan: \(error)\n".utf8))
    exit(1)
}
ticker?.cancel()
if ticker != nil { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }

let s = tree.stats
let root = tree.root
var usage_ = rusage()
getrusage(RUSAGE_SELF, &usage_)
let scanTime = seconds(s.duration - s.finalizeDuration)

print(tree.rootPath)
print("  \(tree.nodeCount.formatted()) entries (\(s.items.formatted()) files, \(s.directories.formatted()) dirs)"
    + " · \(bytes(tree.size(root))) on disk · \(bytes(tree.logicalSize(root))) logical"
    + (tree.reclaimableSize(root).map { " · \(bytes($0)) reclaimable" } ?? ""))
print(String(format: "  scan %.2f s (%@ entries/s) · finalize %.2f s · %d threads",
             scanTime, Int(Double(tree.nodeCount) / max(scanTime, 0.001)).formatted() as NSString,
             seconds(s.finalizeDuration), options.threads))
print("  memory: tree \(bytes(UInt64(tree.memoryFootprint)))"
    + " (\(tree.memoryFootprint / max(1, tree.nodeCount)) B/entry) · peak RSS \(bytes(UInt64(usage_.ru_maxrss)))")
print("  skipped: \(s.mountPointsSkipped) mount points, \(s.firmlinksSkipped) firmlinks"
    + " · \(s.dataless) iCloud placeholders · \(s.hardLinkDuplicates) hard-link duplicates")
if !s.unreadable.isEmpty {
    print("  unreadable: \(s.unreadable.count.formatted()) (permission denied — Full Disk Access?)")
    for id in s.unreadable.prefix(5) { print("    \(tree.path(id))") }
    if s.unreadable.count > 5 { print("    …") }
}
if let hidden = HiddenSpace.measure(root: tree.rootPath, scannedBytes: tree.size(tree.root)) {
    print("  not visible to the scan: \(bytes(hidden.bytes)) of \(bytes(hidden.usedBytes)) used"
        + (hidden.purgeableBytes.map { " · \(bytes($0)) purgeable" } ?? ""))
    for part in hidden.parts { print("    \(pad(bytes(part.bytes), 10))  \(part.title)") }
}
if searchText != nil || regenerable {
    let query = searchText ?? ""
    let snapshot = tree.snapshot()
    _ = snapshot.search(query, regenerableOnly: regenerable)  // warm up (page in the tables)
    guard let r = snapshot.search(query, regenerableOnly: regenerable, limit: top) else { fail("empty search") }
    for g in r.groups {
        print("\(pad(bytes(g.bytes), 10))  \(g.folder.title) (\(g.count.formatted()))")
    }
    print("\nSearch \"\(query)\"\(regenerable ? " (regenerable)" : ""): \(r.totalMatches.formatted()) matches (\(r.nestedMatches.formatted()) more inside them)"
        + " · \(bytes(r.totalBytes)) · \(r.duration)")
    for id in r.matches { print("\(pad(bytes(tree.size(id)), 10))  \(tree.path(id))") }
    exit(0)
}
if quiet { exit(0) }

print("\nTree:")
@MainActor func printNode(_ id: NodeID, prefix: String, childPrefix: String, level: Int) {
    let total = max(1, tree.size(root))
    let pct = String(format: "%5.1f%%", Double(tree.size(id)) / Double(total) * 100)
    let name = id == root ? tree.rootPath : tree.name(id)
    let suffix = tree.isDirectory(id) ? "/" : ""
    print("\(pad(bytes(tree.size(id)), 10)) \(pct)  \(prefix)\(name)\(suffix)")
    guard level < depth, tree.isDirectory(id) else { return }
    let children = tree.children(id)
    let shown = children.prefix(width)
    for (i, child) in shown.enumerated() {
        let last = i == shown.count - 1 && children.count <= width
        printNode(child, prefix: childPrefix + (last ? "└─ " : "├─ "),
                  childPrefix: childPrefix + (last ? "   " : "│  "), level: level + 1)
    }
    if children.count > width {
        let rest = children.dropFirst(width).reduce(UInt64(0)) { $0 + tree.size($1) }
        print("\(pad(bytes(rest), 10))         \(childPrefix)└─ … \(children.count - width) more")
    }
}
printNode(root, prefix: "", childPrefix: "", level: 0)

if top > 0 {
    print("\nLargest files:")
    for id in tree.largestFiles(limit: top) {
        print("\(pad(bytes(tree.size(id)), 10))  \(tree.path(id))")
    }
}
