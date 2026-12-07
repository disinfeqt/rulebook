import SwiftUI

// MARK: Sidebar

/// A repository on the Git side of the sidebar: its name, what's happening to it, how many files it has to
/// commit, and an arrow with the commits it has to push.
struct GitRepoRow: View {
    let name: String
    let files: Int
    let toPush: Int
    var job: GitJob? = nil
    var unsaved = false

    var body: some View {
        HStack(spacing: 6) {
            Text(name).font(.body).lineLimit(1).truncationMode(.middle)
            if unsaved {
                Circle().fill(.secondary).frame(width: 6, height: 6).help("Unsaved changes")
            }
            Spacer(minLength: 4)
            if job?.isRunning == true {
                ProgressView().controlSize(.small)
            } else if let error = job?.error {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.red).help(error)
            }
            if files > 0 {
                Text(verbatim: files.formatted()).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            if toPush > 0 {
                HStack(spacing: 1) {
                    Image(systemName: "arrow.up").imageScale(.small)
                    Text(verbatim: toPush.formatted())
                }
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help(LN(toPush, "%d commit to push", "%d commits to push"))
            }
        }
    }
}

// MARK: All repositories

/// One row of the table of repositories, with the values its columns sort by.
struct GitOverviewRow: Identifiable {
    let id: String
    let name: String
    let changes: String
    let files: Int
    let branch: String
    let toPush: Int
}

/// Every repository with something to commit or push, and one button for all of them.
struct GitOverviewView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: Set<String> = []
    @State private var sortOrder = [KeyPathComparator(\GitOverviewRow.name)]

    var body: some View {
        Group {
            if model.gitRepos == nil {
                ProgressView()
            } else {
                let repos = model.pendingRepos
                if repos.isEmpty && !model.searchText.isEmpty {
                    ContentUnavailableView.search(text: model.searchText)
                } else if repos.isEmpty {
                    Text("Nothing to commit").foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        table(rows(repos))
                        Divider()
                        footer(repos)
                    }
                }
            }
        }
        .navigationTitle("Git")
        .navigationSubtitle(model.rootPath?.tildePath ?? "")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.confirmCommitAll() } label: { ToolbarTitle("Commit & Push All…") }
                    .disabled(model.pendingRepos.isEmpty || model.gitJobs.values.contains(where: \.isRunning))
                    .help("Commit the changed agent files in every project, then push")
            }
        }
        .onAppear { if model.gitRepos == nil { model.refreshGit() } }
    }

    private func rows(_ repos: [GitRepo]) -> [GitOverviewRow] {
        repos.map { repo in
            let files = model.gitRows(repo)
            return GitOverviewRow(id: repo.id, name: repo.name, changes: files.map { GitNames.subject($0.path) }.uniqued().joined(separator: ", "),
                                  files: files.count, branch: repo.branch ?? L("Not on a branch"), toPush: repo.ahead)
        }
    }

    private func table(_ rows: [GitOverviewRow]) -> some View {
        // Cells are given the model, as in the Rules table: they don't always get the window's environment.
        let model = model
        return Table(rows.sorted(using: sortOrder), selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Project", value: \.name) { row in
                HStack(spacing: 6) {
                    Text(row.name)
                    if let repo = model.gitRepo(row.id), !model.unsavedDocs(in: repo).isEmpty {
                        Circle().fill(.secondary).frame(width: 6, height: 6).help("Unsaved changes")
                    }
                }
                .lineLimit(1)
            }
            .width(min: 120, ideal: 200, max: 320)
            TableColumn("Changes", sortUsing: KeyPathComparator(\GitOverviewRow.files, order: .reverse)) { row in
                Text(row.changes).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(row.changes)
            }
            .width(min: 160, ideal: 340)
            TableColumn("Branch", value: \.branch) { row in
                Text(row.branch).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 120, max: 200)
            TableColumn("To Push", sortUsing: KeyPathComparator(\GitOverviewRow.toPush, order: .reverse)) { row in
                if row.toPush > 0 {
                    Text(verbatim: row.toPush.formatted())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .width(min: 56, ideal: 64, max: 90)
            TableColumn("") { row in
                if model.gitJobs[row.id]?.isRunning == true {
                    ProgressView().controlSize(.small)
                } else if let error = model.gitJobs[row.id]?.error {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red).help(error)
                }
            }
            .width(24)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first {
                Button("Open") { model.selection = .gitRepo(id) }
                Button("Commit & Push") { model.commitAndPush(Array(ids)) }
                    .disabled(ids.contains { model.gitJobs[$0]?.isRunning == true })
                Divider()
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: id)]) }
            }
        } primaryAction: { ids in
            if let id = ids.first { model.selection = .gitRepo(id) }
        }
    }

    /// Like the status bar under a Finder window: what the table holds, in one line.
    private func footer(_ repos: [GitRepo]) -> some View {
        let files = repos.reduce(0) { $0 + model.gitRows($1).count }
        let commits = repos.reduce(0) { $0 + $1.ahead }
        var parts = [LN(repos.count, "%d project", "%d projects")]
        if files > 0 { parts.append(LN(files, "%d file to commit", "%d files to commit")) }
        if commits > 0 { parts.append(LN(commits, "%d commit to push", "%d commits to push")) }
        return HStack {
            Text(parts.joined(separator: " · "))
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}

// MARK: One repository

/// One repository: the files a commit would take with what changed in the one selected, the commits not
/// pushed yet, and the message and the button under them.
struct GitRepoView: View {
    let repo: GitRepo
    @Environment(AppModel.self) private var model
    @State private var selected: String?

    var body: some View {
        let rows = model.gitRows(repo)
        Group {
            if rows.isEmpty && repo.unpushed.isEmpty && model.gitJobs[repo.id] == nil {
                Text("Nothing to commit").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    VSplitView {
                        // The list starts as tall as its rows need, up to a point, and the diff gets the rest.
                        list(rows)
                            .frame(minHeight: listHeight(rows))
                        diff(rows.first { $0.path == selected })
                            .frame(minHeight: 160, idealHeight: 480, maxHeight: .infinity)
                            .layoutPriority(1)
                    }
                    Divider()
                    commitBar(rows)
                }
            }
        }
        .navigationTitle(repo.name)
        .navigationSubtitle(branchLine)
        .onChange(of: rows.map(\.path), initial: true) { _, paths in
            if selected.map(paths.contains) != true { selected = paths.first }
        }
    }

    private func list(_ rows: [GitFileRow]) -> some View {
        let model = model
        return List(selection: $selected) {
            if !rows.isEmpty {
                Section("Changes") {
                    ForEach(rows) { row in
                        HStack(spacing: 6) {
                            Text(row.path).lineLimit(1).truncationMode(.middle)
                            if row.unsaved {
                                Circle().fill(.secondary).frame(width: 6, height: 6).help("Unsaved changes")
                            }
                            Spacer(minLength: 8)
                            Text(GitNames.kind(row)).foregroundStyle(.secondary)
                        }
                        .tag(row.path)
                    }
                    if repo.otherChanges > 0 {
                        Text(LN(repo.otherChanges, "%d other change, not included", "%d other changes, not included"))
                            .foregroundStyle(.tertiary)
                            .selectionDisabled()
                    }
                }
            }
            if !repo.unpushed.isEmpty {
                Section("To Push") {
                    ForEach(Array(repo.unpushed.enumerated()), id: \.offset) { _, subject in
                        Text(subject).lineLimit(1).selectionDisabled()
                    }
                    if repo.ahead > repo.unpushed.count {
                        Text(LN(repo.ahead - repo.unpushed.count, "%d more", "%d more"))
                            .foregroundStyle(.tertiary)
                            .selectionDisabled()
                    }
                }
            }
        }
        .contextMenu(forSelectionType: String.self) { paths in
            if let row = paths.first.flatMap({ p in rows.first { $0.path == p } }) {
                if let id = row.docID { Button("Open") { model.open(docID: id) } }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([repo.root.appendingPathComponent(row.path)])
                }
            }
        } primaryAction: { paths in
            if let id = paths.first.flatMap({ p in rows.first { $0.path == p } })?.docID { model.open(docID: id) }
        }
    }

    /// About what the list's rows and section headers take, between 90 and 300 points.
    private func listHeight(_ rows: [GitFileRow]) -> CGFloat {
        let lines = rows.count + (repo.otherChanges > 0 ? 1 : 0) + repo.unpushed.count + (repo.ahead > repo.unpushed.count ? 1 : 0)
        let sections = (rows.isEmpty ? 0 : 1) + (repo.unpushed.isEmpty ? 0 : 1)
        return min(300, max(90, CGFloat(lines) * 26 + CGFloat(sections) * 44 + 16))
    }

    @ViewBuilder private func diff(_ row: GitFileRow?) -> some View {
        if let row {
            GitFileDiff(repo: repo, row: row).id(row.path)
        } else {
            Color.clear
        }
    }

    private func commitBar(_ rows: [GitFileRow]) -> some View {
        @Bindable var model = model
        let job = model.gitJobs[repo.id]
        let running = job?.isRunning == true
        let title = !rows.isEmpty ? (repo.canPush ? L("Commit & Push") : L("Commit")) : L("Push")
        return VStack(alignment: .leading, spacing: 8) {
            if let error = job?.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                TextField("Commit message", text: Binding(get: { model.commitMessages[repo.id] ?? "" },
                                                          set: { model.commitMessages[repo.id] = $0.isEmpty ? nil : $0 }),
                          prompt: Text(verbatim: model.defaultCommitMessage(rows)))
                    .textFieldStyle(.roundedBorder)
                    .disabled(rows.isEmpty || running)
                if running { ProgressView().controlSize(.small) }
                Button(title) { model.commitAndPush([repo.id]) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(running || (rows.isEmpty && !(repo.canPush && repo.ahead > 0)))
                    .help(rows.isEmpty ? "" : L("Commit only the files listed here, then push"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// The branch, and how it stands against the remote.
    private var branchLine: String {
        guard let branch = repo.branch else { return L("Not on a branch") }
        if repo.remote == nil { return L("%@ — no remote", branch) }
        if repo.upstream == nil { return L("%@ — not pushed yet", branch) }
        var parts: [String] = []
        if repo.ahead > 0 { parts.append(LN(repo.ahead, "%d commit to push", "%d commits to push")) }
        if repo.behind > 0 { parts.append(LN(repo.behind, "%d commit to pull", "%d commits to pull")) }
        return parts.isEmpty ? branch : branch + " — " + parts.joined(separator: ", ")
    }
}

/// What changed in one file: the last commit's version beside the one a commit would take, which is the
/// editor's when it has edits not saved yet.
struct GitFileDiff: View {
    let repo: GitRepo
    let row: GitFileRow
    @Environment(AppModel.self) private var model
    @State private var committed: String??
    @State private var current: String??

    var body: some View {
        Group {
            if let committed, let current {
                if let old = committed ?? (row.kind == .added ? "" : nil),
                   let new = current ?? (row.kind == .deleted ? "" : nil) {
                    DiffView(leftTitle: L("Last Commit"), rightTitle: L("Now"), leftText: old, rightText: new)
                } else {
                    Text("No preview for this file").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                Color.clear
            }
        }
        .task(id: row) {
            let root = repo.root, path = row.path, before = row.oldPath ?? row.path
            let draft = row.docID.flatMap { model.drafts[$0] }
            let loaded = await Task.detached {
                let old = Git.committedText(root: root, path: before)
                let new = draft ?? (try? Data(contentsOf: root.appendingPathComponent(path))).flatMap { String(data: $0, encoding: .utf8) }
                return (old, new)
            }.value
            committed = .some(loaded.0)
            current = .some(loaded.1)
        }
    }
}

/// Names for the Git side's lists, in the interface's language.
enum GitNames {
    /// "CLAUDE.md", or "pdf skill" for any file of a skill.
    static func subject(_ path: String) -> String {
        Git.skillName(of: path).map { L("%@ skill", $0) } ?? path
    }

    static func kind(_ row: GitFileRow) -> String {
        switch row.kind {
        case .added: return L("Added")
        case .deleted: return L("Deleted")
        case .renamed: return L("Renamed")
        case .modified: return L("Modified")
        case nil: return L("Unsaved")
        }
    }
}

extension Array where Element: Hashable {
    /// The elements in order, each once.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
