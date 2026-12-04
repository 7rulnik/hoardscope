import AppKit
import SwiftUI

@main
struct CleanerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = ScanModel()

    var body: some Scene {
        Window("Cleaner", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 820, minHeight: 480)
                .task { await LaunchOptions.apply(to: model) }
        }
        .defaultSize(width: 1180, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Scan Folder…") { model.chooseFolderAndScan() }
                    .keyboardShortcut("o")
                Button("Rescan") { model.rescan() }
                    .keyboardShortcut("r")
                    .disabled(model.target == nil || model.phase == .scanning)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Move to Trash") { model.moveSelectionToTrash() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.selectedNode == nil)
            }
            CommandMenu("Go") {
                Button("Open") { model.selectedNode.map(model.open) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                    .disabled(model.selectedNode == nil)
                Button("Reveal in Finder") { model.selectedNode.map(model.revealInFinder) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.selectedNode == nil)
                Button("Copy Path") { model.selectedNode.map(model.copyPath) }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                    .disabled(model.selectedNode == nil)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run Cleaner`) instead of an .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Command-line options:
///   --scan <path>         start scanning a folder right away
///   --snapshot <png>      save a PNG of the window (after the scan, if any), then quit
///   --reveal-largest      (with --snapshot) select the largest file first
///   --self-test           drive the real UI on a temporary folder (navigation, Move to Trash), then quit
enum LaunchOptions {
    @MainActor static func apply(to model: ScanModel) async {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        if args.contains("--self-test") {
            let ok = await SelfTest.run(model: model)
            exit(ok ? 0 : 1)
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

        guard let snapshot = value("--snapshot") else { return }
        while model.phase == .scanning { try? await Task.sleep(for: .milliseconds(100)) }
        if args.contains("--reveal-largest"), let tree = model.tree, let file = tree.largestFile(under: tree.root) {
            model.reveal(file)
        }
        try? await Task.sleep(for: .seconds(1))
        if !snapshotMainWindow(to: snapshot) { FileHandle.standardError.write(Data("snapshot failed\n".utf8)) }
        NSApp.terminate(nil)
    }
}
