import Darwin
import Foundation

public enum PrivilegedLauncherError: Error, Equatable, LocalizedError {
    case invalidPID(String)
    case pipeFailed(String)
    case authorizationCancelled
    case authorizationTimedOut
    case authorizationFailed(String)
    case processMismatch(Int32)
    case processInspectionFailed(String)
    case invalidRecoveryRecord(String)
    case recoveryPending(Int32)
    case operationInProgress
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidPID(value):
            "管理员进程返回了无效 PID：\(value)"
        case let .pipeFailed(message):
            "无法安全传递 TUN 配置：\(message)"
        case .authorizationCancelled:
            "已取消 TUN 管理员授权"
        case .authorizationTimedOut:
            "TUN 管理员授权超时"
        case let .authorizationFailed(message):
            "TUN 管理员授权失败：\(message)"
        case let .processMismatch(pid):
            "TUN 进程身份校验失败（PID \(pid)）"
        case let .processInspectionFailed(message):
            "无法检查 TUN 进程：\(message)"
        case let .invalidRecoveryRecord(message):
            "TUN 恢复记录无效：\(message)"
        case let .recoveryPending(pid):
            "存在待恢复的 TUN 进程（PID \(pid)）"
        case .operationInProgress:
            "另一项 TUN 操作仍在执行"
        case let .persistenceFailed(message):
            "无法保存 TUN 恢复记录：\(message)"
        }
    }
}

public struct PrivilegedProcessRecord: Codable, Equatable, Sendable {
    public let pid: Int32
    public let binaryPath: String
    public let launchedAt: Date

    public init(pid: Int32, binaryPath: String, launchedAt: Date) {
        self.pid = pid
        self.binaryPath = binaryPath
        self.launchedAt = launchedAt
    }
}

public typealias PrivilegedAuthorizer = @Sendable (
    _ appleScript: String,
    _ timeout: TimeInterval
) async throws -> String

public typealias PrivilegedConfigTransport = @Sendable (
    _ config: Data,
    _ runtimeDirectory: URL,
    _ launch: @Sendable (URL) async throws -> Int32
) async throws -> Int32

public typealias PrivilegedProcessInspector = @Sendable (_ pid: Int32) async throws -> String?

public typealias OSAScriptRunner = @Sendable (
    _ executable: URL,
    _ arguments: [String],
    _ timeout: TimeInterval
) async throws -> ProcessResult

public enum OSAScriptAuthorizer {
    public static func run(
        script: String,
        timeout: TimeInterval,
        runner: @escaping OSAScriptRunner = { executable, arguments, timeout in
            try await ProcessRunner.run(
                executable: executable,
                arguments: arguments,
                timeout: timeout
            )
        }
    ) async throws -> String {
        do {
            let result = try await runner(
                URL(fileURLWithPath: "/usr/bin/osascript"),
                ["-e", script],
                timeout
            )
            guard result.exitCode == 0 else {
                let message = authorizationMessage(from: result)
                if message.localizedCaseInsensitiveContains("cancel") || message.contains("-128") {
                    throw PrivilegedLauncherError.authorizationCancelled
                }
                throw PrivilegedLauncherError.authorizationFailed(
                    message.isEmpty ? "osascript 退出码 \(result.exitCode)" : message
                )
            }
            return result.stdout
        } catch ProcessRunnerError.timedOut {
            throw PrivilegedLauncherError.authorizationTimedOut
        } catch let error as PrivilegedLauncherError {
            throw error
        } catch {
            throw PrivilegedLauncherError.authorizationFailed(error.localizedDescription)
        }
    }

    private static func authorizationMessage(from result: ProcessResult) -> String {
        let error = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !error.isEmpty { return error }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum PrivilegedCommandBuilder {
    /// 授权弹窗的正文。macOS 这条路径（`do shell script … with administrator privileges`）
    /// **不允许自定义弹窗里的请求者名称**——那一栏由系统按发起进程显示（osascript）。
    /// 能改的只有这句正文，所以把身份写在正文开头，用户至少看得出是谁在要权限。
    private static let prompt = "空山代理TUN助手需要管理员权限启动 TUN"

    public static func start(binaryURL: URL, fifoURL: URL, logURL: URL) -> String {
        let binary = shellQuote(binaryURL.path)
        // 先清掉本 App 之前残留的 root 内核：失败重试或没正常停止会留下孤儿进程，
        // 它们仍占着 utun 与默认路由，新内核 auto_route 会 `add route: file exists` 启动失败
        //（现象就是点 TUN 一直转圈最后失败）。和本次启动同在一个授权里完成，只需输一次密码。
        //
        // 关键：必须按「进程名」精确匹配（pgrep -x sing-box），不能用 pkill -f 匹配完整命令行——
        // 正在执行本命令的 shell 的命令行里也含内核路径，会把自己（连带后面的启动）一起杀掉，
        // 导致配置写不进 FIFO、内核只读到 EOF（decode config at /dev/stdin: EOF）。
        // 再对每个同名进程核对可执行路径，只杀我们自己的，绝不误伤别的 sing-box。
        // 只有真的杀掉了残留内核才 sleep 1 等路由/utun 释放；没有残留（常态）就不白等这 1 秒。
        //
        // 路径匹配用 grep -F（固定字符串），不用 case glob——若路径里含 * ? [ 等 glob 元字符，
        // case 模式会被当通配符解释，导致匹配错位或漏匹配。grep -F 永远按字面量比较。
        let rawPath = shellQuote(binaryURL.path)
        let cleanup = "killed=0; for p in $(/usr/bin/pgrep -x sing-box 2>/dev/null); do "
            + "cmd=$(/bin/ps -p \"$p\" -o command= 2>/dev/null); "
            + "if /usr/bin/printf '%s' \"$cmd\" | /usr/bin/grep -F -- \(rawPath) >/dev/null 2>&1; then "
            + "/bin/kill -INT \"$p\" 2>/dev/null; killed=1; fi; done; "
            + "[ \"$killed\" = 1 ] && /bin/sleep 1 || true"
        let command = [
            "umask 077",
            "export PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            cleanup,
            // cat 的 stdin/stderr 必须一并重定向：只要后台管道还持有 osascript 的捕获描述符，
            // `do shell script` 就会一直等下去，launch 永不返回，配置也就写不进 FIFO，
            // 内核最终只会读到 EOF（实测现象：decode config at /dev/stdin: EOF）。
            "/bin/cat \(shellQuote(fifoURL.path)) </dev/null 2>/dev/null | \(binary) run -c /dev/stdin >> \(shellQuote(logURL.path)) 2>&1 & /bin/echo $!"
        ].joined(separator: "; ")
        return appleScript(command: command)
    }

    public static func stop(pid: Int32, binaryURL: URL) throws -> String {
        guard pid > 1 else {
            throw PrivilegedLauncherError.invalidPID(String(pid))
        }

        // 与 start 保持一致：用 resolvingSymlinksInPath 解析符号链接，
        // 与 init 中存储的 binaryPath 完全对齐，避免 ps 输出（已解析）与模式不一致。
        // 同样用 grep -F 做固定字符串匹配，规避路径含 glob 元字符的边缘情况。
        let resolvedPath = shellQuote(binaryURL.standardizedFileURL.resolvingSymlinksInPath().path)
        let command = [
            "umask 077",
            "export PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "process=$(/bin/ps -p \(pid) -o command=)",
            "if /usr/bin/printf '%s' \"$process\" | /usr/bin/grep -F -- \(resolvedPath) >/dev/null 2>&1; then /bin/kill -INT \(pid); \(escalation(pid: pid)) else /bin/echo 'kongshan: refusing to stop an unexpected process' >&2; exit 64; fi"
        ].joined(separator: "; ")
        return appleScript(command: command)
    }

    /// 在同一段提权脚本里把信号升级上去（只要一次授权）：每级等 2 秒，不走就 TERM，再不走 KILL。
    /// 睡眠唤醒后内核可能丢了 utun 进入假死，只发 SIGINT 杀不掉；之前不确认就删恢复记录，
    /// 留下一个没人管的 root 内核占着路由。助手路径早已这样升级。
    static func escalation(pid: Int32) -> String {
        let wait = "for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do /bin/kill -0 \(pid) 2>/dev/null || exit 0; /bin/sleep 0.1; done;"
        return "\(wait) /bin/kill -TERM \(pid) 2>/dev/null; \(wait) /bin/kill -KILL \(pid) 2>/dev/null;"
    }

    public static func parsePID(_ output: String) throws -> Int32 {
        let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(value), pid > 1 else {
            throw PrivilegedLauncherError.invalidPID(value)
        }
        return pid
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func appleScript(command: String) -> String {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with prompt \"\(prompt)\" with administrator privileges"
    }
}

enum POSIXConfigPipe {
    static func send(
        _ data: Data,
        runtimeDirectory: URL,
        launch: @Sendable (URL) async throws -> Int32
    ) async throws -> Int32 {
        try prepareRuntimeDirectory(runtimeDirectory)

        let fifoURL = runtimeDirectory.appending(
            path: "config-\(UUID().uuidString).fifo",
            directoryHint: .notDirectory
        )
        guard mkfifo(fifoURL.path, mode_t(0o600)) == 0 else {
            throw posixError()
        }
        defer { unlink(fifoURL.path) }

        let descriptor = open(fifoURL.path, O_RDWR | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw posixError()
        }
        defer { close(descriptor) }

        let pid = try await launch(fifoURL)
        // 保持 O_NONBLOCK 并通过 poll + 下游存活检查写入：本进程以 O_RDWR 自持读端以避开
        // 子进程尚未打开 FIFO 时的竞态，若清除 O_NONBLOCK，下游早退且配置超过管道缓冲时
        // Darwin.write 将永不收到 EPIPE 而永久死锁。
        try await writeAll(data, to: descriptor, readerPID: pid)
        return pid
    }

    private static func prepareRuntimeDirectory(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o700))],
                ofItemAtPath: directory.path
            )
        } catch {
            throw PrivilegedLauncherError.pipeFailed(error.localizedDescription)
        }
    }

    static let writeTimeoutSeconds: TimeInterval = 15

    private static func writeAll(
        _ data: Data,
        to descriptor: Int32,
        readerPID: Int32,
        timeout: TimeInterval = writeTimeoutSeconds
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    try writeAllSynchronously(data, to: descriptor, readerPID: readerPID, timeout: timeout)
                })
            }
        }
    }

    static func writeAllSynchronously(
        _ data: Data,
        to descriptor: Int32,
        readerPID: Int32 = 0,
        timeout: TimeInterval = writeTimeoutSeconds
    ) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(timeout, 0.2) * 1_000_000_000)
        // 仅当调用方传入的是真实存活进程（返回 0 或 root 进程 EPERM）时启用中途退出探测，
        // 避免返回占位假 PID 的测试桩在读取期间被误判退出；超时兜底始终生效。
        let trackLiveness = readerPID > 0 && (Darwin.kill(readerPID, 0) == 0 || errno == EPERM)
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                if count > 0 {
                    offset += count
                    continue
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno != EAGAIN && errno != EWOULDBLOCK {
                        throw posixError()
                    }
                }
                if trackLiveness, Darwin.kill(readerPID, 0) != 0, errno == ESRCH {
                    throw PrivilegedLauncherError.pipeFailed("内核在读取配置完成前已退出")
                }
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadline {
                    throw PrivilegedLauncherError.pipeFailed("向内核管道写入配置超时")
                }
                let remainingMs = Int32(min(200, max(1, (deadline - now) / 1_000_000)))
                var pfd = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                let ready = Darwin.poll(&pfd, 1, remainingMs)
                if ready < 0 && errno != EINTR {
                    throw posixError()
                }
            }
        }
    }

    private static func posixError() -> PrivilegedLauncherError {
        PrivilegedLauncherError.pipeFailed(String(cString: strerror(errno)))
    }
}

/// MVP 只通过固定 AppleScript 获取单次管理员授权。不在此暴露任意 root shell API；
/// 后续若需降低授权频率，应迁移到经签名校验的 SMAppService helper 或 Network Extension。
public protocol PrivilegedLaunching: Sendable {
    func start(config: Data) async throws -> PrivilegedProcessRecord
    func stop() async throws
    func recoverIfNeeded() async throws
}

public actor PrivilegedLauncher: PrivilegedLaunching {
    public nonisolated let recoveryURL: URL

    private let storage: Storage
    private let binaryURL: URL
    private let runtimeDirectory: URL
    private let logURL: URL
    private let logStore: KernelLogStore
    private let logErrorHandler: @Sendable (String) -> Void
    private let authorizationTimeout: TimeInterval
    private let now: @Sendable () -> Date
    private let authorizer: PrivilegedAuthorizer
    private let configTransport: PrivilegedConfigTransport
    private let processInspector: PrivilegedProcessInspector
    private var operationInProgress = false

    public init(
        storage: Storage = Storage(),
        binaryURL: URL,
        logStore: KernelLogStore? = nil,
        logErrorHandler: @escaping @Sendable (String) -> Void = { _ in },
        authorizationTimeout: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = Date.init,
        authorizer: PrivilegedAuthorizer? = nil,
        configTransport: PrivilegedConfigTransport? = nil,
        processInspector: PrivilegedProcessInspector? = nil
    ) {
        self.storage = storage
        self.binaryURL = binaryURL.standardizedFileURL.resolvingSymlinksInPath()
        self.logStore = logStore ?? KernelLogStore(
            directory: storage.rootDirectory.appending(path: "logs", directoryHint: .isDirectory)
        )
        self.logErrorHandler = logErrorHandler
        self.authorizationTimeout = authorizationTimeout
        self.now = now
        self.authorizer = authorizer ?? { script, timeout in
            try await OSAScriptAuthorizer.run(script: script, timeout: timeout)
        }
        self.configTransport = configTransport ?? { data, runtimeDirectory, launch in
            try await POSIXConfigPipe.send(
                data,
                runtimeDirectory: runtimeDirectory,
                launch: launch
            )
        }
        self.processInspector = processInspector ?? { pid in
            try await PrivilegedLauncher.inspectProcess(pid: pid)
        }
        recoveryURL = storage.rootDirectory.appending(path: "tun-recovery.json")
        runtimeDirectory = storage.rootDirectory.appending(path: "runtime", directoryHint: .isDirectory)
        logURL = storage.rootDirectory
            .appending(path: "logs", directoryHint: .isDirectory)
            .appending(path: "sing-box-tun.log")
    }

    public func start(config: Data) async throws -> PrivilegedProcessRecord {
        try beginOperation()
        defer { operationInProgress = false }

        try await storage.prepare()
        try await reconcileRecoveryBeforeStart()
        var monitorsExternalLog = false
        do {
            try await logStore.startExternalRotationMonitoring(source: .tun)
            monitorsExternalLog = true
        } catch {
            logErrorHandler(error.localizedDescription)
        }

        let binaryURL = self.binaryURL
        let authorizer = self.authorizer
        let timeout = authorizationTimeout
        let pid: Int32
        do {
            pid = try await configTransport(config, runtimeDirectory) { fifoURL in
                let script = PrivilegedCommandBuilder.start(
                    binaryURL: binaryURL,
                    fifoURL: fifoURL,
                    logURL: self.logURL
                )
                let output = try await authorizer(script, timeout)
                return try PrivilegedCommandBuilder.parsePID(output)
            }
        } catch {
            if monitorsExternalLog {
                await logStore.stopExternalRotationMonitoring(source: .tun)
            }
            try? removeRecoveryRecord()
            throw error
        }

        guard try await processMatches(pid: pid, expectedPath: binaryURL.path) else {
            if monitorsExternalLog {
                await logStore.stopExternalRotationMonitoring(source: .tun)
            }
            try? removeRecoveryRecord()
            throw PrivilegedLauncherError.processMismatch(pid)
        }

        let record = PrivilegedProcessRecord(
            pid: pid,
            binaryPath: binaryURL.path,
            launchedAt: now()
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try await storage.writeAtomically(try encoder.encode(record), to: recoveryURL)
        } catch {
            try? await stopVerifiedProcess(record)
            if monitorsExternalLog {
                await logStore.stopExternalRotationMonitoring(source: .tun)
            }
            try? removeRecoveryRecord()
            throw PrivilegedLauncherError.persistenceFailed(error.localizedDescription)
        }
        return record
    }

    public func stop() async throws {
        try beginOperation()
        defer { operationInProgress = false }
        try await stopFromRecoveryRecord()
        await logStore.stopExternalRotationMonitoring(source: .tun)
    }

    public func recoverIfNeeded() async throws {
        try beginOperation()
        defer { operationInProgress = false }
        try await stopFromRecoveryRecord()
        await logStore.stopExternalRotationMonitoring(source: .tun)
    }

    private func reconcileRecoveryBeforeStart() async throws {
        guard let record = try await readRecoveryRecord() else { return }
        guard record.pid > 1,
              record.binaryPath == binaryURL.path,
              try await processMatches(pid: record.pid, expectedPath: record.binaryPath) else {
            try removeRecoveryRecord()
            return
        }
        throw PrivilegedLauncherError.recoveryPending(record.pid)
    }

    private func stopFromRecoveryRecord() async throws {
        guard let record = try await readRecoveryRecord() else { return }
        guard record.pid > 1, record.binaryPath == binaryURL.path else {
            try removeRecoveryRecord()
            return
        }
        guard try await processMatches(pid: record.pid, expectedPath: record.binaryPath) else {
            try removeRecoveryRecord()
            return
        }

        try await stopVerifiedProcess(record)
        try removeRecoveryRecord()
    }

    private func stopVerifiedProcess(_ record: PrivilegedProcessRecord) async throws {
        let script = try PrivilegedCommandBuilder.stop(
            pid: record.pid,
            binaryURL: URL(fileURLWithPath: record.binaryPath)
        )
        _ = try await authorizer(script, authorizationTimeout)
    }

    private func processMatches(pid: Int32, expectedPath: String) async throws -> Bool {
        guard let command = try await processInspector(pid)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !command.isEmpty else {
            return false
        }
        return command == expectedPath || command.hasPrefix(expectedPath + " ")
    }

    private func readRecoveryRecord() async throws -> PrivilegedProcessRecord? {
        guard let data = try await storage.readIfPresent(from: recoveryURL) else { return nil }
        do {
            return try JSONDecoder().decode(PrivilegedProcessRecord.self, from: data)
        } catch {
            throw PrivilegedLauncherError.invalidRecoveryRecord(error.localizedDescription)
        }
    }

    private func removeRecoveryRecord() throws {
        guard FileManager.default.fileExists(atPath: recoveryURL.path) else { return }
        try FileManager.default.removeItem(at: recoveryURL)
    }

    private func beginOperation() throws {
        guard !operationInProgress else { throw PrivilegedLauncherError.operationInProgress }
        operationInProgress = true
    }

    private nonisolated static func inspectProcess(pid: Int32) async throws -> String? {
        guard pid > 1 else { throw PrivilegedLauncherError.invalidPID(String(pid)) }
        do {
            let result = try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["-p", String(pid), "-o", "command="],
                timeout: 5
            )
            if result.exitCode == 1 { return nil }
            guard result.exitCode == 0 else {
                let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw PrivilegedLauncherError.processInspectionFailed(
                    message.isEmpty ? "ps 退出码 \(result.exitCode)" : message
                )
            }
            let command = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return command.isEmpty ? nil : command
        } catch let error as PrivilegedLauncherError {
            throw error
        } catch {
            throw PrivilegedLauncherError.processInspectionFailed(error.localizedDescription)
        }
    }
}
