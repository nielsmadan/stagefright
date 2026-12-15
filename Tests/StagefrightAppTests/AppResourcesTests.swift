import Foundation
@testable import StagefrightApp
import Testing

@Test func statusTemplateResolvesFromTheInstalledApp() throws {
    let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).app", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: app) }
    let contents = app.appendingPathComponent("Contents", isDirectory: true)
    let resources = contents.appendingPathComponent("Resources", isDirectory: true)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let info = try PropertyListEncoder().encode([
        "CFBundleIdentifier": "com.nielsmadan.stagefright.tests",
        "CFBundlePackageType": "APPL",
    ])
    try info.write(to: contents.appendingPathComponent("Info.plist"))
    let module = Bundle.module.bundleURL
    try FileManager.default.copyItem(at: module, to: resources.appendingPathComponent(module.lastPathComponent))
    let bundle = try #require(Bundle(url: app))
    let image = try #require(AppResources.statusTemplateURL(in: bundle))
    #expect(image.deletingLastPathComponent().pathComponents.starts(with: resources.pathComponents))
    #expect(image.lastPathComponent == "status-template.png")
    #expect(FileManager.default.isReadableFile(atPath: image.path))
}

@Test func updatesStartOnlyInAnAppWithAFeedAndPublicKey() {
    let app = URL(fileURLWithPath: "/Applications/Stagefright.app")
    let info = ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": "c2lnbmluZy1rZXk="]
    #expect(AppUpdates.isConfigured(bundleURL: app, info: info))
    #expect(!AppUpdates.isConfigured(bundleURL: app, info: info.merging(["SUPublicEDKey": ""]) { $1 }))
    #expect(!AppUpdates.isConfigured(bundleURL: app, info: info.filter { $0.key != "SUFeedURL" }))
    #expect(!AppUpdates.isConfigured(bundleURL: URL(fileURLWithPath: "/tmp/debug"), info: info))
}
