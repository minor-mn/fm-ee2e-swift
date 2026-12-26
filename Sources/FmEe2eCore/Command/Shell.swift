import Darwin
import Foundation

/// シェル（S）。コマンドを1行の入力欄で聞き、開いているフォルダーで組み込み端末で実行する。
final class ShellCommand: Command {
  struct Config {
    var available: (CommandContext) -> Bool = { _ in true }
    let target: (CommandContext) -> PathPane
    let place: (CommandContext) -> String
    let history: (CommandContext) async throws -> [String]
    let remember: (CommandContext, String) async throws -> Void
    let completion: (CommandContext) -> CompletionSource
    let commandLine: (CommandContext, String) throws -> (String, [String], String?)
  }

  init(_ config: Config) { self.config = config }
  private let config: Config
  override var needsReady: Bool { false }

  func available(_ c: CommandContext) -> Bool { config.available(c) }
  override func run(_ c: CommandContext) async { await run(c, initial: "") }

  func run(_ c: CommandContext, initial: String) async {
    guard available(c) else { return }
    await Self.promptAndExecute(
      app: c.app, pane: config.target(c), place: config.place(c), initial: initial,
      history: { try await self.config.history(c) },
      remember: { try await self.config.remember(c, $0) },
      completion: config.completion(c),
      commandLine: { try self.config.commandLine(c, $0) }
    )
  }

  static func promptAndExecute(
    app: App, pane: PathPane, place: String, initial: String,
    history: () async throws -> [String],
    remember: (String) async throws -> Void,
    completion: CompletionSource,
    commandLine: (String) throws -> (String, [String], String?)
  ) async {
    do {
      let entered = await app.inputWithCtrlEnter(
        tr("shell.title"), ctrlEnter: tr("shell.bookmark"), rows: 4, allowNewlines: true, message: place, initial: initial,
        history: try await history(),
        complete: { before in (try await completeShellWord(before, completion)).map { ($0.before, $0.candidates) } }
      )
      guard let (command, bookmark) = entered, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
      if bookmark { try CommandBookmarks.add(command) }
      try await remember(command)
      let (executable, args, workingDirectory) = try commandLine(command)
      let oneLine = command.replacingOccurrences(of: "\n", with: " ")
      _ = await runInTerminal(app, "\(place) $ \(oneLine)", executable, args, workingDirectory: workingDirectory)
      await pane.load(focus: pane.current?.name)
    } catch { await app.showError(error) }
  }
}

func runLocalShell(_ pane: LocalPane, initial: String = "") async {
  let dir = pane.dir
  await ShellCommand.promptAndExecute(
    app: pane.app, pane: pane, place: dir, initial: initial,
    history: { await loadShellHistory() }, remember: { try await appendShellHistory($0) },
    completion: LocalCompletion(dir),
    commandLine: { let args = shellCommand($0); return (args[0], Array(args.dropFirst()), dir) }
  )
}

func LocalShell() -> ShellCommand {
  func local(_ c: CommandContext) -> LocalPane { (c.pane as? LocalPane) ?? c.workspace.local }
  return ShellCommand(.init(
    target: local, place: { local($0).dir },
    history: { _ in await loadShellHistory() }, remember: { try await appendShellHistory($1) },
    completion: { LocalCompletion(local($0).dir) },
    commandLine: { let args = shellCommand($1); return (args[0], Array(args.dropFirst()), local($0).dir) }
  ))
}

private func makeRemoteShell(available: @escaping (CommandContext) -> Bool = { _ in true }, pane: @escaping (CommandContext) -> RemotePane) -> ShellCommand {
  ShellCommand(.init(
    available: available,
    target: { pane($0) },
    place: { let r = pane($0); return "\(r.ssh!.host):\(r.dir)" },
    history: { let r = pane($0); return r.commandHistory[r.ssh!.host] ?? [] },
    remember: { c, cmd in
      let r = pane(c), host = r.ssh!.host
      r.commandHistory[host] = (r.commandHistory[host] ?? []).filter { $0 != cmd } + [cmd]
    },
    completion: { let r = pane($0); return RemoteCompletion(r.ssh!, r.dir) },
    commandLine: { c, cmd in let r = pane(c); return (r.ssh!.executionPath, try r.ssh!.commandArgs(r.dir, cmd), nil) }
  ))
}

func SshShell() -> ShellCommand { makeRemoteShell { $0.pane as! RemotePane } }
func GitSshShell() -> ShellCommand { makeRemoteShell(available: { ($0.workspace.left as? RemotePane)?.ssh != nil }) { $0.workspace.left as! RemotePane } }

// ---- ローカルログインシェルとヒストリー ----

private nonisolated var loginShell: String { ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/bash" }
private nonisolated var isZsh: Bool { p.basename(loginShell) == "zsh" }
private nonisolated var historyFile: String { p.join(homeDir, isZsh ? ".zsh_history" : ".bash_history") }
private nonisolated let zshExtended = try! Regex(#"^: \d+:\d+;(.*)$"#).matchingSemantics(.unicodeScalar)
private nonisolated let bashTimestamp = try! Regex(#"^#\d+$"#).matchingSemantics(.unicodeScalar)

nonisolated func shellCommand(_ command: String) -> [String] {
  isZsh
    ? [loginShell, "-l", "-o", "aliases", "-c", command]
    : [p.basename(loginShell) == "bash" ? loginShell : "/bin/bash", "-l", "-O", "expand_aliases", "-c", command]
}

func loadShellHistory() async -> [String] {
  guard let data = FileManager.default.contents(atPath: historyFile) else { return [] }
  let lines = String(decoding: data, as: UTF8.self).split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
  var commands: [String] = [], pending: String?
  for raw in lines.map(String.init) {
    if !isZsh && pending == nil && raw.firstMatch(of: bashTimestamp) != nil { continue }
    let body = pending != nil ? raw : (isZsh ? (raw.firstMatch(of: zshExtended).flatMap { regexGroup($0, 1) } ?? raw) : raw)
    let merged = pending.map { "\($0)\n\(body)" } ?? body
    if isZsh && merged.hasSuffix("\\") {
      pending = String(merged.dropLast())
    } else {
      pending = nil
      commands.append(merged)
    }
  }
  if let pending { commands.append(pending) }
  var seen = Set<String>()
  return commands.reversed().filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted }.reversed()
}

func appendShellHistory(_ command: String) async throws {
  let saved = isZsh ? command.replacingOccurrences(of: "\n", with: "\\\n") : command.replacingOccurrences(of: "\n", with: "; ")
  let line = isZsh ? ": \(Int(Date().timeIntervalSince1970)):0;\(saved)" : saved
  let fd = open(historyFile, O_WRONLY | O_APPEND | O_CREAT, 0o666)
  guard fd >= 0 else { throw FileSystemException("Cannot open file: \(String(cString: strerror(errno)))", historyFile) }
  defer { close(fd) }
  let bytes = Array("\(line)\n".utf8)
  guard write(fd, bytes, bytes.count) == bytes.count else {
    throw FileSystemException("Cannot write file: \(String(cString: strerror(errno)))", historyFile)
  }
  fsync(fd)
}
