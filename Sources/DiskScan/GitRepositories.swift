/// What a folder is to Git. Kept apart from `KnownFolder`: nothing here is regenerable (a repository's
/// history, stashes and unpushed work exist only in its .git), but marking repositories makes projects
/// easy to spot while browsing.
public enum GitRole: Sendable, Equatable {
    /// A working copy: the folder that holds a .git directory.
    case repository
    /// A linked worktree or a submodule checkout: its .git is a file pointing at the real repository.
    case linkedCheckout
    /// A bare repository (`name.git` with HEAD, objects and refs), as kept by servers and mirrors.
    case bareRepository
    /// The .git directory itself: history, objects, stashes.
    case gitDirectory
}

extension FileTree {
    /// The folder's role in Git, if any. Looks only at the folder's own name and direct children.
    public func gitRole(_ id: NodeID) -> GitRole? {
        let index = id.index
        guard nodes[index].kind == .directory else { return nil }
        let name = nameBytes(index)
        let git = ".git".utf8
        if name.elementsEqual(git) { return .gitDirectory }
        if let dotGit = child(index, named: ".git") {
            switch nodes[Int(dotGit)].kind {
            case .directory: return .repository
            case .file: return .linkedCheckout
            default: return nil
            }
        }
        if name.count > git.count, name.suffix(git.count).elementsEqual(git),
           hasChild(index, named: "HEAD"), hasChild(index, named: "objects"), hasChild(index, named: "refs") {
            return .bareRepository
        }
        return nil
    }

    /// The live child of directory `dir` called `name` (compared as bytes, no allocations).
    func child(_ dir: Int, named name: String) -> Int32? {
        let target = Array(name.utf8)
        return liveChildren(of: dir).first { nameBytes(Int($0)).elementsEqual(target) }
    }
}
