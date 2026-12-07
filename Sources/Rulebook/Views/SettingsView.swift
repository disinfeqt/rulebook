import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        @Bindable var model = model
        let engine = model.engine
        Form {
            Section {
                LabeledContent("Projects folder") {
                    HStack {
                        Text(model.rootPath?.tildePath ?? L("None"))
                            .truncationMode(.middle)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                        Button("Choose…") { model.chooseFolder() }
                    }
                }
                Toggle("Include the global files in ~/.claude and ~/.codex", isOn: $model.includeGlobal)
                Picker("Language", selection: $model.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(verbatim: language.label).tag(language)
                    }
                }
            } footer: {
                if model.language != model.launchLanguage {
                    Text("The language changes the next time you open Rulebook.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Section {
                Picker("Agent", selection: $model.engine) {
                    ForEach(Engine.allCases) { engine in
                        Text(verbatim: engine.name).tag(engine)
                    }
                }
                modelRow(engine)
                TextField("Command", text: Binding(get: { model.cliOverrides[engine] ?? "" },
                                                   set: { model.cliOverrides[engine] = $0.isEmpty ? nil : $0 }),
                          prompt: Text(model.detected[engine]?.path.tildePath ?? L("Not found")))
                Toggle("Audit files again when they change", isOn: $model.autoReaudit)
                Picker("Audits at once", selection: $model.auditConcurrency) {
                    ForEach(1...4, id: \.self) { count in
                        Text(verbatim: "\(count)").tag(count)
                    }
                }
            } header: {
                Text("Audits and Merges")
            } footer: {
                Text("The agent runs with your existing login. It reads your projects and can't change them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            templates
            Section {
                Toggle("Check for updates automatically", isOn: Binding(get: { updater.checksAutomatically },
                                                                         set: { updater.checksAutomatically = $0 }))
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The agent's models by name, with the one runs get checked when none is chosen. Choosing that one again
    /// leaves the choice to the agent. An agent that can't list its models takes a typed name instead.
    @ViewBuilder private func modelRow(_ engine: Engine) -> some View {
        // Runs ignore spaces typed on their own, so the picker does too.
        let chosen = (model.models[engine] ?? "").trimmingCharacters(in: .whitespaces)
        if let catalogs = model.modelCatalogs, let catalog = catalogs[engine] {
            let options = catalog.options
            // A full name typed before shows as the alias it stands for, or as itself.
            let shown = chosen.isEmpty ? catalog.defaultID : (options.first { $0.resolved == chosen }?.id ?? chosen)
            Picker("Model", selection: Binding(get: { shown }, set: { id in
                model.models[engine] = id == catalog.defaultID ? nil : id
            })) {
                ForEach(options) { Text(verbatim: $0.name).tag($0.id) }
                if !options.contains(where: { $0.id == shown }) {
                    Divider()
                    Text(verbatim: shown).tag(shown)
                }
            }
        } else if model.modelCatalogs == nil {
            // Still asking the agent.
            Picker("Model", selection: .constant(chosen)) {
                Text(verbatim: chosen.isEmpty ? L("Default") : chosen).tag(chosen)
            }
            .disabled(true)
        } else {
            TextField("Model", text: Binding(get: { chosen }, set: { model.models[engine] = $0.isEmpty ? nil : $0 }),
                      prompt: Text("Default"))
        }
    }

    /// The picker's last item, which starts a template instead of choosing one.
    private static let newTemplate = "new"

    /// What audits look for. A template someone wrote is edited right under the picker while it's chosen.
    @ViewBuilder private var templates: some View {
        Section {
            Picker("Audit template", selection: Binding(get: { model.auditTemplateID }, set: { id in
                if id == Self.newTemplate { model.addTemplate() } else { model.auditTemplateID = id }
            })) {
                ForEach(AuditTemplate.builtIn(for: model.engine)) { Text(verbatim: $0.name).tag($0.id) }
                if !model.customTemplates.isEmpty {
                    Divider()
                    ForEach(model.customTemplates) { Text(verbatim: $0.displayName).tag($0.id) }
                }
                Divider()
                Text("New Template…").tag(Self.newTemplate)
            }
            if let id = model.customTemplates.first(where: { $0.id == model.auditTemplateID })?.id {
                TextField("Name", text: field(id, \.name), prompt: Text("Untitled Template"))
                // A prompt runs to paragraphs, so it gets the row's whole width, under its label.
                VStack(alignment: .leading, spacing: 6) {
                    Text("Prompt")
                    TextEditor(text: field(id, \.prompt))
                        .font(.body)
                        .multilineTextAlignment(.leading)
                        .scrollContentBackground(.hidden)
                        .frame(height: 120)
                        .overlay(alignment: .topLeading) {
                            if model.customTemplates.first(where: { $0.id == id })?.prompt.isEmpty ?? true {
                                Text("What to look for in the file")
                                    .foregroundStyle(.tertiary)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                        // The text view sets its lines in by 5 points; this lines them up with the label.
                        .padding(.horizontal, -5)
                }
                HStack {
                    Spacer()
                    Button("Delete Template") { model.deleteTemplate(id) }
                }
            }
        }
    }

    /// One field of a template someone wrote, found by its id, so a binding left over from a deleted one does nothing.
    private func field(_ id: String, _ path: WritableKeyPath<AuditTemplate, String>) -> Binding<String> {
        Binding(get: { model.customTemplates.first { $0.id == id }?[keyPath: path] ?? "" },
                set: { value in
                    if let i = model.customTemplates.firstIndex(where: { $0.id == id }) { model.customTemplates[i][keyPath: path] = value }
                })
    }
}
