import AppKit
import CryptoKit
import SwiftUI

enum SidebarItem: Hashable {
    case overview
    case repeatedRules
    case skills
    /// The skills of one place: a project, by its path, or "global".
    case skillsIn(String)
    case doc(String)
    /// Every repository with something to commit or push.
    case git
    /// One repository, by its path.
    case gitRepo(String)
}

/// What the sidebar lists: instruction files, skills, or repositories to commit. The switch at its top chooses.
enum SidebarKind: Hashable {
    case rules, skills, git
}

/// A place that has skills, for the sidebar: the home folder or a project, with how many pass the search field
/// and the attention filter.
struct SkillPlace: Identifiable {
    let id: String
    let name: String
    var count = 0
    var needsAttention = false

    var isGlobal: Bool { id == "global" }
}

struct AlertInfo: Identifiable {
    struct Action: Identifiable {
        let id = UUID()
        let title: String
        var role: ButtonRole? = nil
        let run: () -> Void
    }
    let id = UUID()
    let title: String
    let message: String
    var actions: [Action]
}

struct AgentJob {
    enum Kind { case audit, reconcile }
    let kind: Kind
    var steps: [String] = []
    var error: String?
    var isQueued = false
    var isRunning = true
    var startedAt = Date()
    var task: Task<Void, Never>?
}

struct CompareRequest: Identifiable { let id = UUID(); let agentsID: String; let claudeID: String }
struct RevisionReview: Identifiable { let id = UUID(); let docID: String; let revised: String }
struct ReconcileReview: Identifiable {
    let id = UUID()
    let agentsID: String
    let claudeID: String
    let result: ReconcileResult
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    @ObservationIgnored private let defaults = UserDefaults.standard
    private enum Keys {
        static let root = "rootPath", global = "includeGlobal", engine = "engine", inspector = "showInspector"
        static let autoReaudit = "autoReaudit", concurrency = "auditConcurrency"
        static func cli(_ e: Engine) -> String { "cliPath." + e.rawValue }
        static func model(_ e: Engine) -> String { "model." + e.rawValue }
    }

    // MARK: Settings

    /// The folder whose projects are scanned. Nil until the user picks one.
    var rootPath: String? {
        didSet {
            guard rootPath != oldValue else { return }
            defaults.set(rootPath, forKey: Keys.root)
            scan = nil
            selection = .overview
            skillPath = []
            rescan()
            watch()
        }
    }
    var includeGlobal: Bool { didSet { defaults.set(includeGlobal, forKey: Keys.global); rescan(); watch() } }
    /// The agent picked in Settings. Nil means the first one found on this Mac.
    var engineChoice: Engine? { didSet { defaults.set(engineChoice?.rawValue, forKey: Keys.engine); cliChecked = false } }
    /// A path typed in Settings, for a CLI that isn't where Rulebook looks.
    var cliOverrides: [Engine: String] {
        didSet {
            for e in Engine.allCases { defaults.set(cliOverrides[e], forKey: Keys.cli(e)) }
            cliChecked = false
            refreshAgents()
        }
    }
    /// Model per agent. Empty means the CLI's own default.
    var models: [Engine: String] { didSet { for e in Engine.allCases { defaults.set(models[e], forKey: Keys.model(e)) } } }
    /// Applies the next time the app opens.
    var language: AppLanguage { didSet { AppLanguage.saved = language } }
    /// Re-audit a file automatically when its content changes, in Rulebook or any other editor.
    var autoReaudit: Bool { didSet { defaults.set(autoReaudit, forKey: Keys.autoReaudit); if autoReaudit { queueChangedAudits() } } }
    var auditConcurrency: Int { didSet { defaults.set(auditConcurrency, forKey: Keys.concurrency); pumpAuditQueue() } }
    /// The templates people wrote, after the built-in ones in Settings.
    var customTemplates: [AuditTemplate] { didSet { AuditTemplate.saved = customTemplates } }
    /// The template audits run with. A file keeps one audit, so the next one replaces an audit from another template.
    var auditTemplateID: String { didSet { AuditTemplate.chosenID = auditTemplateID } }

    var auditTemplate: AuditTemplate {
        let builtIn = AuditTemplate.builtIn(for: engine)
        return (builtIn + customTemplates).first { $0.id == auditTemplateID } ?? builtIn[0]
    }

    /// Starts a template and chooses it, so its name and prompt are there to fill in.
    func addTemplate() {
        let template = AuditTemplate(id: UUID().uuidString, name: "", prompt: "")
        customTemplates.append(template)
        auditTemplateID = template.id
    }

    func deleteTemplate(_ id: String) {
        customTemplates.removeAll { $0.id == id }
        if auditTemplateID == id { auditTemplateID = AuditTemplate.promptAuditID }
    }

    // MARK: State

    var scan: ScanResult?
    var isScanning = false
    var selection: SidebarItem? = .overview {
        // A skill is open on top of one list of skills. Another list, or another page, starts without it.
        didSet { if selection != oldValue, !skillPath.isEmpty { skillPath = [] } }
    }
    /// The skill open on top of the Skills list, as the one element of its navigation path.
    var skillPath: [String] = []
    var searchText = ""
    var attentionOnly = false
    var showInspector: Bool { didSet { defaults.set(showInspector, forKey: Keys.inspector) } }
    var drafts: [String: String] = [:]
    var assessments: [String: Assessment] = [:]
    var jobs: [String: AgentJob] = [:]
    var auditQueue: [String] = []
    /// Every repository the projects are in, as git saw it at the last look. Nil until the Git side first shows.
    var gitRepos: [GitRepo]?
    /// Commits and pushes running, or that failed, by repository.
    var gitJobs: [String: GitJob] = [:]
    /// Commit messages typed for a repository. Without one, Rulebook writes it.
    var commitMessages: [String: String] = [:]
    var compare: CompareRequest?
    var revisionReview: RevisionReview?
    var reconcileReview: ReconcileReview?
    var alert: AlertInfo?
    var focusEditorOnAppear = false
    /// A line for the next file that opens to scroll to.
    @ObservationIgnored var revealLineOnAppear: Int?
    /// Agent CLIs found on this Mac.
    var detected: [Engine: URL] = [:]
    /// The models each agent offers, for Settings. Nil while they're being asked for; an agent that couldn't
    /// say is left out, and Settings takes a typed name for it instead.
    var modelCatalogs: [Engine: AgentService.ModelCatalog]?
    /// How Claude Code audits are paid for, from `claude auth status`.
    var billing: AgentService.Billing = .unknown
    /// The language the app launched in, to tell when a change in Settings is still pending.
    let launchLanguage = AppLanguage.saved

    @ObservationIgnored private var rescanQueued = false
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var pendingSelection: String?
    @ObservationIgnored private var cliChecked = false
    @ObservationIgnored private var agentsTask: Task<Void, Never>?
    @ObservationIgnored var gitTask: Task<Void, Never>?

    init() {
        rootPath = LaunchOptions.root ?? defaults.string(forKey: Keys.root)
        includeGlobal = LaunchOptions.noGlobal ? false : defaults.object(forKey: Keys.global) as? Bool ?? true
        engineChoice = defaults.string(forKey: Keys.engine).flatMap(Engine.init(rawValue:))
        var paths: [Engine: String] = [:], names: [Engine: String] = [:]
        for e in Engine.allCases {
            paths[e] = defaults.string(forKey: Keys.cli(e))
            names[e] = defaults.string(forKey: Keys.model(e))
        }
        cliOverrides = paths
        models = names
        language = launchLanguage
        showInspector = defaults.object(forKey: Keys.inspector) as? Bool ?? true
        autoReaudit = defaults.object(forKey: Keys.autoReaudit) as? Bool ?? false
        auditConcurrency = max(1, defaults.object(forKey: Keys.concurrency) as? Int ?? 2)
        customTemplates = AuditTemplate.saved
        auditTemplateID = AuditTemplate.chosenID
        assessments = AssessmentStore.load()
        refreshAgents()
        watch()
    }

    /// Scans again when a file the app shows changes on disk: in the projects folder, and in the home folder's
    /// `.claude`, `.agents` and `.codex` when the global files are included.
    private func watch() {
        watcher = nil
        guard let root = rootURL else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let global = includeGlobal ? [".claude", ".agents", ".codex"].map { home.appendingPathComponent($0) } : []
        let folders = ([root] + global).filter { FileManager.default.fileExists(atPath: $0.path) }
        watcher = FolderWatcher(folders: folders) {
            Task { @MainActor in AppModel.shared.rescan() }
        }
    }

    var rootURL: URL? {
        rootPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    }

    /// The agent that runs audits and merges.
    var engine: Engine {
        get { engineChoice ?? Engine.allCases.first { detected[$0] != nil } ?? .claude }
        set { engineChoice = newValue }
    }

    /// The model runs ask for. Without one chosen, Claude Code runs get the model in its own settings, or else
    /// its default. Settings names which.
    /// Codex can't say which model it would pick, so it's given the one Settings names.
    var agentModel: String {
        let chosen = (models[engine] ?? "").trimmingCharacters(in: .whitespaces)
        if chosen.isEmpty, engine == .codex { return modelCatalogs?[.codex]?.defaultID ?? "" }
        return chosen
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = rootURL
        panel.message = L("Choose the folder that holds your projects.")
        panel.prompt = L("Scan")
        if panel.runModal() == .OK, let url = panel.url { rootPath = url.path }
    }

    // MARK: Lookup

    func doc(_ id: String) -> Doc? { scan?.docs[id] }

    var currentDoc: Doc? {
        if case .doc(let id) = selection { return doc(id) }
        if showsSkills, let id = skillPath.last { return doc(id) }
        return nil
    }

    /// The place whose skills are listed: a project's path or "global". Nil for every skill, and for other pages.
    var skillsPlace: String? {
        if case .skillsIn(let place) = selection { return place }
        return nil
    }

    /// Whether the detail is a list of skills, of everything or of one place.
    var showsSkills: Bool {
        if case .skillsIn = selection { return true }
        return selection == .skills
    }

    func text(for doc: Doc) -> String { drafts[doc.id] ?? doc.primary.content }

    func setText(_ text: String, for id: String) {
        guard let doc = doc(id) else { return }
        if text == doc.primary.content { drafts[id] = nil } else { drafts[id] = text }
    }

    func isDirty(_ id: String) -> Bool { drafts[id] != nil }

    /// Lines and tokens of a file as it is in the editor. Only a file with unsaved changes is counted again.
    func stats(for doc: Doc) -> TextStats { drafts[doc.id].map(MarkdownScan.stats) ?? doc.savedStats }

    func sibling(of doc: Doc) -> Doc? { doc.siblingID.flatMap { self.doc($0) } }

    func insights(for doc: Doc) -> ContentInsights {
        ContentInsights.compute(text: text(for: doc), doc: doc, siblingText: sibling(of: doc).map { text(for: $0) })
    }

    func issues(for doc: Doc, insights: ContentInsights) -> [Issue] {
        (doc.staticIssues + insights.issues).sorted { $0.severity > $1.severity }
    }

    var visibleProjects: [Project] {
        guard let scan else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return scan.projects.compactMap { project in
            var ids = project.docIDs
            if attentionOnly {
                ids = ids.filter { (scan.docs[$0]?.needsAttention ?? false) || isDirty($0) }
            }
            if !query.isEmpty && !project.name.lowercased().contains(query) {
                ids = ids.filter { id in
                    guard let d = scan.docs[id] else { return false }
                    return d.title.lowercased().contains(query) || text(for: d).lowercased().contains(query)
                }
            }
            guard !ids.isEmpty else { return nil }
            var copy = project
            copy.docIDs = ids
            return copy
        }
    }

    var visibleDocIDs: [String] { visibleProjects.flatMap(\.docIDs) }

    // MARK: Navigation

    func select(_ id: String, focusEditor: Bool = false) {
        focusEditorOnAppear = focusEditor
        selection = .doc(id)
    }

    /// Opens a skill on top of the list of skills that's showing, or of the list of all of them.
    func openSkill(_ id: String) {
        focusEditorOnAppear = true
        if !showsSkills { selection = .skills }
        skillPath = [id]
    }

    /// Whether a skill passes the sidebar's search field and the attention filter.
    func isVisible(_ entry: SkillEntry) -> Bool {
        if attentionOnly, !entry.needsAttention, !(entry.docID.map(isDirty) ?? false) { return false }
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return query.isEmpty || [entry.name, entry.projectName, entry.description, entry.source].contains { $0.lowercased().contains(query) }
    }

    /// The home folder and the projects that have skills, the home folder first.
    var skillPlaces: [SkillPlace] {
        guard let scan else { return [] }
        var places: [String: SkillPlace] = [:]
        // An empty folder alone doesn't make a place. It's in the list of all skills.
        for entry in scan.skills where (entry.docID != nil || entry.needsAttention) && isVisible(entry) {
            var place = places[entry.projectID] ?? SkillPlace(id: entry.projectID, name: entry.projectName)
            if entry.docID != nil { place.count += 1 }
            place.needsAttention = place.needsAttention || entry.needsAttention
            places[entry.projectID] = place
        }
        return places.values.sorted {
            $0.isGlobal != $1.isGlobal ? $0.isGlobal : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Which kind the sidebar lists. It follows what's selected, so opening a skill from anywhere shows the
    /// skills, and choosing the other kind stays in the same project where it can.
    var sidebarKind: SidebarKind {
        get { showsSkills ? .skills : showsGit ? .git : .rules }
        set {
            guard newValue != sidebarKind else { return }
            switch newValue {
            case .git:
                // The repository of the file that's open, when it has something to commit.
                let path = currentDoc?.primary.url.path.lowercased()
                let repo = path.flatMap { p in pendingRepos.first { p.hasPrefix($0.root.path.lowercased() + "/") } }
                selection = repo.map { .gitRepo($0.id) } ?? .git
                refreshGit()
            case .skills:
                let place = currentDoc?.projectID
                selection = place.flatMap { id in scan?.skills.contains { $0.projectID == id } == true ? .skillsIn(id) : nil } ?? .skills
            case .rules:
                let file = skillsPlace.flatMap { place in scan?.projects.first { $0.id == place }?.docIDs.first }
                selection = file.map { .doc($0) } ?? .overview
            }
        }
    }

    /// Opens a file with its editor scrolled to `line` and the line selected.
    func open(_ id: String, line: Int) {
        revealLineOnAppear = line
        select(id, focusEditor: true)
    }

    func move(_ delta: Int) {
        if sidebarKind == .git {
            let ids = pendingRepos.map(\.id)
            guard !ids.isEmpty else { return }
            let next = gitRepoID.flatMap(ids.firstIndex(of:)).map { $0 + delta } ?? (delta > 0 ? 0 : ids.count - 1)
            guard ids.indices.contains(next) else { NSSound.beep(); return }
            selection = .gitRepo(ids[next])
            return
        }
        if sidebarKind == .skills {
            // On the Skills side the rows are places, so the same keys step through those.
            let places = skillPlaces.map(\.id)
            guard !places.isEmpty else { return }
            let next = skillsPlace.flatMap(places.firstIndex(of:)).map { $0 + delta } ?? (delta > 0 ? 0 : places.count - 1)
            guard places.indices.contains(next) else { NSSound.beep(); return }
            selection = .skillsIn(places[next])
            return
        }
        let ids = visibleDocIDs
        guard !ids.isEmpty else { return }
        var index = delta > 0 ? 0 : ids.count - 1
        if case .doc(let id) = selection, let i = ids.firstIndex(of: id) {
            index = max(0, min(ids.count - 1, i + delta))
            if ids[index] == id { NSSound.beep(); return }
        }
        select(ids[index], focusEditor: true)
    }

    func nextNeedingAttention() {
        let ids = visibleDocIDs.filter { doc($0)?.needsAttention == true }
        guard !ids.isEmpty else { NSSound.beep(); return }
        var start = -1
        if case .doc(let id) = selection, let i = visibleDocIDs.firstIndex(of: id) { start = i }
        let ordered = visibleDocIDs
        let next = ids.first { (ordered.firstIndex(of: $0) ?? 0) > start } ?? ids[0]
        select(next, focusEditor: true)
    }

    // MARK: Scanning

    func rescan() {
        guard let root = rootURL else { return }
        if isScanning { rescanQueued = true; return }
        isScanning = true
        let global = includeGlobal
        Task.detached(priority: .userInitiated) {
            let result = Scanner.scan(root: root, includeGlobal: global)
            await MainActor.run { AppModel.shared.finishScan(result) }
        }
    }

    /// Synchronous rescan, used right after structural changes so nothing acts on stale data.
    func rescanNow() {
        guard let root = rootURL else { return }
        finishScan(Scanner.scan(root: root, includeGlobal: includeGlobal))
    }

    private func finishScan(_ result: ScanResult) {
        let previous = scan
        // Coming back to the app starts a scan. When it finds what the last one found, nothing is replaced, so
        // no list or table is drawn again.
        if previous?.sameContent(as: result) != true { scan = result }
        isScanning = false
        // A scan follows a save, a change on disk and coming back to the app, each of which can change what git sees.
        if showsGit { refreshGit() }
        for (id, text) in drafts {
            if let d = result.docs[id], d.primary.content == text { drafts[id] = nil }
        }
        if let pending = pendingSelection, result.docs[pending] != nil {
            selection = .doc(pending)
            pendingSelection = nil
        } else if case .doc(let id) = selection, result.docs[id] == nil {
            // The document merged into another one (e.g. CLAUDE.md became an import). Follow it.
            let successor = result.docs.values.first { d in
                d.allFiles.contains { $0.id == id } || d.linkedFrom.contains { $0.file.id == id }
            } ?? previous?.docs[id].flatMap { old in result.docs.values.first { $0.locationDir == old.locationDir } }
            selection = successor.map { .doc($0.id) } ?? .overview
        }
        if case .skillsIn(let place) = selection, !result.skills.contains(where: { $0.projectID == place }) {
            selection = .skills
        }
        if let open = skillPath.last, result.docs[open] == nil {
            // The open skill's folder became a link to another one, or went to the Trash.
            let successor = result.docs.values.first { d in
                d.skill != nil && (d.allFiles.contains { $0.id == open } || d.linkedFrom.contains { $0.file.id == open })
            }
            skillPath = successor.map { [$0.id] } ?? []
        }
        if rescanQueued {
            rescanQueued = false
            rescan()
        } else if autoReaudit {
            queueChangedAudits()
        }
    }

    // MARK: Saving

    @discardableResult
    func save(_ id: String, force: Bool = false) -> Bool {
        guard let doc = doc(id), let text = drafts[id] else { return true }
        if !force {
            let changed = doc.allFiles.filter { (Scanner.readText($0.resolvedURL) ?? "") != $0.content }
            if let first = changed.first {
                alert = AlertInfo(
                    title: L("%@ changed on disk", first.displayName),
                    message: L("Another app modified %@ after Rulebook loaded it.", first.url.path.tildePath),
                    actions: [
                        .init(title: L("Overwrite"), role: .destructive) { [weak self] in self?.save(id, force: true) },
                        .init(title: L("Discard My Edits")) { [weak self] in self?.drafts[id] = nil; self?.rescan() },
                        .init(title: L("Cancel"), role: .cancel) {},
                    ])
                return false
            }
        }
        do {
            for file in doc.allFiles { try text.write(to: file.resolvedURL, atomically: true, encoding: .utf8) }
        } catch {
            alert = AlertInfo(title: L("Couldn't save %@", doc.title), message: error.localizedDescription,
                              actions: [.init(title: L("OK"), role: .cancel) {}])
            return false
        }
        drafts[id] = nil
        if var d = scan?.docs[id] {
            d.savedStats = MarkdownScan.stats(text)
            d.primary.content = text
            d.mirrors = d.mirrors.map { var m = $0; m.content = text; return m }
            scan?.docs[id] = d
        }
        rescan()  // also re-audits the file when "keep audits up to date" is on
        return true
    }

    func saveCurrent() {
        if let doc = currentDoc { save(doc.id) }
    }

    func saveAll() {
        for id in drafts.keys.sorted() where !save(id) { break }
    }

    func revertCurrent() {
        if let doc = currentDoc { drafts[doc.id] = nil }
    }

    func confirmTermination() -> NSApplication.TerminateReply {
        guard !drafts.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = LN(drafts.count, "Save changes to %d file before quitting?", "Save changes to %d files before quitting?")
        alert.informativeText = L("Your edits will be lost if you don't save them.")
        alert.addButton(withTitle: L("Save All"))
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Don't Save"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            saveAll()
            return drafts.isEmpty ? .terminateNow : .terminateCancel
        case .alertSecondButtonReturn:
            return .terminateCancel
        default:
            return .terminateNow
        }
    }

    // MARK: Files

    func reveal(_ doc: Doc) { NSWorkspace.shared.activateFileViewerSelecting([doc.primary.url]) }
    func openExternally(_ doc: Doc) { NSWorkspace.shared.open(doc.primary.resolvedURL) }

    func copyPath(_ doc: Doc) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(doc.primary.url.path, forType: .string)
    }

    private func write(_ text: String, to url: URL) -> Bool {
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            alert = AlertInfo(title: L("Couldn't save %@", url.lastPathComponent), message: error.localizedDescription,
                              actions: [.init(title: L("OK"), role: .cancel) {}])
            return false
        }
    }

    private func confirm(_ title: String, _ message: String, action: String, perform: @escaping () -> Void) {
        alert = AlertInfo(title: title, message: message, actions: [
            .init(title: action) { perform() },
            .init(title: L("Cancel"), role: .cancel) {},
        ])
    }

    func createAgents(in projectRoot: URL) {
        let url = projectRoot.appendingPathComponent("AGENTS.md")
        confirm(L("Create AGENTS.md in %@?", projectRoot.lastPathComponent),
                L("Rulebook will add %@. Claude Code, Codex and most other agents read it.", url.path.tildePath),
                action: L("Create")) { [weak self] in
            guard let self, self.write("# \(projectRoot.lastPathComponent)\n\n", to: url) else { return }
            self.pendingSelection = url.standardizedFileURL.path
            self.focusEditorOnAppear = true
            self.rescanNow()
        }
    }

    // MARK: Global rules

    /// The files Claude Code and Codex read in every project.
    static var globalRuleFiles: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".claude/CLAUDE.md"), home.appendingPathComponent(".codex/AGENTS.md")]
    }

    func confirmMoveToGlobal(_ rule: RepeatedRule) {
        let copies = rule.occurrences.filter { $0.projectID != "global" }
        let kept = copies.filter { !RepeatedRules.isCovered($0.text, by: rule.text) }
        let leaving = Set(copies.filter { RepeatedRules.isCovered($0.text, by: rule.text) }.map(\.projectID)).count
        var message = [
            "“\(rule.text)”",
            L("Rulebook will add it to %@, which Claude Code reads in every project, and to %@, which Codex reads.",
              "~/.claude/CLAUDE.md", "~/.codex/AGENTS.md"),
        ]
        if leaving > 0 {
            message.append(LN(leaving, "It comes out of %d project as an unsaved change for you to review.",
                              "It comes out of %d projects as unsaved changes for you to review."))
        }
        if !kept.isEmpty {
            let names = ListFormatter.localizedString(byJoining: Array(Set(kept.map(\.project))).sorted())
            message.append(kept.count == 1 ? L("The copy in %@ says more, so it stays.", names)
                                           : L("The copies in %@ say more, so they stay.", names))
        }
        message.append(L("Agents without a global file, like Cursor, stop getting it from the projects it leaves."))
        confirm(L("Move this rule to your global files?"), message.joined(separator: "\n\n"), action: L("Move")) { [weak self] in
            self?.moveToGlobal(rule)
        }
    }

    /// Adds the rule to the global files that don't have it yet, and takes out the copies it covers.
    /// A global file Rulebook already shows gets an unsaved change like the projects do; a new one is written.
    func moveToGlobal(_ rule: RepeatedRule) {
        var wrote = false
        for url in Self.globalRuleFiles {
            if let doc = doc(url.standardizedFileURL.path) {
                let text = self.text(for: doc)
                if !RepeatedRules.contains(rule.text, in: text) {
                    setText(RepeatedRules.appending(rule.text, to: text), for: doc.id)
                }
            } else {
                let target = url.resolvingSymlinksInPath()
                let text = Scanner.readText(target) ?? ""
                guard !RepeatedRules.contains(rule.text, in: text) else { continue }
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard write(RepeatedRules.appending(rule.text, to: text), to: target) else { return }
                wrote = true
            }
        }
        for copy in rule.occurrences where copy.projectID != "global" && RepeatedRules.isCovered(copy.text, by: rule.text) {
            guard let doc = doc(copy.docID), let text = RepeatedRules.removing(copy, from: self.text(for: doc)) else { continue }
            setText(text, for: doc.id)
        }
        if wrote { rescanNow() }
    }

    // MARK: Fixes

    func perform(_ fix: Fix, on doc: Doc) {
        switch fix {
        case .compare:
            openCompare(doc)
        case .reconcile:
            reconcile(doc)
        case .replaceWithImport(let claudeURL):
            let name = claudeURL.lastPathComponent
            confirm(L("Replace %@ with an import?", name),
                    L("%@ will contain only “@AGENTS.md”. Claude Code then loads AGENTS.md through it, so there's one file to edit.", name),
                    action: L("Replace")) { [weak self] in
                guard let self else { return }
                if self.isDirty(doc.id) { self.save(doc.id) }
                guard self.write("@AGENTS.md\n", to: claudeURL) else { return }
                self.rescanNow()
            }
        case .shareWithAgents(let claudeURL):
            let agentsURL = claudeURL.deletingLastPathComponent().appendingPathComponent("AGENTS.md")
            let content = text(for: doc)
            confirm(L("Move these rules to AGENTS.md?"),
                    L("Rulebook will create AGENTS.md with this content and reduce %@ to “@AGENTS.md”. Claude Code keeps reading the same rules, and other agents start reading them too.", claudeURL.lastPathComponent),
                    action: L("Move")) { [weak self] in
                guard let self, self.write(content, to: agentsURL), self.write("@AGENTS.md\n", to: claudeURL) else { return }
                self.drafts[doc.id] = nil
                self.pendingSelection = agentsURL.standardizedFileURL.path
                self.rescanNow()
            }
        case .createClaudeImport(let dir):
            let url = dir.appendingPathComponent("CLAUDE.md")
            confirm(L("Create a CLAUDE.md that imports AGENTS.md?"),
                    L("Claude Code will then load AGENTS.md even with a CLAUDE.local.md or a parent CLAUDE.md present."),
                    action: L("Create")) { [weak self] in
                guard let self, self.write("@AGENTS.md\n", to: url) else { return }
                self.rescanNow()
            }
        case .removeBlocks(let names):
            setText(MarkdownScan.removingBlocks(names, from: text(for: doc)), for: doc.id)
        case .retitle(let name):
            setText(MarkdownScan.retitled(text(for: doc), to: name), for: doc.id)
        case .wrapInBackticks(let raw):
            setText(MarkdownScan.wrappingInBackticks(raw, in: text(for: doc)), for: doc.id)
        case .linkSkill(let home):
            guard let skill = doc.skill else { return }
            let link = doc.locationDir.appendingPathComponent(home.folder).appendingPathComponent(skill.name)
            let target = doc.primary.resolvedURL.deletingLastPathComponent()
            confirm(L("Link this skill into %@?", home.folder),
                    L("Rulebook will add %1$@ as a link to %2$@, so agents that look in either place use the same folder.",
                      link.path.tildePath, target.path.tildePath),
                    action: L("Link")) { [weak self] in
                guard let self, self.makeLink(at: link, to: target) else { return }
                self.rescanNow()
            }
        case .moveSkillToAgents:
            guard let skill = doc.skill else { return }
            let from = doc.primary.resolvedURL.deletingLastPathComponent()
            let to = doc.locationDir.appendingPathComponent(SkillHome.agents.folder).appendingPathComponent(skill.name)
            confirm(L("Move this skill to %@?", SkillHome.agents.folder),
                    L("The folder moves to %1$@, where Codex and other agents look. A link stays at %2$@, so Claude Code keeps finding it.",
                      to.path.tildePath, skill.dir.path.tildePath),
                    action: L("Move")) { [weak self] in
                guard let self else { return }
                if self.isDirty(doc.id), !self.save(doc.id) { return }
                do {
                    try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: from, to: to)
                } catch {
                    self.showError(L("Couldn't move %@", skill.name), error)
                    return
                }
                _ = self.makeLink(at: skill.dir, to: to)
                self.rescanNow()
            }
        case .linkSkillCopies:
            guard let skill = doc.skill, !skill.copies.isEmpty else { return }
            let target = doc.primary.resolvedURL.deletingLastPathComponent()
            confirm(L("Replace the copy with a link?"),
                    L("%1$@ moves to the Trash, and a link to %2$@ takes its place. Agents keep finding the skill in both places.",
                      ListFormatter.localizedString(byJoining: skill.copies.map(\.path.tildePath)), target.path.tildePath),
                    action: L("Replace")) { [weak self] in
                guard let self else { return }
                if self.isDirty(doc.id), !self.save(doc.id) { return }
                // The scan compared names and sizes. Nothing goes to the Trash unless every file matches.
                let kept = SkillScan.signature(of: target)
                for copy in skill.copies {
                    guard SkillScan.signature(of: copy.resolvingSymlinksInPath()) == kept else {
                        self.alert = AlertInfo(title: L("The copies aren't the same"),
                                               message: L("%@ has files that differ, so it was left in place.", copy.path.tildePath),
                                               actions: [.init(title: L("OK"), role: .cancel) {}])
                        break
                    }
                    if !self.replaceWithLink(copy, target: target) { break }
                }
                self.rescanNow()
            }
        case .useSkillVersion:
            guard let skill = doc.skill, let other = sibling(of: doc), let otherSkill = other.skill else { return }
            let kept = doc.primary.resolvedURL.deletingLastPathComponent()
            let replaced = [otherSkill.dir] + otherSkill.copies
            // The version that stays ends up in .agents/skills with links to it, the layout `npx skills` writes,
            // when it's a folder of its own and the one it replaces was there.
            let agentsDir = doc.primary.isSymlink || skill.home == .agents ? nil
                : replaced.first { $0.deletingLastPathComponent().path.hasSuffix("/" + SkillHome.agents.folder) }
            let names = ListFormatter.localizedString(byJoining: replaced.map(\.path.tildePath))
            confirm(L("Use this version of %@ everywhere?", skill.name),
                    agentsDir == nil
                        ? L("%1$@ moves to the Trash, and a link to %2$@ takes its place, so every agent gets this version.", names, kept.path.tildePath)
                        : L("%1$@ moves to the Trash. This version takes its place, and %2$@ becomes a link to it, so every agent gets this version.", names, skill.dir.path.tildePath),
                    action: L("Replace")) { [weak self] in
                guard let self else { return }
                if self.isDirty(doc.id), !self.save(doc.id) { return }
                self.drafts[other.id] = nil
                defer { self.rescanNow() }
                var target = kept
                for dir in replaced {
                    do {
                        try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
                    } catch {
                        self.showError(L("Couldn't move %@ to the Trash", dir.lastPathComponent), error)
                        return
                    }
                }
                if let agentsDir {
                    do {
                        try FileManager.default.moveItem(at: kept, to: agentsDir)
                    } catch {
                        self.showError(L("Couldn't move %@", skill.name), error)
                        return
                    }
                    target = agentsDir
                    guard self.makeLink(at: skill.dir, to: target) else { return }
                }
                for dir in replaced where dir != target {
                    guard self.makeLink(at: dir, to: target) else { return }
                }
            }
        case .removeSkillLink(let url):
            removeSkillLink(url)
        case .renameSkill(let name):
            setText(SkillScan.renamed(text(for: doc), to: name), for: doc.id)
        }
    }

    // MARK: Skills

    /// The path a link in `dir` needs to reach `target`: relative when they're near each other, as tools that
    /// install skills write it, so the link survives the folder above them being moved.
    static func linkPath(from dir: URL, to target: URL) -> String {
        let a = dir.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let b = target.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var shared = 0
        while shared < a.count, shared < b.count, a[shared] == b[shared] { shared += 1 }
        guard shared > 1, a.count - shared <= 3 else { return target.path }
        return (Array(repeating: "..", count: a.count - shared) + b[shared...]).joined(separator: "/")
    }

    private func makeLink(at link: URL, to target: URL) -> Bool {
        do {
            let dir = link.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: Self.linkPath(from: dir, to: target))
            return true
        } catch {
            showError(L("Couldn't link %@", link.lastPathComponent), error)
            return false
        }
    }

    /// Moves a skill folder, or a link to one, to the Trash and puts a link to `target` where it was.
    private func replaceWithLink(_ dir: URL, target: URL) -> Bool {
        do {
            try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        } catch {
            showError(L("Couldn't move %@ to the Trash", dir.lastPathComponent), error)
            return false
        }
        return makeLink(at: dir, to: target)
    }

    /// Removes a link whose target is gone. Anything else at that path is left alone.
    func removeSkillLink(_ url: URL) {
        confirm(L("Remove this link?"),
                L("%@ points at a folder that doesn't exist. Removing it changes nothing for agents.", url.path.tildePath),
                action: L("Remove")) { [weak self] in
            let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false
            if isLink, !FileManager.default.fileExists(atPath: url.resolvingSymlinksInPath().path) {
                do { try FileManager.default.removeItem(at: url) } catch { self?.showError(L("Couldn't remove %@", url.lastPathComponent), error) }
            }
            self?.rescanNow()
        }
    }

    /// Moves a skill to the Trash: its folder, its identical copies and the links to it.
    func confirmTrashSkill(_ doc: Doc) {
        guard let skill = doc.skill else { return }
        let dirs = [skill.dir] + skill.copies + skill.links
        var message = L("%@ moves to the Trash, and agents stop finding the skill there.",
                        ListFormatter.localizedString(byJoining: dirs.map(\.path.tildePath)))
        if skill.isSynced { message += " " + L("Claude Code downloads it again while it's in your claude.ai account.") }
        if skill.source != nil {
            message += " " + L("npx skills still lists it. To remove it there too, run “npx skills remove %@”.", skill.name)
        }
        confirm(L("Move “%@” to the Trash?", skill.name), message, action: L("Move to Trash")) { [weak self] in
            guard let self else { return }
            self.drafts[doc.id] = nil
            self.trash(dirs)
        }
    }

    /// Moves several skills to the Trash at once, each with its copies and links, and with them the links and
    /// empty folders selected alongside.
    func confirmTrashSkills(_ docs: [Doc], others: [SkillEntry] = []) {
        if docs.count == 1, others.isEmpty { return confirmTrashSkill(docs[0]) }
        if docs.isEmpty, others.count == 1 { return confirmTrash(others[0]) }
        let skills = docs.compactMap(\.skill)
        let dirs = skills.flatMap { [$0.dir] + $0.copies + $0.links } + others.map(\.dir)
        guard !dirs.isEmpty else { return }
        var message = L("Their folders, with the copies of them and the links to them, move to the Trash, and agents stop finding them.")
        if skills.contains(where: \.isSynced) { message += " " + L("Claude Code downloads the ones in your claude.ai account again.") }
        if skills.contains(where: { $0.source != nil }) {
            message += " " + L("npx skills still lists the ones it installed. To remove those there too, run “npx skills remove”.")
        }
        confirm(L("Move %d skills to the Trash?", docs.count + others.count), message, action: L("Move to Trash")) { [weak self] in
            guard let self else { return }
            for doc in docs { self.drafts[doc.id] = nil }
            self.trash(dirs)
        }
    }

    /// Moves a folder that isn't a skill, such as an empty one, out of a skills folder.
    func confirmTrash(_ entry: SkillEntry) {
        confirm(L("Move “%@” to the Trash?", entry.name),
                L("%@ moves to the Trash, and agents stop finding the skill there.", entry.dir.path.tildePath),
                action: L("Move to Trash")) { [weak self] in self?.trash([entry.dir]) }
    }

    private func trash(_ dirs: [URL]) {
        for dir in dirs {
            do {
                try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
            } catch {
                showError(L("Couldn't move %@ to the Trash", dir.lastPathComponent), error)
                break
            }
        }
        rescanNow()
    }

    /// AGENTS.md and CLAUDE.md docs of a pair, in that order.
    func pair(for doc: Doc) -> (agents: Doc, claude: Doc)? {
        guard let other = sibling(of: doc) else { return nil }
        if let home = doc.skill?.home, let otherHome = other.skill?.home {
            // For skills, the version Claude Code loads goes on the right, as CLAUDE.md does.
            let order: [SkillHome] = [.agents, .codex, .claude]
            return order.firstIndex(of: home)! <= order.firstIndex(of: otherHome)! ? (doc, other) : (other, doc)
        }
        return doc.primary.kind == .agents ? (doc, other) : (other, doc)
    }

    func openCompare(_ doc: Doc) {
        guard let pair = pair(for: doc) else { return }
        compare = CompareRequest(agentsID: pair.agents.id, claudeID: pair.claude.id)
    }

    // MARK: Agent

    func resolveCLI() -> URL? {
        let override = ((cliOverrides[engine] ?? "") as NSString).expandingTildeInPath
        if !override.isEmpty {
            return FileManager.default.isExecutableFile(atPath: override) ? URL(fileURLWithPath: override) : nil
        }
        if detected[engine] == nil { detected[engine] = AgentService.locate(engine) }
        return detected[engine]
    }

    /// Finds the installed CLIs and how Claude Code is billed, off the main thread.
    func refreshAgents() {
        let overrides = cliOverrides.mapValues { ($0 as NSString).expandingTildeInPath }.filter { !$0.value.isEmpty }
        modelCatalogs = nil
        // A path typed in Settings comes a key at a time. Ask once it stops changing.
        agentsTask?.cancel()
        agentsTask = Task.detached {
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return }
            let found = Dictionary(uniqueKeysWithValues: Engine.allCases.compactMap { e in AgentService.locate(e).map { (e, $0) } })
            let cli = { (e: Engine) in overrides[e].map { URL(fileURLWithPath: $0) } ?? found[e] }
            let billing = cli(.claude).map(AgentService.billing(of:)) ?? .unknown
            await MainActor.run {
                AppModel.shared.detected = found
                AppModel.shared.billing = billing
            }
            let catalogs = Dictionary(uniqueKeysWithValues: Engine.allCases.compactMap { e in
                cli(e).flatMap { AgentService.modelCatalog(e, cli: $0) }.map { (e, $0) }
            })
            if Task.isCancelled { return }
            await MainActor.run { AppModel.shared.modelCatalogs = catalogs }
        }
    }

    /// The CLI, after checking Claude Code is new enough to audit. Shows an alert and returns nil otherwise.
    private func checkedCLI(silent: Bool = false) -> URL? {
        guard let cli = resolveCLI() else {
            if !silent { showError(L("%@ not found", engine.name), AgentError.notFound(engine)) }
            return nil
        }
        if !cliChecked, engine == .claude {
            if let v = AgentService.version(of: cli), !AgentService.isAtLeast(v, AgentService.minimumClaudeVersion) {
                if !silent { showError(L("Claude Code is out of date"), AgentError.tooOld(v)) }
                return nil
            }
        }
        cliChecked = true
        return cli
    }

    private func showError(_ title: String, _ error: Error) {
        alert = AlertInfo(title: title, message: error.localizedDescription, actions: [.init(title: L("OK"), role: .cancel) {}])
    }

    nonisolated static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The audit no longer matches what's in the editor (saved or not).
    func isAssessmentStale(_ doc: Doc) -> Bool {
        guard let a = assessments[doc.id] else { return false }
        return a.contentHash != Self.hash(text(for: doc))
    }

    /// The saved file changed since its audit.
    private func savedContentChanged(_ doc: Doc) -> Bool {
        guard let a = assessments[doc.id] else { return false }
        return a.contentHash != Self.hash(doc.primary.content)
    }

    static func reconcileJobID(_ agentsID: String) -> String { "reconcile:" + agentsID }

    func reconcileJob(for doc: Doc) -> AgentJob? {
        pair(for: doc).flatMap { jobs[Self.reconcileJobID($0.agents.id)] }
    }

    // MARK: Prompt audits

    private func isAuditable(_ doc: Doc) -> Bool {
        !doc.primary.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Files with no audit yet, or whose saved content changed since the last one.
    var auditCandidates: [Doc] {
        guard let scan else { return [] }
        return scan.projects.flatMap { $0.docIDs.compactMap { scan.docs[$0] } }
            .filter { isAuditable($0) && (assessments[$0.id] == nil || savedContentChanged($0)) }
    }

    var runningAudits: Int { jobs.values.filter { $0.kind == .audit && $0.isRunning && !$0.isQueued }.count }

    /// Average cost of this agent's past audits. Only Claude Code reports one.
    var typicalAuditCost: Double? {
        let costs = assessments.values.filter { ($0.engine ?? "claude") == engine.rawValue }.compactMap(\.costUSD)
        if costs.isEmpty { return engine == .claude ? 0.8 : nil }
        return costs.reduce(0, +) / Double(costs.count)
    }

    var typicalAuditSeconds: Double {
        let times = assessments.values.compactMap(\.durationSeconds)
        return times.isEmpty ? 60 : times.reduce(0, +) / Double(times.count)
    }

    func auditCurrent() { if let d = currentDoc { audit(d) } }

    /// Whether the file can be audited now: an instruction file, saved, and not already waiting or being audited.
    /// The audit reads the file from disk, so it would leave unsaved edits out.
    func canAudit(_ doc: Doc) -> Bool {
        doc.skill == nil && !isDirty(doc.id) && (jobs[doc.id].map { $0.error != nil } ?? true)
    }

    /// Audit one file now (ahead of anything queued).
    func audit(_ doc: Doc) {
        // Audits are written for instruction files. A skill would need its own.
        guard doc.skill == nil, !isDirty(doc.id) else { return }
        if let job = jobs[doc.id], job.isRunning { return }
        guard checkedCLI() != nil else { return }
        showInspector = true
        enqueueAudits([doc.id], front: true)
    }

    func confirmAuditAll() {
        let docs = auditCandidates.filter { jobs[$0.id] == nil }
        guard !docs.isEmpty, checkedCLI() != nil else { return }
        let minutes = max(1, Int((typicalAuditSeconds * Double(docs.count) / Double(auditConcurrency) / 60).rounded(.up)))
        var message = L("%1$@ reads each file and its project without changing anything. This takes about %2$d min.", engine.name, minutes) + "\n"
        if engine == .claude, case .plan(let plan) = billing {
            message += L("It counts toward your Claude %@ plan's usage limits.", plan)
        } else if engine == .claude, billing == .metered, let cost = typicalAuditCost {
            message += L("Estimated cost: about $%d.", Int(max(1, (cost * Double(docs.count)).rounded())))
        } else {
            message += L("It counts toward your %@ usage.", engine.name)
        }
        alert = AlertInfo(
            title: LN(docs.count, "Audit %d file?", "Audit %d files?"),
            message: message,
            actions: [
                .init(title: L("Audit")) { [weak self] in self?.enqueueAudits(docs.map(\.id)) },
                .init(title: L("Cancel"), role: .cancel) {},
            ])
    }

    /// Queue re-audits for files whose saved content changed since their last audit.
    func queueChangedAudits() {
        guard scan != nil else { return }
        let changed = auditCandidates.filter { assessments[$0.id] != nil && jobs[$0.id] == nil && !isDirty($0.id) }
        if !changed.isEmpty, checkedCLI(silent: true) != nil { enqueueAudits(changed.map(\.id)) }
    }

    func enqueueAudits(_ ids: [String], front: Bool = false) {
        var added: [String] = []
        for id in ids where jobs[id] == nil || jobs[id]?.error != nil {
            var job = AgentJob(kind: .audit)
            job.isQueued = true
            jobs[id] = job
            added.append(id)
        }
        if front {
            auditQueue.removeAll { ids.contains($0) }
            auditQueue.insert(contentsOf: ids.filter { jobs[$0]?.isQueued == true }, at: 0)
        } else {
            auditQueue.append(contentsOf: added)
        }
        pumpAuditQueue()
    }

    private func pumpAuditQueue() {
        while runningAudits < auditConcurrency, !auditQueue.isEmpty {
            startAudit(auditQueue.removeFirst())
        }
    }

    private func startAudit(_ id: String) {
        guard let doc = doc(id), let cli = resolveCLI() else { jobs[id] = nil; return }
        let cwd: URL, path: String
        if doc.role == .global {
            cwd = doc.primary.containingDir
            path = doc.primary.name
        } else {
            let root = URL(fileURLWithPath: doc.projectID, isDirectory: true)
            cwd = root
            path = Scanner.relative(doc.primary.url, to: root) ?? doc.primary.name
        }
        let hash = Self.hash(doc.primary.content)
        let engine = engine, model = agentModel, template = auditTemplate
        jobs[id]?.isQueued = false
        jobs[id]?.startedAt = Date()
        jobs[id]?.task = Task { [weak self] in
            do {
                var result = try await AgentService.audit(engine: engine, template: template, relativePath: path, cwd: cwd,
                                                          cli: cli, model: model, language: .active) { step in
                    Task { @MainActor in AppModel.shared.jobs[id]?.steps.append(step) }
                }
                result.contentHash = hash
                self?.assessments[id] = result
                AssessmentStore.save(self?.assessments ?? [:])
                self?.jobs[id] = nil
            } catch {
                if !Task.isCancelled {
                    self?.jobs[id]?.isRunning = false
                    self?.jobs[id]?.error = error.localizedDescription
                    if case AgentError.limit(let message) = error { self?.pauseAudits(message) }
                }
            }
            self?.pumpAuditQueue()
        }
    }

    /// After a usage limit, the files still waiting would all fail the same way. Take them off the queue
    /// and say so once, instead of marking each one failed.
    private func pauseAudits(_ message: String) {
        let waiting = auditQueue
        guard !waiting.isEmpty else { return }
        auditQueue.removeAll()
        for id in waiting { jobs[id] = nil }
        alert = AlertInfo(title: L("Audits paused"),
                          message: message + "\n" + LN(waiting.count, "%d file was left unaudited.", "%d files were left unaudited."),
                          actions: [.init(title: L("OK"), role: .cancel) {}])
    }

    func cancelJob(_ id: String) {
        auditQueue.removeAll { $0 == id }
        jobs[id]?.task?.cancel()
        jobs[id] = nil
        pumpAuditQueue()
    }

    func stopAllAudits() {
        auditQueue.removeAll()
        for (id, job) in jobs where job.kind == .audit {
            job.task?.cancel()
            jobs[id] = nil
        }
    }

    // MARK: Merge

    func reconcile(_ doc: Doc) {
        guard doc.skill == nil, let pair = pair(for: doc) else { return }
        let jobID = Self.reconcileJobID(pair.agents.id)
        if jobs[jobID]?.isRunning == true { return }
        guard let cli = resolveCLI() else {
            showError(L("%@ not found", engine.name), AgentError.notFound(engine))
            return
        }
        compare = nil
        let agentsText = text(for: pair.agents), claudeText = text(for: pair.claude)
        let agentsID = pair.agents.id, claudeID = pair.claude.id
        let project = doc.projectName, dir = URL(fileURLWithPath: doc.projectID, isDirectory: true), engine = engine, model = agentModel
        var job = AgentJob(kind: .reconcile)
        job.task = Task { [weak self] in
            do {
                let result = try await AgentService.reconcile(
                    engine: engine, projectName: project, dir: dir, agentsText: agentsText, claudeText: claudeText,
                    cli: cli, model: model, language: .active) { step in
                    Task { @MainActor in AppModel.shared.jobs[jobID]?.steps.append(step) }
                }
                self?.jobs[jobID] = nil
                self?.reconcileReview = ReconcileReview(agentsID: agentsID, claudeID: claudeID, result: result)
            } catch {
                if Task.isCancelled { self?.jobs[jobID] = nil; return }
                self?.jobs[jobID]?.isRunning = false
                self?.jobs[jobID]?.error = error.localizedDescription
            }
        }
        jobs[jobID] = job
    }

    /// Puts the merged text into both files and saves them together, so neither is left half merged.
    func applyReconcile(_ review: ReconcileReview) {
        setText(review.result.agentsMD, for: review.agentsID)
        setText(review.result.claudeMD, for: review.claudeID)
        reconcileReview = nil
        if save(review.agentsID) { save(review.claudeID) }
        select(review.agentsID)
    }
}

enum AssessmentStore {
    static var url: URL {
        let dir = LaunchOptions.storeDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Rulebook", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("assessments.json")
    }

    static func load() -> [String: Assessment] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: Assessment].self, from: data)) ?? [:]
    }

    static func save(_ assessments: [String: Assessment]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(assessments) { try? data.write(to: url, options: .atomic) }
    }
}
