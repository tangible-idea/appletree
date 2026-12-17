import Foundation
import Darwin
import Testing
@testable import AppleTreeCore

private func makeHome() throws -> URL {
    let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(resolved) }
    let home = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent("AppleTree-leftover-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

private func write(_ home: URL, _ path: String, size: Int = 4096) throws -> URL {
    let url = home.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 1, count: size).write(to: url)
    return url
}

@Test func leftoverIdentifiersAreReadFromLibraryNames() {
    #expect(LeftoverFinder.identifier(from: "com.spotify.client.plist", location: .preferences) == "com.spotify.client")
    #expect(LeftoverFinder.identifier(from: "com.spotify.client", location: .preferences) == nil)
    #expect(LeftoverFinder.identifier(from: "com.foo.Bar.savedState", location: .savedState) == "com.foo.bar")
    #expect(LeftoverFinder.identifier(from: "ABCDE12345.com.foo.shared", location: .groupContainers) == "com.foo.shared")
    #expect(LeftoverFinder.identifier(from: "group.com.foo.shared", location: .groupContainers) == "com.foo.shared")
    #expect(LeftoverFinder.identifier(from: "W5364U7YZB.group.io.tailscale.ipn.macos", location: .groupContainers) == "io.tailscale.ipn.macos")
    #expect(LeftoverFinder.identifier(from: "243LU875E5.groups.com.apple.podcasts", location: .groupContainers) == nil)
    #expect(LeftoverFinder.identifier(from: "com.apple.Safari", location: .containers) == nil)
    #expect(LeftoverFinder.identifier(from: "Google", location: .applicationSupport) == nil)
    #expect(LeftoverFinder.identifier(from: "com.foo", location: .caches) == nil)
}

@Test func installedAppsAndTheirVendorsAreNotLeftovers() {
    let finder = LeftoverFinder(home: URL(fileURLWithPath: "/tmp"), ownIdentifier: "net.tangibleidea.appletree")
    let installed = InstalledApps(identifiers: ["com.google.Chrome", "com.vendor.app", "com.github.one"])
    #expect(finder.isInstalled("com.google.chrome", installed: installed))
    #expect(finder.isInstalled("com.vendor.app.helper", installed: installed))
    #expect(finder.isInstalled("com.google.keystone", installed: installed))
    #expect(finder.isInstalled("net.tangibleidea.appletree", installed: installed))
    #expect(!finder.isInstalled("com.github.two", installed: installed))
    #expect(!finder.isInstalled("com.spotify.client", installed: installed))
    // Command-line tools and apps found by name.
    let tools = InstalledApps(names: ["swift", "Android Studio"])
    #expect(finder.isInstalled("org.swift.swiftpm", installed: tools))
    #expect(finder.isInstalled("com.android.emulator", installed: tools))
    #expect(LeftoverFinder.groupKey("com.jetbrains.pycharm") == "com.jetbrains")
    #expect(LeftoverFinder.groupKey("com.electron.ollama") == "com.electron.ollama")
}

@Test func leftoverSearchGroupsDataOfDeletedAppsOnly() throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let gone = [try write(home, "Library/Application Support/com.gone.editor/data.bin"),
                try write(home, "Library/Caches/com.gone.editor/cache.bin"),
                try write(home, "Library/Preferences/com.gone.editor.plist"),
                try write(home, "Library/Saved Application State/com.gone.editor.savedState/window.data"),
                try write(home, "Library/Application Support/Gone/settings.json")]
    let kept = [try write(home, "Library/Application Support/com.kept.app/data.bin"),
                try write(home, "Library/Preferences/com.apple.finder.plist"),
                try write(home, "Library/Application Support/Kept/data.bin"),
                try write(home, "Library/Application Support/Editor/data.bin")]
    let finder = LeftoverFinder(home: home, ownIdentifier: "")
    let groups = try finder.find(installed: InstalledApps(identifiers: ["com.kept.app"], names: ["Kept"]))
    #expect(groups.map(\.id) == ["com.gone"])
    #expect(groups[0].identifiers == ["com.gone.editor"])
    #expect(Set(groups[0].items.map(\.url)) == Set(gone.map { $0.path.hasSuffix(".bin") || $0.path.hasSuffix(".json") || $0.path.hasSuffix(".data") ? $0.deletingLastPathComponent() : $0 }))
    #expect(groups[0].size >= 5 * 4096)

    for url in kept { #expect(FileManager.default.fileExists(atPath: url.path)) }
    // Only entries directly inside their Library folder may be moved (this check runs before anything is trashed).
    let nested = LeftoverItem(url: kept[0], location: .caches, size: 0, modified: nil)
    #expect(throws: CleanupFailure.self) { try finder.moveToTrash(nested) }
}
