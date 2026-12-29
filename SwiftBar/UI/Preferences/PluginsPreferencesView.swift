import Preferences
import SwiftUI

struct PluginsPreferencesView: View {
    @ObservedObject var pluginManager: PluginManager

    var body: some View {
        VStack {
            if pluginManager.filePlugins.isEmpty {
                Text(Localizable.Preferences.NoPluginsMessage.localized)
                    .font(.largeTitle)
                    .padding(.bottom, 50)
            } else {
                PluginsView(plugins: pluginManager.filePlugins)
            }
        }.frame(minWidth: 750, idealWidth: 750, maxWidth: .infinity, minHeight: 400, idealHeight: 400, maxHeight: .infinity)
    }
}

struct PluginsView: View {
    /// An ID stays valid when a reload replaces the plugin object.
    @State var selectedPluginID: PluginID?
    /// Changes when the selected plugin gets another metadata object.
    @State private var metadataRevision = 0

    var plugins: [Plugin]

    /// The selected plugin from the current list, or the first one when it is gone.
    static func selectedPlugin(id: PluginID?, in plugins: [Plugin]) -> Plugin? {
        plugins.first { $0.id == id } ?? plugins.first
    }

    var body: some View {
        if let plugin = Self.selectedPlugin(id: selectedPluginID, in: plugins) {
            PluginPreferencesSplitView(master: {
                SidebarView(plugins: plugins, selectedPluginID: Binding(get: { plugin.id }, set: { selectedPluginID = $0 }))
            }, detail: {
                PluginDetailsView(md: plugin.metadata ?? .empty(), plugin: plugin, onReset: { metadataRevision += 1 })
                    .id("\(plugin.id)-\(metadataRevision)")
            })
        }
    }
}

struct SidebarView: View {
    var plugins: [Plugin]
    @Binding var selectedPluginID: PluginID
    var body: some View {
        List {
            ForEach(plugins, id: \.id) { plugin in
                PluginRowView(plugin: plugin, selected: selectedPluginID == plugin.id)
                    .onTapGesture {
                        selectedPluginID = plugin.id
                    }
                    .listRowBackground(Group {
                        if selectedPluginID == plugin.id {
                            Color(NSColor.selectedContentBackgroundColor).mask(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        } else { Color.clear }
                    })
            }
        }.listStyle(SidebarListStyle())
            .frame(minWidth: 200)
    }
}

struct PluginRowView: View {
    /// Publishes changes of the enabled state made anywhere in the app.
    @ObservedObject private var preferences = PreferencesStore.shared
    var label: String {
        guard let name = plugin.metadata?.name, !name.isEmpty else {
            return plugin.name
        }
        return name
    }

    let plugin: Plugin
    var selected: Bool = false
    var body: some View {
        HStack(alignment: .center) {
            Toggle("", isOn: Self.enabledBinding(for: plugin))

            if selected {
                Text(label)
                    .foregroundColor(Color.white)
            } else {
                Text(label)
            }
        }.padding(5)
    }

    static func enabledBinding(for plugin: Plugin) -> Binding<Bool> {
        Binding(get: { plugin.enabled }, set: { enabled in
            enabled ? delegate.pluginManager.enablePlugin(plugin: plugin) :
                delegate.pluginManager.disablePlugin(plugin: plugin)
        })
    }
}

struct PluginPreferencesSplitView<Master: View, Detail: View>: View {
    var master: Master
    var detail: Detail

    init(@ViewBuilder master: () -> Master, @ViewBuilder detail: () -> Detail) {
        self.master = master()
        self.detail = detail()
    }

    var body: some View {
        let viewControllers = [NSHostingController(rootView: master), NSHostingController(rootView: detail)]
        return SplitViewController(viewControllers: viewControllers)
    }
}

struct SplitViewController: NSViewControllerRepresentable {
    typealias NSViewControllerType = NSSplitViewController

    var viewControllers: [NSViewController]

    func makeNSViewController(context _: Context) -> NSSplitViewController {
        NSSplitViewController()
    }

    func updateNSViewController(_ splitController: NSSplitViewController, context _: Context) {
        splitController.children = viewControllers
    }
}
