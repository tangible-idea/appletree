import Foundation
import Darwin

/// Build outputs inside the user's own projects: folders a build tool recreates, found only next to that tool's project file.
extension SmartCleanup {
    struct ProjectRule: Sendable {
        let markers: [String]
        let outputs: [String]
    }

    static let projectRules = [
        ProjectRule(markers: ["package.json"], outputs: ["node_modules", ".next", ".nuxt", ".turbo", ".parcel-cache", ".svelte-kit", "build"]),
        ProjectRule(markers: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"], outputs: ["build", ".gradle", ".cxx", ".kotlin"]),
        ProjectRule(markers: ["pubspec.yaml"], outputs: ["build", ".dart_tool"]),
        ProjectRule(markers: ["Package.swift"], outputs: [".build"]),
        ProjectRule(markers: ["Cargo.toml"], outputs: ["target"]),
        ProjectRule(markers: ["pom.xml"], outputs: ["target"]),
    ]
    /// Names common enough to hold real work; removed only when a git repository ignores them.
    static let genericOutputs: Set<String> = ["build", "target"]
    private static let skippedFolders: Set<String> = ["Library", "Applications", "Pods", "vendor", "venv", "DerivedData",
                                                      "Movies", "Music", "Pictures", "Photos Library.photoslibrary"]
    private static let projectSearchDepth = 7

    /// Common places for source code under the home folder, kept only when they exist.
    public static func defaultProjectRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        ["Documents/Source", "Documents/GitHub", "Documents/Projects", "Developer", "Projects", "Source", "src", "code",
         "dev", "workspace", "repos", "git", "GitHub", "AndroidStudioProjects", "StudioProjects", "IdeaProjects"]
            .map { home.appendingPathComponent($0).path }
            .filter { var isDirectory: ObjCBool = false
                      return FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) && isDirectory.boolValue }
    }

    func projectOutputs(settings: CleanupSettings, activity: CleanupActivity, moleProtection: [String], now: Date,
                        skipped: inout [CleanupSkip: Int], progress: (URL) -> Void) throws -> [CleanupFile] {
        var files: [CleanupFile] = []
        var visited: Set<String> = []
        var count = 0
        let cutoff = now.timeIntervalSince1970 - Double(max(1, settings.projectAgeDays)) * 86_400

        func visit(_ directory: URL, depth: Int) throws {
            try Task.checkCancellation()
            guard visited.insert(directory.path).inserted else { return }
            count += 1
            guard count <= 200_000 else { return }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
            let present = Set(names)
            var outputs: Set<String> = []
            for rule in Self.projectRules where rule.markers.contains(where: present.contains) {
                outputs.formUnion(rule.outputs.filter(present.contains))
            }
            if !outputs.isEmpty {
                progress(directory)
                files += try candidates(in: directory, outputs: outputs, settings: settings, activity: activity,
                                        moleProtection: moleProtection, cutoff: cutoff, skipped: &skipped)
            }
            guard depth < Self.projectSearchDepth else { return }
            for name in names.sorted() where !name.hasPrefix(".") && !outputs.contains(name) && name != "node_modules"
                && !Self.skippedFolders.contains(name) && !name.hasSuffix(".app") {
                let child = directory.appendingPathComponent(name)
                guard let info = metadata(child), info.st_mode & S_IFMT == S_IFDIR else { continue }
                try visit(child, depth: depth + 1)
            }
        }

        for root in settings.projectRoots {
            let url = Self.resolved(root)
            // Only the user's own folders: never the home folder itself, the Library or anything outside home.
            guard url.path.hasPrefix(home.path + "/"), !url.path.hasPrefix(home.path + "/Library/"),
                  url.path != home.path + "/Library" else { continue }
            try visit(url, depth: 0)
        }
        return files
    }

    private func candidates(in project: URL, outputs: Set<String>, settings: CleanupSettings, activity: CleanupActivity,
                            moleProtection: [String], cutoff: TimeInterval, skipped: inout [CleanupSkip: Int]) throws -> [CleanupFile] {
        let repository = Self.repositoryRoot(of: project, home: home)
        let ignored = repository == nil ? [] : Self.ignoredNames(outputs, in: project)
        var files: [CleanupFile] = []
        for name in outputs.sorted() {
            let url = project.appendingPathComponent(name)
            if repository != nil ? !ignored.contains(name) : Self.genericOutputs.contains(name) {
                skipped[.protected, default: 0] += 1; continue
            }
            if isUserProtected(url, settings: settings, patterns: moleProtection) { skipped[.protected, default: 0] += 1; continue }
            guard let info = metadata(url), info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
                skipped[.protected, default: 0] += 1; continue
            }
            if isProjectBusy(project, activity: activity) { skipped[.inUse, default: 0] += 1; continue }
            if Self.lastActivity(of: project, output: url, repository: repository) > cutoff { skipped[.recent, default: 0] += 1; continue }
            try Task.checkCancellation()
            let size = try Self.allocatedSize(of: url)
            guard size > 0 else { continue }
            var file = CleanupFile(url: url, category: .projectBuilds, size: size, device: info.st_dev, inode: info.st_ino,
                                   modified: info.st_mtimespec, changed: info.st_ctimespec)
            file.isDirectory = true
            files.append(file)
        }
        return files
    }

    /// Removes one planned build-output folder. Returns why it was kept, or nil when it was removed.
    func removeProjectOutput(_ file: CleanupFile, plan: CleanupPlan, activity: CleanupActivity,
                             additionalProtection: [String]) -> CleanupSkip? {
        let project = file.url.deletingLastPathComponent()
        guard file.category == .projectBuilds, plan.settings.categories.contains(.projectBuilds),
              plan.settings.projectRoots.contains(where: {
                  file.url.path.hasPrefix(Self.resolved($0).path + "/")
              }),
              !isUserProtected(file.url, settings: plan.settings, patterns: plan.moleProtection + additionalProtection) else { return .protected }
        guard !isProjectBusy(project, activity: activity) else { return .inUse }
        // Same folder (not a link or a replacement) at the same place, reached without following links.
        guard let parent = openParent(file.url) else { return .changed }
        defer { close(parent) }
        var current = stat()
        guard fstatat(parent, file.url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_mode & S_IFMT == S_IFDIR, current.st_uid == getuid(),
              current.st_dev == file.device, current.st_ino == file.inode,
              parentStillAtPath(parent, project) else { return .changed }
        do { try FileManager.default.removeItem(at: file.url) } catch { return .unreadable }
        return nil
    }

    /// Any process with a file or working folder inside the project means it is being worked on.
    private func isProjectBusy(_ project: URL, activity: CleanupActivity) -> Bool {
        let path = project.path
        return activity.openPaths.contains(path) || activity.openPaths.contains(where: { $0.hasPrefix(path + "/") })
    }

    // MARK: - Helpers

    /// The real path (Foundation would turn /private/var back into the /var link, which no longer matches home).
    static func resolved(_ path: String) -> URL {
        guard let real = realpath(path, nil) else { return URL(fileURLWithPath: path) }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    static func repositoryRoot(of project: URL, home: URL) -> URL? {
        var directory = project
        while directory.path.hasPrefix(home.path + "/") {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) { return directory }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }

    /// The names git ignores in this folder. An empty answer (git missing or failing) keeps everything.
    static func ignoredNames(_ names: Set<String>, in directory: URL) -> Set<String> {
        guard let git = gitExecutable else { return [] }
        let process = Process()
        process.executableURL = git
        process.arguments = ["-C", directory.path, "check-ignore", "--stdin"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        input.fileHandleForWriting.write(Data(names.sorted().joined(separator: "\n").appending("\n").utf8))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
        return Set(lines.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }).intersection(names)
    }

    /// A real git, never the /usr/bin stub that asks to install developer tools.
    private static let gitExecutable: URL? = {
        let manager = FileManager.default
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
                     "/Applications/Xcode.app/Contents/Developer/usr/bin/git"] where manager.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }()

    /// Newest change among the project's top-level entries, its git state and the output folder itself.
    static func lastActivity(of project: URL, output: URL, repository: URL?) -> TimeInterval {
        var paths = [output.path]
        // Finder's .DS_Store and an editor's background fetch change without any real work on the project.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: project.path)) ?? []
            where name != output.lastPathComponent && name != ".DS_Store" {
            paths.append(project.appendingPathComponent(name).path)
        }
        if let repository {
            paths += ["index", "HEAD", "logs/HEAD"].map { repository.appendingPathComponent(".git/" + $0).path }
        }
        return paths.reduce(0) { newest, path in
            var info = stat()
            guard lstat(path, &info) == 0 else { return newest }
            return max(newest, TimeInterval(info.st_mtimespec.tv_sec))
        }
    }

    static func allocatedSize(of url: URL) throws -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [],
                                                              errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        var count = 0
        for case let child as URL in enumerator {
            count += 1
            if count % 1000 == 0 { try Task.checkCancellation() }
            guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
