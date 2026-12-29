import Foundation

class PluginDebugInfo: ObservableObject {
    enum EventType: String {
        case ContentUpdate
        case ContentUpdateError
        case PluginRefresh
        case Environment
        case PluginMetadata
    }

    struct Event {
        let date: Date
        let type: EventType
        let value: String

        var eventString: String {
            "\(type): \(value)"
        }
    }

    static let maximumEventCount = 1000
    static let maximumSize = 1024 * 1024

    /// Oldest first.
    @Published private(set) var events: [Event] = []
    private var size = 0

    func addEvent(type: EventType, value: String) {
        guard PreferencesStore.shared.pluginDebugMode else {
            return
        }
        var newValue = value
        DispatchQueue.main.async { [weak self] in
            if type == .PluginRefresh {
                newValue = """

                ==================================
                \(newValue)
                ==================================

                """
            }
            self?.append(Event(date: Date(), type: type, value: newValue))
        }
    }

    /// Adds an event and drops the oldest ones beyond the limits.
    func append(_ event: Event) {
        var event = event
        if event.value.utf8.count > Self.maximumSize {
            var tail = Data()
            tail.appendKeepingTail(Data(event.value.utf8), limit: Self.maximumSize)
            event = Event(date: event.date, type: event.type, value: String(decoding: tail, as: UTF8.self))
        }

        var kept = events[...]
        kept.append(event)
        size += event.value.utf8.count
        while kept.count > Self.maximumEventCount || (size > Self.maximumSize && kept.count > 1) {
            size -= kept.removeFirst().value.utf8.count
        }
        events = Array(kept)
    }

    /// The end of the log, at most `limit` characters long.
    func newestText(limit: Int) -> String {
        var parts: [String] = []
        var length = 0
        for event in events.reversed() where length < limit {
            let part = "\n🕐 \(event.date) \(event.eventString)"
            parts.append(part)
            length += part.count + 1
        }
        return String(parts.reversed().joined(separator: "\n").suffix(limit))
    }

    func clear() {
        DispatchQueue.main.async { [weak self] in
            self?.events.removeAll()
            self?.size = 0
        }
    }
}
