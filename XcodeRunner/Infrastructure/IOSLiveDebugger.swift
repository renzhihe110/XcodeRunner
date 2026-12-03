import Foundation

enum IOSLiveDebuggerError: LocalizedError {
    case attachFailed(String)

    var errorDescription: String? {
        switch self {
        case let .attachFailed(details):
            return "LLDB 附加失败 · \(details)"
        }
    }
}

struct IOSLiveDebugger {
    let directory: URL

    var isAttached: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("LLDB-Attached").path)
    }

    var backtrace: String? {
        try? String(contentsOf: directory.appendingPathComponent("LLDB-Backtrace.txt"), encoding: .utf8)
    }

    func command(destination: RunDestination, processIdentifier: Int32, executionID: ExecutionID, localExecutable: URL? = nil) throws -> CommandSpec {
        guard processIdentifier > 0 else {
            throw IOSLiveDebuggerError.attachFailed("无有效进程 PID。")
        }
        var arguments = ["lldb", "--batch", "--no-lldbinit", "--no-use-colors", "--source-quietly", "-o", "settings set auto-confirm true"]
        switch destination {
        case let .physical(device):
            guard let identifier = UUID(uuidString: device.id) else {
                throw IOSLiveDebuggerError.attachFailed("无法识别真机标识。")
            }
            // 真机启动时只读取堆栈展开所需的模块信息，崩溃后再加载本地符号。
            let waiter = directory.appendingPathComponent("RunnerAttach.py")
            try Self.physicalAttachWaiter.write(to: waiter, atomically: true, encoding: .utf8)
            arguments += [
                "-O", "settings set target.memory-module-load-level partial",
                "-o", "device select \(identifier.uuidString)",
                "-o", "command script import RunnerAttach.py",
                "-o", "device process attach --pid \(processIdentifier)",
                "-o", "runner-wait-for-attach \(processIdentifier)"
            ]
        case .simulator:
            arguments += ["-o", "process attach --pid \(processIdentifier)"]
        case .android:
            throw IOSLiveDebuggerError.attachFailed("仅支持 iOS 运行。")
        }

        let handler = directory.appendingPathComponent("LLDB-HandleCrash.py")
        try Self.crashHandler.write(to: handler, atomically: true, encoding: .utf8)
        arguments += [
            "-o", "process handle -p true -s true SIGABRT SIGBUS SIGFPE SIGILL SIGSEGV SIGTRAP",
            "-o", "script open('LLDB-Attached', 'x').close()",
            "-o", "process continue",
            "-k", "script exec(open('LLDB-HandleCrash.py', encoding='utf-8').read())"
        ]
        let environment = CommandEnvironment.make(extra: localExecutable.map { ["XCODE_RUNNER_LLDB_EXECUTABLE": $0.path] } ?? [:])
        return CommandSpec(id: executionID, label: "iOS LLDB", executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments, environment: environment, currentDirectoryURL: directory)
    }

    // 真机 Attach 命令会提前返回。等 LLDB 收到目标停止事件后才写入附加标记并继续。
    private static let physicalAttachWaiter = #"""
    import lldb
    import time

    def wait_for_attach(debugger, command, result, _):
        pid = int(command)
        process = debugger.GetSelectedTarget().GetProcess()
        if not process.IsValid() or process.GetProcessID() != pid:
            result.SetError(f"LLDB did not select the expected device process (PID {pid}).")
            return

        deadline = time.monotonic() + 25
        while True:
            state = process.GetState()
            if state == lldb.eStateStopped:
                result.SetStatus(lldb.eReturnStatusSuccessFinishNoResult)
                return
            if state in (lldb.eStateInvalid, lldb.eStateDetached, lldb.eStateExited, lldb.eStateUnloaded, lldb.eStateCrashed):
                result.SetError(f"Device process {pid} ended attachment ({lldb.SBDebugger.StateAsCString(state)}).")
                return
            if time.monotonic() >= deadline:
                result.SetError(f"Timed out waiting for device process {pid} to stop ({lldb.SBDebugger.StateAsCString(state)}).")
                return
            time.sleep(0.05)

    def __lldb_init_module(debugger, _):
        debugger.HandleCommand("command script add -f RunnerAttach.wait_for_attach runner-wait-for-attach")
    """#

    // Apple 在 Mach 异常时建议解除调试以完成崩溃。信号停住时继续执行，将原信号交还给进程。
    private static let crashHandler = #"""
    import json
    import lldb
    import os
    from pathlib import Path
    import signal

    def save_backtrace(interpreter):
        result = lldb.SBCommandReturnObject()
        interpreter.HandleCommand("thread backtrace -c 96", result)
        output = result.GetOutput()
        if not result.Succeeded() or not output:
            raise RuntimeError(result.GetError() or "LLDB did not return a backtrace")
        pending = Path("LLDB-Backtrace.tmp")
        pending.write_text(output, encoding="utf-8")
        pending.replace("LLDB-Backtrace.txt")

    process = lldb.debugger.GetSelectedTarget().GetProcess()
    fatal_signals = {signal.SIGABRT, signal.SIGBUS, signal.SIGFPE, signal.SIGILL, signal.SIGSEGV, signal.SIGTRAP}
    crash_thread = None
    for thread in process:
        reason = thread.GetStopReason()
        if reason == lldb.eStopReasonException or (
            reason == lldb.eStopReasonSignal and thread.GetStopReasonDataAtIndex(0) in fatal_signals
        ):
            crash_thread = thread
            break

    try:
        if crash_thread is not None:
            process.SetSelectedThread(crash_thread)
            interpreter = lldb.debugger.GetCommandInterpreter()
            save_backtrace(interpreter)
            local_executable = os.environ.get("XCODE_RUNNER_LLDB_EXECUTABLE")
            if local_executable:
                executable = Path(local_executable)
                dsym = executable.parent.with_suffix(".app.dSYM") / "Contents" / "Resources" / "DWARF" / executable.name
                symbols = dsym if dsym.is_file() else executable
                # LLDB 按镜像 UUID 匹配，无法匹配时保留先前保存的堆栈。
                result = lldb.SBCommandReturnObject()
                interpreter.HandleCommand("target symbols add -- " + json.dumps(str(symbols), ensure_ascii=False), result)
                if result.Succeeded():
                    save_backtrace(interpreter)
    finally:
        if crash_thread is not None and crash_thread.GetStopReason() == lldb.eStopReasonSignal:
            error = process.Continue()
        else:
            error = process.Detach(False)
        if error.Fail():
            raise RuntimeError(error.GetCString())
    """#
}
