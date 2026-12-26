import Foundation

/// ssh・scp コマンド。1つのホストに ControlMaster で1本つなぎ、コマンドと転送はその接続を使い回す。
///
/// 一覧やファイルの操作は、リモートで `sh -c` を実行して行う（ログインシェルが fish などでも同じ書き方で済むように）。
/// 転送は従来の SCP プロトコル（scp -O）で行う。
///
/// [via] があれば、その接続先で ssh を実行してつなぐ（その接続先の ~/.ssh/config と鍵を使う）。
/// そのときの [controlPath] は [via] の接続先のパスで、scp の転送はできない。
final class Ssh: RemoteShell {
  init(_ host: String, _ controlPath: String, via: Ssh? = nil) {
    self.host = host
    self.controlPath = controlPath
    self.via = via
  }

  static let executable = "/usr/bin/ssh"
  static let scpExecutable = "/usr/bin/scp"

  var executionPath: String { Ssh.executable }
  var historyNamespace: String { "ssh" }

  /// ~/.ssh/config の Host 名。
  let host: String

  /// ControlMaster のソケット。
  let controlPath: String

  /// この接続先へは、この接続先で ssh を実行してつなぐ。この Mac から直接つなぐなら nil。
  let via: Ssh?

  /// この接続先への ssh の引数 [args] を、この Mac で実行する ssh（[executable]）の引数にする。
  /// [via] があれば、その接続先のログインシェルに ssh を実行させる。[tty] なら途中の接続にも端末を割り当てる。
  private func wrap(_ args: [String], tty: Bool = false) throws -> [String] {
    guard let via else {
      return args
    }
    return try via.wrap(
      via.options + (tty ? ["-tt"] : []) + ["--", via.host, try (["ssh"] + args).map(shellWord).joined(separator: " ")],
      tty: tty
    )
  }

  /// つないだあとのコマンドは、マスターの接続だけを使う（切れていたら認証を聞かずに失敗する）。
  private var options: [String] {
    [
      "-o", "ControlMaster=no", "-o", "ControlPath=\(controlPath)", "-o", "BatchMode=yes",
      // マスターが失われた場合、別の接続を勝手に作らずに失敗させる。
      "-o", "ProxyCommand=false",
    ]
  }

  /// マスターの接続を作る引数。つながったら裏に回る。[batch] なら何も聞かずに、聞く必要があれば失敗する。
  /// [via] の接続先で作るときは、-f で裏に回ったマスターが出力をつないだままにして途中の接続が終わらないことがあるので、
  /// -f を使わず true を実行させる（ControlPersist で裏に回るマスターは、出力を /dev/null につなぎ直す）。
  /// [inTerminal]（枠の中の端末で聞く）ときも、-f で裏に回ったマスターが端末をつないだままにしないよう、同じく true を実行させる。
  private func masterArgs(batch: Bool = false, inTerminal: Bool = false) throws -> [String] {
    var args = ["-o", "ControlMaster=yes", "-o", "ControlPath=\(controlPath)", "-o", "ControlPersist=1h"]
    if batch {
      args += ["-o", "BatchMode=yes"]
    }
    let runsTrue = via != nil || inTerminal
    if !runsTrue {
      args += ["-f", "-N"]
    }
    args += ["--", host]
    if runsTrue {
      args.append("true")
    }
    return try wrap(args, tty: !batch)
  }

  /// マスターの接続を作る実行ファイルと引数。パスワードやパスフレーズを聞かれるので、枠の中の端末で実行する。
  /// 終了時に [close] で閉じる。閉じ忘れても、1時間使わなければ閉じる。
  func connectCommand() throws -> (String, [String]) { (Ssh.executable, try masterArgs(inTerminal: true)) }

  /// 何も聞かずに（鍵や ssh-agent だけで）マスターの接続を作る。つながったら true。
  /// パスワードや、初めてのホストの鍵の確認が要るときは false（そのときは [connect] で聞く）。
  func connectWithoutPrompt() async throws -> Bool {
    let process = try RunningProcess(Ssh.executable, try masterArgs(batch: true))
    // 裏に回ったマスターが出力をつないだままにしても待たないよう、出力は読み捨てて（onStdout・onStderr なし）終了コードだけを待つ。
    // 呼んだ Task が取り消されたら（Esc）、ssh を止めて [CancellationError] を投げる。
    let pid = process.pid
    let code = await withTaskCancellationHandler {
      await process.exitCode
    } onCancel: {
      Darwin.kill(pid, SIGTERM)
    }
    try Task.checkCancellation()
    return code == 0
  }

  /// マスターの接続が生きているか。
  func alive() async throws -> Bool {
    let result = try await runProcess(Ssh.executable, try wrap(["-o", "ControlPath=\(controlPath)", "-O", "check", "--", host]))
    return result.exitCode == 0
  }

  /// マスターの接続を閉じる。
  func close() async throws {
    try await runProcess(Ssh.executable, try wrap(["-o", "ControlPath=\(controlPath)", "-O", "exit", "--", host]))
  }

  /// リモートのログインシェルで [command] を実行する（テストでは差し替える）。
  func exec(_ command: String) async throws -> ProcResult {
    try await runProcess(Ssh.executable, try wrap(options + ["--", host, command]))
  }

  /// リモートの `sh -c` で [script]（1行）を実行し、標準出力を返す。失敗したら [SshException]。
  @discardableResult
  func run(_ script: String) async throws -> Data {
    let result = try await exec("sh -c \(try shellWord(script))")
    if result.exitCode != 0 {
      let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw SshException(message.isEmpty ? tr("ssh.exit_code", ["code": result.exitCode]) : message)
    }
    return result.stdoutData
  }

  func downloadArgs(_ path: String) throws -> [String] {
    try wrap(options + ["--", host, "sh -c \(try shellWord("cat -- \(shQuote(path))"))"])
  }

  /// 一覧で開いている場所から、[file] をエディタ（接続先の $EDITOR、なければ vim）で開く。認証済みの接続を共有する。
  func interactiveArgs(_ dir: String, file: String) throws -> [String] {
    let editor = "exec sh -c \(shQuote("exec ${EDITOR:-vim} \"$1\"")) sh \(shQuote(file))"
    return try ttyArgs(dir, "exec \"${SHELL:-/bin/sh}\" -l -i -c \(shQuote(editor))")
  }

  /// 一覧で開いている場所で、[command] をログインシェルに実行させる。
  func commandArgs(_ dir: String, _ command: String) throws -> [String] {
    try ttyArgs(dir, "exec \"${SHELL:-/bin/sh}\" -l -i -c \(shQuote(command))")
  }

  /// 接続先の `sh -c` で git を [args] で実行する引数。
  func gitArgs(_ args: [String], dir: String? = nil, tty: Bool = false) throws -> [String] {
    try wrap(
      options + (tty ? ["-tt"] : [])
        + ["--", host, "sh -c \(try shellWord(gitScript(args, dir: dir)))"],
      tty: tty
    )
  }

  /// 端末を割り当てて、[dir] で [script] を `sh -c` に実行させる引数。
  private func ttyArgs(_ dir: String, _ script: String) throws -> [String] {
    try wrap(options + ["-tt", "--", host, "sh -c \(try shellWord("cd -- \(shQuote(dir)) && \(script)"))"], tty: true)
  }

  /// リモートの [path] を scp で指す形（host:path）。scp -O はパスをリモートのシェルに渡す。
  func remote(_ path: String) throws -> String { "\(host):\(try shellWord(path))" }

  /// scp の引数。[from]・[to] のどちらかは [remote] の形にする。
  func scpArgs(_ from: String, _ to: String) -> [String] { ["-O", "-r"] + options + ["--", from, to] }

  /// scp で [from] から [to] へ送るプログラムと引数。[via] があれば、その接続先で scp を実行する
  /// （そこにあるこの接続先のマスターの接続を使い、[via] の接続先と、この接続先の間で送る）。
  func scpCommand(_ from: String, _ to: String) throws -> (String, [String]) {
    guard let via else {
      return (Ssh.scpExecutable, scpArgs(from, to))
    }
    return (
      Ssh.executable,
      try via.wrap(
        via.options + ["--", via.host, try (["scp"] + scpArgs(from, to)).map(shellWord).joined(separator: " ")]
      )
    )
  }
}

nonisolated struct SshException: Error, CustomStringConvertible {
  init(_ message: String) {
    self.message = message
  }

  let message: String

  var description: String { message }
}

/// リモートの一覧の1項目。
nonisolated struct RemoteEntry: Sendable {
  let name: String
  let isDir: Bool
  var isLink = false
  var size: Int?
  var modified: Date?
  var mode: Int?
  var permissions: String?
  var owner: String?
  var group: String?
  var linkTarget: String?
}

/// POSIX sh の1語として、' で囲む。
nonisolated func shQuote(_ s: String) -> String { "'\(s.replacingOccurrences(of: "'", with: #"'\''"#))'" }

/// リモートのログインシェル（sh・bash・zsh・fish）が1語として読む形。特殊な文字の前に \ を付ける。
/// 改行は \ を付けても消えてしまうので扱えない。
nonisolated func shellWord(_ s: String) throws -> String {
  if s.unicodeScalars.contains("\n") { throw SshException(tr("ssh.newline_in_name")) }
  return s.isEmpty ? "''" : escapeShellWord(s, extra: "^%".unicodeScalars)
}

/// LC_ALL=C の ls -l の1行（GNU・BSD・BusyBox）。デバイスファイルはサイズの代わりに「8, 1」が出る。
private nonisolated let lsLine = try! Regex(
  #"^([-bcdlps])([-rwxsStT]{9})\S*\s+\S+\s+(\S+)\s+(\S+)\s+(\d+|\d+,\s*\d+)\s+(\w{3})\s+(\d{1,2})\s+(\d{1,2}:\d{2}|\d{4}) (.*)$"#
).matchingSemantics(.unicodeScalar)

/// [Ssh.list] の出力を読む。ls -la の出力、NUL、「d名前」「f名前」の NUL 区切りの順。
/// 名前と種類は後半を正とし、サイズ・日時などを ls -la の行から足す（シンボリックリンクの行は「名前 -> 先」なので、知っている名前で切る）。
nonisolated func parseRemoteList(_ out: Data, _ now: Date) -> [RemoteEntry] {
  guard let split = out.firstIndex(of: 0) else {
    return []
  }
  func decode(_ bytes: Data) -> String { String(decoding: bytes, as: UTF8.self) }
  // 名前は（正規化で同じとみなさないよう）バイト列で引き、書いた順に並べる。
  var names: [String] = []
  var kinds: [[UInt8]: Bool] = [:]
  for item in decode(out[(split + 1)...]).components(separatedBy: "\0") where item.utf16.count > 1 {
    let name = String(item.unicodeScalars.dropFirst())
    let key = Array(name.utf8)
    if kinds[key] == nil {
      names.append(name)
    }
    kinds[key] = item.unicodeScalars.first == "d"
  }
  var details: [[UInt8]: Regex<AnyRegexOutput>.Match] = [:]
  var targets: [[UInt8]: String] = [:]
  for line in decode(out[..<split]).components(separatedBy: "\n") {
    guard let m = line.firstMatch(of: lsLine) else {
      continue
    }
    var name = regexGroup(m, 9)!
    if regexGroup(m, 1) == "l" {
      // 「名前 -> 先」。名前に「 -> 」が入っていても、知っている名前のうち一番長いもので切る。
      let whole = name
      var known: String?
      for k in names where Array(whole.utf8).starts(with: Array("\(k) -> ".utf8)) {
        if known == nil || k.utf16.count > known!.utf16.count {
          known = k
        }
      }
      name = known ?? whole.components(separatedBy: " -> ")[0]
      let prefix = Array("\(name) -> ".utf8)
      let bytes = Array(whole.utf8)
      if bytes.starts(with: prefix) {
        targets[Array(name.utf8)] = String(decoding: bytes[prefix.count...], as: UTF8.self)
      }
    }
    details[Array(name.utf8)] = m
  }
  return names.map { name in
    let isDir = kinds[Array(name.utf8)]!
    guard let m = details[Array(name.utf8)] else {
      return RemoteEntry(name: name, isDir: isDir)
    }
    return RemoteEntry(
      name: name,
      isDir: isDir,
      isLink: regexGroup(m, 1) == "l",
      size: isDir ? nil : Int(regexGroup(m, 5)!),
      modified: parseLsDate(regexGroup(m, 6)!, regexGroup(m, 7)!, regexGroup(m, 8)!, now),
      mode: parseMode(regexGroup(m, 2)!),
      permissions: "\(regexGroup(m, 1)!)\(regexGroup(m, 2)!)",
      owner: regexGroup(m, 3),
      group: regexGroup(m, 4),
      linkTarget: targets[Array(name.utf8)]
    )
  }
}

/// 「rwxr-sr-t」を下位12ビットにする。
private nonisolated func parseMode(_ text: String) -> Int {
  let s = Array(text.utf8)
  var mode = 0
  for i in 0..<9 {
    let c = s[i]
    if c != UInt8(ascii: "-") && c != UInt8(ascii: "S") && c != UInt8(ascii: "T") {
      mode |= 1 << (8 - i)
    }
  }
  if s[2] == UInt8(ascii: "s") || s[2] == UInt8(ascii: "S") {
    mode |= 0x800
  }
  if s[5] == UInt8(ascii: "s") || s[5] == UInt8(ascii: "S") {
    mode |= 0x400
  }
  if s[8] == UInt8(ascii: "t") || s[8] == UInt8(ascii: "T") {
    mode |= 0x200
  }
  return mode
}

/// ~/.ssh/config（と Include したファイル）の Host 名。* などのパターンは除く。書いてある順。
func readSshHosts(_ configPath: String) async throws -> [String] {
  try await readSshHosts(
    configPath,
    read: { path in
      try? String(contentsOfFile: path, encoding: .utf8)
    },
    expand: { pattern in
      expandInclude(pattern, p.dirname(configPath))
    }
  )
}

/// [via] の接続先の ~/.ssh/config（と Include したファイル）の Host 名。~/.ssh/config がなければ nil。
func readRemoteSshHosts(_ via: Ssh) async throws -> [String]? {
  let home = try await via.home()
  let sshDir = PathContext.posix.join(home, ".ssh")
  let config = PathContext.posix.join(sshDir, "config")
  if !(try await via.exists(config)) {
    return nil
  }
  return try await readSshHosts(
    config,
    read: { path in
      do {
        return String(decoding: try await via.run("cat \(shQuote(path))"), as: UTF8.self)
      } catch is SshException {
        return nil
      }
    },
    expand: { pattern in
      var path = expandHome(pattern, home)
      if !path.hasPrefix("/") {
        path = PathContext.posix.join(sshDir, path)
      }
      let name = PathContext.posix.basename(path)
      if !name.unicodeScalars.contains(where: { $0 == "*" || $0 == "?" }) {
        return [path]
      }
      // * と ? だけを接続先の sh に展開させ、ほかは ' で囲む。
      var glob = ""
      var part = String.UnicodeScalarView()
      for c in name.unicodeScalars {
        if c == "*" || c == "?" {
          if !part.isEmpty {
            glob += shQuote(String(part))
            part = String.UnicodeScalarView()
          }
          glob.unicodeScalars.append(c)
        } else {
          part.append(c)
        }
      }
      if !part.isEmpty {
        glob += shQuote(String(part))
      }
      let out = try await via.run(
        "for f in \(shQuote(PathContext.posix.dirname(path)))/\(glob); do [ -f \"$f\" ] && printf '%s\\0' \"$f\"; done; true"
      )
      return String(decoding: out, as: UTF8.self).components(separatedBy: "\0").filter { !$0.isEmpty }
        .sorted(by: codeUnitsBefore)
    }
  )
}

/// [configPath] から Host 名を集める。ファイルは [read]（読めなければ nil）、Include のパスは [expand] で読む。
private func readSshHosts(
  _ configPath: String,
  read: @escaping (String) async throws -> String?,
  expand: @escaping (String) async throws -> [String]
) async throws -> [String] {
  var hosts: [String] = []
  var seen = Set<String>()
  func readFile(_ path: String, _ depth: Int) async throws {
    guard let text = try await read(path) else {
      return
    }
    for (keyword, values) in parseSshConfigLines(text) {
      if keyword == "host" {
        for v in values where !v.unicodeScalars.contains(where: { "*?!".unicodeScalars.contains($0) }) {
          if seen.insert(v).inserted {
            hosts.append(v)
          }
        }
      } else if keyword == "include" && depth < 8 {
        for pattern in values {
          for file in try await expand(pattern) {
            try await readFile(file, depth + 1)
          }
        }
      }
    }
  }

  try await readFile(configPath, 0)
  return hosts
}

private nonisolated let configLine = try! Regex(#"^\s*([A-Za-z]+)\s*(?:=\s*|\s+)(.*)$"#)
  .matchingSemantics(.unicodeScalar)
private nonisolated let configValue = try! Regex(#""([^"]*)"|([^\s#]+)"#).matchingSemantics(.unicodeScalar)

/// ssh_config の行を（小文字のキーワード, 値）にする。「キー 値」「キー=値」、"" で囲んだ値に対応する。
nonisolated func parseSshConfigLines(_ text: String) -> [(String, [String])] {
  var result: [(String, [String])] = []
  for raw in text.components(separatedBy: "\n") {
    guard let m = raw.firstMatch(of: configLine),
      !raw.drop(while: { $0.unicodeScalars.allSatisfy(isRegExpSpace) }).hasPrefix("#")
    else {
      continue
    }
    var values: [String] = []
    for v in withoutComment(regexGroup(m, 2)!).trimmingCharacters(in: .whitespacesAndNewlines).matches(of: configValue) {
      let value = regexGroup(v, 1) ?? regexGroup(v, 2)!
      if !value.isEmpty {
        values.append(value)
      }
    }
    result.append((regexGroup(m, 1)!.lowercased(), values))
  }
  return result
}

private nonisolated func withoutComment(_ value: String) -> String {
  var quoted = false
  var out = String.UnicodeScalarView()
  for c in value.unicodeScalars {
    if c == "\"" {
      quoted = !quoted
    }
    if !quoted && c == "#" {
      return String(out)
    }
    out.append(c)
  }
  return value
}

/// Include のパス。相対パスは ~/.ssh から。* と ? は最後の部分でだけ展開する。
private nonisolated func expandInclude(_ pattern: String, _ sshDir: String) -> [String] {
  var path = expandHome(pattern, ProcessInfo.processInfo.environment["HOME"] ?? "")
  if !p.isAbsolute(path) {
    path = p.join(sshDir, path)
  }
  let name = p.basename(path)
  if !name.unicodeScalars.contains(where: { $0 == "*" || $0 == "?" }) {
    return [path]
  }
  let escaped = NSRegularExpression.escapedPattern(for: name)
    .replacingOccurrences(of: #"\*"#, with: ".*")
    .replacingOccurrences(of: #"\?"#, with: ".")
  guard let glob = try? Regex("^\(escaped)$").matchingSemantics(.unicodeScalar) else {
    return []
  }
  let dir = p.dirname(path)
  // 開けなければ空。
  guard let entities = try? listDirectory(dir) else {
    return []
  }
  return entities.filter { statPath($0).type == .file && p.basename($0).wholeMatch(of: glob) != nil }
    .sorted(by: codeUnitsBefore)
}
