import Foundation
import os

extension URL {
    var queryParameters: [String: String]? {
        guard
            let components = URLComponents(url: self, resolvingAgainstBaseURL: true),
            let queryItems = components.queryItems else { return nil }
        return queryItems.reduce(into: [String: String]()) { result, item in
            result[item.name] = item.value
        }
    }

    /// Value of a query parameter where `+` stands for a space and `%2B` for a plus sign.
    func plusDecodedQueryParameter(_ name: String) -> String? {
        URLComponents(url: self, resolvingAgainstBaseURL: true)?.percentEncodedQueryItems?
            .last { $0.name.removingPercentEncoding == name }?
            .value?.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
}

/// Source of a `swiftbar://addplugin` link, or nil unless it is a plain https file URL.
func pluginSourceFromLink(_ url: URL) -> (url: URL, fileName: String)? {
    guard let source = url.queryParameters?["src"],
          let sourceURL = URL(string: source),
          sourceURL.scheme?.lowercased() == "https",
          sourceURL.host?.isEmpty == false,
          // `https://example.com@evil.example/` looks like another host.
          sourceURL.user == nil, sourceURL.password == nil,
          let fileName = importedPluginFileName(for: sourceURL)
    else { return nil }
    return (sourceURL, fileName)
}

/// Command of a `swiftbar://notify` link. Built from the parsed parameters, so
/// a value can never add or replace another parameter.
func notificationCommandParameters(from queryParameters: [String: String]) -> MenuLineParameters? {
    let parameters = Dictionary(queryParameters.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        .filter { ["bash", "shell", "terminal", "refresh"].contains($0.key) || $0.key.hasPrefix("param") }
    guard parameters["bash"] != nil || parameters["shell"] != nil else { return nil }
    var commandParameters = MenuLineParameters(line: "")
    commandParameters.params = parameters
    return commandParameters
}

/// URL of an `href` that came through a link, or nil if it must not be opened.
/// Opening a local file could launch a program, so the URL needs a scheme other
/// than `file`. Without a scheme it is relative and could resolve to a file.
func linkTargetURL(_ href: String) -> URL? {
    guard let url = href.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).getURL(),
          let scheme = url.scheme?.lowercased(), !scheme.isEmpty, scheme != "file", !url.isFileURL
    else {
        os_log("Ignoring href from a link, it is a file or has no scheme: %{public}@", log: Log.plugin, type: .error, href)
        return nil
    }
    return url
}

/// Decides which parameters of a `swiftbar://refreshplugin` link become
/// environment variables. Any web page can open such a link, so a parameter
/// must not replace a variable or change how a shell, interpreter or common
/// tool runs. Names are compared without case. A plugin lists the parameters it
/// accepts in `swiftbar.refreshParams`. Any other name has to appear in the
/// plugin and needs the user's consent, because even an ordinary value can be
/// evaluated, for example by shell arithmetic.
enum RefreshLinkEnvironment {
    struct Parameters: Equatable {
        /// Listed by the plugin.
        var accepted: [String: String] = [:]
        /// Used by the plugin, but not listed.
        var needingConsent: [String: String] = [:]
    }

    private static let routingKeys: Set<String> = ["NAME", "PLUGIN", "INDEX"]

    private static let reservedNames: Set<String> = [
        // Set by SwiftBar
        "SWIFTBAR", "OS_APPEARANCE", "OS_VERSION_MAJOR", "OS_VERSION_MINOR", "OS_VERSION_PATCH", "OS_LAST_SLEEP_TIME", "OS_LAST_WAKE_TIME",
        "PACKAGE_DIR", "PACKAGE_LIB_DIR", "PACKAGE_BIN_DIR", "PACKAGE_ASSETS_DIR", "PACKAGE_RESOURCES_DIR",
        "DROPPED_FILES", "DROPPED_URL", "LAUNCHED_FROM_DROP_ACTION",
        // Session and shell controls
        "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "PWD", "OLDPWD", "TERM", "PATH", "ENV", "IFS", "CDPATH", "FPATH", "MANPATH",
        "PS0", "PS1", "PS2", "PS3", "PS4", "PROMPT", "PROMPT_COMMAND", "SHELLOPTS", "ZDOTDIR", "NULLCMD", "READNULLCMD",
        "HISTFILE", "INPUTRC", "GLOBIGNORE", "POSIXLY_CORRECT", "TERMINFO", "TERMCAP", "NLSPATH", "CFFIXED_USER_HOME",
        // Programs started by other tools
        "EDITOR", "VISUAL", "PAGER", "BROWSER", "LESSOPEN", "LESSCLOSE", "WGETRC", "KUBECONFIG",
        "AWS_CONFIG_FILE", "AWS_SHARED_CREDENTIALS_FILE",
        "GIT_SSH", "GIT_SSH_COMMAND", "GIT_EXEC_PATH", "GIT_EXTERNAL_DIFF", "GIT_PROXY_COMMAND", "SSH_SK_PROVIDER", "SSH_PKCS11_HELPER",
        "OPENSSL_CONF", "OPENSSL_MODULES", "OPENSSL_ENGINES",
        // Interpreters and toolchains
        "CLASSPATH", "JAVA_HOME", "AWKPATH", "AWKLIBPATH", "TCLLIBPATH", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS", "VIRTUAL_ENV", "GOPATH", "GOROOT", "GOFLAGS",
        "R_HOME", "R_PROFILE", "R_PROFILE_USER", "R_ENVIRON", "R_ENVIRON_USER", "R_LIBS", "R_LIBS_USER", "R_LIBS_SITE",
        "UV_PYTHON", "CONDA_EXE", "CONDA_PYTHON_EXE",
    ]

    private static let reservedPrefixes = [
        "SWIFTBAR_", "BASH", "ZSH_", "FISH_", "__", "LD_", "DYLD_", "MALLOC", "OBJC_", "XCRUN_", "PYTHON",
        "NODE_", "NPM_", "DENO_", "BUN_", "RUBY", "GEM_", "BUNDLE_", "PERL", "LUA_", "PHP", "JULIA_", "DOTNET_", "CORECLR_", "RUST", "CARGO_",
        "GIT_CONFIG",
    ]

    /// Settings of common tools. A plugin can list such a name of its own.
    private static let toolPrefixes = [
        "R_", "PIP_", "UV_", "CONDA_", "GIT_", "SSH_", "SSL_", "OPENSSL_", "CURL_", "HOMEBREW_", "DOCKER_", "XDG_",
    ]

    /// Covers the option variables of interpreters (JAVA_TOOL_OPTIONS, RUBYOPT and the like).
    private static let reservedSuffixes = [
        "_PRELOAD", "_OPTIONS", "_OPTS", "_PAGER", "_EDITOR", "_ASKPASS", "_SHELL", "_PROXY",
    ]

    private static func isAllowed(name: String, isListed: Bool, environmentNames: Set<String>) -> Bool {
        guard name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else { return false }
        let name = name.uppercased()
        return !routingKeys.contains(name) &&
            !reservedNames.contains(name) &&
            !environmentNames.contains(name) &&
            !reservedPrefixes.contains(where: name.hasPrefix) &&
            (isListed || !toolPrefixes.contains(where: name.hasPrefix)) &&
            !reservedSuffixes.contains(where: name.hasSuffix)
    }

    /// Names the plugin sets through `swiftbar.environment` or `xbar.var`.
    private static func declaredNames(of plugin: Plugin) -> Set<String> {
        var names = Set<String>()
        if let metadata = plugin.metadata {
            names.formUnion(metadata.environment.keys)
            names.formUnion(metadata.variables.map(\.name))
        }
        // Metadata edited in Preferences hides what the script declares.
        if plugin.file.hasPrefix("/"), let script = try? String(contentsOf: URL(fileURLWithPath: plugin.file)) {
            names.formUnion(PluginMetadata.parser(script: script).environment.keys)
        }
        return names
    }

    /// Returns the names that appear as whole words in the plugin's own file or,
    /// for a packaged plugin, in the regular files of the package. Bytes are
    /// compared, so compiled plugins work. Symlinks inside a package are skipped.
    static func names(_ names: Set<String>, usedBy plugin: Plugin, byteLimit: Int = 32 * 1024 * 1024, fileLimit: Int = 2000) -> Set<String> {
        guard !names.isEmpty, plugin.file.hasPrefix("/") else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey]
        func isRegularFile(_ url: URL) -> Bool {
            (try? url.resourceValues(forKeys: keys))?.isRegularFile == true
        }

        let files: AnySequence<URL>
        if let package = plugin as? PackagedPlugin {
            let enumerator = FileManager.default.enumerator(at: package.packageDirectory.resolvingSymlinksInPath(), includingPropertiesForKeys: Array(keys))
            files = AnySequence(AnyIterator { enumerator?.nextObject() as? URL })
        } else {
            files = AnySequence([URL(fileURLWithPath: plugin.file).resolvingSymlinksInPath()])
        }

        var missing = names
        var remainingBytes = byteLimit
        var remainingFiles = fileLimit
        for file in files where isRegularFile(file) {
            guard remainingBytes > 0, remainingFiles > 0 else {
                os_log("Stopped looking for refresh link parameters, the package is too large: %{public}@", log: Log.plugin, type: .error, plugin.file)
                break
            }
            remainingFiles -= 1
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: remainingBytes) else { continue }
            remainingBytes -= data.count
            missing.subtract(words(missing, in: data))
            if missing.isEmpty { break }
        }
        return names.subtracting(missing)
    }

    private static func words(_ words: Set<String>, in data: Data) -> Set<String> {
        let candidates = Set(words.map { Data($0.utf8) })
        let lengths = Set(candidates.map(\.count))
        var found = Set<String>()
        data.withUnsafeBytes { bytes in
            var start = 0
            for index in 0 ... bytes.count {
                if index < bytes.count, isIdentifierByte(bytes[index]) { continue }
                if index > start, lengths.contains(index - start) {
                    let word = Data(bytes[start ..< index])
                    if candidates.contains(word) { found.insert(String(decoding: word, as: UTF8.self)) }
                }
                start = index + 1
            }
        }
        return found
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a") ... UInt8(ascii: "z"), UInt8(ascii: "A") ... UInt8(ascii: "Z"), UInt8(ascii: "0") ... UInt8(ascii: "9"), UInt8(ascii: "_"):
            return true
        default:
            return false
        }
    }

    /// Logs every parameter that is dropped, except the ones that select the plugin.
    static func parameters(from queryParameters: [String: String], for plugin: Plugin,
                           environment: [String: String] = ProcessInfo.processInfo.environment.merging(sharedEnv.systemEnvStr) { current, _ in current }) -> Parameters
    {
        guard queryParameters.keys.contains(where: { !routingKeys.contains($0.uppercased()) }) else { return Parameters() }
        let environmentNames = Set(Set(environment.keys).union(declaredNames(of: plugin)).map { $0.uppercased() })
        let listedNames = Set(plugin.metadata?.refreshParams ?? [])
        let allowed = queryParameters.filter { name, value in
            isAllowed(name: name, isListed: listedNames.contains(name), environmentNames: environmentNames) && !value.unicodeScalars.contains("\0")
        }
        let usedNames = names(Set(allowed.keys).subtracting(listedNames), usedBy: plugin)
        for name in queryParameters.keys where !routingKeys.contains(name.uppercased()) {
            guard allowed[name] == nil || !(listedNames.contains(name) || usedNames.contains(name)) else { continue }
            os_log("Ignoring refresh link parameter %{public}@: it is reserved or the plugin does not use it", log: Log.plugin, type: .error, name)
        }
        return Parameters(accepted: allowed.filter { listedNames.contains($0.key) },
                          needingConsent: allowed.filter { usedNames.contains($0.key) })
    }
}

// https://stackoverflow.com/questions/38343186/write-extend-file-attributes-swift-example
extension URL {
    func extendedAttribute(forName name: String) throws -> Data {
        let data = try withUnsafeFileSystemRepresentation { fileSystemPath -> Data in

            // Determine attribute size:
            let length = getxattr(fileSystemPath, name, nil, 0, 0, 0)
            guard length >= 0 else { throw URL.posixError(errno) }

            // Create buffer with required size:
            var data = Data(count: length)

            // Retrieve attribute:
            let result = data.withUnsafeMutableBytes { [count = data.count] in
                getxattr(fileSystemPath, name, $0.baseAddress, count, 0, 0)
            }
            guard result >= 0 else { throw URL.posixError(errno) }
            return data
        }
        return data
    }

    /// Set extended attribute.
    func setExtendedAttribute(data: Data, forName name: String) throws {
        try withUnsafeFileSystemRepresentation { fileSystemPath in
            let result = data.withUnsafeBytes {
                setxattr(fileSystemPath, name, $0.baseAddress, data.count, 0, 0)
            }
            guard result >= 0 else { throw URL.posixError(errno) }
        }
    }

    /// Remove extended attribute.
    func removeExtendedAttribute(forName name: String) throws {
        try withUnsafeFileSystemRepresentation { fileSystemPath in
            let result = removexattr(fileSystemPath, name, 0)
            guard result >= 0 else { throw URL.posixError(errno) }
        }
    }

    /// Get list of all extended attributes.
    func listExtendedAttributes() throws -> [String] {
        let list = try withUnsafeFileSystemRepresentation { fileSystemPath -> [String] in
            let length = listxattr(fileSystemPath, nil, 0, 0)
            guard length >= 0 else { throw URL.posixError(errno) }

            // Create buffer with required size:
            var namebuf = [CChar](repeating: 0, count: length)

            // Retrieve attribute list:
            let result = listxattr(fileSystemPath, &namebuf, namebuf.count, 0)
            guard result >= 0 else { throw URL.posixError(errno) }

            // Extract attribute names:
            let list = namebuf.split(separator: 0).compactMap {
                $0.withUnsafeBufferPointer {
                    $0.withMemoryRebound(to: UInt8.self) {
                        String(bytes: $0, encoding: .utf8)
                    }
                }
            }
            return list
        }
        return list
    }

    /// Helper function to create an NSError from a Unix errno.
    private static func posixError(_ err: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))])
    }
}
