import Foundation

/// A commit and push running for a repository, or how it failed.
struct GitJob: Hashable {
    var isRunning = true
    var error: String?
}

/// A file the Git side lists for a repository: a change git sees, an edit not saved yet, or both.
struct GitFileRow: Identifiable, Hashable {
    /// Relative to the repository.
    let path: String
    /// Nil for a file whose only change is an edit not saved yet.
    let kind: GitChange.Kind?
    /// Where a renamed file was.
    var oldPath: String? = nil
    let unsaved: Bool
    /// The file's document, when Rulebook has one to open.
    let docID: String?
    var id: String { path }
}

extension AppModel {
    var showsGit: Bool {
        if case .gitRepo = selection { return true }
        return selection == .git
    }

    /// The repository whose changes are showing. Nil for the list of all of them, and for other pages.
    var gitRepoID: String? {
        if case .gitRepo(let id) = selection { return id }
        return nil
    }

    func gitRepo(_ id: String) -> GitRepo? { gitRepos?.first { $0.id == id } }

    /// Opens a file in its editor: a skill over the list of skills, an instruction file on the Rules side.
    func open(docID id: String) {
        guard let doc = doc(id) else { return }
        if doc.skill != nil { openSkill(id) } else { select(id, focusEditor: true) }
    }

    /// The repositories with agent files to commit, commits to push or edits not saved yet, filtered by the
    /// sidebar's search field.
    var pendingRepos: [GitRepo] {
        guard let repos = gitRepos else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return repos.filter { repo in
            (!repo.changes.isEmpty || (repo.ahead > 0 && repo.canPush) || !unsavedDocs(in: repo).isEmpty)
                && (query.isEmpty || repo.name.lowercased().contains(query))
        }
    }

    /// Files open in Rulebook with edits not saved yet, in a repository.
    func unsavedDocs(in repo: GitRepo) -> [Doc] {
        drafts.keys.sorted().compactMap(doc).filter { doc in doc.allFiles.contains { relativePath($0.url, in: repo) != nil } }
    }

    /// What a commit here would take: git's changes, and the files edits will be saved to first.
    func gitRows(_ repo: GitRepo) -> [GitFileRow] {
        var docsByPath: [String: String] = [:], unsaved = Set<String>()
        for doc in scan?.docs.values.map({ $0 }) ?? [] {
            for file in doc.allFiles {
                guard let path = relativePath(file.url, in: repo) else { continue }
                docsByPath[path.lowercased()] = doc.id
                if isDirty(doc.id) { unsaved.insert(path) }
            }
        }
        var rows = repo.changes.map { change in
            GitFileRow(path: change.path, kind: change.kind, oldPath: change.oldPath, unsaved: unsaved.contains(change.path),
                       docID: docsByPath[change.path.lowercased()])
        }
        let listed = Set(rows.map(\.path))
        for path in unsaved.sorted() where !listed.contains(path) {
            rows.append(GitFileRow(path: path, kind: nil, unsaved: true, docID: docsByPath[path.lowercased()]))
        }
        return rows
    }

    /// The message a commit of these rows gets when none is typed.
    func defaultCommitMessage(_ rows: [GitFileRow]) -> String {
        Git.defaultMessage(for: rows.map { GitChange(path: $0.path, oldPath: nil, kind: $0.kind ?? .modified) })
    }

    /// A file's path in a repository, or nil when it's outside it. Folders are compared ignoring case, as the
    /// Mac's disks do, since git and the folder chosen in Settings can spell one differently.
    private func relativePath(_ url: URL, in repo: GitRepo) -> String? {
        let base = repo.root.path + "/", path = url.standardizedFileURL.path
        guard path.lowercased().hasPrefix(base.lowercased()) else { return nil }
        return String(path.dropFirst(base.count))
    }

    // MARK: Looking

    /// Asks git about every repository a project is in: the projects folder's, and the home folder's agent
    /// folders when the global files are included and one of them is in a repository.
    func refreshGit() {
        guard let scan else { return }
        var dirs: [(dir: URL, name: String)] = scan.projects.filter { !$0.isGlobal }.map { ($0.root, $0.name) }
        for entry in scan.skills where entry.projectID != "global" && !dirs.contains(where: { $0.dir.path == entry.projectID }) {
            dirs.append((URL(fileURLWithPath: entry.projectID, isDirectory: true), entry.projectName))
        }
        if includeGlobal {
            let home = FileManager.default.homeDirectoryForCurrentUser
            for folder in [".claude", ".codex", ".agents"] {
                let dir = home.appendingPathComponent(folder, isDirectory: true)
                if FileManager.default.fileExists(atPath: dir.path) { dirs.append((dir, "~/" + folder)) }
            }
        }
        gitTask?.cancel()
        gitTask = Task.detached(priority: .userInitiated) {
            // Which repository each folder is in. A project inside a larger repository goes by the repository's name.
            var roots = [(root: URL, name: String)?](repeating: nil, count: dirs.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: dirs.count) { i in
                guard let root = Git.repoRoot(of: dirs[i].dir) else { return }
                let name = root.path == dirs[i].dir.standardizedFileURL.path ? dirs[i].name : root.lastPathComponent
                lock.lock(); roots[i] = (root, name); lock.unlock()
            }
            if Task.isCancelled { return }
            var seen = Set<String>()
            let unique = roots.compactMap { $0 }.filter { seen.insert($0.root.path).inserted }
            var repos = [GitRepo?](repeating: nil, count: unique.count)
            DispatchQueue.concurrentPerform(iterations: unique.count) { i in
                let repo = Git.status(root: unique[i].root, name: unique[i].name)
                lock.lock(); repos[i] = repo; lock.unlock()
            }
            if Task.isCancelled { return }
            let sorted = repos.compactMap { $0 }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            await MainActor.run { AppModel.shared.gitRepos = sorted }
        }
    }

    // MARK: Committing

    func confirmCommitAll() {
        let repos = pendingRepos
        guard !repos.isEmpty else { return }
        alert = AlertInfo(
            title: LN(repos.count, "Commit and push %d project?", "Commit and push %d projects?"),
            message: L("Each project's changed agent files are saved, committed and pushed. Other changes stay as they are."),
            actions: [
                .init(title: L("Commit & Push")) { [weak self] in self?.commitAndPush(repos.map(\.id)) },
                .init(title: L("Cancel"), role: .cancel) {},
            ])
    }

    /// Saves the edits in these repositories, then in each one commits the agent files and nothing else, and
    /// pushes. One that fails says why and the rest go on.
    func commitAndPush(_ ids: [String]) {
        let ids = ids.filter { gitJobs[$0]?.isRunning != true }
        // Saved first, so the commit has what's on screen. A save that needs an answer stops everything here.
        for id in ids {
            guard let repo = gitRepo(id) else { continue }
            for doc in unsavedDocs(in: repo) where !save(doc.id) { return }
        }
        var work: [(root: URL, name: String, message: String?)] = []
        for id in ids {
            guard let repo = gitRepo(id) else { continue }
            gitJobs[id] = GitJob()
            let typed = commitMessages[id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            work.append((repo.root, repo.name, typed.isEmpty ? nil : typed))
        }
        Task.detached(priority: .userInitiated) {
            for item in work {
                let id = item.root.path
                do {
                    // Asked again: the save just now may have changed what git sees.
                    guard let repo = Git.status(root: item.root, name: item.name) else {
                        throw GitError(message: L("git couldn't read this repository"))
                    }
                    if !repo.changes.isEmpty {
                        try Git.commit(repo.changes, message: item.message ?? Git.defaultMessage(for: repo.changes), in: repo.root)
                    }
                    if let after = Git.status(root: repo.root, name: repo.name), after.canPush, after.ahead > 0 {
                        try Git.push(after)
                    }
                    await MainActor.run {
                        AppModel.shared.gitJobs[id] = nil
                        AppModel.shared.commitMessages[id] = nil
                    }
                } catch {
                    let message = error.localizedDescription
                    await MainActor.run { AppModel.shared.gitJobs[id] = GitJob(isRunning: false, error: message) }
                }
            }
            await MainActor.run { AppModel.shared.refreshGit() }
        }
    }
}
