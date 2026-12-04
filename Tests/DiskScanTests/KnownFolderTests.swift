import Foundation
import Testing
@testable import DiskScan

@Suite struct KnownFolderTests {
    func kind(_ tree: FileTree, _ path: String) throws -> KnownFolder? {
        tree.knownFolder(try #require(tree.node(at: path), "missing \(path)"))
    }

    @Test func recognizesToolFoldersByNameAndMarker() throws {
        let fx = try Fixture()
        let dirs = ["web/node_modules/left-pad/node_modules", "web/.next", "rusty/target/debug", "tool/target",
                    "pkg/.build", "ios/Pods", "py/__pycache__", "py/.venv/bin", "app/build", "app/.gradle",
                    "ex/_build", "ex/deps", "proj/CMakeFiles", "cmake-build-debug", "lib/obj",
                    "Library/Developer/Xcode/DerivedData", "Library/Caches/com.example", "tagged", ".Trash",
                    "home/.yarn/cache", "go/pkg/mod"]
        for d in dirs { try fx.dir(d) }
        for f in ["web/package.json", "web/node_modules/left-pad/package.json",
                  "rusty/Cargo.toml", "tool/target/.rustc_info.json", "pkg/Package.swift", "ios/Podfile",
                  "py/.venv/pyvenv.cfg", "app/build.gradle.kts", "ex/mix.exs", "lib/thing.csproj",
                  "tagged/CACHEDIR.TAG", "web/node_modules/left-pad/index.js"] {
            try fx.file(f, bytes: 100)
        }
        let tree = try Scanner.scan(fx.root)

        #expect(try kind(tree, "web/node_modules") == .nodeModules)
        #expect(try kind(tree, "web/node_modules/left-pad/node_modules") == .nodeModules)
        #expect(try kind(tree, "web/.next")?.ecosystem == .node)
        #expect(try kind(tree, "rusty/target") == .cargoTarget)            // next to Cargo.toml
        #expect(try kind(tree, "tool/target") == .cargoTarget)             // contains .rustc_info.json
        #expect(try kind(tree, "pkg/.build") == .swiftBuild)
        #expect(try kind(tree, "ios/Pods") == .pods)
        #expect(try kind(tree, "py/__pycache__") == .pycache)
        #expect(try kind(tree, "py/.venv") == .venv)
        #expect(try kind(tree, "app/build") == .gradleBuild)
        #expect(try kind(tree, "app/.gradle") == .gradleCache)
        #expect(try kind(tree, "ex/_build") == .elixirBuild)
        #expect(try kind(tree, "ex/deps") == .elixirDeps)
        #expect(try kind(tree, "proj/CMakeFiles") == .cmake)
        #expect(try kind(tree, "cmake-build-debug") == .cmake)
        #expect(try kind(tree, "lib/obj") == .dotnetObj)
        #expect(try kind(tree, "Library/Developer/Xcode/DerivedData") == .derivedData)
        #expect(try kind(tree, "Library/Caches") == .macCaches)
        #expect(try kind(tree, "tagged") == .cacheTag)
        #expect(try kind(tree, ".Trash")?.kind == .trash)
        #expect(try kind(tree, "home/.yarn/cache") == .yarnCache)
        #expect(try kind(tree, "go/pkg/mod") == .goModules)
    }

    @Test func installedSoftwareIsNeverRegenerable() throws {
        let fx = try Fixture()
        let looksRegenerable = [
            "Foo.app/Contents/Resources/app/node_modules",              // Electron app
            "Lib.framework/Versions/A/Resources/__pycache__",
            "home/.vscode/extensions/ms-python/node_modules",           // editor extension
            "home/.cursor/extensions/some.ext/node_modules",
            "global/lib/node_modules",                                  // global npm installs
            "Tool.bundle/Contents/Resources/.venv",
        ]
        for d in looksRegenerable { try fx.dir(d) }
        for f in ["Foo.app/Contents/Resources/app/package.json", "home/.vscode/extensions/ms-python/package.json",
                  "home/.cursor/extensions/some.ext/package.json", "Tool.bundle/Contents/Resources/.venv/pyvenv.cfg"] {
            try fx.file(f, bytes: 100)
        }
        try fx.dir("proj/node_modules")
        try fx.file("proj/package.json", bytes: 100)
        let tree = try Scanner.scan(fx.root)

        for d in looksRegenerable { #expect(try kind(tree, d) == nil, "\(d) belongs to installed software") }
        #expect(try kind(tree, "proj/node_modules") == .nodeModules)
        #expect(tree.snapshot().regenerableIndex().roots == [try #require(tree.node(at: "proj/node_modules"))])
    }

    @Test func genericNamesNeedTheirProjectFile() throws {
        let fx = try Fixture()
        for d in ["photos/target", "site/build", "notes/.build", "music/Pods", "x/deps", "y/obj", "Caches",
                  "other/cache", "py-ish/env"] {
            try fx.dir(d)
        }
        try fx.file("site/index.html", bytes: 10)
        try fx.file("readme.md", bytes: 10)
        let tree = try Scanner.scan(fx.root)

        for d in ["photos/target", "site/build", "notes/.build", "music/Pods", "x/deps", "y/obj", "Caches",
                  "other/cache", "py-ish/env", "photos", "site"] {
            #expect(try kind(tree, d) == nil, "\(d) should not be recognized")
        }
        #expect(tree.knownFolder(try #require(tree.node(at: "readme.md"))) == nil, "files are never recognized")
    }
}
