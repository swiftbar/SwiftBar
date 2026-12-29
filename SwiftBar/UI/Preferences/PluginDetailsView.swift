import Preferences
import SwiftUI

struct PluginDetailsView: View {
    @ObservedObject var md: PluginMetadata
    let plugin: Plugin
    var onReset: () -> Void = {}
    @State var isEditing: Bool = false
    @State var dependencies: String = ""
    @State var userVariableValues: [String: String] = [:]
    let screenProportion: CGFloat = 0.3
    let width: CGFloat = 400
    var body: some View {
        if #available(macOS 13.0, *) {
            detailsScrollView
                .scrollIndicators(.visible)
        } else {
            detailsScrollView
        }
    }

    private var detailsScrollView: some View {
        ScrollView {
            VStack(spacing: 0) {
                Preferences.Container(contentWidth: 500) {
                    Preferences.Section(label: {
                        HStack {
                            Text(Localizable.Preferences.PluginDetailsAbout.localized)
                            if #available(OSX 11.0, *) {
                                Button(action: {
                                    AppShared.openPluginFolder(path: plugin.file)
                                }) {
                                    Image(systemName: "folder")
                                }.padding(.trailing)
                            }
                            Spacer()
                        }
                    }, content: {})
                    Preferences.Section(label: {
                        PluginDetailsTextView(label: Localizable.Preferences.PluginDetailsName.localized,
                                              text: $md.name,
                                              width: width * screenProportion)
                    }, content: {})
                    Preferences.Section(label: {
                        PluginDetailsTextView(label: Localizable.Preferences.PluginDetailsDescription.localized,
                                              text: $md.desc,
                                              width: width * screenProportion)
                    }, content: {})
                    Preferences.Section(label: {
                        PluginDetailsTextView(label: Localizable.PluginRepository.Dependencies.localized,
                                              text: $dependencies,
                                              width: width * screenProportion)
                            .onAppear(perform: {
                                dependencies = md.dependencies.joined(separator: ",")
                            })
                    }, content: {})
                    Preferences.Section(label: {
                        HStack {
                            PluginDetailsTextView(label: "GitHub",
                                                  text: $md.github,
                                                  width: width * screenProportion)
                            PluginDetailsTextView(label: Localizable.Preferences.PluginDetailsAuthor.localized,
                                                  text: $md.author,
                                                  width: width * 0.2)
                        }
                    }, content: {})
                    Preferences.Section(bottomDivider: true, label: {
                        HStack {
                            PluginDetailsTextView(label: Localizable.Preferences.PluginDetailsVersion.localized,
                                                  text: $md.version,
                                                  width: width * screenProportion)
                            PluginDetailsTextView(label: Localizable.Preferences.PluginDetailsSchedule.localized,
                                                  text: $md.schedule,
                                                  width: width * 0.2)
                        }
                    }, content: {})
                    Preferences.Section(label: {
                        HStack {
                            Text("\(Localizable.Preferences.PluginDetailsHideMenuItems.localized):")
                            Spacer()
                        }
                    }, content: {})
                    Preferences.Section(label: {
                        HStack {
                            PluginDetailsToggleView(label: Localizable.MenuBar.AboutPlugin.localized,
                                                    state: $md.hideAbout,
                                                    width: width * screenProportion)
                            PluginDetailsToggleView(label: Localizable.Preferences.PluginDetailsHideRunInTerminal.localized,
                                                    state: $md.hideRunInTerminal,
                                                    width: width * screenProportion)
                            PluginDetailsToggleView(label: Localizable.Preferences.PluginDetailsHideLastUpdated.localized,
                                                    state: $md.hideLastUpdated,
                                                    width: width * screenProportion)
                        }
                    }, content: {})

                    Preferences.Section(bottomDivider: !md.variables.isEmpty, label: {
                        HStack {
                            PluginDetailsToggleView(label: "SwiftBar",
                                                    state: $md.hideSwiftBar,
                                                    width: width * screenProportion)

                            PluginDetailsToggleView(label: Localizable.Preferences.PluginDetailsHideDisablePlugin.localized,
                                                    state: $md.hideDisablePlugin,
                                                    width: width * screenProportion)
                        }
                    }, content: {})
                }

                // Plugin Variables Section
                if !md.variables.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(Localizable.Preferences.PluginDetailsVariables.localized)
                            .font(.headline)
                            .padding(.horizontal)
                            .padding(.top, 8)

                        ForEach(md.variables) { variable in
                            PluginVariableEditorView(
                                variable: variable,
                                value: bindingForVariable(variable)
                            )
                            .padding(.horizontal)
                        }

                        Divider()
                            .padding(.top, 4)
                    }
                }

                // Buttons section
                HStack {
                    if #available(macOS 11.0, *) {
                        Button(action: {
                            NSWorkspace.shared.open(URL(string: "https://github.com/swiftbar/SwiftBar#metadata-for-binary-plugins")!)
                        }, label: {
                            Image(systemName: "questionmark.circle")
                        }).buttonStyle(LinkButtonStyle())
                    }
                    Spacer()
                    Button(Localizable.Preferences.PluginDetailsReset.localized, action: {
                        Self.resetMetadata(of: plugin)
                        onReset()
                    })
                    Button(Localizable.Preferences.PluginDetailsSave.localized, action: {
                        md.dependencies = Self.dependencies(from: dependencies)
                        PluginMetadata.writeMetadata(metadata: md, fileURL: URL(fileURLWithPath: plugin.file))
                    })
                }
                .padding()
            }
        }
        .onAppear {
            loadUserVariableValues()
        }
        .onChange(of: plugin.id) { _ in
            loadUserVariableValues()
        }
        .id(plugin.id)
    }

    static func dependencies(from text: String) -> [String] {
        text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Drops the saved metadata and reads what the plugin file itself declares.
    static func resetMetadata(of plugin: Plugin) {
        PluginMetadata.cleanMetadata(fileURL: URL(fileURLWithPath: plugin.file))
        // A binary plugin declares nothing, so nothing would replace the old values.
        plugin.metadata = nil
        plugin.refreshPluginMetadata()
    }

    private func loadUserVariableValues() {
        userVariableValues = PluginVariableStorage.loadUserValues(pluginFile: plugin.file)
        // Fill in defaults for any missing values
        for variable in md.variables where userVariableValues[variable.name] == nil {
            userVariableValues[variable.name] = variable.defaultValue
        }
    }

    private func bindingForVariable(_ variable: PluginVariable) -> Binding<String> {
        Binding(
            get: { userVariableValues[variable.name] ?? variable.defaultValue },
            set: { newValue in
                userVariableValues[variable.name] = newValue
                PluginVariableStorage.saveUserValues(userVariableValues, pluginFile: plugin.file)
                // Refresh the plugin to apply changes
                plugin.refresh(reason: .PluginSettings)
            }
        )
    }
}

struct PluginVariableEditorView: View {
    let variable: PluginVariable
    @Binding var value: String

    // Local state for text editing to avoid refreshing on every keystroke
    @State private var editingText: String = ""
    @State private var debounceWorkItem: DispatchWorkItem?

    /// Display label: use description if available, otherwise humanize the variable name
    private var displayLabel: String {
        if !variable.description.isEmpty {
            return variable.description
        }
        return Self.humanizeVariableName(variable.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(displayLabel)
                .font(.system(.body))
            Text(variable.name)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)

            controlView
                .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var controlView: some View {
        switch variable.type {
        case .boolean:
            Toggle(isOn: Binding(
                get: { value.lowercased() == "true" },
                set: { value = $0 ? "true" : "false" }
            )) {
                EmptyView()
            }
            .toggleStyle(.switch)
        case .select:
            Picker("", selection: $value) {
                ForEach(variable.options, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 200)
        case .string, .number:
            TextField(variable.defaultValue, text: $editingText)
                .textFieldStyle(.roundedBorder)
                .onAppear { editingText = value }
                .onChange(of: editingText) { newText in
                    scheduleCommit(newText: newText)
                }
                .onChange(of: value) { newValue in
                    // External value change - update local text if different
                    if editingText != newValue {
                        debounceWorkItem?.cancel()
                        editingText = newValue
                    }
                }
        }
    }

    private func scheduleCommit(newText: String) {
        debounceWorkItem?.cancel()
        let workItem = DispatchWorkItem {
            if editingText == newText && newText != value {
                value = newText
            }
        }
        debounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    /// Converts "VAR_REFRESH_INTERVAL" → "Refresh Interval"
    static func humanizeVariableName(_ name: String) -> String {
        var cleaned = name
        if cleaned.hasPrefix("VAR_") {
            cleaned = String(cleaned.dropFirst(4))
        }
        return cleaned
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")
    }
}

struct PluginDetailsTextView: View {
    @EnvironmentObject var preferences: PreferencesStore
    let label: String
    @Binding var text: String
    let width: CGFloat
    var body: some View {
        HStack {
            HStack {
                Spacer()
                Text("\(label):")
            }.frame(width: width)
            TextField("", text: $text)
                .disabled(!PreferencesStore.shared.pluginDeveloperMode)
            Spacer()
        }
    }
}

struct PluginDetailsToggleView: View {
    let label: String
    @Binding var state: Bool
    let width: CGFloat
    var body: some View {
        HStack {
            HStack {
                Spacer()
                Text("\(label):")
            }.frame(width: width)
            Toggle("", isOn: $state)
        }
    }
}
