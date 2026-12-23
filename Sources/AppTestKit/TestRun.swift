import Foundation

/// A test run: the app started with `APP_STORE` pointing at a store in /tmp, so a self-test, snapshots or seed data
/// never touch the person's real data. An app reads its store path here instead of reading `APP_STORE` itself.
public enum TestRun {
    /// The variable that names the test store.
    public static let storeKey = "APP_STORE"
    /// The variable that asks for sample data (`APP_SEED=1`).
    public static let seedKey = "APP_SEED"
    /// The folders a test store may live in.
    public static let allowedFolders = ["/tmp/", "/private/tmp/"]

    /// Why a store path was refused.
    public enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        /// `APP_STORE` names a path outside /tmp.
        case outsideTemporaryFolder(String)
        /// A self-test or snapshots were asked for with no `APP_STORE`: they would run on the person's real data.
        case noTestStore

        public var description: String {
            switch self {
            case .outsideTemporaryFolder(let path): "APP_STORE must be a file in /tmp, not \(path)"
            case .noTestStore: "--selftest and APP_SNAPSHOT need APP_STORE set to a file in /tmp"
            }
        }
    }

    /// True when `APP_STORE` is set, whatever its value. Apps use it where they wrote `Store.isOverridden`:
    /// keep secrets in memory, skip notifications, don't save settings.
    public static func isTestRun(env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        !(env[storeKey] ?? "").isEmpty
    }

    /// True in a test run that asked for sample data: `APP_SEED=1` with `APP_STORE` set.
    public static func isSeeded(env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        env[seedKey] == "1" && isTestRun(env: env)
    }

    /// True when `path` is a file inside /tmp or /private/tmp, after `..` and symbolic links are followed.
    /// "/tmp" itself, "/tmpfoo/x", "/tmp/../Users/x" and any relative path ("tmp/x.json", which would depend on the
    /// folder the app runs from) are not.
    public static func isInTemporaryFolder(_ path: String) -> Bool {
        isInTemporaryFolder(path, resolve: resolveSymlinks)
    }

    /// Resolves symlinks across every existing path component, even when the final file or deeper folders don't
    /// exist yet (unlike `URL.resolvingSymlinksInPath()`, which stops if the leaf doesn't exist).
    static func resolveSymlinks(_ url: URL) -> URL {
        var current = url.standardized
        let fileManager = FileManager.default
        var hops = 0
        var resolved = false
        while !resolved {
            resolved = true
            let components = current.pathComponents
            var prefix = URL(fileURLWithPath: "/", isDirectory: true)
            for index in 1..<components.count {
                let component = components[index]
                let candidate = prefix.appendingPathComponent(component, isDirectory: index < components.count - 1)
                if let destination = try? fileManager.destinationOfSymbolicLink(atPath: candidate.path) {
                    hops += 1
                    guard hops <= 40 else { return URL(fileURLWithPath: "/") }
                    let target = destination.hasPrefix("/")
                        ? URL(fileURLWithPath: destination).standardized
                        : prefix.appendingPathComponent(destination).standardized
                    let remaining = components[(index + 1)...].joined(separator: "/")
                    current = remaining.isEmpty
                        ? target
                        : target.appendingPathComponent(remaining).standardized
                    resolved = false
                    break
                }
                prefix = candidate
            }
        }
        return current
    }

    /// `isInTemporaryFolder` with the way links are followed given, for tests.
    static func isInTemporaryFolder(_ path: String, resolve: (URL) -> URL) -> Bool {
        // Only an absolute path: a relative one is read against the working directory, so the answer would change
        // with where the app was started (/ from Finder, a clone under /private/tmp, the home folder).
        guard path.hasPrefix("/") else { return false }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // The path as written and where it leads must both be inside: a link in /tmp can point anywhere.
        return [url.path, resolve(url).path].allSatisfy { candidate in
            allowedFolders.contains { candidate.hasPrefix($0) && candidate.count > $0.count }
        }
    }

    /// The test store, or nil in a normal run (no `APP_STORE`). Throws when `APP_STORE` points outside /tmp.
    /// Also throws when a self-test (`--selftest`) or snapshots (`APP_SNAPSHOT`) were asked for without a test store,
    /// so the refusal comes before the app opens its real data, not after.
    public static func storeURL(env: [String: String] = ProcessInfo.processInfo.environment,
                                arguments: [String] = CommandLine.arguments) throws(Refusal) -> URL? {
        guard let path = env[storeKey], !path.isEmpty else {
            if wantsTestStore(env: env, arguments: arguments) { throw .noTestStore }
            return nil
        }
        guard isInTemporaryFolder(path) else { throw .outsideTemporaryFolder(path) }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    /// The test store, or nil in a normal run. When `APP_STORE` points outside /tmp, says so on stderr and exits
    /// with 1 before anything is read or written: call it where the app decides where its data lives.
    public static func store(env: [String: String] = ProcessInfo.processInfo.environment,
                             arguments: [String] = CommandLine.arguments) -> URL? {
        do {
            return try storeURL(env: env, arguments: arguments)
        } catch {
            FileHandle.standardError.write(Data("\(error.description)\n".utf8))
            exit(1)
        }
    }

    /// True when the run may use a test store: `APP_STORE` is set and inside /tmp.
    public static func hasTestStore(env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        (try? storeURL(env: env, arguments: [])) != nil
    }

    /// True when the app was started for a self-test or snapshots, which must only ever run on a test store.
    public static func wantsTestStore(env: [String: String] = ProcessInfo.processInfo.environment,
                                      arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.contains("--selftest") || !(env[SnapshotRequest.folderKey] ?? "").isEmpty
    }
}
