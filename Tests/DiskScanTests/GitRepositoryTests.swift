import Foundation
import Testing
@testable import DiskScan

@Suite struct GitRepositoryTests {
    func role(_ tree: FileTree, _ path: String) throws -> GitRole? {
        tree.gitRole(try #require(tree.node(at: path), "missing \(path)"))
    }

    @Test func recognizesRepositoriesWorktreesBareReposAndGitData() throws {
        let fx = try Fixture()
        for d in ["app/.git/objects", "app/src", "app/vendor/lib/.git", "linked", "mirror.git/objects",
                  "mirror.git/refs", "plain", "lookalike.git", "file-not-dir"] {
            try fx.dir(d)
        }
        for f in ["app/src/main.c", "linked/.git", "mirror.git/HEAD", "plain/.gitignore", "lookalike.git/README",
                  "file-not-dir/.git.bak"] {
            try fx.file(f, bytes: 10)
        }
        let tree = try Scanner.scan(fx.root)

        #expect(try role(tree, "app") == .repository)
        #expect(try role(tree, "app/.git") == .gitDirectory)
        #expect(try role(tree, "app/vendor/lib") == .repository)       // nested repositories count too
        #expect(try role(tree, "linked") == .linkedCheckout)           // .git is a file
        #expect(try role(tree, "mirror.git") == .bareRepository)
        #expect(try role(tree, "app/src") == nil)
        #expect(try role(tree, "plain") == nil)                        // a .gitignore alone isn't a repository
        #expect(try role(tree, "lookalike.git") == nil)                // .git suffix without HEAD/objects/refs
        #expect(try role(tree, "file-not-dir") == nil)
        #expect(try role(tree, "app/src/main.c") == nil)               // files never have a role
    }
}
