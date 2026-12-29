import Foundation
import Testing

@testable import SwiftBar

struct PluginMetadataTagTests {
    @Test func scriptWithoutMetadataIsEmpty() {
        let metadata = PluginMetadata.parser(script: "#!/bin/sh\necho hi\n")
        #expect(metadata.isEmpty)
        #expect(metadata.dependencies.isEmpty)
        #expect(metadata.dropTypes.isEmpty)
        #expect(!PluginMetadata.parser(script: "<xbar.about>https://example.com</xbar.about>").isEmpty)
        #expect(!PluginMetadata.parser(script: "<xbar.image>https://example.com/i.png</xbar.image>").isEmpty)
        #expect(!PluginMetadata.parser(script: "<xbar.dependencies>ruby</xbar.dependencies>").isEmpty)
    }

    @Test(arguments: [
        "<xbar.var>string(NAME=\"x\"): Name.</xbar.var>", "<swiftbar.environment>[A=b]</swiftbar.environment>",
        "<swiftbar.schedule>* * * * *</swiftbar.schedule>", "<swiftbar.type>streamable</swiftbar.type>",
        "<swiftbar.runInBash>false</swiftbar.runInBash>", "<swiftbar.refreshOnOpen>true</swiftbar.refreshOnOpen>",
        "<swiftbar.collapseOnClose>true</swiftbar.collapseOnClose>", "<swiftbar.persistentWebView>true</swiftbar.persistentWebView>",
        "<swiftbar.droptypes>public.url</swiftbar.droptypes>",
    ])
    func everythingTheAboutWindowShowsCountsAsMetadata(tag: String) {
        #expect(!PluginMetadata.parser(script: tag).isEmpty)
    }

    @Test func metadataTheAboutWindowDoesNotShowCountsAsEmpty() {
        // The window lists the defaults the parser puts into the environment, not the declarations.
        let parsed = PluginMetadata.parser(script: "<xbar.var>string(NAME=\"x\"): Name.</xbar.var>")
        #expect(parsed.environment == ["NAME": "x"])
        #expect(parsed.variables.count == 1)
        #expect(PluginMetadata(variables: parsed.variables).isEmpty)
        #expect(PluginMetadata(dropTypes: ["", ""]).isEmpty)
        #expect(!PluginMetadata(dropTypes: ["", "public.url"]).isEmpty)
    }

    @Test(arguments: ["xbar.about", "xbar.abouturl", "bitbar.about", "bitbar.abouturl"])
    func aboutLinkAcceptsDocumentedTags(tag: String) {
        let metadata = PluginMetadata.parser(script: "<\(tag)>https://example.com/about</\(tag)>")
        #expect(metadata.aboutURL?.absoluteString == "https://example.com/about")
    }

    @Test(arguments: ["xbar.droptypes", "swiftbar.droptypes"])
    func dropTypesAcceptBothPrefixes(tag: String) {
        #expect(PluginMetadata.parser(script: "<\(tag)>public.url, public.png</\(tag)>").dropTypes == ["public.url", "public.png"])
    }

    @Test func generatedMetadataIsReadBack() {
        let metadata = PluginMetadata(name: "Name", github: "octocat", dependencies: ["ruby", "jq"],
                                      aboutURL: URL(string: "https://example.com"), dropTypes: ["public.url"], timeout: 2.5)
        let parsed = PluginMetadata.parser(script: metadata.genereteMetadataString())
        #expect(parsed.name == "Name")
        #expect(parsed.github == "octocat")
        #expect(parsed.dependencies == ["ruby", "jq"])
        #expect(parsed.aboutURL == metadata.aboutURL)
        #expect(parsed.dropTypes == ["public.url"])
        #expect(parsed.timeout == 2.5)
    }

    @Test(arguments: [("30", 30.0), (" 0.5 ", 0.5), ("0", nil), ("-1", nil), ("nan", nil), ("inf", nil), ("soon", nil), ("", nil)])
    func timeoutHasToBeAPositiveNumber(value: String, expected: Double?) {
        #expect(PluginMetadata.parser(script: "<swiftbar.timeout>\(value)</swiftbar.timeout>").timeout == expected)
    }

    @Test func pluginTypeComesFromTheAttributeBeforeTheScript() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "<swiftbar.type>streamable</swiftbar.type>".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(PluginMetadata.pluginType(fileURL: file) == .Streamable)
        PluginMetadata.writeMetadata(metadata: PluginMetadata(name: "Binary"), fileURL: file)
        #expect(PluginMetadata.pluginType(fileURL: file) == .Executable)
    }
}
