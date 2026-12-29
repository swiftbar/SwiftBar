import Foundation

extension String {
    func escaped() -> Self {
        guard contains(" ") else { return self }
        return shellQuoted()
    }

    /// A single-quoted shell word that stands for exactly this string in sh, bash, zsh, fish and csh.
    ///
    /// Backslashes are written outside the quotes because fish treats them as escapes
    /// inside, and `!` because csh expands its history there.
    func shellQuoted() -> String {
        let quoted = map { character in
            "'\\!".contains(character) ? "'\\\(character)'" : String(character)
        }.joined()
        return "'\(quoted)'"
    }

    /// The command position of a generated shell line. The path of an existing file
    /// is taken literally; anything else, such as `$HOME/bin/tool`, is left to the shell.
    func shellCommandWord() -> String {
        guard hasPrefix("/"), FileManager.default.fileExists(atPath: self) else { return escaped() }
        return needsShellQuoting ? shellQuoted() : self
    }

    /// Whether the string can name an environment variable in any shell.
    var isShellIdentifier: Bool {
        range(of: "\\A[A-Za-z_][A-Za-z0-9_]*\\z", options: .regularExpression) != nil
    }

    func appleScriptEscaped() -> String {
        replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

extension String {
    func getURL() -> URL? {
        if let url = URL(string: self) {
            return url
        }

        var characterSet = CharacterSet.urlHostAllowed
        characterSet.formUnion(.urlPathAllowed)
        if let str = addingPercentEncoding(withAllowedCharacters: characterSet) {
            return URL(string: str)
        }

        return nil
    }
}

extension String {
    var URLEncoded: String {
        let unreservedChars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/:"
        let unreservedCharsSet = CharacterSet(charactersIn: unreservedChars)
        let encodedString = addingPercentEncoding(withAllowedCharacters: unreservedCharsSet)!
        return encodedString
    }
}

extension String {
    var isEnclosedInQuotes: Bool {
        singleQuotedContent != nil
    }

    /// The text a complete single-quoted shell word stands for, or nil if the string is not one.
    /// Between quoted parts only the escapes written by `shellQuoted()` are accepted.
    private var singleQuotedContent: String? {
        guard count >= 2, hasPrefix("'"), hasSuffix("'") else { return nil }

        var content = ""
        var rest = dropFirst()
        while let quote = rest.firstIndex(of: "'") {
            content += rest[..<quote]
            rest = rest[quote...]
            if rest.count == 1 { return content }

            guard let escaped = ["'", "\\", "!"].first(where: { rest.hasPrefix("'\\\($0)'") }) else { return nil }
            content += escaped
            rest = rest.dropFirst(4)
        }
        return nil
    }

    var needsShellQuoting: Bool {
        let specialCharacters = " \t\n\"'`$\\|&;()<>[]*?{}!^~#%"
        let shellOperators = ["&&", "||", ";", "|", "<", ">"]

        // Check if the string is exactly a logical operator
        if shellOperators.contains(self) {
            return false
        }

        return rangeOfCharacter(from: CharacterSet(charactersIn: specialCharacters)) != nil
    }

    /// Quotes an argument written by a plugin author, who may have quoted it for the shell already.
    /// Values from anywhere else have to use `shellQuoted()`.
    func quoteIfNeeded() -> String {
        // An empty argument has to be written out, or the shell drops it.
        guard !isEmpty else { return "''" }
        guard needsShellQuoting else { return self }
        // Quoting the content again keeps its meaning in shells with other rules inside quotes.
        return (singleQuotedContent ?? self).shellQuoted()
    }
}
