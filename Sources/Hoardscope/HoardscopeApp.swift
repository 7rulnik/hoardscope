import AppKit
import Quartz
import SwiftUI

@main
struct HoardscopeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var model: ScanModel { appDelegate.model }

    var body: some Scene {
        Window("Hoardscope", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 820, minHeight: 480)
                .task { await LaunchOptions.apply(to: model) }
        }
        .defaultSize(width: 1180, height: 720)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Hoardscope") {
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: AboutPanel.credits])
                }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { appDelegate.updates.checkForUpdates() }
                    .disabled(!appDelegate.updates.canCheck)
                Toggle("Check for Updates Automatically", isOn: Bindable(appDelegate.updates).automaticallyChecks)
                    .disabled(!appDelegate.updates.isRunning)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Folder…") { model.chooseFolderAndScan() }
                    .keyboardShortcut("o")
                Button("Rescan") { model.rescan() }
                    .keyboardShortcut("r")
                    .disabled(model.target == nil || model.phase == .scanning)
                Button("Close Scan") { Task { await model.closeScan() } }
                    .disabled(model.phase != .ready)
            }
            CommandGroup(replacing: .undoRedo) {
                Button(model.undoTitle) { model.undo() }
                    .keyboardShortcut("z")
                    .disabled(!model.canUndo)
                Button(model.redoTitle) { model.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!model.canRedo)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button(model.selectedNodes.count > 1 ? "Move \(model.selectedNodes.count) Items to Trash" : "Move to Trash") {
                    model.moveSelectionToTrash()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(model.selectedNodes.isEmpty)
            }
            CommandGroup(before: .toolbar) {
                Picker("Sort By", selection: Bindable(model).sortOrder) {
                    Text("Size").tag(SortOrder.size).keyboardShortcut("1", modifiers: [.command, .control])
                    Text("Name").tag(SortOrder.name).keyboardShortcut("2", modifiers: [.command, .control])
                }
                Divider()
            }
            CommandMenu("Go") {
                Button("Quick Look") { model.toggleQuickLook() }
                    .keyboardShortcut("y")
                    .disabled(model.selectedNodes.isEmpty)
                Button("Open") { model.selectedNode.map(model.open) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                    .disabled(model.selectedNode == nil)
                Button("Reveal in Finder") { model.revealInFinder(model.selectedNodes) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.selectedNodes.isEmpty)
                Button(model.selectedNodes.count > 1 ? "Copy Paths" : "Copy Path") { model.copyPaths(model.selectedNodes) }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                    .disabled(model.selectedNodes.isEmpty)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @preconcurrency QLPreviewPanelDataSource,
    @preconcurrency QLPreviewPanelDelegate {
    let model = ScanModel()
    let updates = Updates()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // AppKit reads `-key value` pairs from the command line and opens any leftover argument as a
        // file; a launch that opens files gets no main window. Value-less flags like --regenerable
        // leave such leftovers, so launch options must not be taken as files.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run Hoardscope`) instead of an .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // Test runs (self-test, snapshots, scratch store) never check for updates or ask about it.
        if !LaunchOptions.isTestRun {
            updates.start()
            if CommandLine.arguments.contains("--check-updates-in-background") { updates.checkInBackground() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if let scratch = LaunchOptions.scratchStore {
            try? FileManager.default.removeItem(at: scratch)  // a test run leaves nothing behind
            return
        }
        model.saveNow()  // so the next launch reopens this scan instantly
    }

    // MARK: Quick Look — the app delegate is at the end of every responder chain, so the panel
    // finds its controller here wherever focus is.

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // These come from an NSObject category, so Swift sees them as nonisolated; AppKit calls them on main.
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = self
            panel.delegate = self
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { model.quickLookURLs.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let urls = model.quickLookURLs
        return index < urls.count ? urls[index] as NSURL : nil
    }

    /// Arrow keys pressed while the panel is in front move the selection in the columns, like Finder.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, [123, 124, 125, 126].contains(event.keyCode),
              let table = NSApp.windows.first(where: { $0 !== panel && $0.isVisible })?.firstResponder as? NSTableView
        else { return false }
        table.keyDown(with: event)
        return true
    }
}

/// Command-line options:
///   --scan <path>         start scanning a folder right away
///   --snapshot <png>      save a PNG of the window (after the scan, if any), then quit
///   --reveal-largest      (with --scan) select the largest file once the scan is done
///   --reveal <path>       (with --scan) select this item (relative to the scanned folder)
///   --search <text>       (with --scan) search names once the scan is done
///   --regenerable         (with --scan) turn on the Regenerable filter once the scan is done
///   --window-size WxH     resize the window first (for checking layouts)
///   --appearance dark|light   force an appearance (for checking both)
///   --self-test           drive the real UI on a temporary folder (navigation, Move to Trash), then quit
///   --scratch-store       keep saved scans and recent folders in a temporary folder (for test runs)
///   --check-updates-in-background   check for an update silently right away (testing updates)
enum LaunchOptions {
    /// Automated runs: no update checks, nothing that would wait for a person.
    static var isTestRun: Bool {
        let args = CommandLine.arguments
        return ["--self-test", "--snapshot", "--scratch-store"].contains(where: args.contains)
    }

    /// Set by --scratch-store; removed when the app quits.
    @MainActor static var scratchStore: URL?

    @MainActor static func apply(to model: ScanModel) async {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        switch value("--appearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        if args.contains("--scratch-store") {
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("hoardscope-scratch-\(ProcessInfo.processInfo.processIdentifier)")
            scratchStore = scratch
            ScanStore.directoryOverride = scratch
        }
        if args.contains("--self-test") {
            let ok = await SelfTest.run(model: model)
            exit(ok ? 0 : 1)
        }
        if let size = value("--window-size")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            try? await Task.sleep(for: .milliseconds(300))
            if let window = NSApp.windows.first(where: \.isVisible) {
                window.setContentSize(NSSize(width: size[0], height: size[1]))
            }
        }
        guard let path = value("--scan") else {
            if let snapshot = value("--snapshot") {  // start screen
                try? await Task.sleep(for: .seconds(1))
                _ = snapshotMainWindow(to: snapshot)
                NSApp.terminate(nil)
            }
            return
        }
        model.scan(.folder(URL(fileURLWithPath: path)))

        while model.phase == .scanning {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if let relative = value("--reveal"), let tree = model.tree,
           let id = tree.node(atPath: (tree.rootPath as NSString).appendingPathComponent(relative)) {
            model.reveal(id)
        }
        if args.contains("--reveal-largest"), let tree = model.tree, let file = tree.largestFile(under: tree.root) {
            model.reveal(file)
        }
        if let query = value("--search") { model.searchText = query }
        if args.contains("--regenerable") { model.showRegenerable = true }
        guard let snapshot = value("--snapshot") else { return }
        try? await Task.sleep(for: .seconds(1))
        if !snapshotMainWindow(to: snapshot) { FileHandle.standardError.write(Data("snapshot failed\n".utf8)) }
        NSApp.terminate(nil)
    }
}

/// Credits for the standard About panel: what the app is, and where it lives. Built in code with
/// system colors, so it reads in dark mode too (credits from an HTML file come out black).
@MainActor enum AboutPanel {
    static var credits: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let text = NSMutableAttributedString(string: "Scan once, then browse instantly.\n", attributes: base)
        var link = base
        link[.link] = URL(string: "https://github.com/7rulnik/hoardscope")!
        text.append(NSAttributedString(string: "github.com/7rulnik/hoardscope", attributes: link))
        return text
    }
}
