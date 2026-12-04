/// Recognizes well-known regenerable folders — dependency trees, build output, caches — so the UI
/// can mark the space that tools recreate on their own.
///
/// Recognition uses only the in-memory tree (names of a folder, its children and its siblings);
/// it never touches the disk. Generic names (`target`, `build`, `.build`, `Pods`, …) only count
/// next to the project file of their tool, so a random folder called `build` is left alone.
public struct KnownFolder: Sendable, Hashable {
    public enum Kind: String, Sendable {
        /// Downloaded packages (node_modules, Pods, a virtualenv): reinstalled by a package manager.
        case dependencies
        /// Compiler output (Rust target, DerivedData, .build): rebuilt by the next build.
        case buildOutput
        /// Caches: recreated as needed.
        case cache
        /// Items already deleted, still taking space.
        case trash
    }

    public enum Ecosystem: String, Sendable {
        case node, rust, swift, xcode, cocoapods, python, jvm, go, elixir, haskell, zig, dotnet, terraform,
             cmake, dart, php, ruby, gameEngine, macOS, generic
    }

    /// What it is, in a few words ("Rust build artifacts").
    public let title: String
    /// What brings it back ("Rebuilt by cargo build; cargo clean removes it.").
    public let regenerate: String
    public let kind: Kind
    public let ecosystem: Ecosystem
}

extension KnownFolder {
    static let nodeModules = KnownFolder(title: "JavaScript packages", regenerate: "Reinstalled by npm, yarn or pnpm install.", kind: .dependencies, ecosystem: .node)
    static let bowerComponents = KnownFolder(title: "Bower packages", regenerate: "Reinstalled by bower install.", kind: .dependencies, ecosystem: .node)
    static let yarnCache = KnownFolder(title: "Yarn package cache", regenerate: "Downloaded again by yarn install.", kind: .dependencies, ecosystem: .node)
    static let pnpmStore = KnownFolder(title: "pnpm package store", regenerate: "Shared by your projects; pnpm store prune removes unused packages.", kind: .dependencies, ecosystem: .node)
    static let npmCache = KnownFolder(title: "npm cache", regenerate: "Downloaded again when needed; npm cache clean --force empties it.", kind: .cache, ecosystem: .node)
    static func jsBuild(_ tool: String) -> KnownFolder {
        KnownFolder(title: "\(tool) build output and cache", regenerate: "Rebuilt by the next build or dev server run.", kind: .buildOutput, ecosystem: .node)
    }
    static func jsCache(_ tool: String) -> KnownFolder {
        KnownFolder(title: "\(tool) cache", regenerate: "Recreated by the next build.", kind: .cache, ecosystem: .node)
    }
    static let cargoTarget = KnownFolder(title: "Rust build artifacts", regenerate: "Rebuilt by cargo build; cargo clean removes it.", kind: .buildOutput, ecosystem: .rust)
    static let cargoRegistry = KnownFolder(title: "Cargo package registry", regenerate: "Downloaded again when a project needs a crate.", kind: .dependencies, ecosystem: .rust)
    static let swiftBuild = KnownFolder(title: "Swift package build output", regenerate: "Rebuilt by swift build.", kind: .buildOutput, ecosystem: .swift)
    static let derivedData = KnownFolder(title: "Xcode build products and indexes", regenerate: "Rebuilt by the next Xcode build.", kind: .buildOutput, ecosystem: .xcode)
    static let deviceSupport = KnownFolder(title: "Xcode device debug symbols", regenerate: "Copied again when that device connects.", kind: .cache, ecosystem: .xcode)
    static let pods = KnownFolder(title: "CocoaPods dependencies", regenerate: "Reinstalled by pod install.", kind: .dependencies, ecosystem: .cocoapods)
    static let pycache = KnownFolder(title: "Compiled Python bytecode", regenerate: "Recreated automatically when the code runs.", kind: .cache, ecosystem: .python)
    static let venv = KnownFolder(title: "Python virtual environment", regenerate: "Recreated with python -m venv and pip install.", kind: .dependencies, ecosystem: .python)
    static func pythonCache(_ tool: String) -> KnownFolder {
        KnownFolder(title: "\(tool) cache", regenerate: "Recreated on the next run.", kind: .cache, ecosystem: .python)
    }
    static let tox = KnownFolder(title: "tox environments", regenerate: "Recreated by the next tox run.", kind: .dependencies, ecosystem: .python)
    static let gradleCache = KnownFolder(title: "Gradle caches", regenerate: "Downloaded and rebuilt by the next Gradle build.", kind: .cache, ecosystem: .jvm)
    static let gradleBuild = KnownFolder(title: "Gradle build output", regenerate: "Rebuilt by the next Gradle build.", kind: .buildOutput, ecosystem: .jvm)
    static let maven = KnownFolder(title: "Maven local repository", regenerate: "Downloaded again when a build needs it.", kind: .dependencies, ecosystem: .jvm)
    static let goModules = KnownFolder(title: "Go module cache", regenerate: "Downloaded again by go build; go clean -modcache empties it.", kind: .dependencies, ecosystem: .go)
    static let elixirBuild = KnownFolder(title: "Elixir build output", regenerate: "Rebuilt by mix compile.", kind: .buildOutput, ecosystem: .elixir)
    static let elixirDeps = KnownFolder(title: "Elixir dependencies", regenerate: "Reinstalled by mix deps.get.", kind: .dependencies, ecosystem: .elixir)
    static let haskellBuild = KnownFolder(title: "Haskell build output", regenerate: "Rebuilt by the next stack or cabal build.", kind: .buildOutput, ecosystem: .haskell)
    static let zigCache = KnownFolder(title: "Zig build cache", regenerate: "Recreated by the next zig build.", kind: .cache, ecosystem: .zig)
    static let zigOut = KnownFolder(title: "Zig build output", regenerate: "Rebuilt by zig build.", kind: .buildOutput, ecosystem: .zig)
    static let dotnetObj = KnownFolder(title: ".NET intermediate build output", regenerate: "Rebuilt by dotnet build.", kind: .buildOutput, ecosystem: .dotnet)
    static let terraform = KnownFolder(title: "Terraform providers and modules", regenerate: "Downloaded again by terraform init.", kind: .dependencies, ecosystem: .terraform)
    static let cmake = KnownFolder(title: "CMake build files", regenerate: "Regenerated by the next CMake configure and build.", kind: .buildOutput, ecosystem: .cmake)
    static let macCaches = KnownFolder(title: "App caches", regenerate: "Apps recreate what they need.", kind: .cache, ecosystem: .macOS)
    static let homeCache = KnownFolder(title: "Tool caches (~/.cache)", regenerate: "Command-line tools keep caches here (pip, uv, Hugging Face, …) and recreate them as needed.", kind: .cache, ecosystem: .generic)
    static let jsToolCache = KnownFolder(title: "JavaScript tool cache", regenerate: "Bundlers, test runners and linters (rspack/webpack, Vitest, ESLint, …) recreate it; the next build is just slower.", kind: .cache, ecosystem: .node)
    static let jsCoverage = KnownFolder(title: "Test coverage reports", regenerate: "Recreated by the next test run with coverage.", kind: .buildOutput, ecosystem: .node)
    static let bunCache = KnownFolder(title: "Bun package cache", regenerate: "Downloaded again by bun install.", kind: .dependencies, ecosystem: .node)
    static let cargoGit = KnownFolder(title: "Cargo git checkouts", regenerate: "Fetched again when a project needs a git dependency.", kind: .dependencies, ecosystem: .rust)
    static let mavenTarget = KnownFolder(title: "Maven build output", regenerate: "Rebuilt by mvn package; mvn clean removes it.", kind: .buildOutput, ecosystem: .jvm)
    static let androidNative = KnownFolder(title: "Android native build cache", regenerate: "Rebuilt by the next Gradle build.", kind: .buildOutput, ecosystem: .jvm)
    static let pythonEggs = KnownFolder(title: "setuptools eggs", regenerate: "Recreated by the next setup run.", kind: .cache, ecosystem: .python)
    static let pythonCoverage = KnownFolder(title: "Test coverage reports", regenerate: "Recreated by the next coverage run.", kind: .buildOutput, ecosystem: .python)
    static let nox = KnownFolder(title: "nox environments", regenerate: "Recreated by the next nox run.", kind: .dependencies, ecosystem: .python)
    static let condaPackages = KnownFolder(title: "Conda package cache", regenerate: "Downloaded again when needed; conda clean --all empties it.", kind: .cache, ecosystem: .python)
    static let dartTool = KnownFolder(title: "Dart / Flutter tool cache", regenerate: "Recreated by the next pub get or build.", kind: .cache, ecosystem: .dart)
    static let flutterBuild = KnownFolder(title: "Flutter build output", regenerate: "Rebuilt by flutter build.", kind: .buildOutput, ecosystem: .dart)
    static let pubCache = KnownFolder(title: "Dart package cache", regenerate: "Downloaded again by pub get.", kind: .dependencies, ecosystem: .dart)
    static let carthage = KnownFolder(title: "Carthage dependencies", regenerate: "Rebuilt by carthage bootstrap.", kind: .dependencies, ecosystem: .xcode)
    static let xcodeDocs = KnownFolder(title: "Xcode documentation cache", regenerate: "Downloaded again when you open the documentation.", kind: .cache, ecosystem: .xcode)
    static let simulatorCaches = KnownFolder(title: "Simulator caches", regenerate: "Recreated by the Simulator as needed.", kind: .cache, ecosystem: .xcode)
    static let testDevices = KnownFolder(title: "Xcode test device clones", regenerate: "Created again by the next parallel test run.", kind: .cache, ecosystem: .xcode)
    static let cocoapodsRepos = KnownFolder(title: "CocoaPods spec repos", regenerate: "Cloned again by pod repo update.", kind: .cache, ecosystem: .cocoapods)
    static let dotnetBin = KnownFolder(title: ".NET build output", regenerate: "Rebuilt by dotnet build.", kind: .buildOutput, ecosystem: .dotnet)
    static let nugetPackages = KnownFolder(title: "NuGet package cache", regenerate: "Downloaded again by the next restore.", kind: .dependencies, ecosystem: .dotnet)
    static let composerVendor = KnownFolder(title: "Composer packages", regenerate: "Reinstalled by composer install.", kind: .dependencies, ecosystem: .php)
    static let bundlerGems = KnownFolder(title: "Bundler gems", regenerate: "Reinstalled by bundle install.", kind: .dependencies, ecosystem: .ruby)
    static let terragrunt = KnownFolder(title: "Terragrunt cache", regenerate: "Downloaded again by the next terragrunt run.", kind: .dependencies, ecosystem: .terraform)
    static let unityLibrary = KnownFolder(title: "Unity import cache", regenerate: "Reimported by Unity when the project opens.", kind: .cache, ecosystem: .gameEngine)
    static let godotCache = KnownFolder(title: "Godot import cache", regenerate: "Reimported by Godot when the project opens.", kind: .cache, ecosystem: .gameEngine)
    static let trash = KnownFolder(title: "Trash", regenerate: "Deleted items; emptying the Trash frees this space.", kind: .trash, ecosystem: .macOS)
}

extension FileTree {
    /// What kind of well-known regenerable folder `id` is, if any.
    ///
    /// Never inside installed software — an app or framework bundle (deleting anything in there
    /// breaks the app and its code signature), an editor's extensions, or system locations (/System,
    /// /usr, root-level /Library) —
    /// even when the folder looks like project output (Electron apps ship a node_modules).
    public func knownFolder(_ id: NodeID) -> KnownFolder? {
        guard let known = classify(id) else { return nil }
        return isInsideInstalledSoftware(id) ? nil : known
    }

    /// Bundle-like folders whose contents belong to the software, never to a project.
    static let bundleExtensions: Set<String> = [
        "app", "framework", "bundle", "appex", "xpc", "plugin", "kext", "dext", "systemextension", "component",
        "prefpane", "qlgenerator", "mdimporter", "saver", "photoslibrary", "musiclibrary", "tvlibrary",
        "fcpbundle", "logicx", "xcarchive",
    ]
    /// `<editor>/extensions` folders: installed extensions, not projects.
    static let editorFolders: Set<Substring> = [".vscode", ".vscode-insiders", ".vscode-oss", ".cursor", ".windsurf", ".positron"]

    /// Checked only for folders that matched a rule, so the path walk stays cheap.
    func isInsideInstalledSoftware(_ id: NodeID) -> Bool {
        var path = self.path(id)
        if path.hasPrefix(Self.dataVolume + "/") { path.removeFirst(Self.dataVolume.count) }
        // System locations and Homebrew's prefix (installed formulae bundle their own virtualenvs).
        for prefix in ["/System/", "/usr/", "/Library/", "/bin/", "/sbin/", "/opt/homebrew/"] where path.hasPrefix(prefix) {
            return true
        }
        // Command-line tools installed into their own environments (pipx, uv tool, uv's Pythons).
        for fragment in ["/.local/pipx/", "/.local/share/pipx/", "/.local/share/uv/tools/", "/.local/share/uv/python/"]
        where path.contains(fragment) {
            return true
        }
        let ancestors = path.split(separator: "/").dropLast()
        for (i, component) in ancestors.enumerated() {
            if let dot = component.lastIndex(of: "."),
               Self.bundleExtensions.contains(component[component.index(after: dot)...].lowercased()) {
                return true
            }
            if component == "extensions", i > 0, Self.editorFolders.contains(ancestors[ancestors.index(ancestors.startIndex, offsetBy: i - 1)]) {
                return true
            }
        }
        return false
    }

    private func classify(_ id: NodeID) -> KnownFolder? {
        let index = id.index
        guard nodes[index].kind == .directory else { return nil }
        let name = self.name(id)
        let parentIndex = Int(nodes[index].parent)
        func parentHas(_ names: String...) -> Bool {
            parentIndex >= 0 && names.contains { hasChild(parentIndex, named: $0) }
        }
        func has(_ child: String) -> Bool { hasChild(index, named: child) }
        func parentName() -> String? { parentIndex >= 0 ? self.name(NodeID(Int32(parentIndex))) : nil }
        func grandparentHas(_ child: String) -> Bool {
            guard parentIndex >= 0 else { return false }
            let g = Int(nodes[parentIndex].parent)
            return g >= 0 && hasChild(g, named: child)
        }

        switch name {
        // A project's dependencies sit next to its manifest; lib/node_modules (global installs) doesn't.
        case "node_modules" where parentHas("package.json"): return .nodeModules
        case "bower_components" where parentHas("bower.json"): return .bowerComponents
        case ".pnpm-store": return .pnpmStore
        case ".npm": return .npmCache
        case ".next": return .jsBuild("Next.js")
        case ".nuxt": return .jsBuild("Nuxt")
        case ".svelte-kit": return .jsBuild("SvelteKit")
        case ".turbo": return .jsCache("Turborepo")
        case ".parcel-cache": return .jsCache("Parcel")
        case ".angular": return .jsCache("Angular")
        // Generic-sounding names count only next to a package.json.
        case ".output" where parentHas("package.json"): return .jsBuild("Nuxt / Nitro")
        case ".astro" where parentHas("package.json"): return .jsBuild("Astro")
        case ".docusaurus" where parentHas("package.json"): return .jsBuild("Docusaurus")
        case ".vite" where parentHas("package.json"): return .jsCache("Vite")
        case ".nx" where parentHas("package.json", "nx.json"): return .jsCache("Nx")
        case ".expo" where parentHas("package.json"): return .jsCache("Expo")
        case ".cache" where parentHas("package.json"): return .jsToolCache
        case "coverage" where parentHas("package.json"), ".nyc_output" where parentHas("package.json"): return .jsCoverage
        // ~/.cache: where command-line tools keep their caches (the XDG convention).
        case ".cache" where grandparentName(of: parentIndex) == "Users": return .homeCache
        case "cache" where parentName() == ".yarn": return .yarnCache
        case "cache" where parentName() == "berry" && grandparentName(of: parentIndex) == ".yarn": return .yarnCache
        case "cache" where parentName() == "install" && grandparentName(of: parentIndex) == ".bun": return .bunCache
        case "store" where parentName() == "pnpm": return .pnpmStore
        case "target" where parentHas("Cargo.toml") || has(".rustc_info.json"): return .cargoTarget
        case "target" where parentHas("pom.xml"): return .mavenTarget
        case "registry" where parentName() == ".cargo": return .cargoRegistry
        case "git" where parentName() == ".cargo": return .cargoGit
        case ".build" where parentHas("Package.swift"): return .swiftBuild
        case "DerivedData": return .derivedData
        case "DocumentationCache" where parentName() == "Xcode": return .xcodeDocs
        case "Caches" where parentName() == "CoreSimulator": return .simulatorCaches
        case "XCTestDevices" where parentName() == "Developer": return .testDevices
        case "Carthage" where parentHas("Cartfile", "Cartfile.resolved"): return .carthage
        case "repos" where parentName() == ".cocoapods": return .cocoapodsRepos
        case "iOS DeviceSupport", "watchOS DeviceSupport", "tvOS DeviceSupport", "xrOS DeviceSupport",
             "visionOS DeviceSupport", "macOS DeviceSupport":
            return .deviceSupport
        case "Pods" where parentHas("Podfile"): return .pods
        case "__pycache__": return .pycache
        case ".pytest_cache": return .pythonCache("pytest")
        case ".mypy_cache": return .pythonCache("mypy")
        case ".ruff_cache": return .pythonCache("Ruff")
        case ".tox": return .tox
        case ".nox": return .nox
        case ".eggs" where parentHas("setup.py", "pyproject.toml", "setup.cfg"): return .pythonEggs
        case "htmlcov" where parentHas("pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "tox.ini", ".coveragerc"):
            return .pythonCoverage
        case "pkgs" where ["anaconda3", "miniconda3", "miniforge3", "mambaforge", ".conda"].contains(parentName() ?? ""):
            return .condaPackages
        case ".gradle": return .gradleCache
        case "build" where parentHas("build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"):
            return .gradleBuild
        case ".cxx" where parentHas("build.gradle", "build.gradle.kts"): return .androidNative
        case "build" where parentHas("pubspec.yaml"): return .flutterBuild
        case ".dart_tool" where parentHas("pubspec.yaml"): return .dartTool
        case ".pub-cache" where grandparentName(of: parentIndex) == "Users": return .pubCache
        case ".m2": return .maven
        case "mod" where parentName() == "pkg" && grandparentName(of: parentIndex) == "go": return .goModules
        case "_build" where parentHas("mix.exs"): return .elixirBuild
        case "deps" where parentHas("mix.exs"): return .elixirDeps
        case ".stack-work", "dist-newstyle": return .haskellBuild
        case "zig-cache", ".zig-cache": return .zigCache
        case "zig-out" where parentHas("build.zig"): return .zigOut
        case "obj" where parentIndex >= 0 && hasChild(parentIndex, withSuffix: ".csproj", ".fsproj", ".vbproj"):
            return .dotnetObj
        case "bin" where parentIndex >= 0 && hasChild(parentIndex, withSuffix: ".csproj", ".fsproj", ".vbproj"):
            return .dotnetBin
        case "packages" where parentName() == ".nuget": return .nugetPackages
        // PHP's vendor is installed by Composer; Go's vendor (next to go.mod) is committed source.
        case "vendor" where parentHas("composer.json"): return .composerVendor
        case "bundle" where parentName() == "vendor" && grandparentHas("Gemfile"): return .bundlerGems
        case ".terraform": return .terraform
        case ".terragrunt-cache": return .terragrunt
        case "Library" where parentHas("Assets") && parentHas("ProjectSettings"): return .unityLibrary
        case ".godot" where parentHas("project.godot"): return .godotCache
        case "CMakeFiles": return .cmake
        case "Caches" where parentName() == "Library": return .macCaches
        case ".Trash", ".Trashes": return .trash
        default: break
        }
        if name.hasPrefix("cmake-build-") { return .cmake }
        // A virtualenv can have any name; its pyvenv.cfg gives it away. Checked only in small folders
        // (a venv has a handful of entries at the top) so this stays cheap for every directory row.
        // No generic CACHEDIR.TAG rule: backup tools (restic, borg, Kopia) have people tag any
        // folder they want left out of backups — Downloads, VMs — so the tag alone proves nothing.
        if nodes[index].childCount <= 48, has("pyvenv.cfg") { return .venv }
        return nil
    }

    private func grandparentName(of index: Int) -> String? {
        guard index >= 0 else { return nil }
        let p = nodes[index].parent
        return p >= 0 ? name(NodeID(p)) : nil
    }

    /// Whether directory `dir` has a live child called `name` (compared as bytes, no allocations).
    func hasChild(_ dir: Int, named name: String) -> Bool {
        let target = Array(name.utf8)
        return liveChildren(of: dir).contains { nameBytes(Int($0)).elementsEqual(target) }
    }

    func hasChild(_ dir: Int, withSuffix suffixes: String...) -> Bool {
        let targets = suffixes.map { Array($0.utf8) }
        return liveChildren(of: dir).contains { child in
            let bytes = nameBytes(Int(child))
            return targets.contains { t in bytes.count > t.count && bytes.suffix(t.count).elementsEqual(t) }
        }
    }
}
