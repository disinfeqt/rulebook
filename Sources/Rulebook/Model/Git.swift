import Foundation

/// A change git sees to an agent file: an instruction file, a file of a skill, or the lock file `npx skills` keeps.
struct GitChange: Hashable, Identifiable, Sendable {
    enum Kind: Hashable, Sendable { case modified, added, deleted, renamed }
    /// Relative to the repository.
    let path: String
    /// Where a renamed file was.
    let oldPath: String?
    let kind: Kind
    var id: String { path }
}

/// A repository with projects in it, as git saw it at the last look.
struct GitRepo: Hashable, Identifiable, Sendable {
    let root: URL
    let name: String
    /// Nil when HEAD isn't on a branch.
    let branch: String?
    let upstream: String?
    /// Commits a push would send: ahead of the upstream, or not on any remote when there's no upstream.
    let ahead: Int
    let behind: Int
    /// Where a branch without an upstream is pushed. Nil when the repository has no remote.
    let remote: String?
    let changes: [GitChange]
    /// Changes to anything else, which a commit from Rulebook leaves alone.
    let otherChanges: Int
    /// The subjects of the commits a push would send, newest first, at most 20.
    let unpushed: [String]

    var id: String { root.path }
    var canPush: Bool { branch != nil && (upstream != nil || remote != nil) }
}

struct GitError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Git {
    // MARK: Agent files

    private static let agentNames: Set<String> = ["claude.md", "agents.md", "claude.local.md", "skills-lock.json"]
    /// The folders whose `skills` folder holds skills.
    private static let skillHomes: Set<String> = [".claude", ".agents", ".codex"]

    /// Whether a repository path is one Rulebook looks after: an instruction file anywhere, anything inside
    /// `.claude/skills` or `.agents/skills`, and `skills-lock.json`.
    static func isAgentPath(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/").map(String.init)
        guard let last = parts.last else { return false }
        if agentNames.contains(last) { return true }
        return skillName(in: parts) != nil || zip(parts, parts.dropFirst()).contains { skillHomes.contains($0) && $1 == "skills" }
    }

    /// The skill a path belongs to: the folder right inside `.claude/skills` or `.agents/skills`.
    static func skillName(of path: String) -> String? {
        skillName(in: path.split(separator: "/").map(String.init))
    }

    private static func skillName(in parts: [String]) -> String? {
        guard parts.count >= 3 else { return nil }
        for i in 0..<(parts.count - 2)
        where skillHomes.contains(parts[i].lowercased()) && parts[i + 1].lowercased() == "skills" {
            return parts[i + 2]
        }
        return nil
    }

    /// What a commit of these changes is about, in the words of a commit log: "Update CLAUDE.md and AGENTS.md",
    /// "Add the pdf skill". Commit messages stay in English, the language most repositories keep theirs in.
    static func defaultMessage(for changes: [GitChange]) -> String {
        let items = subjects(of: changes)
        let verb = changes.allSatisfy { $0.kind == .added } ? "Add"
            : changes.allSatisfy { $0.kind == .deleted } ? "Remove" : "Update"
        switch items.count {
        case 0: return "Update agent instructions"
        case 1: return "\(verb) \(items[0])"
        case 2: return "\(verb) \(items[0]) and \(items[1])"
        case 3: return "\(verb) \(items[0]), \(items[1]) and \(items[2])"
        default: return "\(verb) agent instructions in \(items.count) places"
        }
    }

    /// The files and skills changes are to, each once: a skill's files and its copies count as the skill.
    static func subjects(of changes: [GitChange]) -> [String] {
        var items: [String] = []
        for change in changes {
            let item = skillName(of: change.path).map { "the \($0) skill" } ?? change.path
            if !items.contains(item) { items.append(item) }
        }
        return items
    }

    // MARK: Status

    /// The repository a folder is in, or nil when it isn't in one.
    static func repoRoot(of dir: URL) -> URL? {
        let r = run(["rev-parse", "--show-toplevel"], in: dir)
        guard r.status == 0, !r.out.isEmpty else { return nil }
        return URL(fileURLWithPath: r.out, isDirectory: true).standardizedFileURL
    }

    /// Where a repository stands now. Nil when git can't say, as in a repository without a first commit.
    static func status(root: URL, name: String) -> GitRepo? {
        let r = run(["status", "--porcelain=v1", "-z", "--branch", "--untracked-files=all"], in: root)
        guard r.status == 0 else { return nil }
        var fields = r.out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        guard let header = fields.first, header.hasPrefix("## ") else { return nil }
        fields.removeFirst()

        // A repository that is itself an agent folder, like ~/.claude kept in git, has its skills at `skills/…`.
        let home = skillHomes.contains(root.lastPathComponent.lowercased()) ? root.lastPathComponent + "/" : ""
        let isAgent = { (path: String) in isAgentPath(home + path) }
        var changes: [GitChange] = [], other = 0
        var i = 0
        while i < fields.count {
            let entry = fields[i]
            i += 1
            guard entry.count > 3 else { continue }
            let x = entry.first!, y = entry[entry.index(after: entry.startIndex)]
            let path = String(entry.dropFirst(3))
            // A rename is followed by the path it came from.
            var oldPath: String?
            if x == "R" || x == "C" || y == "R" || y == "C", i < fields.count { oldPath = fields[i]; i += 1 }
            guard isAgent(path) || oldPath.map(isAgent) == true else { other += 1; continue }
            let kind: GitChange.Kind = x == "?" ? .added
                : (x == "D" || y == "D") ? .deleted
                : x == "A" ? .added
                : (x == "R" || y == "R") ? .renamed : .modified
            changes.append(GitChange(path: path, oldPath: oldPath, kind: kind))
        }

        // "## main...origin/main [ahead 1, behind 2]", "## main", "## HEAD (no branch)", "## No commits yet on main"
        var line = String(header.dropFirst(3))
        if line.hasPrefix("No commits yet on ") || line.hasPrefix("Initial commit on ") { return nil }
        var ahead = 0, behind = 0, gone = false
        if let open = line.range(of: " [", options: .backwards), line.hasSuffix("]") {
            let inside = line[open.upperBound..<line.index(before: line.endIndex)]
            for part in inside.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if part.hasPrefix("ahead ") { ahead = Int(part.dropFirst(6)) ?? 0 }
                if part.hasPrefix("behind ") { behind = Int(part.dropFirst(7)) ?? 0 }
                if part == "gone" { gone = true }
            }
            line = String(line[..<open.lowerBound])
        }
        var branch: String? = line, upstream: String?
        if line.hasPrefix("HEAD (no branch)") { branch = nil }
        if let dots = line.range(of: "...") {
            branch = String(line[..<dots.lowerBound])
            upstream = gone ? nil : String(line[dots.upperBound...])
        }

        let remotes = run(["remote"], in: root).out.split(separator: "\n").map(String.init)
        let remote = remotes.contains("origin") ? "origin" : remotes.first
        var unpushed: [String] = []
        if upstream != nil, ahead > 0 {
            unpushed = lines(run(["log", "--format=%s", "-n", "20", "@{u}..HEAD"], in: root).out)
        } else if upstream == nil, branch != nil, remote != nil {
            // Never pushed: what isn't on any remote yet.
            ahead = Int(run(["rev-list", "--count", "HEAD", "--not", "--remotes"], in: root).out) ?? 0
            if ahead > 0 { unpushed = lines(run(["log", "--format=%s", "-n", "20", "HEAD", "--not", "--remotes"], in: root).out) }
        }
        return GitRepo(root: root, name: name, branch: branch, upstream: upstream, ahead: ahead, behind: behind,
                       remote: remote, changes: changes, otherChanges: other, unpushed: unpushed)
    }

    /// A file as the last commit has it. Nil when the commit doesn't have it or it isn't text.
    static func committedText(root: URL, path: String) -> String? {
        let r = run(["show", "HEAD:" + path], in: root)
        return r.status == 0 ? r.text : nil
    }

    // MARK: Commit and push

    /// Commits these changes and nothing else: whatever else is changed or staged stays as it is.
    static func commit(_ changes: [GitChange], message: String, in root: URL) throws {
        let paths = changes.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) }
        guard !paths.isEmpty else { return }
        // New files have to be added before a commit can take them. A deleted file, or where a renamed one
        // was, can't be added, and `commit --only` takes those as they are on disk anyway. A link counts as
        // there even when what it points to isn't.
        let present = changes.map(\.path).filter {
            (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent($0).path)) != nil
        }
        // Literal pathspecs, so a name with * or [ in it means only itself.
        if !present.isEmpty { try check(run(["--literal-pathspecs", "add", "-A", "--"] + present, in: root)) }
        try check(run(["--literal-pathspecs", "commit", "--only", "-m", message, "--"] + paths, in: root))
    }

    /// Pushes the branch to its upstream, or to the remote, setting it as the upstream.
    static func push(_ repo: GitRepo) throws {
        let r = repo.upstream != nil ? run(["push"], in: repo.root)
            : repo.remote.map { run(["push", "--set-upstream", $0, "HEAD"], in: repo.root) }
        guard let r else { return }
        // The usual refusal, said once instead of as the remote's whole address and git's advice.
        if r.status != 0, r.err.contains("[rejected]"), r.err.contains("fetch first") || r.err.contains("non-fast-forward") {
            throw GitError(message: L("The remote has newer commits. Pull them, then push again."))
        }
        try check(r)
    }

    // MARK: Running git

    struct Result {
        let status: Int32
        /// Standard output, trimmed. `text` has it as it came.
        let out: String
        let text: String?
        let err: String
    }

    private static func check(_ r: Result) throws {
        guard r.status != 0 else { return }
        // git says what went wrong last; hints and progress come before it.
        let said = (r.err.isEmpty ? r.out : r.err).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("hint:") }
        throw GitError(message: said.suffix(3).joined(separator: "\n").nilIfEmpty ?? L("git stopped with status %d", Int(r.status)))
    }

    private static func lines(_ s: String) -> [String] {
        s.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// git from Homebrew when there is one, as in a terminal, or the one that comes with Xcode.
    static let executable: URL? = {
        let candidates = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }()

    /// The PATH a terminal has, so hooks find what they run (node for lint-staged, and so on). The app itself
    /// starts with only the system's folders on it.
    private static let path: String = {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-lc", "printf '%s' \"$PATH\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        var login = ""
        if (try? p.run()) != nil {
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            login = String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fallback = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return ([login] + fallback + [ProcessInfo.processInfo.environment["PATH"] ?? ""])
            .filter { !$0.isEmpty }.joined(separator: ":")
    }()

    static func run(_ args: [String], in dir: URL) -> Result {
        guard let git = executable else { return Result(status: -1, out: "", text: nil, err: L("git not found")) }
        let p = Process()
        p.executableURL = git
        p.arguments = args
        p.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        // Nothing can be typed into a prompt here: a push that needs a password fails and says so.
        env["GIT_TERMINAL_PROMPT"] = "0"
        if env["GIT_SSH_COMMAND"] == nil { env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes" }
        // Looking at status shouldn't take the index lock from a git command running in a terminal.
        env["GIT_OPTIONAL_LOCKS"] = "0"
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return Result(status: -1, out: "", text: nil, err: L("git not found")) }
        // Both pipes are read at once: either could fill while the other is waited on.
        let errData = Box()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errData.data = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        let text = String(data: outData, encoding: .utf8)
        return Result(status: p.terminationStatus,
                      out: String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                      text: text,
                      err: String(decoding: errData.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private final class Box: @unchecked Sendable { var data = Data() }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
