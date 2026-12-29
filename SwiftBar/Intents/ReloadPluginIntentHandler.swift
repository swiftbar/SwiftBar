import Intents

public class ReloadPluginIntentHandler: NSObject, ReloadPluginIntentHandling {
    @available(macOS 11.0, *)
    public func handle(intent: ReloadPluginIntent, completion: @escaping (ReloadPluginIntentResponse) -> Void) {
        // SiriKit calls handlers on a background thread; refresh (and the
        // plugin.operation ownership it manages) is serialized on main.
        DispatchQueue.main.async {
            guard let pluginID = intent.plugin?.identifier,
                  // Actions saved by older versions hold the file name of a streamable plugin.
                  let plugin = delegate.pluginManager.getPluginByNameOrID(identifier: pluginID)
            else {
                completion(ReloadPluginIntentResponse(code: .failure, userActivity: nil))
                return
            }
            delegate.pluginManager.menuBarItems[plugin.id]?.dimOnManualRefresh()
            plugin.refresh(reason: .Shortcut)
            completion(ReloadPluginIntentResponse(code: .success, userActivity: nil))
        }
    }

    @available(macOS 11.0, *)
    public func resolvePlugin(for intent: ReloadPluginIntent, with completion: @escaping (SKPluginResolutionResult) -> Void) {
        guard let plugin = intent.plugin else {
            completion(.needsValue())
            return
        }
        completion(.success(with: plugin))
    }

    @available(macOS 11.0, *)
    public func providePluginOptionsCollection(for _: ReloadPluginIntent, with completion: @escaping (INObjectCollection<SKPlugin>?, Error?) -> Void) {
        DispatchQueue.main.async {
            let plugins = delegate.pluginManager.plugins.map { SKPlugin(identifier: $0.id, display: $0.name) }
            completion(INObjectCollection(items: plugins), nil)
        }
    }
}
