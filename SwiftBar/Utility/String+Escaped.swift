import Foundation

extension String {
    func escaped() -> Self {
        guard unicodeScalars.contains(" ") else { return self }
        return shellQuoted()
    }

    /// A single-quoted shell word that stands for exactly this string in sh, bash, zsh, fish and csh.
    ///
    /// Backslashes are written outside the quotes because fish treats them as escapes
    /// inside, and `!` because csh expands its history there.
    ///
    /// Works on scalars: a quote followed by a combining mark is a single `Character`,
    /// but still ends the quoted text for a shell.
    func shellQuoted() -> String {
        var quoted = "'"
        for scalar in unicodeScalars {
            switch scalar {
            case "'", "\\", "!":
                quoted += "'\\"
                quoted.unicodeScalars.append(scalar)
                quoted += "'"
            default:
                quoted.unicodeScalars.append(scalar)
            }
        }
        return quoted + "'"
    }

    /// The command position of a generated shell line. The path of an existing file
    /// is taken literally; anything else, such as `$HOME/bin/tool`, is left to the shell.
    func shellCommandWord() -> String {
        guard unicodeScalars.first == "/", FileManager.default.fileExists(atPath: self) else { return escaped() }
        return needsShellQuoting ? shellQuoted() : self
    }

    /// Whether the string can name an environment variable in any shell.
    var isShellIdentifier: Bool {
        range(of: "\\A[A-Za-z_][A-Za-z0-9_]*\\z", options: .regularExpression) != nil
    }

    func appleScriptEscaped() -> String {
        // Scalars, because a quote followed by a combining mark is a different Character.
        var escaped = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            if scalar == "\\" || scalar == "\"" { escaped.append("\\") }
            escaped.append(scalar)
        }
        return String(escaped)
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
        let scalars = Array(unicodeScalars)
        guard scalars.count >= 2, scalars.first == "'", scalars.last == "'" else { return nil }

        var content = String.UnicodeScalarView()
        var index = 1
        while index < scalars.count - 1 {
            guard scalars[index] == "'" else {
                content.append(scalars[index])
                index += 1
                continue
            }
            // A quote may only leave the quoted text for one escaped scalar: '\''
            guard index + 4 < scalars.count, scalars[index + 1] == "\\",
                  ["'", "\\", "!"].contains(scalars[index + 2]), scalars[index + 3] == "'"
            else { return nil }
            content.append(scalars[index + 2])
            index += 4
        }
        return String(content)
    }

    var needsShellQuoting: Bool {
        let specialCharacters = " \t\r\n\"'`$\\|&;()<>[]*?{}!^~#%"
        let shellOperators = ["&&", "||", ";", "|", "<", ">"]

        // Check if the string is exactly a logical operator
        if shellOperators.contains(self) {
            return false
        }

        return unicodeScalars.contains(where: specialCharacters.unicodeScalars.contains)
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
