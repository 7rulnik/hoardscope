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
                    "Library/Developer/Xcode/DerivedData", "Library/Caches/com.example", ".Trash",
                    "home/.yarn/cache", "go/pkg/mod"]
        for d in dirs { try fx.dir(d) }
        for f in ["web/package.json", "web/node_modules/left-pad/package.json",
                  "rusty/Cargo.toml", "tool/target/.rustc_info.json", "pkg/Package.swift", "ios/Podfile",
                  "py/.venv/pyvenv.cfg", "app/build.gradle.kts", "ex/mix.exs", "lib/thing.csproj",
                  "web/node_modules/left-pad/index.js"] {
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

    @Test func recognizesToolsFromMolesList() throws {
        let fx = try Fixture()
        let dirs = ["js/.vite", "js/.nx", "js/.astro", "js/.docusaurus", "js/.expo", "js/.output", "js/.cache/vitest",
                    "js/coverage", "js/.nyc_output", "Users/alice/.cache/uv", "Users/alice/.pub-cache",
                    "Users/alice/.bun/install/cache", "Users/alice/.yarn/berry/cache", "Users/alice/.cargo/git",
                    "Users/alice/.nuget/packages", "Users/alice/.cocoapods/repos", "Users/alice/miniconda3/pkgs",
                    "mvn/target", "rn/android/app/.cxx", "flutter/build", "flutter/.dart_tool", "ios/Carthage",
                    "py/.nox", "py/.eggs", "py/htmlcov", "net/bin", "php/vendor", "rb/vendor/bundle",
                    "tf/.terragrunt-cache", "game/Library", "game/Assets", "game/ProjectSettings", "gd/.godot",
                    "Library/Developer/Xcode/DocumentationCache", "Library/Developer/CoreSimulator/Caches",
                    "Library/Developer/XCTestDevices"]
        for d in dirs { try fx.dir(d) }
        for f in ["js/package.json", "mvn/pom.xml", "rn/android/app/build.gradle", "flutter/pubspec.yaml",
                  "ios/Cartfile", "py/pyproject.toml", "net/app.csproj", "php/composer.json", "rb/Gemfile",
                  "gd/project.godot"] {
            try fx.file(f, bytes: 100)
        }
        let tree = try Scanner.scan(fx.root)

        let expected: [String: KnownFolder] = [
            "js/.vite": .jsCache("Vite"), "js/.nx": .jsCache("Nx"), "js/.astro": .jsBuild("Astro"),
            "js/.docusaurus": .jsBuild("Docusaurus"), "js/.expo": .jsCache("Expo"), "js/.output": .jsBuild("Nuxt / Nitro"),
            "js/.cache": .jsToolCache, "js/coverage": .jsCoverage, "js/.nyc_output": .jsCoverage,
            "Users/alice/.cache": .homeCache, "Users/alice/.pub-cache": .pubCache,
            "Users/alice/.bun/install/cache": .bunCache, "Users/alice/.yarn/berry/cache": .yarnCache,
            "Users/alice/.cargo/git": .cargoGit, "Users/alice/.nuget/packages": .nugetPackages,
            "Users/alice/.cocoapods/repos": .cocoapodsRepos, "Users/alice/miniconda3/pkgs": .condaPackages,
            "mvn/target": .mavenTarget, "rn/android/app/.cxx": .androidNative, "flutter/build": .flutterBuild,
            "flutter/.dart_tool": .dartTool, "ios/Carthage": .carthage, "py/.nox": .nox, "py/.eggs": .pythonEggs,
            "py/htmlcov": .pythonCoverage, "net/bin": .dotnetBin, "php/vendor": .composerVendor,
            "rb/vendor/bundle": .bundlerGems, "tf/.terragrunt-cache": .terragrunt, "game/Library": .unityLibrary,
            "gd/.godot": .godotCache, "Library/Developer/Xcode/DocumentationCache": .xcodeDocs,
            "Library/Developer/CoreSimulator/Caches": .simulatorCaches, "Library/Developer/XCTestDevices": .testDevices,
        ]
        for (path, folder) in expected.sorted(by: { $0.key < $1.key }) {
            #expect(try kind(tree, path) == folder, "\(path)")
        }
    }

    @Test func lookAlikesStayOut() throws {
        let fx = try Fixture()
        let dirs = ["backups/vm-images", "home/.local/pipx/venvs/black", "loose/coverage", "loose/.cache", "loose/.vite",
                    "go/vendor", "random/target", "random/bin", "notes/Library", "x/pkgs"]
        for d in dirs { try fx.dir(d) }
        for f in ["backups/vm-images/CACHEDIR.TAG",               // excluded from backups, not regenerable
                  "home/.local/pipx/venvs/black/pyvenv.cfg",      // an installed command-line tool
                  "go/go.mod"] {
            try fx.file(f, bytes: 100)
        }
        let tree = try Scanner.scan(fx.root)
        for d in dirs { #expect(try kind(tree, d) == nil, "\(d) should not be recognized") }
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
