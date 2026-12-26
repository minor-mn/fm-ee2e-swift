import Foundation

/// POSIX `sh -c` を介してリモート（SSH 接続先または Apple Container）のファイルを操作する共通インターフェース。
/// Ssh と ContainerConnection がそれぞれ独立して準拠し、不要な継承関係を持たない。
protocol RemoteShell: AnyObject {
  /// 接続先の識別名（SSH の Host 名、またはコンテナ名）。
  var host: String { get }

  /// 移動履歴などの名前空間（"ssh" または "container"）。
  var historyNamespace: String { get }

  /// コマンドを起動する実行ファイルのパス（/usr/bin/ssh または container CLI）。
  var executionPath: String { get }

  /// 接続先のシェルで [command] を実行し、終了コードと出力を返す。
  func exec(_ command: String) async throws -> ProcResult

  /// 接続先の `sh -c` で [script] を実行し、標準出力を返す（失敗時は例外）。
  @discardableResult
  func run(_ script: String) async throws -> Data

  /// 接続が生きているか。
  func alive() async throws -> Bool

  /// 接続を閉じる（コンテナ自体は止めない）。
  func close() async throws

  /// リモートの [path] の中身を標準出力へ流す実行引数。
  func downloadArgs(_ path: String) throws -> [String]

  /// [dir] で [file] を対話エディタで開く実行引数。
  func interactiveArgs(_ dir: String, file: String) throws -> [String]

  /// [dir] で [command] を端末付きで実行する引数。
  func commandArgs(_ dir: String, _ command: String) throws -> [String]

  /// 接続先で git を [args] で実行する引数。
  func gitArgs(_ args: [String], dir: String?, tty: Bool) throws -> [String]
}

extension RemoteShell {
  func gitArgs(_ args: [String], tty: Bool = false) throws -> [String] {
    try gitArgs(args, dir: nil, tty: tty)
  }

  /// [dir] があればそこへ移って、git を [args] で実行する sh のスクリプト。
  func gitScript(_ args: [String], dir: String?) -> String {
    (dir.map { "cd -- \(shQuote($0)) && " } ?? "") + "exec git \(args.map(shQuote).joined(separator: " "))"
  }

  /// [run] の出力から、最後の改行を除いた文字列。
  func runLine(_ script: String) async throws -> String {
    var text = String(decoding: try await run(script), as: UTF8.self)
    if text.unicodeScalars.last == "\n" {
      text = String(text.unicodeScalars.dropLast())
    }
    return text
  }

  /// リモートの [path] を、手元の [local] に書き出す（子プロセスの標準出力をファイル記述子へ直結し、メインスレッド I/O を行わない）。
  func download(_ path: String, to local: String, started: (_ stop: @escaping () -> Void) -> Void = { _ in }) async throws {
    guard FileManager.default.createFile(atPath: local, contents: nil) else {
      throw FileSystemException(tr("ssh.cannot_create_file"), local)
    }
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: local))
    defer { try? file.close() }
    let process = try RunningProcess(executionPath, try downloadArgs(path), stdoutFile: file)
    var err = Data()
    process.onStderr = { err.append($0) }
    process.closeStdin()
    var stopped = false
    started { [weak process] in
      stopped = true
      process?.kill()
    }
    let code = await process.exitCode
    await process.waitForOutput()
    if stopped {
      try? FileManager.default.removeItem(atPath: local)
      throw CancellationError()
    }
    if code != 0 {
      try? FileManager.default.removeItem(atPath: local)
      let message = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      throw SshException(message.isEmpty ? tr("ssh.exit_code", ["code": code]) : message)
    }
  }

  /// ログインしたときのフォルダー（ホーム）。
  func home() async throws -> String { try await runLine("pwd") }

  /// 移動先が存在するディレクトリであることを確認し、リモートの絶対パスを返す。
  func directory(_ path: String) async throws -> String { try await runLine("cd -- \(shQuote(path)) && pwd -P") }

  /// [dir] の項目（隠しファイルを含む。. と .. は含めない）。
  func list(_ dir: String) async throws -> [RemoteEntry] {
    let out = try await run(
      "cd -- \(shQuote(dir)) || exit 1; LC_ALL=C ls -la; printf '\\0'; "
        + "for f in .* *; do [ -e \"$f\" ] || [ -L \"$f\" ] || continue; case $f in .|..) continue;; esac; "
        + "if [ -d \"$f\" ]; then printf 'd%s\\0' \"$f\"; else printf 'f%s\\0' \"$f\"; fi; done"
    )
    return parseRemoteList(out, Date())
  }

  /// [dir] のファイルシステムの容量（バイト）と、接続先のメモリ（Linux の /proc/meminfo。なければ読まない）。
  func usage(_ dir: String) async throws -> DiskUsage? {
    let out = String(decoding: try await run("df -kP -- \(shQuote(dir)); s=$?; printf '\\0'; cat /proc/meminfo 2>/dev/null; exit $s"), as: UTF8.self)
    let parts = out.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    let disk = parseDf(parts[0])
    let memory = parts.count > 1 ? parseMeminfo(parts[1]) : nil
    if disk == nil && memory == nil {
      return nil
    }
    return DiskUsage(total: disk?.total, used: disk?.used, free: disk?.free, memory: memory)
  }

  /// 接続先で使える圧縮の形式。
  func archiveFormats() async throws -> [ArchiveFormat] {
    let out = try await runLine(
      "has() { command -v \"$1\" >/dev/null 2>&1; }; "
        + "has zip && echo zip; has tar && has gzip && echo tar.gz; has tar && has xz && echo tar.xz; true"
    )
    let names = Set(out.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
    return ArchiveFormat.allCases.filter { names.contains($0.label) }
  }

  /// 接続先で、[paths] をまとめて [output] に [format] で圧縮する。
  func compress(_ paths: [String], _ output: String, _ format: ArchiveFormat) async throws {
    func name(_ path: String) -> String {
      let base = PathContext.posix.basename(path)
      return shQuote(base.hasPrefix("-") ? "./\(base)" : base)
    }

    let script: String
    switch format {
    case .zip:
      script = paths.map {
        "(cd -- \(shQuote(PathContext.posix.dirname($0))) && zip -q -r -y \(shQuote(output)) \(name($0)))"
      }.joined(separator: " && ")
    default:
      script = (["tar -c \(format.tarOptions.joined(separator: " ")) -f \(shQuote(output))"]
        + paths.map { "-C \(shQuote(PathContext.posix.dirname($0))) \(name($0))" }).joined(separator: " ")
    }
    try await run("{ \(script); } || { rm -f -- \(shQuote(output)); exit 1; }")
  }

  func mkdir(_ path: String) async throws { try await run("mkdir -- \(shQuote(path))") }

  func touch(_ path: String) async throws { try await run("touch -- \(shQuote(path))") }

  func move(_ from: String, _ to: String) async throws { try await run("mv -- \(shQuote(from)) \(shQuote(to))") }

  func copy(_ from: String, _ to: String) async throws { try await run("cp -R -- \(shQuote(from)) \(shQuote(to))") }

  func remove(_ paths: [String]) async throws { try await run("rm -rf -- \(paths.map(shQuote).joined(separator: " "))") }

  func chmod(_ mode: Int, _ path: String) async throws { try await run("chmod \(String(mode, radix: 8)) -- \(shQuote(path))") }

  func exists(_ path: String) async throws -> Bool {
    !(try await run("if [ -e \(shQuote(path)) ] || [ -L \(shQuote(path)) ]; then printf 1; fi")).isEmpty
  }

  func isDirectory(_ path: String) async throws -> Bool {
    !(try await run("if [ -d \(shQuote(path)) ]; then printf 1; fi")).isEmpty
  }

  func transferTemp(_ parent: String) async throws -> String {
    try await runLine("mktemp -d \(shQuote(PathContext.posix.join(parent, ".fm-ee2e-scp.XXXXXX")))")
  }
}
