import Cocoa
import Foundation
import os

enum PluginMetadataType: String {
    case bitbar
    case xbar
    case swiftbar
}

// MARK: - Plugin Variable Support (xbar.var)

enum PluginVariableType: String, Codable {
    case string
    case number
    case boolean
    case select
}

struct PluginVariable: Codable, Identifiable, Hashable {
    var id: String { name }
    let type: PluginVariableType
    let name: String
    let defaultValue: String
    let description: String
    let options: [String]  // For select type

    init(type: PluginVariableType, name: String, defaultValue: String, description: String, options: [String] = []) {
        self.type = type
        self.name = name
        self.defaultValue = defaultValue
        self.description = description
        self.options = options
    }
}

enum PluginMetadataOption: String, CaseIterable {
    case title
    case version
    case author
    case github = "author.github"
    case desc
    case about
    case image
    case dependencies
    case droptypes
    case schedule
    case type
    case hideAbout
    case hideRunInTerminal
    case hideLastUpdated
    case hideDisablePlugin
    case hideSwiftBar
    case environment
    case runInBash
    case refreshOnOpen
    case collapseOnClose
    case persistentWebView
    case useTrailingStreamSeparator
    case alwaysVisible
    case timeout
    case refreshParams

    var optionType: [PluginMetadataType] {
        switch self {
        case .title, .version, .author, .github, .desc, .about, .image, .dependencies:
            [.bitbar, .xbar]
        case .runInBash, .environment, .schedule, .type, .hideAbout, .hideRunInTerminal, .hideLastUpdated, .hideDisablePlugin, .hideSwiftBar, .refreshOnOpen, .collapseOnClose, .persistentWebView, .useTrailingStreamSeparator, .alwaysVisible, .timeout, .refreshParams:
            [.swiftbar]
        case .droptypes:
            [.xbar, .swiftbar]
        }
    }
}

class PluginMetadata: ObservableObject {
    @Published var name: String
    @Published var version: String
    @Published var author: String
    @Published var github: String
    @Published var desc: String
    @Published var previewImageURL: URL?
    @Published var dependencies: [String]
    @Published var aboutURL: URL?
    @Published var dropTypes: [String]
    @Published var schedule: String
    @Published var type: PluginType
    @Published var hideAbout: Bool
    @Published var hideRunInTerminal: Bool
    @Published var hideLastUpdated: Bool
    @Published var hideDisablePlugin: Bool
    @Published var hideSwiftBar: Bool
    @Published var environment: [String: String]
    @Published var runInBash: Bool
    @Published var refreshOnOpen: Bool
    @Published var collapseOnClose: Bool
    @Published var persistentWebView: Bool
    @Published var useTrailingStreamSeparator: Bool
    @Published var alwaysVisible: Bool
    /// Seconds a single run may take, or nil when it may take as long as it needs.
    @Published var timeout: TimeInterval?
    /// Parameters of refreshplugin links the plugin accepts.
    @Published var refreshParams: [String]
    @Published var variables: [PluginVariable]

    var isEmpty: Bool {
        name.isEmpty
            && version.isEmpty
            && author.isEmpty
            && github.isEmpty
            && desc.isEmpty
            && previewImageURL == nil
            && dependencies.isEmpty
            && aboutURL == nil
            && environment.isEmpty
            && variables.isEmpty
            && dropTypes.isEmpty
            && !hasDisplayedSettings
    }

    /// Whether the About window lists any plugin settings.
    var hasDisplayedSettings: Bool {
        type != .Executable || !schedule.isEmpty || !runInBash || refreshOnOpen || collapseOnClose || persistentWebView
    }

    var nextDate: Date? {
        // parse schedule string and return the minimum date
        let now = Date()
        return CronSchedule.expressions(in: schedule).compactMap { CronSchedule($0)?.next(after: now) }.min()
    }

    init(name: String = "", version: String = "", author: String = "", github: String = "", desc: String = "", previewImageURL: URL? = nil, dependencies: [String] = [], aboutURL: URL? = nil, dropTypes: [String] = [], schedule: String = "", type: PluginType = .Executable, hideAbout: Bool = false, hideRunInTerminal: Bool = false, hideLastUpdated: Bool = false, hideDisablePlugin: Bool = false, hideSwiftBar: Bool = false, environment: [String: String] = [:], runInBash: Bool = true, refreshOnOpen: Bool = false, collapseOnClose: Bool = false, persistentWebView: Bool = false, useTrailingStreamSeparator: Bool = false, alwaysVisible: Bool = false, timeout: TimeInterval? = nil, refreshParams: [String] = [], variables: [PluginVariable] = []) {
        self.name = name
        self.version = version
        self.author = author
        self.github = github
        self.desc = desc
        self.previewImageURL = previewImageURL
        self.dependencies = dependencies
        self.dropTypes = dropTypes
        self.schedule = schedule
        self.aboutURL = aboutURL
        self.type = type
        self.hideAbout = hideAbout
        self.hideRunInTerminal = hideRunInTerminal
        self.hideLastUpdated = hideLastUpdated
        self.hideDisablePlugin = hideDisablePlugin
        self.hideSwiftBar = hideSwiftBar
        self.environment = environment
        self.runInBash = runInBash
        self.refreshOnOpen = refreshOnOpen
        self.collapseOnClose = collapseOnClose
        self.persistentWebView = persistentWebView
        self.useTrailingStreamSeparator = useTrailingStreamSeparator
        self.alwaysVisible = alwaysVisible
        self.timeout = timeout
        self.refreshParams = refreshParams
        self.variables = variables
    }

    var shouldRunInBash: Bool {
        if PreferencesStore.shared.disableBashWrapper {
            return false
        }
        return runInBash
    }

    private static func tagValue(named name: String, types: [PluginMetadataType], in script: String) -> String {
        let values = types.compactMap { prefix in
            script.slice(from: "<\(prefix).\(name)>", to: "</\(prefix).\(name)>")
        }
        return values.last ?? ""
    }

    private static func pluginType(script: String) -> PluginType {
        let value = tagValue(named: PluginMetadataOption.type.rawValue, types: PluginMetadataOption.type.optionType, in: script)
        return PluginType(rawValue: value.capitalized) ?? .Executable
    }

    /// The type a plugin file declares, without parsing the rest of its metadata.
    static func pluginType(fileURL: URL) -> PluginType {
        // Metadata in extended attributes replaces the one in the script
        guard let script = attributeMetadata(fileURL: fileURL) ?? (try? String(contentsOf: fileURL)) else {
            return .Executable
        }
        return pluginType(script: script)
    }

    static func parser(script: String) -> PluginMetadata {
        func getTagValue(tag: PluginMetadataOption) -> String {
            tagValue(named: tag.rawValue, types: tag.optionType, in: script)
        }

        func getList(tag: PluginMetadataOption) -> [String] {
            getTagValue(tag: tag).components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        // Parse variable tags like <xbar.var>string(VAR_LOCATION="Cupertino"): Your location.</xbar.var>
        // or <xbar.var>select(VAR_STYLE="normal"): Which style. [small, normal, big]</xbar.var>
        func parseVarTags() -> [PluginVariable] {
            var variables: [PluginVariable] = []

            // Defaults can be double-quoted strings or bare tokens such as 15 and false.
            // Groups: 1=type, 2=name, 3=default, 4=description+options
            let pattern = #"<(?:xbar|swiftbar)\.var>\s*(string|number|boolean|select)\s*\(\s*([^=\s]+)\s*=\s*("[^"]*"|[^\s"'()]+)\s*\)\s*:\s*(.*?)\s*<\/(?:xbar|swiftbar)\.var>"#

            do {
                let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
                let range = NSRange(location: 0, length: script.utf16.count)
                let matches = regex.matches(in: script, options: [], range: range)

                for match in matches {
                    guard match.numberOfRanges > 4,
                          let typeRange = Range(match.range(at: 1), in: script),
                          let nameRange = Range(match.range(at: 2), in: script),
                          let defaultRange = Range(match.range(at: 3), in: script),
                          let descRange = Range(match.range(at: 4), in: script)
                    else { continue }

                    let typeStr = String(script[typeRange])
                    let name = String(script[nameRange])
                    let token = script[defaultRange]
                    let defaultValue = token.first == "\"" ? String(token.dropFirst().dropLast()) : String(token)
                    let descAndOptions = String(script[descRange])

                    guard let varType = PluginVariableType(rawValue: typeStr) else { continue }

                    // Parse description and options (for select type)
                    var description = descAndOptions
                    var options: [String] = []

                    // Check for options in square brackets: [option1, option2, ...]
                    if let bracketStart = descAndOptions.lastIndex(of: "["),
                       let bracketEnd = descAndOptions.lastIndex(of: "]"),
                       bracketStart < bracketEnd {
                        description = String(descAndOptions[..<bracketStart]).trimmingCharacters(in: .whitespaces)
                        let optionsStr = descAndOptions[descAndOptions.index(after: bracketStart)..<bracketEnd]
                        options = optionsStr.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    }

                    // Remove trailing period from description if present
                    if description.hasSuffix(".") {
                        description = String(description.dropLast())
                    }

                    let variable = PluginVariable(
                        type: varType,
                        name: name,
                        defaultValue: defaultValue,
                        description: description,
                        options: options
                    )
                    variables.append(variable)
                }
            } catch {
                print("Error parsing variable tags: \(error)")
            }

            return variables
        }

        var imageURL: URL?
        if !getTagValue(tag: .image).isEmpty {
            imageURL = URL(string: getTagValue(tag: .image))
        }
        var aboutURL: URL?
        // xbar documents this tag as `abouturl`
        for name in [PluginMetadataOption.about.rawValue, "abouturl"] where aboutURL == nil {
            aboutURL = URL(string: tagValue(named: name, types: PluginMetadataOption.about.optionType, in: script))
        }

        let schedule = getTagValue(tag: .schedule)
        for expression in CronSchedule.expressions(in: schedule) where CronSchedule(expression) == nil {
            os_log("Ignoring invalid cron expression: %{public}@", log: Log.plugin, type: .error, expression)
        }

        var timeout: TimeInterval?
        let timeoutValue = getTagValue(tag: .timeout).trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(timeoutValue), seconds.isFinite, seconds > 0 {
            timeout = seconds
        } else if !timeoutValue.isEmpty {
            os_log("Ignoring invalid plugin timeout: %{public}@", log: Log.plugin, type: .error, timeoutValue)
        }

        // Parse variables from var tags
        let variables = parseVarTags()

        // Parse environment from both environment tag and var tags
        var environment: [String: String] = [:]

        // First, add default values from variables
        for variable in variables {
            environment[variable.name] = variable.defaultValue
        }

        // Then, parse the environment tag if present
        if !getTagValue(tag: .environment).isEmpty {
            let envString = getTagValue(tag: .environment)

            // Handle both formats: with brackets [...] and without
            let processedString = envString.starts(with: "[") && envString.hasSuffix("]")
                ? String(envString.dropFirst().dropLast())
                : envString

            // Try both separators: = and :
            for strSegment in processedString.split(separator: ",") {
                let str = String(strSegment) // Convert Substring to String for easier processing
                let equalsIndex = str.firstIndex(of: "=")
                let colonIndex = str.firstIndex(of: ":")

                var key: String?
                var value: String?

                if let eqIdx = equalsIndex, let colIdx = colonIndex {
                    // Both separators are present, decide which one is primary
                    if str.distance(from: str.startIndex, to: eqIdx) < str.distance(from: str.startIndex, to: colIdx) {
                        // '=' comes first, so it's the separator
                        key = str[..<eqIdx].trimmingCharacters(in: .whitespaces)
                        value = str[str.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                    } else {
                        // ':' comes first or at the same position (though same position is unlikely for distinct chars), so it's the separator
                        key = str[..<colIdx].trimmingCharacters(in: .whitespaces)
                        value = str[str.index(after: colIdx)...].trimmingCharacters(in: .whitespaces)
                    }
                } else if let eqIdx = equalsIndex {
                    // Only '=' is present
                    key = str[..<eqIdx].trimmingCharacters(in: .whitespaces)
                    value = str[str.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                } else if let colIdx = colonIndex {
                    // Only ':' is present
                    key = str[..<colIdx].trimmingCharacters(in: .whitespaces)
                    value = str[str.index(after: colIdx)...].trimmingCharacters(in: .whitespaces)
                }

                if let finalKey = key, let finalValue = value, !finalKey.isEmpty {
                    environment[finalKey] = finalValue
                }
            }
        }

        return PluginMetadata(name: getTagValue(tag: .title),
                              version: getTagValue(tag: .version),
                              author: getTagValue(tag: .author),
                              github: getTagValue(tag: .github),
                              desc: getTagValue(tag: .desc),
                              previewImageURL: imageURL,
                              dependencies: getList(tag: .dependencies),
                              aboutURL: aboutURL,
                              dropTypes: getList(tag: .droptypes),
                              schedule: schedule,
                              type: pluginType(script: script),
                              hideAbout: getTagValue(tag: .hideAbout) == "true",
                              hideRunInTerminal: getTagValue(tag: .hideRunInTerminal) == "true",
                              hideLastUpdated: getTagValue(tag: .hideLastUpdated) == "true",
                              hideDisablePlugin: getTagValue(tag: .hideDisablePlugin) == "true",
                              hideSwiftBar: getTagValue(tag: .hideSwiftBar) == "true",
                              environment: environment,
                              runInBash: getTagValue(tag: .runInBash) == "false" ? false : true,
                              refreshOnOpen: getTagValue(tag: .refreshOnOpen) == "true" ? true : false,
                              collapseOnClose: getTagValue(tag: .collapseOnClose) == "true",
                              persistentWebView: getTagValue(tag: .persistentWebView) == "true" ? true : false,
                              useTrailingStreamSeparator: getTagValue(tag: .useTrailingStreamSeparator) == "true" ? true : false,
                              alwaysVisible: getTagValue(tag: .alwaysVisible) == "true",
                              timeout: timeout,
                              refreshParams: getList(tag: .refreshParams),
                              variables: variables)
    }

    private static func attributeMetadata(fileURL: URL) -> String? {
        guard let base64 = try? fileURL.extendedAttribute(forName: "com.ameba.SwiftBar"),
              let decodedData = Data(base64Encoded: base64),
              let decodedString = String(data: decodedData, encoding: .utf8)
        else {
            return nil
        }
        return decodedString
    }

    static func parser(fileURL: URL) -> PluginMetadata? {
        attributeMetadata(fileURL: fileURL).map { parser(script: $0) }
    }

    static func writeMetadata(metadata: PluginMetadata, fileURL: URL) {
        let metadataString = metadata.genereteMetadataString()
        if let encodedString = metadataString.data(using: .utf8)?.base64EncodedData() {
            try? fileURL.setExtendedAttribute(data: encodedString, forName: "com.ameba.SwiftBar")
            return
        }
    }

    static func cleanMetadata(fileURL: URL) {
        try? fileURL.removeExtendedAttribute(forName: "com.ameba.SwiftBar")
    }

    static func empty() -> PluginMetadata {
        PluginMetadata()
    }

    func genereteMetadataString() -> String {
        var result = ""
        for option in PluginMetadataOption.allCases {
            var value = ""
            switch option {
            case .title:
                value = name
            case .version:
                value = version
            case .author:
                value = author
            case .github:
                value = github
            case .desc:
                value = desc
            case .about:
                value = aboutURL?.absoluteString ?? ""
            case .image:
                value = previewImageURL?.absoluteString ?? ""
            case .dependencies:
                value = dependencies.joined(separator: ",")
            case .droptypes:
                value = dropTypes.joined(separator: ",")
            case .schedule:
                value = schedule
            case .type:
                value = type == .Streamable ? type.rawValue : ""
            case .hideAbout:
                value = hideAbout ? "true" : ""
            case .hideRunInTerminal:
                value = hideRunInTerminal ? "true" : ""
            case .hideLastUpdated:
                value = hideLastUpdated ? "true" : ""
            case .hideDisablePlugin:
                value = hideDisablePlugin ? "true" : ""
            case .hideSwiftBar:
                value = hideSwiftBar ? "true" : ""
            case .environment:
                value = environment.isEmpty ? "" : "[\(environment.map { "\($0.key)=\($0.value)" }.joined(separator: ","))]"
            case .runInBash:
                value = runInBash ? "" : "false"
            case .refreshOnOpen:
                value = refreshOnOpen ? "true" : ""
            case .collapseOnClose:
                value = collapseOnClose ? "true" : ""
            case .persistentWebView:
                value = persistentWebView ? "true" : ""
            case .useTrailingStreamSeparator:
                value = useTrailingStreamSeparator ? "true" : ""
            case .alwaysVisible:
                value = alwaysVisible ? "true" : ""
            case .timeout:
                value = timeout.map { String(format: "%g", $0) } ?? ""
            case .refreshParams:
                value = refreshParams.joined(separator: ",")
            }
            guard !value.isEmpty else { continue }
            let tag = option
            let prefix = tag.optionType.last!.rawValue
            result.append("\n<\(prefix).\(tag.rawValue)>\(value)</\(prefix).\(tag.rawValue)>")
        }

        return result.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Cron Schedule

/// A cron expression with five fields, or six when it starts with seconds.
///
/// Times are wall clock times. When clocks go forward over a run at a fixed time,
/// it runs right after the change. When they go back, it runs only the first time.
/// Expressions with `*` in the minute or hour field simply follow the clock.
struct CronSchedule {
    private let seconds: [Int]
    private let minutes: [Int]
    private let hours: [Int]
    private let daysOfMonth: Set<Int>
    private let months: Set<Int>
    private let daysOfWeek: Set<Int>
    private let matchesEitherDay: Bool
    private let isFixedTime: Bool

    private static let monthNames = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    private static let weekdayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
    /// Longer than any gap between leap days, including the eight years around 2100.
    private static let searchedMonths = 40 * 12

    static func expressions(in schedule: String) -> [String] {
        schedule.components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    init?(_ expression: String) {
        var fields = expression.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        if fields.count == 5 { fields.insert("0", at: 0) }
        guard fields.count == 6,
              let seconds = Self.values(of: fields[0], in: 0 ... 59),
              let minutes = Self.values(of: fields[1], in: 0 ... 59),
              let hours = Self.values(of: fields[2], in: 0 ... 23),
              let daysOfMonth = Self.values(of: fields[3], in: 1 ... 31),
              let months = Self.values(of: fields[4], in: 1 ... 12, names: Self.monthNames, firstName: 1),
              let daysOfWeek = Self.values(of: fields[5], in: 0 ... 7, names: Self.weekdayNames, firstName: 0)
        else { return nil }

        self.seconds = seconds.sorted()
        self.minutes = minutes.sorted()
        self.hours = hours.sorted()
        self.daysOfMonth = daysOfMonth
        self.months = months
        self.daysOfWeek = Set(daysOfWeek.map { $0 % 7 })
        // Standard cron: when both day fields are restricted, either one is enough.
        matchesEitherDay = !fields[3].hasPrefix("*") && !fields[5].hasPrefix("*")
        isFixedTime = !fields[1].hasPrefix("*") && !fields[2].hasPrefix("*")
    }

    private static func values(of field: String, in range: ClosedRange<Int>, names: [String] = [], firstName: Int = 0) -> Set<Int>? {
        func number(_ text: Substring) -> Int? {
            if let index = names.firstIndex(of: String(text)) { return index + firstName }
            guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(text), range.contains(value) else { return nil }
            return value
        }

        var result: Set<Int> = []
        for part in field.split(separator: ",", omittingEmptySubsequences: false) {
            let stepParts = part.split(separator: "/", omittingEmptySubsequences: false)
            var step = 1
            if stepParts.count == 2 {
                guard let value = Int(stepParts[1]), value > 0 else { return nil }
                step = value
            } else if stepParts.count > 2 {
                return nil
            }

            var first = range.lowerBound
            // 7 is another name for Sunday, so open-ended weekday ranges stop before it.
            var last = names == weekdayNames ? 6 : range.upperBound
            if stepParts[0] != "*" {
                let bounds = stepParts[0].split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count <= 2, let start = number(bounds[0]) else { return nil }
                first = start
                if bounds.count == 2 {
                    guard let end = number(bounds[1]) else { return nil }
                    // A range up to Sunday, such as fri-sun, ends the week.
                    last = bounds[1] == "sun" && start > 0 ? 7 : end
                } else {
                    last = stepParts.count == 1 ? start : max(start, last)
                }
            }
            guard first <= last else { return nil }
            result.formUnion(stride(from: first, through: last, by: step))
        }
        return result
    }

    /// The first run after `date` in the time zone of `calendar`, or nil if the schedule never matches.
    func next(after date: Date, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone

        let earliest = Int(date.timeIntervalSince1970.rounded(.down)) + 1
        let start = gregorian.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(earliest)))
        guard let startYear = start.year, let startMonth = start.month, let startDay = start.day else { return nil }

        for offset in 0 ... Self.searchedMonths {
            let year = startYear + (startMonth - 1 + offset) / 12
            let month = (startMonth - 1 + offset) % 12 + 1
            guard months.contains(month),
                  let monthStart = gregorian.date(from: DateComponents(year: year, month: month, day: 1, hour: 12)),
                  let days = gregorian.range(of: .day, in: .month, for: monthStart)
            else { continue }
            let firstWeekday = gregorian.component(.weekday, from: monthStart) - 1

            for day in days where offset > 0 || day >= startDay {
                let matchesDayOfMonth = daysOfMonth.contains(day)
                let matchesDayOfWeek = daysOfWeek.contains((firstWeekday + day - 1) % 7)
                guard matchesEitherDay ? matchesDayOfMonth || matchesDayOfWeek : matchesDayOfMonth && matchesDayOfWeek else { continue }
                // Noon exists on every day; midnight may be skipped by a clock change.
                if let noon = gregorian.date(from: DateComponents(year: year, month: month, day: day, hour: 12)),
                   let match = firstRun(onDayOf: noon, notBefore: earliest, calendar: gregorian)
                {
                    return Date(timeIntervalSince1970: TimeInterval(match))
                }
            }
        }
        return nil
    }

    /// Walks the parts of a day between clock changes. Instants are seconds since 1970,
    /// clock times are seconds since midnight.
    private func firstRun(onDayOf noon: Date, notBefore earliest: Int, calendar: Calendar) -> Int? {
        guard let interval = calendar.dateInterval(of: .day, for: noon) else { return nil }
        let timeZone = calendar.timeZone
        let dayEnd = Int(interval.end.timeIntervalSince1970)
        var partStart = Int(interval.start.timeIntervalSince1970)
        // The offset before the day tells whether it starts with a clock change.
        var utcOffset = timeZone.secondsFromGMT(for: interval.start.addingTimeInterval(-1))
        let noonClock = Int(noon.timeIntervalSince1970) + timeZone.secondsFromGMT(for: noon)
        let midnight = noonClock - 12 * 3600
        // Clock times before this one have already occurred today.
        var reachedClock = 0

        while partStart < dayEnd {
            let newOffset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(partStart)))
            let clockBefore = max(0, partStart + utcOffset - midnight)
            let clockAfter = partStart + newOffset - midnight
            utcOffset = newOffset
            if isFixedTime, partStart >= earliest, clockBefore < clockAfter,
               firstMatch(from: clockBefore, before: clockAfter) != nil
            {
                return partStart
            }

            var partEnd = dayEnd
            if let change = timeZone.nextDaylightSavingTimeTransition(after: Date(timeIntervalSince1970: TimeInterval(partStart))) {
                partEnd = min(dayEnd, Int(change.timeIntervalSince1970))
            }
            guard partEnd > partStart else { return nil }

            var from = max(partStart, earliest) + utcOffset - midnight
            if isFixedTime { from = max(from, reachedClock) }
            let clockEnd = partEnd + utcOffset - midnight
            if let match = firstMatch(from: from, before: clockEnd) {
                return match - utcOffset + midnight
            }
            reachedClock = max(reachedClock, clockEnd)
            partStart = partEnd
        }
        return nil
    }

    private func firstMatch(from start: Int, before end: Int) -> Int? {
        for hour in hours where hour * 3600 + 3599 >= start {
            for minute in minutes where hour * 3600 + minute * 60 + 59 >= start {
                for second in seconds {
                    let time = hour * 3600 + minute * 60 + second
                    guard time >= start else { continue }
                    return time < end ? time : nil
                }
            }
        }
        return nil
    }
}

// MARK: - Plugin Variable Storage

class PluginVariableStorage {
    /// Get the variables file URL for a plugin (stored next to the plugin file, matching xbar behavior)
    static func variablesFileURL(forPluginFile pluginFile: String) -> URL {
        let pluginURL = URL(fileURLWithPath: pluginFile)
        return pluginURL.deletingPathExtension()
            .appendingPathExtension("vars")
            .appendingPathExtension("json")
    }

    /// Load user-configured variable values from the plugin's vars.json file
    static func loadUserValues(pluginFile: String) -> [String: String] {
        let fileURL = variablesFileURL(forPluginFile: pluginFile)

        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let values = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }

        return values
    }

    /// Save user-configured variable values to the plugin's vars.json file
    static func saveUserValues(_ values: [String: String], pluginFile: String) {
        let fileURL = variablesFileURL(forPluginFile: pluginFile)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        if let data = try? encoder.encode(values) {
            try? data.write(to: fileURL)
        }
    }

    /// Build environment dictionary by merging defaults with user values
    static func buildEnvironment(variables: [PluginVariable], userValues: [String: String]) -> [String: String] {
        var environment: [String: String] = [:]

        for variable in variables {
            // Use user value if available, otherwise use default
            environment[variable.name] = userValues[variable.name] ?? variable.defaultValue
        }

        return environment
    }
}

extension String {
    func slice(from: String, to: String) -> String? {
        (range(of: from)?.upperBound).flatMap { substringFrom in
            (range(of: to, range: substringFrom ..< endIndex)?.lowerBound).map { substringTo in
                String(self[substringFrom ..< substringTo])
            }
        }
    }
}
