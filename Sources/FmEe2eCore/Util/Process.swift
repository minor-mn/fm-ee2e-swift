import Darwin
import Foundation

struct AppError: Error, CustomStringConvertible {
  init(_ message: String) { self.message = message }
  let message: String
  var description: String { message }
}

struct CommandFailed: Error, CustomStringConvertible {
  init(_ message: String) { self.message = message }
  let message: String
  var description: String { message }
}

struct ProcessError: Error, CustomStringConvertible {
  init(_ executable: String, _ arguments: [String], _ message: String, _ errorCode: Int = 0) {
    self.executable = executable; self.arguments = arguments; self.message = message; self.errorCode = errorCode
  }
  let executable: String, arguments: [String], message: String, errorCode: Int
  var description: String { message.isEmpty ? tr("process.failed", ["command": "\(executable) \(arguments.joined(separator: " "))"]) : message }
}

func errorMessage(_ error: any Error) -> String {
  let ns = error as NSError
  return [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSURLErrorDomain].contains(ns.domain) ? ns.localizedDescription : String(describing: error)
}

nonisolated func shellStatus(_ exitCode: Int) -> Int { exitCode < 0 ? 128 - exitCode : exitCode }
nonisolated func exitStatusText(_ exitCode: Int) -> String { tr("process.exit_status", ["code": shellStatus(exitCode)]) }

nonisolated struct ProcResult: Sendable {
  let exitCode: Int
  let stdoutData: Data
  let stderrData: Data
  var stdout: String { String(decoding: stdoutData, as: UTF8.self) }
  var stderr: String { String(decoding: stderrData, as: UTF8.self) }
}

nonisolated func resolveExecutable(_ name: String) -> String {
  if name.contains("/") { return name }
  for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":") {
    let candidate = "\(dir)/\(name)"
    if access(candidate, X_OK) == 0 { return candidate }
  }
  return name
}

nonisolated enum ChildProcesses {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var pids = Set<Int32>()

  static func add(_ process: Process) {
    let pid = process.processIdentifier
    lock.withLock { _ = pids.insert(pid) }
    if !process.isRunning { remove(pid) }
  }

  static func remove(_ pid: Int32) { lock.withLock { _ = pids.remove(pid) } }
  static var running: Set<Int32> { lock.withLock { pids } }
  static func terminateAll() { for pid in running { Darwin.kill(pid, SIGTERM) } }
}

final class RunningProcess {
  init(
    _ executable: String, _ arguments: [String],
    workingDirectory: String? = nil, environment: [String: String]? = nil,
    stdoutFile: FileHandle? = nil
  ) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: resolveExecutable(executable))
    process.arguments = arguments
    if let workingDirectory { process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory) }
    if let environment { process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new } }
    self.process = process
    let stdinPipe = Pipe(), stdoutPipe: Pipe? = stdoutFile == nil ? Pipe() : nil, stderrPipe = Pipe()
    process.standardInput = stdinPipe
    _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    process.standardOutput = stdoutFile ?? stdoutPipe
    process.standardError = stderrPipe
    self.stdinPipe = stdinPipe; self.stdoutPipe = stdoutPipe; self.stderrPipe = stderrPipe
    process.terminationHandler = { [weak self] p in
      ChildProcesses.remove(p.processIdentifier)
      let code = p.terminationReason == .uncaughtSignal ? -Int(p.terminationStatus) : Int(p.terminationStatus)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          self.exitCodeValue = code
          for waiter in self.exitWaiters { waiter.resume(returning: code) }
          self.exitWaiters.removeAll()
        }
      }
    }
    do { try process.run() } catch {
      throw ProcessError(executable, arguments, tr("process.cannot_run", ["executable": executable, "error": error.localizedDescription]), -1)
    }
    ChildProcesses.add(process)
    startReading()
  }

  private let process: Process
  fileprivate let stdinPipe: Pipe?
  private let stdoutPipe: Pipe?, stderrPipe: Pipe?
  private var exitCodeValue: Int?
  private var exitWaiters: [CheckedContinuation<Int, Never>] = []
  private var outputDone = 0
  private var outputWaiters: [CheckedContinuation<Void, Never>] = []
  var onStdout: ((Data) -> Void)?
  var onStderr: ((Data) -> Void)?
  var pid: Int32 { process.processIdentifier }
  var isRunning: Bool { process.isRunning }

  private var ioChannels: [DispatchIO] = []

  private func startReading() {
    for (pipe, isStdout) in [(stdoutPipe, true), (stderrPipe, false)] {
      guard let pipe else { outputDone += 1; continue }
      let handle = pipe.fileHandleForReading
      let io = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: .main) { _ in
        try? handle.close()
      }
      io.setLimit(lowWater: 1)
      ioChannels.append(io)
      io.read(offset: 0, length: .max, queue: .main) { [weak self, weak io] done, data, _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if let data, !data.isEmpty {
            let chunk = Data(data)
            if isStdout { self.onStdout?(chunk) } else { self.onStderr?(chunk) }
          }
          if done {
            io?.close()
            self.outputDone += 1
            if self.outputDone >= 2 {
              for waiter in self.outputWaiters { waiter.resume() }
              self.outputWaiters.removeAll()
            }
          }
        }
      }
    }
  }

  func waitForOutput() async {
    if outputDone < 2 { await withCheckedContinuation { outputWaiters.append($0) } }
  }

  var exitCode: Int {
    get async {
      if let exitCodeValue { return exitCodeValue }
      return await withCheckedContinuation { exitWaiters.append($0) }
    }
  }

  func write(_ data: Data) { try? stdinPipe?.fileHandleForWriting.write(contentsOf: data) }
  func write(_ text: String) { write(Data(text.utf8)) }
  func closeStdin() { try? stdinPipe?.fileHandleForWriting.close() }
  func kill(_ signal: Int32 = SIGTERM) { if process.isRunning { Darwin.kill(process.processIdentifier, signal) } }
}

@discardableResult
func runProcess(_ executable: String, _ arguments: [String], environment: [String: String]? = nil, onStderrLine: @escaping (String) -> Void) async throws -> ProcResult {
  let process = try RunningProcess(executable, arguments, environment: environment)
  var out = Data(), err = Data(), pending = Data()
  process.onStdout = { out.append($0) }
  process.onStderr = { chunk in
    err.append(chunk); pending.append(chunk)
    while let newline = pending.firstIndex(of: 0x0a) {
      let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
      pending.removeSubrange(pending.startIndex...newline)
      onStderrLine(line)
    }
  }
  process.closeStdin()
  let pid = process.pid
  let code = await withTaskCancellationHandler { await process.exitCode } onCancel: { Darwin.kill(pid, SIGTERM) }
  await process.waitForOutput()
  return ProcResult(exitCode: code, stdoutData: out, stderrData: err)
}

@discardableResult
func runProcess(_ executable: String, _ arguments: [String], workingDirectory: String? = nil, environment: [String: String]? = nil, input: Data? = nil) async throws -> ProcResult {
  let process = try RunningProcess(executable, arguments, workingDirectory: workingDirectory, environment: environment)
  var out = Data(), err = Data()
  process.onStdout = { out.append($0) }
  process.onStderr = { err.append($0) }
  if let input {
    let handle = process.stdinPipe?.fileHandleForWriting
    DispatchQueue.global(qos: .userInitiated).async {
      try? handle?.write(contentsOf: input)
      try? handle?.close()
    }
  } else {
    process.closeStdin()
  }
  let pid = process.pid
  let code = await withTaskCancellationHandler { await process.exitCode } onCancel: { Darwin.kill(pid, SIGTERM) }
  await process.waitForOutput()
  return ProcResult(exitCode: code, stdoutData: out, stderrData: err)
}

func runOrThrow(_ executable: String, _ arguments: [String]) async throws {
  let result = try await runProcess(executable, arguments)
  if result.exitCode != 0 { throw CommandFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

// ---- 2プロセス直結パイプライン ----

private nonisolated final class RunningProcesses: @unchecked Sendable {
  private let lock = NSLock()
  private var processes: [Process] = []
  private var cancelled = false

  func add(_ process: Process) {
    ChildProcesses.add(process)
    let stop = lock.withLock { processes.append(process); return cancelled }
    if stop { process.terminate() }
  }

  func cancel() {
    let list = lock.withLock { cancelled = true; return processes }
    for process in list where process.isRunning { process.terminate() }
  }
}

nonisolated func runPipeline(
  _ producer: String, _ producerArgs: [String],
  _ consumer: String, _ consumerArgs: [String],
  environment: [String: String] = [:]
) async throws -> ProcResult {
  let running = RunningProcesses()
  return try await withTaskCancellationHandler {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fm-ee2e-pipe-\(UUID().uuidString)")
          try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
          defer { try? FileManager.default.removeItem(at: directory) }
          let log = directory.appendingPathComponent("stderr")
          FileManager.default.createFile(atPath: log.path, contents: nil)
          let errors = try FileHandle(forUpdating: log)
          defer { try? errors.close() }
          let pipe = Pipe(), source = Process(), dest = Process()
          for (proc, exe, args) in [(source, producer, producerArgs), (dest, consumer, consumerArgs)] {
            proc.executableURL = URL(fileURLWithPath: resolveExecutable(exe))
            proc.arguments = args
            proc.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
            proc.standardError = errors
          }
          source.standardInput = FileHandle.nullDevice; source.standardOutput = pipe
          dest.standardInput = pipe; dest.standardOutput = FileHandle.nullDevice
          try dest.run()
          running.add(dest)
          do { try source.run(); running.add(source) } catch {
            try? pipe.fileHandleForWriting.close()
            dest.terminate(); dest.waitUntilExit(); ChildProcesses.remove(dest.processIdentifier)
            throw error
          }
          try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close()
          source.waitUntilExit(); dest.waitUntilExit()
          ChildProcesses.remove(source.processIdentifier); ChildProcesses.remove(dest.processIdentifier)
          try errors.seek(toOffset: 0)
          let failed = source.terminationStatus != 0 ? source : dest
          let code = failed.terminationReason == .uncaughtSignal ? -Int(failed.terminationStatus) : Int(failed.terminationStatus)
          continuation.resume(returning: ProcResult(exitCode: code, stdoutData: Data(), stderrData: try errors.readToEnd() ?? Data()))
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  } onCancel: { running.cancel() }
}
