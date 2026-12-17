import AppKit
import SwiftUI
import AppleTreeCore

/// Finds ~/Library data left behind by deleted apps. Nothing is removed without the user's selection,
/// and removal goes to the Trash so it can be put back.
@MainActor
final class LeftoverStore: ObservableObject {
    @Published private(set) var groups: [LeftoverGroup] = []
    @Published private(set) var isSearching = false
    @Published private(set) var isTrashing = false
    @Published private(set) var searched = false
    @Published private(set) var detail = ""
    @Published private(set) var message: String?
    @Published var selection: Set<String> = []
    private var task: Task<Void, Never>?
    private let finder = LeftoverFinder()

    var isBusy: Bool { isSearching || isTrashing }
    var selectedBytes: Int64 { groups.filter { selection.contains($0.id) }.reduce(0) { $0 + $1.size } }
    var totalBytes: Int64 { groups.reduce(0) { $0 + $1.size } }

    func search() {
        guard !isBusy else { return }
        isSearching = true
        message = nil
        selection = []
        detail = L10n.text("leftovers.detail.apps")
        let finder = finder
        task = Task { [weak self] in
            defer { self?.isSearching = false; self?.detail = ""; self?.task = nil }
            do {
                var installed = await Self.installedApps()
                for app in NSWorkspace.shared.runningApplications {
                    if let identifier = app.bundleIdentifier { installed.insert(identifier: identifier) }
                    if let url = app.bundleURL { installed.add(bundle: url) }
                }
                try Task.checkCancellation()
                let installedApps = installed
                let report: @Sendable (String) -> Void = { [weak self] path in
                    Task { @MainActor in self?.detail = path }
                }
                let search = Task.detached(priority: .utility) {
                    try finder.find(installed: installedApps, progress: report)
                }
                let found = try await withTaskCancellationHandler { try await search.value } onCancel: { search.cancel() }
                self?.groups = found
                self?.searched = true
            } catch is CancellationError {
                self?.message = L10n.text("leftovers.cancelled")
            } catch {
                self?.message = error.localizedDescription
            }
        }
    }

    func cancel() { task?.cancel() }

    func toggle(_ group: LeftoverGroup) {
        if selection.contains(group.id) { selection.remove(group.id) } else { selection.insert(group.id) }
    }

    func reveal(_ item: LeftoverItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func trashSelected(afterwards: @escaping @MainActor () async -> Void) {
        guard !isBusy else { return }
        let chosen = groups.filter { selection.contains($0.id) }
        guard !chosen.isEmpty else { return }
        isTrashing = true
        message = nil
        let finder = finder
        Task { [weak self] in
            // Re-check right before moving: an app installed since the search keeps its data.
            var installed = await Self.installedApps()
            for app in NSWorkspace.shared.runningApplications {
                if let identifier = app.bundleIdentifier { installed.insert(identifier: identifier) }
            }
            let stillInstalled = installed
            let outcome = await Task.detached(priority: .utility) { () -> (moved: Set<String>, bytes: Int64, failed: Int) in
                var moved: Set<String> = []
                var bytes: Int64 = 0
                var failed = 0
                for group in chosen {
                    if group.identifiers.contains(where: { finder.isInstalled($0, installed: stillInstalled) }) {
                        failed += group.items.count; continue
                    }
                    for item in group.items {
                        do { try finder.moveToTrash(item); moved.insert(item.id); bytes += item.size }
                        catch { failed += 1 }
                    }
                }
                return (moved, bytes, failed)
            }.value
            guard let self else { return }
            groups = groups.compactMap { group in
                let remaining = group.items.filter { !outcome.moved.contains($0.id) }
                return remaining.isEmpty ? nil : LeftoverGroup(id: group.id, identifiers: group.identifiers, items: remaining)
            }
            selection = selection.filter { id in groups.contains { $0.id == id } }
            message = outcome.failed == 0
                ? L10n.format("leftovers.trashed", SizeText.format(outcome.bytes))
                : L10n.format("leftovers.trashedPartly", SizeText.format(outcome.bytes), outcome.failed.formatted())
            isTrashing = false
            await afterwards()
        }
    }

    /// Apps in the usual folders, anywhere Spotlight knows of, and the labels of installed launch agents.
    nonisolated private static func installedApps() async -> InstalledApps {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var apps = await Task.detached(priority: .utility) {
            InstalledApps.scan(roots: ["/Applications", "/System/Applications", "/System/Library/CoreServices",
                                       "/Library/Application Support"].map { URL(fileURLWithPath: $0) }
                               + [home.appendingPathComponent("Applications")])
        }.value
        if let spotlight = try? await CleanupCommand.run(URL(fileURLWithPath: "/usr/bin/mdfind"),
                                                         arguments: ["kMDItemContentType == 'com.apple.application-bundle'"],
                                                         timeout: 30), spotlight.status == 0 {
            let paths = spotlight.text.components(separatedBy: .newlines).filter { $0.hasSuffix(".app") }
            apps.formUnion(await Task.detached(priority: .utility) {
                var found = InstalledApps()
                for path in paths { found.add(bundle: URL(fileURLWithPath: path)) }
                return found
            }.value)
        }
        let commandFolders = ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin",
                              "/opt/homebrew/Cellar", "/opt/homebrew/Caskroom", "/usr/local/Cellar", "/usr/local/Caskroom"]
            .map { URL(fileURLWithPath: $0) }
            + [".local/bin", "bin", ".bun/bin", ".cargo/bin", "go/bin", ".npm-global/bin"].map { home.appendingPathComponent($0) }
            + ((try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".nvm/versions/node").path)) ?? [])
                .map { home.appendingPathComponent(".nvm/versions/node/\($0)/bin") }
        apps.addCommands(in: commandFolders)
        if let launchd = try? await CleanupCommand.run(URL(fileURLWithPath: "/bin/launchctl"), arguments: ["list"]),
           launchd.status == 0 {
            for line in launchd.text.components(separatedBy: .newlines) {
                if let label = line.split(separator: "\t").last, label != "Label" { apps.insert(identifier: String(label)) }
            }
        }
        for folder in [home.appendingPathComponent("Library/LaunchAgents").path, "/Library/LaunchAgents", "/Library/LaunchDaemons"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasSuffix(".plist") {
                apps.insert(identifier: String(name.dropLast(6)))
            }
        }
        return apps
    }
}
