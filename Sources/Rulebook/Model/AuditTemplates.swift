import Foundation

/// What an audit looks for. Every template answers in the same report, so the inspector shows them alike.
/// Prompt Audit is the default: Anthropic's `/doctor prompt-audit` in Claude Code, Rulebook's own prompt in Codex.
struct AuditTemplate: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    /// What to look for, in a template someone wrote. The built-in templates' prompts are in `AgentService`.
    var prompt: String

    static let promptAuditID = "prompt-audit"
    static let codeOverProseID = "code-over-prose"

    /// Named for who wrote them. Prompt Audit is Anthropic's only in Claude Code; Codex runs Rulebook's own.
    /// Code over Prose follows a prompt @poteto posted, cut down to one file and to changes Rulebook can make.
    static func builtIn(for engine: Engine) -> [AuditTemplate] {
        [AuditTemplate(id: promptAuditID, name: engine == .claude ? L("Prompt Audit by Anthropic") : L("Prompt Audit by Rulebook"),
                       prompt: ""),
         AuditTemplate(id: codeOverProseID, name: L("Code over Prose by @poteto"), prompt: "")]
    }

    /// What the Audit button does with this template, for its tooltip.
    var help: String {
        switch id {
        case Self.promptAuditID: return L("Check this file against its project for outdated or conflicting instructions")
        case Self.codeOverProseID: return L("Find the lines that code, types, lints or tests could replace")
        default: return L("Audit this file with “%@”", displayName)
        }
    }

    /// A new template's name until it's given one.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? L("Untitled Template") : trimmed
    }

    // MARK: Saved

    private static let customKey = "auditTemplates", chosenKey = "auditTemplate"

    /// The templates people wrote, in the order they were added.
    static var saved: [AuditTemplate] {
        get {
            guard let data = UserDefaults.standard.data(forKey: customKey) else { return [] }
            return (try? JSONDecoder().decode([AuditTemplate].self, from: data)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: customKey) }
    }

    /// The template chosen in Settings.
    static var chosenID: String {
        get { UserDefaults.standard.string(forKey: chosenKey) ?? promptAuditID }
        set { UserDefaults.standard.set(newValue, forKey: chosenKey) }
    }

    /// A template by its id, or by a name typed on the command line.
    static func find(_ key: String, in custom: [AuditTemplate], engine: Engine) -> AuditTemplate? {
        let all = builtIn(for: engine) + custom
        return all.first { $0.id == key } ?? all.first { $0.displayName.localizedCaseInsensitiveCompare(key) == .orderedSame }
    }
}
