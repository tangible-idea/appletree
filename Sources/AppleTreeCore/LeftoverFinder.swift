import Foundation
import Darwin

/// Where a leftover lives inside ~/Library.
public enum LeftoverLocation: String, CaseIterable, Sendable {
    case applicationSupport = "Application Support"
    case caches = "Caches"
    case preferences = "Preferences"
    case containers = "Containers"
    case groupContainers = "Group Containers"
    case savedState = "Saved Application State"
    case httpStorages = "HTTPStorages"
    case webKit = "WebKit"
    case logs = "Logs"
    case cookies = "Cookies"
    case applicationScripts = "Application Scripts"
    public var title: String { L10n.text("leftovers.location.\(rawValue)") }
}

public struct LeftoverItem: Identifiable, Sendable, Hashable {
    public var id: String { url.path }
    public let url: URL
    public let location: LeftoverLocation
    public let size: Int64
    public let modified: Date?
    /// True when part of a folder could not be read (usually another app's container without Full Disk Access).
    public var sizeIsPartial = false
    public init(url: URL, location: LeftoverLocation, size: Int64, modified: Date?, sizeIsPartial: Bool = false) {
        self.url = url
        self.location = location
        self.size = size
        self.modified = modified
        self.sizeIsPartial = sizeIsPartial
    }
}

/// Data left in ~/Library by one developer's apps, none of which appear to be installed any more.
public struct LeftoverGroup: Identifiable, Sendable, Hashable {
    /// The developer prefix (com.vendor), or the full identifier for prefixes many developers share.
    public let id: String
    /// The lowercased bundle identifiers the items were found under.
    public let identifiers: [String]
    public let items: [LeftoverItem]
    public var size: Int64 { items.reduce(0) { $0 + $1.size } }
    public var lastModified: Date? { items.compactMap(\.modified).max() }
    public var sizeIsPartial: Bool { items.contains(where: \.sizeIsPartial) }
    public init(id: String, identifiers: [String], items: [LeftoverItem]) {
        self.id = id
        self.identifiers = identifiers
        self.items = items
    }
}

/// The apps (and their helpers) known to be on this Mac. Anything matching one of them is never a leftover.
public struct InstalledApps: Sendable {
    public private(set) var identifiers: Set<String> = []
    public private(set) var names: Set<String> = []
    /// Every leading part (5+ characters) of every name, so “android” finds “androidstudio” without a scan.
    private(set) var namePrefixes: Set<String> = []
    public init(identifiers: some Sequence<String> = [], names: some Sequence<String> = []) {
        for identifier in identifiers { insert(identifier: identifier) }
        for name in names { insert(name: name) }
    }
    public mutating func insert(identifier: String) {
        let value = identifier.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { identifiers.insert(value) }
    }
    public mutating func insert(name: String) {
        let value = LeftoverFinder.simplify(name)
        guard !value.isEmpty, names.insert(value).inserted else { return }
        var prefix = ""
        for character in value {
            prefix.append(character)
            if prefix.count >= 5 { namePrefixes.insert(prefix) }
        }
    }
    public mutating func formUnion(_ other: InstalledApps) {
        identifiers.formUnion(other.identifiers)
        names.formUnion(other.names)
        namePrefixes.formUnion(other.namePrefixes)
    }

    /// Command-line tools and Homebrew packages also write reverse-DNS caches and settings; their names count as installed.
    public mutating func addCommands(in folders: [URL]) {
        for folder in folders {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !name.hasPrefix(".") {
                insert(name: (name as NSString).deletingPathExtension)
            }
        }
    }

    /// Reads every app bundle in `roots` (a few levels deep) plus the helpers and extensions inside them.
    public static func scan(roots: [URL], depth: Int = 3) -> InstalledApps {
        var apps = InstalledApps()
        let manager = FileManager.default
        func visit(_ url: URL, level: Int) {
            guard !Task.isCancelled, let children = try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return }
            for child in children {
                if child.pathExtension == "app" { apps.add(bundle: child) }
                else if level < depth, (try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
                            .map({ $0.isDirectory == true && $0.isSymbolicLink != true }) == true {
                    visit(child, level: level + 1)
                }
            }
        }
        for root in roots { visit(root, level: 1) }
        return apps
    }

    /// Adds an app bundle and the bundles it ships inside (login items, helpers, extensions, XPC services).
    public mutating func add(bundle url: URL) {
        guard !url.path.contains("/.Trash/") else { return }
        // iPhone and iPad apps on Apple silicon keep the real bundle in Wrapper/.
        let wrapper = url.appendingPathComponent("Wrapper")
        if let wrapped = try? FileManager.default.contentsOfDirectory(at: wrapper, includingPropertiesForKeys: nil) {
            if let metadata = NSDictionary(contentsOf: url.appendingPathComponent("Wrapper/iTunesMetadata.plist")),
               let identifier = metadata["softwareVersionBundleId"] as? String { insert(identifier: identifier) }
            for inner in wrapped where inner.pathExtension == "app" {
                read(inner)
                for plugin in (try? FileManager.default.contentsOfDirectory(at: inner.appendingPathComponent("PlugIns"), includingPropertiesForKeys: nil)) ?? [] {
                    read(plugin)
                }
            }
        }
        read(url)
        let contents = url.appendingPathComponent("Contents")
        for folder in ["Library/LoginItems", "Library/LaunchServices", "Library/SystemExtensions", "PlugIns",
                       "Extensions", "XPCServices", "Helpers", "Frameworks", "MacOS"] {
            let directory = contents.appendingPathComponent(folder)
            for child in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
                if ["app", "appex", "xpc", "systemextension"].contains(child.pathExtension) { read(child) }
                if child.pathExtension == "framework" {
                    // Electron and similar apps keep their helper apps inside a framework.
                    let helpers = child.appendingPathComponent("Versions/A/Helpers")
                    for helper in (try? FileManager.default.contentsOfDirectory(at: helpers, includingPropertiesForKeys: nil)) ?? [] where helper.pathExtension == "app" {
                        read(helper)
                    }
                }
            }
        }
    }

    private mutating func read(_ bundle: URL) {
        insert(name: bundle.deletingPathExtension().lastPathComponent)
        guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
                ?? NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) else { return }
        if let identifier = info["CFBundleIdentifier"] as? String { insert(identifier: identifier) }
        for key in ["CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"] {
            if let name = info[key] as? String { insert(name: name) }
        }
    }
}

/// Finds ~/Library data of apps that are no longer installed. It only reports; removal is the user's choice.
public struct LeftoverFinder: Sendable {
    public let home: URL
    /// The app's own identifier, so AppleTree never reports itself.
    public let ownIdentifier: String

    /// Vendor prefixes shared by unrelated developers, so a match there says nothing about the app.
    private static let sharedVendors: Set<String> = ["com.github", "io.github", "com.electron", "org.electron",
                                                      "com.example", "org.example", "com.mycompany", "com.company",
                                                      "com.yourcompany", "org.nodejs", "io.flutter", "com.todesktop"]
    /// Frameworks, SDKs and runtimes that write settings on behalf of other, installed apps. Never reported.
    private static let libraryVendors: Set<String> = ["org.sparkle-project", "com.segment", "com.telemetrydeck", "io.sentry",
                                                      "com.firebase", "com.crashlytics", "com.amplitude", "com.mixpanel",
                                                      "com.bugsnag", "com.microsoft.appcenter", "net.java", "com.oracle",
                                                      "org.python", "org.webkit", "org.mozilla.updater", "com.squirrel",
                                                      "org.swift", "com.github.electron", "com.google.firebase", "org.codehaus",
                                                      "org.gradle", "org.eclipse", "is.workflow"]
    /// Words too common to tie a plainly named folder to one app.
    private static let genericWords: Set<String> = ["app", "apps", "mac", "macos", "osx", "client", "desktop", "helper",
                                                    "agent", "launcher", "updater", "update", "service", "daemon", "main",
                                                    "beta", "free", "pro", "lite", "plus", "player", "editor", "viewer",
                                                    "studio", "tool", "tools", "data", "cache", "caches", "logs", "plugin"]

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, ownIdentifier: String = Bundle.main.bundleIdentifier ?? "") {
        if let path = realpath(home.path, nil) {
            self.home = URL(fileURLWithPath: String(cString: path))
            free(path)
        } else { self.home = home }
        self.ownIdentifier = ownIdentifier.lowercased()
    }

    public func find(installed: InstalledApps, progress: (String) -> Void = { _ in }) throws -> [LeftoverGroup] {
        let manager = FileManager.default
        let library = home.appendingPathComponent("Library")
        var found: [String: [LeftoverItem]] = [:]
        var identifiers: [String: Set<String>] = [:]
        var claimed: Set<String> = []

        for location in LeftoverLocation.allCases {
            try Task.checkCancellation()
            let folder = library.appendingPathComponent(location.rawValue)
            progress("~/Library/" + location.rawValue)
            guard let children = try? manager.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in children.sorted() {
                try Task.checkCancellation()
                guard let identifier = Self.identifier(from: name, location: location),
                      !isInstalled(identifier, installed: installed),
                      let item = try item(folder.appendingPathComponent(name), location: location) else { continue }
                let key = Self.groupKey(identifier)
                found[key, default: []].append(item)
                identifiers[key, default: []].insert(identifier)
                claimed.insert(item.url.path)
            }
        }

        // Many apps also keep a plainly named folder, e.g. com.spotify.client → Application Support/Spotify.
        for key in found.keys.sorted() {
            let words = Set((identifiers[key] ?? []).flatMap(Self.nameWords)).sorted()
            for word in words where !installed.names.contains(where: { $0.contains(word) })
                && !installed.identifiers.contains(where: { $0.contains(word) }) {
                for location in [LeftoverLocation.applicationSupport, .caches, .logs] {
                    try Task.checkCancellation()
                    let folder = library.appendingPathComponent(location.rawValue)
                    guard let children = try? manager.contentsOfDirectory(atPath: folder.path) else { continue }
                    for name in children where Self.simplify(name) == word {
                        let url = folder.appendingPathComponent(name)
                        guard !claimed.contains(url.path), let item = try item(url, location: location) else { continue }
                        found[key, default: []].append(item)
                        claimed.insert(url.path)
                    }
                }
            }
        }

        return found.map { LeftoverGroup(id: $0.key, identifiers: (identifiers[$0.key] ?? []).sorted(),
                                          items: $0.value.sorted { $0.size > $1.size }) }
            .filter { $0.size > 0 || $0.sizeIsPartial }
            .sorted { $0.size == $1.size ? $0.id < $1.id : $0.size > $1.size }
    }

    /// Moves one leftover to the Trash after checking it is still a user-owned entry directly inside a Library folder.
    @discardableResult
    public func moveToTrash(_ item: LeftoverItem) throws -> URL? {
        let parent = item.url.deletingLastPathComponent().path
        guard parent == home.appendingPathComponent("Library").appendingPathComponent(item.location.rawValue).path,
              !item.url.lastPathComponent.isEmpty, item.url.lastPathComponent != "..",
              let metadata = Self.metadata(item.url), metadata.st_uid == getuid() else {
            throw CleanupFailure("leftovers.error.changed")
        }
        var trashed: NSURL?
        try FileManager.default.trashItem(at: item.url, resultingItemURL: &trashed)
        return trashed as URL?
    }

    // MARK: - Matching

    /// Turns a Library entry name into the bundle identifier it belongs to, if it looks like one.
    static func identifier(from name: String, location: LeftoverLocation) -> String? {
        var value = name
        for suffix in [".plist", ".savedState", ".binarycookies"] where value.hasSuffix(suffix) {
            value = String(value.dropLast(suffix.count))
        }
        if location == .preferences && value == name { return nil }
        if location == .groupContainers {
            // TEAMID.group.com.vendor.app, group.com.vendor.app and TEAMID.com.vendor.app all name com.vendor.app.
            if let range = value.range(of: #"^[A-Z0-9]{10}\."#, options: .regularExpression) { value.removeSubrange(range) }
            for prefix in ["group.", "groups."] where value.lowercased().hasPrefix(prefix) { value = String(value.dropFirst(prefix.count)) }
        }
        value = value.lowercased()
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }),
              let first = parts.first, (2...6).contains(first.count), first.allSatisfy(\.isLetter) else { return nil }
        if ["com.apple", "apple", "systemgroup", "group.com.apple"].contains(where: { value == $0 || value.hasPrefix($0 + ".") }) { return nil }
        return value
    }

    public func isInstalled(_ identifier: String, installed: InstalledApps) -> Bool {
        if !ownIdentifier.isEmpty, identifier == ownIdentifier || identifier.hasPrefix(ownIdentifier + ".") { return true }
        if installed.identifiers.contains(identifier) { return true }
        if Self.libraryVendors.contains(where: { identifier == $0 || identifier.hasPrefix($0 + ".") }) { return true }
        // A helper's data (com.vendor.app.helper) belongs to its installed app, and the reverse.
        var prefix = identifier
        while let dot = prefix.lastIndex(of: ".") {
            prefix = String(prefix[..<dot])
            if prefix.contains("."), installed.identifiers.contains(prefix) { return true }
        }
        if installed.identifiers.contains(where: { $0.hasPrefix(identifier + ".") }) { return true }
        // Same vendor as an installed app: its updaters and shared data are easily mistaken, so leave them alone.
        let vendor = identifier.split(separator: ".").prefix(2).joined(separator: ".")
        if !Self.sharedVendors.contains(vendor),
           installed.identifiers.contains(where: { $0 == vendor || $0.hasPrefix(vendor + ".") }) { return true }
        // A tool or app installed under a matching name, e.g. org.swift.swiftpm and /usr/bin/swift.
        return Self.nameWords(of: identifier).contains { word in
            installed.names.contains(word) || installed.namePrefixes.contains(word)
        }
    }

    /// One group per developer, except where the prefix is shared by unrelated developers.
    static func groupKey(_ identifier: String) -> String {
        let vendor = identifier.split(separator: ".").prefix(2).joined(separator: ".")
        return sharedVendors.contains(vendor) ? identifier : vendor
    }

    static func nameWords(of identifier: String) -> [String] {
        identifier.split(separator: ".").dropFirst().map { simplify(String($0)) }
            .filter { $0.count >= 4 && !genericWords.contains($0) }
    }

    /// Lowercased letters and digits only, so “Google Chrome” and “google-chrome” compare equal.
    public static func simplify(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: - Measuring

    private func item(_ url: URL, location: LeftoverLocation) throws -> LeftoverItem? {
        guard let metadata = Self.metadata(url), metadata.st_uid == getuid() else { return nil }
        let kind = metadata.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return nil }
        let (size, partial) = kind == S_IFDIR ? try Self.directorySize(url) : (Int64(metadata.st_blocks) * 512, false)
        let modified = Date(timeIntervalSince1970: TimeInterval(metadata.st_mtimespec.tv_sec))
        return LeftoverItem(url: url, location: location, size: size, modified: modified, sizeIsPartial: partial)
    }

    private static func metadata(_ url: URL) -> stat? {
        var value = stat()
        return lstat(url.path, &value) == 0 ? value : nil
    }

    private static func directorySize(_ url: URL) throws -> (Int64, partial: Bool) {
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        final class Flag: @unchecked Sendable { var value = false }
        let failed = Flag()
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [],
                                                              errorHandler: { _, _ in failed.value = true; return true }) else { return (0, true) }
        var count = 0
        for case let child as URL in enumerator {
            count += 1
            if count % 500 == 0 { try Task.checkCancellation() }
            guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return (total, failed.value)
    }
}
