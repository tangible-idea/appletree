import Foundation
import Darwin
import Testing
@testable import AppleTreeCore

private struct ProjectFixture {
    let home: URL
    let root: URL
    init() throws {
        let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        home = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent("AppleTree-project-test-\(UUID().uuidString)")
        root = home.appendingPathComponent("Source")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: home) }
    @discardableResult
    func file(_ path: String, size: Int = 2048) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: size).write(to: url)
        return url
    }
    /// Makes everything under the root look untouched for 100 days.
    func age() throws {
        let old = Date(timeIntervalSinceNow: -100 * 86_400)
        let paths = (FileManager.default.subpaths(atPath: root.path) ?? []).map { root.appendingPathComponent($0).path } + [root.path]
        for path in paths.sorted(by: { $0.count > $1.count }) {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
        }
    }
    var settings: CleanupSettings {
        var settings = CleanupSettings()
        settings.categories = [.projectBuilds]
        settings.projectRoots = [root.path]
        return settings
    }
    var cleaner: SmartCleanup { SmartCleanup(home: home) }
}

@Test func projectOutputsAreRemovedOnlyNextToTheirProjectFile() throws {
    let fixture = try ProjectFixture()
    defer { fixture.remove() }
    try fixture.file("web/package.json")
    let modules = try fixture.file("web/node_modules/left-pad/index.js")
    let webBuild = try fixture.file("web/build/app.js")          // generic name without git: kept
    let loose = try fixture.file("notes/node_modules/keep.js")   // no package.json: kept
    try fixture.file("recent/package.json")
    let recent = try fixture.file("recent/node_modules/x.js")
    try fixture.age()
    try Data("{}".utf8).write(to: fixture.root.appendingPathComponent("recent/package.json"))

    let plan = try fixture.cleaner.plan(paths: [], settings: fixture.settings, activity: CleanupActivity())
    #expect(plan.files.map(\.url) == [fixture.root.appendingPathComponent("web/node_modules")])
    #expect(plan.skipped[.recent] == 1)
    let result = fixture.cleaner.execute(plan, activity: CleanupActivity())
    #expect(result.removedFiles == 1)
    #expect(result.removed[.projectBuilds] ?? 0 >= 2048)
    #expect(!FileManager.default.fileExists(atPath: modules.path))
    for kept in [webBuild, loose, recent] { #expect(FileManager.default.fileExists(atPath: kept.path)) }
}

@Test func projectOutputsInGitRepositoriesMustBeIgnored() throws {
    let git = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
               "/Applications/Xcode.app/Contents/Developer/usr/bin/git"].first { FileManager.default.isExecutableFile(atPath: $0) }
    guard let git else { return }
    let fixture = try ProjectFixture()
    defer { fixture.remove() }
    try fixture.file("android/build.gradle")
    try Data("build\n".utf8).write(to: fixture.root.appendingPathComponent("android/.gitignore"))
    let build = try fixture.file("android/build/out.apk")
    let gradle = try fixture.file("android/.gradle/state.bin")   // not ignored: kept
    let process = try Process.run(URL(fileURLWithPath: git), arguments: ["-C", fixture.root.appendingPathComponent("android").path, "init", "-q"])
    process.waitUntilExit()
    try fixture.age()

    let plan = try fixture.cleaner.plan(paths: [], settings: fixture.settings, activity: CleanupActivity())
    #expect(plan.files.map(\.url) == [build.deletingLastPathComponent()])
    // A terminal or editor inside the project keeps everything.
    let busy = CleanupActivity(openPaths: [fixture.root.appendingPathComponent("android").path])
    let result = fixture.cleaner.execute(plan, activity: busy)
    #expect(result.removedFiles == 0 && result.skipped[.inUse] == 1)
    _ = fixture.cleaner.execute(plan, activity: CleanupActivity())
    #expect(!FileManager.default.fileExists(atPath: build.path))
    #expect(FileManager.default.fileExists(atPath: gradle.path))
}

@Test func olderSavedSettingsStillLoad() throws {
    let saved = #"{"categories":["toolCaches"],"protectedPaths":["/x"],"cacheAgeDays":14,"logAgeDays":60}"#
    let settings = try JSONDecoder().decode(CleanupSettings.self, from: Data(saved.utf8))
    #expect(settings.categories == [.toolCaches])
    #expect(settings.cacheAgeDays == 14 && settings.logAgeDays == 60 && settings.protectedPaths == ["/x"])
    #expect(settings.projectAgeDays == 30)
}
