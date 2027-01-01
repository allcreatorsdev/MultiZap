import AppKit
import Darwin
import OSLog

enum BackgroundNotifications {
    private static let argument = "--background-notifications"
    private static let accountArgument = "--select-account"
    static let log = Logger(subsystem: "com.victor.multizap", category: "BackgroundNotifications")

    static var isWorker: Bool { CommandLine.arguments.contains(argument) }

    static var requestedAccountID: UUID? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: accountArgument),
              arguments.indices.contains(index + 1) else { return nil }
        return UUID(uuidString: arguments[index + 1])
    }

    static func startWorker() {
        guard let executable = Bundle.main.executableURL else { return }
        _ = launchAfterExit(executable, arguments: [argument])
    }

    static func reopenAfterExit(accountID: UUID?) -> Bool {
        var arguments = ["-a", Bundle.main.bundleURL.path]
        if let accountID {
            arguments += ["--args", accountArgument, accountID.uuidString]
        }
        return launchAfterExit(URL(fileURLWithPath: "/usr/bin/open"), arguments: arguments)
    }

    private static func launchAfterExit(_ executable: URL, arguments: [String]) -> Bool {
        // LaunchServices must retire the old instance before registering its successor.
        let script = #"""
        previous_pid="$1"
        shift
        attempt=0
        while [ "$attempt" -lt 100 ]; do
            if ! kill -0 "$previous_pid" 2>/dev/null &&
               [ -z "$(/usr/bin/lsappinfo find "pid=$previous_pid" 2>/dev/null)" ]; then
                exec "$@"
            fi
            attempt=$((attempt + 1))
            /bin/sleep 0.1
        done
        """#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "multizap-handoff", String(getpid()), executable.path] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            log.error("Could not schedule the process handoff: \(error.localizedDescription)")
            return false
        }
    }
}

/// One process at a time may open the persistent WebKit stores.
/// The interface claims its lock first so the notification process can yield.
@MainActor
struct NotificationSession {
    private let interface: FileLock
    private let webStores: FileLock

    init(directory: URL = AppPaths.supportDir) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        interface = try FileLock(url: directory.appendingPathComponent("interface.lock"))
        webStores = try FileLock(url: directory.appendingPathComponent("web-sessions.lock"))
    }

    func claimInterface() throws -> Bool {
        try interface.acquire()
    }

    func interfaceIsRunning() throws -> Bool {
        guard try interface.acquire() else { return true }
        interface.release()
        return false
    }

    func claimWebStores(timeout: TimeInterval = 10) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if try webStores.acquire() { return true }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.05)
        } while true
    }
}

private final class FileLock {
    private let descriptor: Int32

    init(url: URL) throws {
        descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.error() }
    }

    deinit { close(descriptor) }

    func acquire() throws -> Bool {
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        if errno == EWOULDBLOCK { return false }
        throw Self.error()
    }

    func release() {
        flock(descriptor, LOCK_UN)
    }

    private static func error() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
