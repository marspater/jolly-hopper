//
//  YtdlpProcessRunner.swift
//  Siphon
//

import Foundation
import Darwin
import os
import Synchronization
import SiphonCore

public final class DownloadProcessController: @unchecked Sendable {
    private var internalLifecycle: ProcessLifecycleState = .created
    private var activeProcess: Process?
    private var activeProcessStartTime: UInt64?
    private var wasCancelled: Bool = false
    /// Process group of an exited process whose descendants still hold its
    /// output pipes. A group id stays reserved while any member is alive.
    private var drainingProcessGroup: pid_t = 0
    private var drainingGroupStartTime: UInt64?
    private let lock = NSLock()

    private struct WeakController: @unchecked Sendable {
        weak var controller: DownloadProcessController?
    }
    /// Every controller with a live process, including ones no download job owns
    /// (metadata fetches, probes, conversions). Their tools run in their own
    /// process group, so app exit alone would leave them running.
    private static let running = OSAllocatedUnfairLock<[ObjectIdentifier: WeakController]>(initialState: [:])

    public init() {
        // Default initializer for ProcessController
    }

    /// Quit-time stop for every running process. Pair with
    /// `waitForPendingTerminations()` before the app exits.
    public static func cancelAllRunning() {
        let controllers = running.withLock { $0.values.compactMap(\.controller) }
        for controller in controllers {
            controller.cancel()
        }
    }

    private func setRunning(_ isRunning: Bool) {
        let id = ObjectIdentifier(self)
        Self.running.withLock { $0[id] = isRunning ? WeakController(controller: self) : nil }
    }

    public var lifecycleState: ProcessLifecycleState {
        lock.lock()
        defer { lock.unlock() }
        return internalLifecycle
    }

    /// `drainingProcessGroup` is the group whose descendants may still hold the
    /// output pipes; a cancel until `endDrain()` stops it. Recording it in the same
    /// step as the exit leaves no window where a cancel sees neither the process
    /// nor the group, and a cancel that arrived just before the exit stops it now.
    private static func processGroupPIDs(for pgid: pid_t) -> [pid_t] {
        guard pgid > 1 else { return [] }
        let byteCount = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), nil, 0)
        guard byteCount > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(byteCount) / MemoryLayout<pid_t>.size)
        let actualBytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), &pids, byteCount)
        guard actualBytes > 0 else { return [] }
        return pids.prefix(Int(actualBytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }

    /// Signals a draining process group only if it still appears to be our own
    /// group and not a reused PID belonging to an unrelated leader.
    static func signalDrainingGroup(_ group: pid_t, leaderStartTime: UInt64?, _ sig: Int32) {
        guard group > 1, group != getpgrp() else { return }
        let members = processGroupPIDs(for: group)
        guard !members.isEmpty else { return }
        if let leaderStartTime,
           let currentLeaderStart = processStartTime(group),
           currentLeaderStart != leaderStartTime {
            return
        }
        let uid = getuid()
        let hasOwnedMember = members.contains { pid in
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_uid == uid
        }
        guard hasOwnedMember else { return }
        kill(-group, sig)
    }

    var drainingLeaderStartTime: UInt64? {
        lock.withLock { drainingGroupStartTime ?? activeProcessStartTime }
    }

    public func transitionToTerminated(
        exitCode: Int32,
        reason: Process.TerminationReason,
        drainingProcessGroup group: pid_t = 0
    ) {
        let shouldKill: Bool
        let leaderStart: UInt64?
        lock.lock()
        leaderStart = activeProcessStartTime
        activeProcess = nil
        activeProcessStartTime = nil
        internalLifecycle = .terminated(exitCode: exitCode, reason: reason)
        drainingProcessGroup = group
        drainingGroupStartTime = group > 0 ? leaderStart : nil
        // Still running for quit-time cancellation while the group drains.
        setRunning(group > 0)
        shouldKill = wasCancelled && group > 0
        lock.unlock()
        if shouldKill {
            Self.signalDrainingGroup(group, leaderStartTime: leaderStart, SIGKILL)
        }
    }

    private static func getDescendantPIDs(for parentPID: pid_t) -> [pid_t] {
        guard parentPID > 0 else { return [] }
        var descendants: [pid_t] = []
        var seenPIDs: Set<pid_t> = []
        var queue: [pid_t] = [parentPID]

        while !queue.isEmpty {
            for child in childPIDs(of: queue.removeFirst()) where seenPIDs.insert(child).inserted {
                descendants.append(child)
                queue.append(child)
            }
        }
        return descendants
    }

    private static func childPIDs(of parentPID: pid_t) -> [pid_t] {
        let byteCount = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parentPID), nil, 0)
        guard byteCount > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(byteCount) / MemoryLayout<pid_t>.size)
        let actualBytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parentPID), &pids, byteCount)
        guard actualBytes > 0 else { return [] }
        return pids.prefix(Int(actualBytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }

    /// Stops tools left running by a Siphon process that died without teardown
    /// (crash, force quit, SIGKILL). siphon-pgrp puts each tool in its own process
    /// group, so the app's death does not stop it and launchd adopts it. A live
    /// recording would then grow forever, and a recovered job would race it for the
    /// same partial file. Tools of a running Siphon still have that Siphon as their
    /// parent and are never matched.
    @discardableResult
    static func reapOrphanedProcesses(executablePaths: [URL]) -> [pid_t] {
        let targets = Set(executablePaths.map { $0.resolvingSymlinksInPath().path })
        guard !targets.isEmpty else { return [] }
        let uid = getuid()
        var reaped: [pid_t] = []
        for pid in childPIDs(of: 1) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == uid, info.pbi_ppid == 1 else { continue }
            var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0, let rawPath = String(bytes: buffer.prefix(Int(length)), encoding: .utf8) else { continue }
            let path = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
            guard targets.contains(path) else { continue }
            let message = "Stopping orphaned \(URL(fileURLWithPath: path).lastPathComponent) (pid \(pid)) left by an earlier Siphon run"
            Task { @MainActor in LoggerService.shared.log(message, level: .warning) }
            terminateProcessTree(nil, pid: pid)
            reaped.append(pid)
        }
        return reaped
    }

    /// Kernel start time of `pid`, or nil once it has exited. A PID alone is not an
    /// identity: after a process exits the kernel can hand its PID to an unrelated one.
    static func processStartTime(_ pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    /// Signals `pid` only while it is still the process first seen at `startTime`.
    private static func signal(_ pid: pid_t, startedAt startTime: UInt64?, _ sig: Int32) {
        guard let startTime, processStartTime(pid) == startTime else { return }
        kill(pid, sig)
    }

    public static func terminateProcessTree(_ proc: Process?, pid: pid_t? = nil) {
        let resolvedPID: pid_t = if let pid, pid > 0 { pid } else { proc?.processIdentifier ?? 0 }
        // Foundation reaps the process before isRunning turns false; after that its PID
        // may be reused, so a reaped process is never signalled, even by a tree kill
        // queued just before it exited on its own.
        guard proc?.isRunning ?? (resolvedPID > 0) else { return }

        // Identity of every process signalled here, so a later escalation never
        // reaches an unrelated process that inherited a PID after an exit.
        let rootStart = processStartTime(resolvedPID)

        // 1. Gather all descendants BEFORE terminating the parent to prevent reparenting to launchd (PID 1)
        var signaled: [pid_t: UInt64] = [:]
        if resolvedPID > 0 {
            for child in getDescendantPIDs(for: resolvedPID) {
                guard let start = processStartTime(child) else { continue }
                signaled[child] = start
                kill(child, SIGTERM)
            }

            // Also signal process group if distinct from main process group and verified as group leader
            let pgid = getpgid(resolvedPID)
            let appPgrp = getpgrp()
            if let rootStart, processStartTime(resolvedPID) == rootStart,
               pgid > 0 && pgid == resolvedPID && pgid != appPgrp {
                kill(-pgid, SIGTERM)
            }
        }

        // 2. Terminate main parent process
        if let proc, proc.isRunning {
            proc.terminate()
        }
        if resolvedPID > 0 {
            // proc.terminate() already sent SIGTERM; a bare PID is signalled directly.
            if proc == nil {
                signal(resolvedPID, startedAt: rootStart, SIGTERM)
            }

            // 3. Multi-pass sweep to catch any late spawns during shutdown
            for _ in 0..<2 {
                usleep(25_000) // 25ms grace period
                // Once the root is reaped its children belong to launchd and its PID may be reused.
                guard proc?.isRunning != false, processStartTime(resolvedPID) == rootStart else { break }
                for child in getDescendantPIDs(for: resolvedPID) where signaled[child] == nil {
                    guard let start = processStartTime(child) else { continue }
                    signaled[child] = start
                    kill(child, SIGTERM)
                }
            }

            // 4. Forceful SIGKILL escalation if processes refuse SIGTERM
            let isLingering = { (pid: pid_t, start: UInt64) in processStartTime(pid) == start }
            if let rootStart, proc?.isRunning != false, isLingering(resolvedPID, rootStart) {
                signaled[resolvedPID] = rootStart
            }
            if signaled.contains(where: isLingering) {
                usleep(50_000) // 50ms final grace period
                let rootRunning = proc?.isRunning != false && processStartTime(resolvedPID) == rootStart
                if !rootRunning {
                    signaled[resolvedPID] = nil
                }
                for (targetPID, start) in signaled {
                    signal(targetPID, startedAt: start, SIGKILL)
                }
                let pgid = getpgid(resolvedPID)
                let appPgrp = getpgrp()
                if rootRunning && pgid > 0 && pgid == resolvedPID && pgid != appPgrp {
                    kill(-pgid, SIGKILL)
                }
            }
        }
    }

    /// Starts the process atomically under the controller's lock.
    /// If the controller has already been cancelled, throws without starting the process.
    public func start(_ proc: Process) throws {
        lock.lock()
        if wasCancelled {
            lock.unlock()
            throw YtdlpError.downloadFailed("Download was stopped.")
        }
        switch internalLifecycle {
        case .cancelling:
            lock.unlock()
            throw YtdlpError.downloadFailed("Download was stopped.")
        case .running, .starting:
            lock.unlock()
            throw YtdlpError.downloadFailed("Process already running.")
        case .created, .failed, .terminated:
            // A completed process may be followed by a bounded recovery attempt using
            // the same per-download controller. Explicit cancellation is still blocked
            // above by wasCancelled / .cancelling.
            internalLifecycle = .starting
            activeProcess = proc
        }

        // Registered before launch, under the lock: a quit-time cancel finds a
        // live process and waits here for its PID, and the exit handler of a
        // process that exits at once cannot be overtaken by the registration.
        setRunning(true)
        do {
            try proc.run()
            let pid = proc.processIdentifier
            activeProcessStartTime = Self.processStartTime(pid)
            internalLifecycle = .running(pid: pid)
            lock.unlock()
        } catch {
            setRunning(false)
            internalLifecycle = .failed(error.localizedDescription)
            activeProcess = nil
            activeProcessStartTime = nil
            lock.unlock()
            throw error
        }
    }

    /// Detaches the process upon completion or cleanup.
    /// A requested cancellation is sticky: detaching must not let a later
    /// recovery attempt start a new process for a stopped download.
    public func detach() {
        setRunning(false)
        lock.lock()
        defer { lock.unlock() }
        activeProcess = nil
        activeProcessStartTime = nil
        switch internalLifecycle {
        case .running:
            internalLifecycle = .created
        case .created, .cancelling, .terminated, .failed, .starting:
            break
        }
    }

    func endDrain() {
        lock.withLock {
            drainingProcessGroup = 0
            drainingGroupStartTime = nil
        }
        setRunning(false)
    }

    /// Requests cancellation of the process and any active child process.
    public func cancel() {
        lock.lock()
        wasCancelled = true
        let procToKill: Process?
        let pidToKill: pid_t
        switch internalLifecycle {
        case .cancelling:
            lock.unlock()
            return
        case .terminated:
            let group = drainingProcessGroup
            let leaderStart = drainingGroupStartTime
            lock.unlock()
            if group > 0 { Self.signalDrainingGroup(group, leaderStartTime: leaderStart, SIGKILL) }
            return
        case .created, .failed:
            internalLifecycle = .cancelling(pid: 0)
            procToKill = nil
            pidToKill = 0
        case .starting:
            internalLifecycle = .cancelling(pid: 0)
            procToKill = activeProcess
            pidToKill = activeProcess?.processIdentifier ?? 0
        case .running(let pid):
            internalLifecycle = .cancelling(pid: pid)
            procToKill = activeProcess
            pidToKill = pid
        }
        lock.unlock()

        if let proc = procToKill, proc.isRunning || pidToKill > 0 {
            // Tree termination sleeps through up to ~100 ms of grace periods. Callers
            // are often the main actor (Stop, Pause, Stop All), so it runs elsewhere.
            Self.pendingTerminations.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                Self.terminateProcessTree(proc, pid: pidToKill)
                Self.pendingTerminations.leave()
            }
        }
    }

    /// Stops the current process tree (or its draining group) without recording a
    /// cancellation, so a later step of the same job can still run.
    func stopProcessTree() {
        lock.lock()
        let process = activeProcess
        var pid: pid_t = 0
        if case .running(let running) = internalLifecycle { pid = running }
        let group = drainingProcessGroup
        let leaderStart = drainingGroupStartTime
        lock.unlock()

        if group > 0 {
            Self.signalDrainingGroup(group, leaderStartTime: leaderStart, SIGKILL)
        } else if let process, pid > 0 {
            Self.pendingTerminations.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                Self.terminateProcessTree(process, pid: pid)
                Self.pendingTerminations.leave()
            }
        }
    }

    private static let pendingTerminations = DispatchGroup()

    /// Blocks until requested terminations finish. Quit calls this so no
    /// yt-dlp process group outlives the app; the groups run concurrently,
    /// so the wait stays near one grace period regardless of the job count.
    public static func waitForPendingTerminations(timeout: TimeInterval = 2) {
        _ = pendingTerminations.wait(timeout: .now() + timeout)
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wasCancelled || internalLifecycle.isCancelling
    }
}

/// Runs a completion once every output stream of a process has reached EOF,
/// without blocking a thread and without DispatchGroup's crash when a group is
/// released with outstanding entries (a process that never launched).
final class StreamDrainBarrier: Sendable {
    private struct State {
        var pendingStreams: Int
        var onDrained: (@Sendable () -> Void)?
    }

    private let state: Mutex<State>

    init(streams: Int) {
        state = Mutex(State(pendingStreams: streams))
    }

    func streamFinished() {
        let action: (@Sendable () -> Void)? = state.withLock { state in
            state.pendingStreams -= 1
            guard state.pendingStreams == 0 else { return nil }
            return state.onDrained.take()
        }
        action?()
    }

    /// Runs `action` after the last stream finishes, or now if all already have.
    func whenDrained(_ action: @escaping @Sendable () -> Void) {
        let runNow: Bool = state.withLock { state in
            guard state.pendingStreams > 0 else { return true }
            state.onDrained = action
            return false
        }
        if runNow { action() }
    }

    /// Like `whenDrained`, but stops waiting after `timeout`: a descendant that
    /// inherited the pipes can hold them open after the process exits, and the
    /// job must not wait for it forever. `onTimeout` runs before `action`.
    func whenDrained(
        within timeout: TimeInterval,
        onTimeout: @escaping @Sendable () -> Void,
        _ action: @escaping @Sendable () -> Void
    ) {
        whenDrained(action)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [self] in
            let pending: (@Sendable () -> Void)? = state.withLock { state in
                guard state.pendingStreams > 0 else { return nil }
                state.pendingStreams = 0
                return state.onDrained.take()
            }
            guard let pending else { return }
            onTimeout()
            pending()
        }
    }
}

public struct DownloadProcessResult: Sendable {
    public let primaryPath: String
    public let allPaths: [String]
    /// Set when yt-dlp exited with an error after some entries (for example
    /// playlist items) had already finished: the error of the ones that failed.
    public let partialFailure: String?

    public init(primaryPath: String, allPaths: [String] = [], partialFailure: String? = nil) {
        self.partialFailure = partialFailure
        let validPaths = allPaths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let validPrimary = primaryPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : primaryPath
        self.allPaths = validPaths.isEmpty ? (validPrimary.map { [$0] } ?? []) : validPaths
        self.primaryPath = validPrimary ?? self.allPaths.first ?? ""
    }
}

public protocol YtdlpProcessRunning: Sendable {
    func runCommand(_ args: [String]) async throws -> String
    func runCommand(_ args: [String], processController: DownloadProcessController?) async throws -> String
    func runDownloadProcess(
        args: [String],
        saveFolder: URL,
        processController: DownloadProcessController?,
        onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadProcessResult
}

extension YtdlpProcessRunning {
    public func runCommand(_ args: [String], processController: DownloadProcessController?) async throws -> String {
        try Task.checkCancellation()
        guard processController?.isCancelled != true else { throw CancellationError() }
        return try await runCommand(args)
    }
}

public struct DefaultYtdlpProcessRunner: YtdlpProcessRunning {
    // Bolt Performance Optimization: Pre-compile double-quote CharacterSet to eliminate repeated Foundation object allocations during high-frequency stdout line parsing.
    nonisolated private static let doubleQuoteCharacterSet = CharacterSet(charactersIn: "\"")

    /// How long to wait for pipe EOF after the process itself has exited.
    let streamDrainTimeout: TimeInterval

    public init(streamDrainTimeout: TimeInterval = 10) {
        self.streamDrainTimeout = streamDrainTimeout
    }

    /// The process group to stop when descendants outlive `process`. Only the
    /// siphon-pgrp helper makes the process a group leader; without it the id
    /// may already name an unrelated group, so there is none (0).
    static func ownedProcessGroup(of process: Process) -> pid_t {
        process.executableURL?.lastPathComponent == "env" ? 0 : process.processIdentifier
    }

    /// Stops descendants still holding the output pipes after the process exited.
    static func stopOutputHolders(processGroup: pid_t, leaderStartTime: UInt64? = nil) {
        Task { @MainActor in
            LoggerService.shared.log("A background process kept subprocess output open after exit; stopping its process group.", level: .warning)
        }
        if processGroup > 0 {
            DownloadProcessController.signalDrainingGroup(processGroup, leaderStartTime: leaderStartTime, SIGKILL)
        }
    }

    public static func helperExecutableURL() -> URL? {
        // 1. Auxiliary executable in application bundle
        if let url = Bundle.main.url(forAuxiliaryExecutable: "siphon-pgrp"),
           FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        // 2. Contents/Helpers/siphon-pgrp in main bundle
        let helperInBundle = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/siphon-pgrp")
        if FileManager.default.isExecutableFile(atPath: helperInBundle.path) {
            return helperInBundle
        }
        // Tests are hosted in Siphon.app, so the helper never needs to come from
        // outside the app bundle. The bundle's parent (e.g. /Applications) is untrusted.
        return nil
    }

    public static func configureProcessCommand(_ process: Process, args: [String]) {
        if let helperURL = helperExecutableURL() {
            if YtdlpService.isPathContained(targetURL: helperURL, inside: Bundle.main.bundleURL) {
                process.executableURL = helperURL
                process.arguments = args
                return
            } else {
                Task { @MainActor in
                    LoggerService.shared.log("Process group helper at \(helperURL.path) is outside trusted bundle directory; falling back to /usr/bin/env.", level: .warning)
                }
            }
        }
        Task { @MainActor in
            LoggerService.shared.log("Native process group helper unavailable; running directly via /usr/bin/env.", level: .warning)
        }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["--"] + args
    }

    public func runCommand(_ args: [String]) async throws -> String {
        try await runCommand(args, processController: nil)
    }

    public func runCommand(_ args: [String], processController: DownloadProcessController?) async throws -> String {
        try Task.checkCancellation()
        let routed = try EgressBoundary.movingProxyCredentialToConfig(EgressBoundary.applying(to: args))
        defer { routed.configFile.map { try? FileManager.default.removeItem(at: $0) } }
        let prepared = try ChromiumCookieReader.prepare(routed.args)
        defer { prepared.cookieFile?.cleanup() }
        let args = prepared.args
        let process = Process()
        let pipe = Pipe()
        let controller = processController ?? DownloadProcessController()

        Self.configureProcessCommand(process, args: args)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        process.environment = YtdlpService.createSanitizedEnvironment()

        return try await withTaskCancellationHandler {
            try await executeRunCommand(process: process, pipe: pipe, controller: controller)
        } onCancel: {
            controller.cancel()
        }
    }

    private func executeRunCommand(
        process: Process,
        pipe: Pipe,
        controller: DownloadProcessController
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let safeContinuation = SafeContinuation(continuation)

            if Task.isCancelled || controller.isCancelled {
                safeContinuation.resume(throwing: YtdlpError.downloadFailed("Command was cancelled."))
                return
            }

            let outputBuffer = ThreadSafeDataBuffer()
            let overflowTriggered = OSAllocatedUnfairLock<Bool>(initialState: false)
            // Finished once the reader sees EOF. Clearing the handler on exit instead
            // would race an invocation that already took the last chunk.
            let outputDrained = StreamDrainBarrier(streams: 1)
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    // Closed here, after the last read: closing from another thread
                    // while a read is in flight raises an uncatchable ObjC exception.
                    try? handle.close()
                    outputDrained.streamFinished()
                    return
                }
                if !outputBuffer.append(data) {
                    let shouldStop = overflowTriggered.withLock { triggered in
                        if triggered { return false }
                        triggered = true
                        return true
                    }
                    if shouldStop {
                        // Not cancel(): that is sticky and would block the job's later steps.
                        controller.stopProcessTree()
                    }
                }
            }

            let drainTimeout = streamDrainTimeout
            process.terminationHandler = { proc in
                proc.terminationHandler = nil
                let exitCode = proc.terminationStatus
                let reason = proc.terminationReason
                let processGroup = Self.ownedProcessGroup(of: proc)
                let leaderStartTime = controller.drainingLeaderStartTime
                // First: a controller left in .running would signal the stale PID on
                // a later cancel, after the OS may reuse it, and miss the pipe holders.
                controller.transitionToTerminated(exitCode: exitCode, reason: reason, drainingProcessGroup: processGroup)
                // The overflow may have hit after the exit but before the transition above.
                if outputBuffer.isOverflow { controller.stopProcessTree() }
                outputDrained.whenDrained(within: drainTimeout, onTimeout: {
                    Self.stopOutputHolders(processGroup: processGroup, leaderStartTime: leaderStartTime)
                    pipe.fileHandleForReading.readabilityHandler = nil
                }, {
                    controller.endDrain()

                    if outputBuffer.isOverflow {
                        safeContinuation.resume(throwing: YtdlpError.downloadFailed("Subprocess output exceeded the 32 MB safety limit."))
                        return
                    }

                    let output = outputBuffer.getString()

                    if controller.isCancelled {
                        safeContinuation.resume(throwing: YtdlpError.downloadFailed("Command was cancelled."))
                    } else if reason == .uncaughtSignal {
                        safeContinuation.resume(throwing: YtdlpError.commandFailed("Process terminated unexpectedly with signal \(exitCode).\n" + output))
                    } else if exitCode == 0 {
                        safeContinuation.resume(returning: output)
                    } else {
                        safeContinuation.resume(throwing: YtdlpError.commandFailed(output))
                    }
                })
            }

            do {
                if Task.isCancelled {
                    pipe.fileHandleForReading.readabilityHandler = nil
                    try? pipe.fileHandleForReading.close()
                    process.terminationHandler = nil
                    safeContinuation.resume(throwing: YtdlpError.downloadFailed("Command was cancelled."))
                    return
                }
                try controller.start(process)
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForReading.close()
                process.terminationHandler = nil
                safeContinuation.resume(throwing: error)
            }
        }
    }

    public func runDownloadProcess(
        args: [String],
        saveFolder: URL,
        processController: DownloadProcessController?,
        onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadProcessResult {
        try Task.checkCancellation()
        let routed = try EgressBoundary.movingProxyCredentialToConfig(EgressBoundary.applying(to: args))
        defer { routed.configFile.map { try? FileManager.default.removeItem(at: $0) } }
        let prepared = try ChromiumCookieReader.prepare(routed.args)
        defer { prepared.cookieFile?.cleanup() }
        let args = prepared.args
        let controller = processController ?? DownloadProcessController()

        return try await withTaskCancellationHandler(operation: {
            try await executeDownloadProcess(
                args: args,
                saveFolder: saveFolder,
                controller: controller,
                onProgress: onProgress,
                onOutput: onOutput
            )
        }, onCancel: {
            controller.cancel()
        })
    }

    private static func parseAriaToken(from substring: Substring) -> String? {
        if let token = substring.split(whereSeparator: { $0.isWhitespace || $0 == "]" }).first {
            return String(token)
        }
        return nil
    }

    /// yt-dlp prints placeholders for a missing speed or ETA ("NA" from the
    /// progress template, " Unknown B/s", "--:--:--"). The row shows nothing instead.
    static func progressField(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty,
              !["NA", "N/A", "Unknown", "Unknown B/s", "--:--:--"].contains(trimmed) else { return nil }
        return trimmed
    }

    /// yt-dlp's ETA style: "04:51", or "01:02:03" once an hour or more remains.
    static func formatETA(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds < 360_000 else { return nil }
        let total = Int(seconds)
        let (hours, minutes, secs) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%02d:%02d:%02d", hours, minutes, secs) : String(format: "%02d:%02d", minutes, secs)
    }

    /// aria2c's "7s", "4m51s" or "1h2m3s" ETA in seconds.
    static func ariaSeconds(_ token: String) -> Double? {
        let units: [Character: Double] = ["h": 3600, "m": 60, "s": 1]
        var total = 0.0
        var number = ""
        for character in token {
            if character.isASCII && character.isNumber { number.append(character); continue }
            guard let value = Double(number), let unit = units[character] else { return nil }
            total += value * unit
            number = ""
        }
        return number.isEmpty && !token.isEmpty ? total : nil
    }

    private static func extractCleanError(from errorOutput: String) -> String {
        for line in errorOutput.lazy.split(whereSeparator: \.isNewline).reversed() where line.contains("ERROR:") {
            return String(line).replacingOccurrences(of: "ERROR: ", with: "")
        }
        return errorOutput
    }

    /// Maps a failed yt-dlp run to an error. Rate-limit and subtitle
    /// classification looks only at the terminal `ERROR:` line: stderr also
    /// carries warnings (for example "There are no subtitles for the requested
    /// languages"), and matching those would hide the real failure from the
    /// download recovery strategies, which only inspect `.downloadFailed`.
    static func classifyFailure(errorOutput: String, exitCode: Int32) -> YtdlpError {
        let lower = errorOutput.lowercased()
        if errorOutput.contains("Cloudflare") || (errorOutput.contains("403") && (lower.contains("cloudflare") || lower.contains("turnstile") || mentionsBot(errorOutput))) || lower.contains("sign in to confirm you're not a bot") || lower.contains("sign in to confirm you’re not a bot") {
            return .cloudflareBlocked
        }

        let cleanError = extractCleanError(from: errorOutput)
        // Without an ERROR: line (traceback, crash, signal) cleanError is the
        // whole stderr, warnings included, so it must not drive classification.
        if errorOutput.contains("ERROR:") {
            let lowerCleanError = cleanError.lowercased()
            if lowerCleanError.contains("http error 429") || lowerCleanError.contains("too many requests") {
                return .tooManyRequests
            }
            if lowerCleanError.contains("subtitle") || lowerCleanError.contains("caption") {
                return .subtitleError(errorOutput)
            }
        }
        let trimmed = cleanError.trimmingCharacters(in: .whitespacesAndNewlines)
        return .downloadFailed(trimmed.isEmpty ? "Process exited with code \(exitCode)" : cleanError)
    }

    // Bolt Performance Optimization: Pre-compile static bot detection regex to eliminate dynamic regex compilation on every process output check.
    nonisolated private static let botMentionRegex = try? NSRegularExpression(pattern: #"\b(anti-)?bots?\b"#, options: .caseInsensitive)

    /// "bot" or "anti-bot" as a word, not inside "both" or "robot".
    static func mentionsBot(_ text: String) -> Bool {
        guard let regex = botMentionRegex else { return false }
        return regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private func executeDownloadProcess(
        args: [String],
        saveFolder: URL,
        controller: DownloadProcessController,
        onProgress: @escaping @Sendable (Double, String?, String?) -> Void,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            let safeContinuation = SafeContinuation(continuation)

            if Task.isCancelled || controller.isCancelled {
                safeContinuation.resume(throwing: YtdlpError.downloadFailed("Download was stopped."))
                return
            }

            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()

            Self.configureProcessCommand(process, args: args)
            process.currentDirectoryURL = saveFolder
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            process.environment = YtdlpService.createSanitizedEnvironment()

            let outputState = ThreadSafeOutputState()
            let ffmpegProgress = FfmpegDownloadProgress(sectionDuration: FfmpegDownloadProgress.sectionDuration(in: args))
            let mergeSignpost = MergeSignpost()

            // Bolt Performance Optimization: Process output lines using Substring slices and range searches to eliminate intermediate String array allocations during real-time output stream handling
            let processOutputLine: @Sendable (String) -> Void = { line in
                mergeSignpost.observe(line)
                if let range = line.range(of: "SIPHON_FINAL_PATH:") {
                    let extracted = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !extracted.isEmpty {
                        outputState.addFinalPath(extracted)
                    }
                    onOutput(line)
                    return
                }

                if let range = line.range(of: "SIPHON_PROG:") {
                    let fields = line[range.upperBound...].split(separator: "|", omittingEmptySubsequences: false)
                    let percentSub = fields.first?.trimmingCharacters(in: .whitespaces) ?? ""
                    let stripped = percentSub.hasSuffix("%") ? String(percentSub.dropLast()) : percentSub
                    let normalized = stripped.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
                    let speed = fields.count > 1 ? Self.progressField(String(fields[1])) : nil
                    let eta = fields.count > 2 ? Self.progressField(String(fields[2])) : nil
                    if normalized != "NA" && !normalized.isEmpty, let percent = Double(normalized), !percent.isNaN && !percent.isInfinite {
                        let safePercent = max(0.0, min(1.0, percent / 100.0))
                        onProgress(safePercent, speed, eta)
                    }
                    onOutput(line)
                    return
                }

                // Parse aria2c multi-connection progress lines (e.g. "[#50a1f3 18MiB/220MiB(8%) CN:16 DL:27MiB ETA:7s]")
                if (line.hasPrefix("[#") || line.contains("CN:")) && line.contains("DL:"),
                   let openParen = line.range(of: "("),
                   let closeParen = line.range(of: "%)", range: openParen.upperBound..<line.endIndex) {
                    let percentStr = String(line[openParen.upperBound..<closeParen.lowerBound]).trimmingCharacters(in: .whitespaces)
                    if let percentVal = Double(percentStr), !percentVal.isNaN && !percentVal.isInfinite {
                        let safePercent = max(0.0, min(1.0, percentVal / 100.0))

                        var speedStr: String?
                        if let dlRange = line.range(of: "DL:") {
                            let afterDl = line[dlRange.upperBound...]
                            if let token = Self.parseAriaToken(from: afterDl) {
                                speedStr = "\(token)/s"
                            }
                        }

                        var etaStr: String?
                        if let etaRange = line.range(of: "ETA:") {
                            let afterEta = line[etaRange.upperBound...]
                            if let token = Self.parseAriaToken(from: afterEta) {
                                etaStr = Self.ariaSeconds(token).flatMap(Self.formatETA)
                            }
                        }

                        onProgress(safePercent, speedStr, etaStr)
                    }
                }

                // Parse direct download destination file path from standard yt-dlp logs
                if line.contains("[download] Destination:") {
                    let path = line.replacingOccurrences(of: "[download] Destination:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !path.isEmpty {
                        outputState.addCandidatePath(path)
                    }
                } else if line.contains("[Merger] Merging formats into") {
                    let path = line.replacingOccurrences(of: "[Merger] Merging formats into", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: Self.doubleQuoteCharacterSet)
                    if !path.isEmpty {
                        outputState.addCandidatePath(path)
                    }
                } else if line.contains("[VideoConvertor] Converting video to") {
                    let path = line.replacingOccurrences(of: "[VideoConvertor] Converting video to", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: Self.doubleQuoteCharacterSet)
                    if !path.isEmpty {
                        outputState.addCandidatePath(path)
                    }
                } else if line.contains("[Fixup") {
                    if let intoRange = line.range(of: " into \"", options: .backwards) {
                        let path = line[intoRange.upperBound...]
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .trimmingCharacters(in: Self.doubleQuoteCharacterSet)
                        if !path.isEmpty {
                            outputState.addCandidatePath(path)
                        }
                    }
                } else if line.contains("has already been downloaded") {
                    if let prefixRange = line.range(of: "[download] ") {
                        let sub = line[prefixRange.upperBound...]
                        if let endRange = sub.range(of: " has already been downloaded") {
                            let path = sub[..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                            if !path.isEmpty {
                                outputState.addCandidatePath(path)
                            }
                        }
                    }
                } else if line.contains("[ExtractAudio] Destination:") {
                    let path = line.replacingOccurrences(of: "[ExtractAudio] Destination:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !path.isEmpty {
                        outputState.addCandidatePath(path)
                    }
                } else if line.contains("[download]") && line.contains("100%"),
                          let destRange = line.range(of: "Destination: ") {
                    let path = line[destRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !path.isEmpty {
                        outputState.addCandidatePath(path)
                    }
                }

                // If yt-dlp finishes downloading 100% of a file, check if it printed the filename
                if line.hasPrefix("[download] 100% of ") {
                    let sub = line.replacingOccurrences(of: "[download] 100% of ", with: "")
                    if let inRange = sub.range(of: " in ") {
                        let path = sub[..<inRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !path.isEmpty && !path.contains(" ") && !path.contains("MiB") && !path.contains("GiB") {
                            outputState.addCandidatePath(path)
                        }
                    }
                }

                onOutput(line)
            }

            let outputBuffer = StreamBuffer()
            let errorBuffer = StreamBuffer()

            // Delivered synchronously, like stdout: an async hop to main could
            // land after the drain barrier and the caller's final log flush.
            let postErrorLine: @Sendable (String) -> Void = { line in
                if let progress = ffmpegProgress.parse(line) {
                    onProgress(progress.fraction, progress.speed, progress.eta)
                    onOutput(line)
                    return
                }
                outputState.appendError(line + "\n")
                onOutput("[ERROR] \(line)")
            }

            // Finished once each reader sees EOF. Clearing the handlers on exit
            // instead would race an invocation that already took the last bytes
            // (the final path or the real ERROR: line) from the pipe.
            let streamsDrained = StreamDrainBarrier(streams: 2)
            let launchSignpost = OSAllocatedUnfairLock<OSSignpostIntervalState?>(
                initialState: Signposts.begin("Process launch to first output")
            )
            let endLaunchSignpost: @Sendable () -> Void = {
                if let state = launchSignpost.withLock({ current in defer { current = nil }; return current }) {
                    Signposts.end("Process launch to first output", state)
                }
            }

            outputPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    try? handle.close()
                    for line in outputBuffer.flush() {
                        processOutputLine(line)
                    }
                    streamsDrained.streamFinished()
                    return
                }
                let lines = outputBuffer.appendAndExtractLines(data)
                if !lines.isEmpty { endLaunchSignpost() }
                for line in lines {
                    processOutputLine(line)
                }
            }

            errorPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    try? handle.close()
                    for line in errorBuffer.flush() {
                        postErrorLine(line)
                    }
                    streamsDrained.streamFinished()
                    return
                }
                let lines = errorBuffer.appendAndExtractLines(data)
                if !lines.isEmpty { endLaunchSignpost() }
                for line in lines {
                    postErrorLine(line)
                }
            }

            let drainTimeout = streamDrainTimeout
            process.terminationHandler = { proc in
                proc.terminationHandler = nil
                let exitCode = proc.terminationStatus
                let reason = proc.terminationReason
                let processGroup = Self.ownedProcessGroup(of: proc)
                let leaderStartTime = controller.drainingLeaderStartTime
                controller.transitionToTerminated(exitCode: exitCode, reason: reason, drainingProcessGroup: processGroup)
                streamsDrained.whenDrained(within: drainTimeout, onTimeout: {
                    Self.stopOutputHolders(processGroup: processGroup, leaderStartTime: leaderStartTime)
                    outputPipe.fileHandleForReading.readabilityHandler = nil
                    errorPipe.fileHandleForReading.readabilityHandler = nil
                }) {
                    // After the drain, so a fast exit cannot end this before its output is read.
                    endLaunchSignpost()
                    mergeSignpost.finish()
                    controller.endDrain()
                    // Each reader closes its handle at EOF. After a timeout the
                    // handles close on release, never under an in-flight read.

                    // If user requested cancellation or process was terminated via signal, resume with appropriate error
                    if controller.isCancelled {
                        safeContinuation.resume(throwing: YtdlpError.downloadFailed("Download was stopped."))
                        return
                    }
                    if reason == .uncaughtSignal {
                        safeContinuation.resume(throwing: YtdlpError.downloadFailed("Process terminated unexpectedly with signal (exit code \(exitCode))."))
                        return
                    }

                    let fileManager = FileManager.default
                    var verifiedFinalPaths: [String] = []
                    var finishedEntryCount = 0

                    // 1. Check deterministic final path(s) emitted by yt-dlp
                    for directPath in outputState.getFinalPaths() {
                        let rawURL = directPath.hasPrefix("/") ? URL(fileURLWithPath: directPath) : saveFolder.appendingPathComponent(directPath)
                        let resolved = rawURL.standardizedFileURL.resolvingSymlinksInPath()
                        if fileManager.fileExists(atPath: resolved.path),
                           let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]),
                           values.isRegularFile == true,
                           YtdlpService.isMediaFilePath(resolved.path),
                           YtdlpService.isPathContained(targetURL: resolved, inside: saveFolder),
                           !verifiedFinalPaths.contains(resolved.path) {
                            verifiedFinalPaths.append(resolved.path)
                        }
                    }
                    finishedEntryCount = verifiedFinalPaths.count

                    // 2. Fallback to candidate paths parsed from output if no direct final paths verified
                    if verifiedFinalPaths.isEmpty {
                        let candidates = outputState.getCandidatePaths()
                        for candidate in candidates.reversed() {
                            let rawURL = candidate.hasPrefix("/") ? URL(fileURLWithPath: candidate) : saveFolder.appendingPathComponent(candidate)
                            let resolved = rawURL.standardizedFileURL.resolvingSymlinksInPath()

                            if fileManager.fileExists(atPath: resolved.path),
                               let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]),
                               values.isRegularFile == true,
                               YtdlpService.isMediaFilePath(resolved.path),
                               YtdlpService.isPathContained(targetURL: resolved, inside: saveFolder) {
                                verifiedFinalPaths.append(resolved.path)
                                break
                            }
                        }
                    }

                    let errorOutput = outputState.getErrorText()

                    if exitCode == 0 {
                        if let primary = verifiedFinalPaths.first {
                            safeContinuation.resume(returning: DownloadProcessResult(primaryPath: primary, allPaths: verifiedFinalPaths))
                        } else {
                            safeContinuation.resume(throwing: YtdlpError.downloadFailed("Download process completed, but no valid media file was verified in the target destination."))
                        }
                    } else if finishedEntryCount > 0 {
                        // yt-dlp moves past a failed playlist entry but still exits 1.
                        // Entries that printed their after_move path are complete, so
                        // keep them instead of failing (and later re-running) the job.
                        let failure = Self.extractCleanError(from: errorOutput).trimmingCharacters(in: .whitespacesAndNewlines)
                        safeContinuation.resume(returning: DownloadProcessResult(
                            primaryPath: verifiedFinalPaths[0],
                            allPaths: verifiedFinalPaths,
                            partialFailure: failure.isEmpty ? "Process exited with code \(exitCode)" : failure
                        ))
                    } else {
                        safeContinuation.resume(throwing: Self.classifyFailure(
                            errorOutput: errorOutput,
                            exitCode: exitCode
                        ))
                    }
                }
            }

            do {
                try controller.start(process)
            } catch {
                endLaunchSignpost()
                mergeSignpost.finish()
                controller.detach()
                outputPipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil
                try? outputPipe.fileHandleForReading.close()
                try? errorPipe.fileHandleForReading.close()
                process.terminationHandler = nil
                safeContinuation.resume(throwing: error)
            }
        }
    }
}

/// FFmpeg writes elapsed media time to stderr rather than yt-dlp progress hooks.
final class FfmpegDownloadProgress: Sendable {
    private let duration = Mutex<Double?>(nil)
    /// A `--download-sections` range: FFmpeg reports the whole source's
    /// Duration but only writes the section, so that length is the total.
    private let sectionDuration: Double?

    init(sectionDuration: Double? = nil) {
        self.sectionDuration = sectionDuration.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Length of a single `*start-end` section in yt-dlp arguments.
    static func sectionDuration(in args: [String]) -> Double? {
        guard let index = args.firstIndex(of: "--download-sections"), index + 1 < args.count else { return nil }
        let range = args[index + 1].drop { $0 == "*" }.split(separator: "-")
        guard range.count == 2, let start = clockSeconds(range[0]), let end = clockSeconds(range[1]) else { return nil }
        return end - start
    }

    /// `83`, `1:23` or `1:02:03.5` in seconds.
    private static func clockSeconds(_ text: Substring) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
        return parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }

    func parse(_ line: String) -> (fraction: Double, speed: String?, eta: String?)? {
        func token(after marker: String) -> String? {
            guard let range = line.range(of: marker) else { return nil }
            return line[range.upperBound...].split(whereSeparator: { $0.isWhitespace || $0 == "," }).first.map(String.init)
        }
        func seconds(_ text: String?) -> Double? {
            guard let text else { return nil }
            let parts = text.split(separator: ":").compactMap { Double($0) }
            guard parts.count == 3, parts.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        }
        // Each FFmpeg run (one per playlist entry) describes its own input;
        // a longer earlier entry must not shrink this one's progress.
        if line.hasPrefix("Input #0") {
            duration.withLock { $0 = nil }
            return nil
        }
        if line.contains("Duration:") {
            if let parsed = seconds(token(after: "Duration:")) {
                duration.withLock { if parsed > ($0 ?? 0) { $0 = parsed } }
            }
            return nil
        }
        guard line.trimmingCharacters(in: .whitespaces).hasPrefix("frame=") ||
                line.trimmingCharacters(in: .whitespaces).hasPrefix("size=") else { return nil }
        guard let duration = sectionDuration ?? self.duration.withLock({ $0 }), duration > 0,
              let elapsed = seconds(token(after: "time=")) else { return nil }
        // The "2x" realtime factor is not a transfer rate, so no speed is reported.
        let multiplier = token(after: "speed=").flatMap { Double($0.replacingOccurrences(of: "x", with: "")) }
        let eta: String?
        if let multiplier, multiplier.isFinite, multiplier > 0 {
            eta = DefaultYtdlpProcessRunner.formatETA(max(0, duration - elapsed) / multiplier)
        } else {
            eta = nil
        }
        return (min(1, elapsed / duration), nil, eta)
    }
}
