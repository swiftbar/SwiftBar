import Foundation

extension String {
    func escaped() -> Self {
        guard contains(" ") else { return self }
        return shellQuoted()
    }

    /// A single-quoted shell word that stands for exactly this string.
    func shellQuoted() -> String {
        "'\(replacingOccurrences(of: "'", with: "'\\''"))'"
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
        guard count >= 2, hasPrefix("'"), hasSuffix("'") else { return false }

        var index = self.index(after: startIndex)
        while index < endIndex {
            while index < endIndex, self[index] != "'" {
                index = self.index(after: index)
            }

            guard index < endIndex else { return false }

            let afterClosingQuote = self.index(after: index)
            if afterClosingQuote == endIndex {
                return true
            }

            guard self[index...].hasPrefix("'\\''") else { return false }
            index = self.index(index, offsetBy: 4)
        }

        return false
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

    func quoteIfNeeded() -> String {
        // An empty argument has to be written out, or the shell drops it.
        guard !isEmpty else { return "''" }
        guard needsShellQuoting else { return self }
        return isEnclosedInQuotes ? self : shellQuoted()
    }
}
