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

/// Decides which parameters of a `swiftbar://refreshplugin` link become
/// environment variables. Any web page can open such a link, so a parameter
/// must not replace a variable or change how a shell, interpreter or common
/// tool runs. Names are compared without case.
enum RefreshLinkEnvironment {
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
        // Interpreters and toolchains
        "CLASSPATH", "JAVA_HOME", "AWKPATH", "AWKLIBPATH", "TCLLIBPATH", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS", "VIRTUAL_ENV", "GOPATH", "GOROOT", "GOFLAGS",
    ]

    private static let reservedPrefixes = [
        "SWIFTBAR_", "BASH", "ZSH_", "FISH_", "__", "LD_", "DYLD_", "MALLOC_", "OBJC_", "XCRUN_", "PYTHON", "PIP_", "UV_", "CONDA_",
        "NODE_", "NPM_", "DENO_", "BUN_", "RUBY", "GEM_", "BUNDLE_", "PERL", "LUA_", "PHP", "JULIA_", "R_", "DOTNET_", "CORECLR_",
        "GIT_", "SSH_", "SSL_", "OPENSSL_", "CURL_", "HOMEBREW_", "DOCKER_", "XDG_",
    ]

    /// Covers the option variables of interpreters (JAVA_TOOL_OPTIONS, RUBYOPT and the like).
    private static let reservedSuffixes = [
        "_PRELOAD", "_OPTIONS", "_OPTS", "_PAGER", "_EDITOR", "_ASKPASS", "_SHELL", "_PROXY",
    ]

    static func isAllowed(name: String, environmentNames: Set<String>) -> Bool {
        guard name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else { return false }
        let name = name.uppercased()
        return !routingKeys.contains(name) &&
            !reservedNames.contains(name) &&
            !environmentNames.contains(name) &&
            !reservedPrefixes.contains(where: name.hasPrefix) &&
            !reservedSuffixes.contains(where: name.hasSuffix)
    }

    /// Logs every parameter that is dropped, except the ones that select the plugin.
    static func variables(from queryParameters: [String: String],
                          environment: [String: String] = ProcessInfo.processInfo.environment.merging(sharedEnv.systemEnvStr) { current, _ in current }) -> [String: String]
    {
        let environmentNames = Set(environment.keys.map { $0.uppercased() })
        return queryParameters.filter { name, value in
            if isAllowed(name: name, environmentNames: environmentNames), !value.unicodeScalars.contains("\0") { return true }
            if !routingKeys.contains(name.uppercased()) {
                os_log("Ignoring refresh link parameter %{public}@: it is not allowed as an environment variable", log: Log.plugin, type: .error, name)
            }
            return false
        }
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
