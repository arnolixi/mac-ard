import ARDCore
import Darwin
import Foundation

/// Shell、输出排空和取消使用同一个单调时钟截止时间。只回收本任务创建的进程组。
enum CommandRunner {
    static func execute(_ request: ShellCommandRequest) async -> ShellCommandResponse {
        let start = ProcessInfo.processInfo.systemUptime
        let cancellation = TransferCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let result = run(request, start: start, cancellation: cancellation)
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func run(_ request: ShellCommandRequest, start: Double,
                            cancellation: TransferCancellation) -> ShellCommandResponse {
        let limit = request.timeoutSeconds.isFinite ? min(300, max(1, request.timeoutSeconds)) : 30
        let deadline = start + limit
        let output = Pipe(), errors = Pipe()
        var stdout = Data(), stderr = Data()
        func response(_ code: Int32, _ message: String = "") -> ShellCommandResponse {
            ShellCommandResponse(requestId: request.requestId, exitCode: code,
                stdout: String(decoding: stdout, as: UTF8.self),
                stderr: String(decoding: stderr, as: UTF8.self) + message,
                durationMs: Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
        }
        if cancellation.isCancelled { return response(-1, "命令已取消") }
        let out = output.fileHandleForReading.fileDescriptor
        let err = errors.fileHandleForReading.fileDescriptor
        defer {
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
        }
        guard fcntl(out, F_SETFL, O_NONBLOCK) == 0, fcntl(err, F_SETFL, O_NONBLOCK) == 0 else {
            return response(-1, "无法设置输出管道")
        }
        let pid: pid_t
        do {
            pid = try launch(request.command, output: output.fileHandleForWriting.fileDescriptor,
                             errors: errors.fileHandleForWriting.fileDescriptor)
        } catch {
            return response(-1, "启动 Shell 失败，" + error.localizedDescription)
        }
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()

        var fds = [pollfd(fd: out, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: err, events: Int16(POLLIN), revents: 0)]
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        func drain(_ index: Int, _ data: inout Data) {
            guard fds[index].fd >= 0, fds[index].revents != 0 else { return }
            // 每轮只读一块，让高输出命令也能及时响应超时。
            let count = read(fds[index].fd, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(min(count, 512 * 1024 - data.count)))
            } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                fds[index].fd = -1
            }
        }
        var exited = false
        var status: Int32 = 0
        while !cancellation.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            _ = poll(&fds, 2, 20)
            drain(0, &stdout)
            drain(1, &stderr)
            // 在输出关闭前保留父进程的 wait 状态，避免进程组标识被其他任务复用。
            if !exited {
                var info = siginfo_t()
                if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 {
                    exited = info.si_pid == pid
                } else if errno == ECHILD {
                    return response(-1, "命令进程已退出，无法获取状态")
                }
            }
            if exited && fds.allSatisfy({ $0.fd < 0 }) {
                if waitpid(pid, &status, WNOHANG) == pid {
                    return response(status & 127 == 0 ? (status >> 8) & 255 : 128 + (status & 127))
                }
            }
        }

        _ = kill(-pid, SIGTERM)
        usleep(100_000)
        _ = kill(-pid, SIGKILL)
        // 即使有脱离进程组的写端或系统调用长时间阻塞，调用方也不会无限等待。
        DispatchQueue.global(qos: .utility).async {
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        }
        return cancellation.isCancelled ? response(-1, "\n[MacARD] 命令已取消")
            : response(124, "\n[MacARD] 命令执行或输出收集超时（\(Int(limit)) 秒）")
    }

    private static func launch(_ command: String, output: Int32, errors: Int32) throws -> pid_t {
        func check(_ rc: Int32) throws {
            if rc != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc)) }
        }
        guard !command.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, errors, STDERR_FILENO))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var signals = sigset_t()
        for signal in [SIGTERM, SIGINT, SIGPIPE] { sigaddset(&signals, signal) }
        try check(posix_spawnattr_setsigdefault(&attributes, &signals))
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["LANG"] = "en_US.UTF-8"
        // 在不同版本的 Darwin 模块下都显式分离 Swift 字符串与以 nil 结尾的 C 数组。
        func vector(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] {
            var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { string in
                string.withCString { pointer in Darwin.strdup(pointer) }
            }
            pointers.append(nil)
            return pointers
        }
        var arguments = vector(["/bin/zsh", "-c", command])
        var environment = vector(env.map { $0.key + "=" + $0.value })
        defer {
            for ptr in arguments { free(ptr) }
            for ptr in environment { free(ptr) }
        }
        guard !arguments.dropLast().contains(where: { $0 == nil }),
              !environment.dropLast().contains(where: { $0 == nil }) else { throw POSIXError(.ENOMEM) }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, "/bin/zsh", &actions, &attributes, &arguments, &environment))
        return pid
    }
}
