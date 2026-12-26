import Darwin
import Foundation

/// git コマンド。この Mac の git（[locate]）か、接続先の git（[overSsh]）を実行する。
/// git 2.31 より古い git では [LegacyGit] を使う。
class Git {
  init(_ executable: String, ssh: (any RemoteShell)? = nil) {
    self.executable = executable
    self.ssh = ssh
  }

  let executable: String
  let ssh: (any RemoteShell)?

  static func locate() async throws -> Git? {
    for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":") where !dir.isEmpty {
      let path = p.join(dir, "git"), s = statPath(path)
      guard s.type == .file, s.mode & 0x49 != 0 else { continue }
      if path == "/usr/bin/git", (try await runProcess("/usr/bin/xcode-select", ["-p"])).exitCode != 0 { continue }
      let version = try await runProcess(path, ["--version"])
      if let git = make(Self.decode(version.stdoutData), path) { return git }
    }
    return nil
  }

  static func overSsh(_ ssh: any RemoteShell) async throws -> Git? {
    let version = String(decoding: try await ssh.run("git --version 2>/dev/null || true"), as: UTF8.self)
    return trim(version).isEmpty ? nil : make(version, "git", ssh: ssh)
  }

  private static func make(_ version: String, _ executable: String, ssh: (any RemoteShell)? = nil) -> Git? {
    isUnsupportedVersion(version) ? nil : (isLegacyVersion(version) ? LegacyGit(executable, ssh: ssh) : Git(executable, ssh: ssh))
  }

  func commandLine(in dir: String, _ args: [String], tty: Bool = false) throws -> (program: String, args: [String], workingDirectory: String?) {
    if let remote = ssh {
      return (remote.executionPath, try remote.gitArgs(args, dir: dir, tty: tty), nil)
    }
    return (executable, args, dir)
  }

  var literalPathspecs: [String] { ["--literal-pathspecs"] }
  var rawPathNames: [String] { ["-c", "core.quotepath=false"] }
  var dateOption: String { "--date=format:%Y-%m-%d %H:%M" }
  var recordEnd: String { "" }
  var noHeader: String { "--format=" }
  var firstParentDiff: [String] { ["--diff-merges=first-parent"] }
  var followFirstParent: [String] { ["--diff-merges=first-parent"] }
  var unstageArgs: [String] { ["restore", "--staged"] }

  func placeOf(_ root: String) -> String { ssh.map { "\($0.host):\(root)" } ?? root }

  func run(_ dir: String, _ args: [String]) async throws -> ProcResult {
    let cmd = try commandLine(in: dir, args)
    return try await runProcess(cmd.program, cmd.args, workingDirectory: cmd.workingDirectory)
  }

  private func runInput(_ dir: String, _ args: [String], _ input: Data) async throws -> ProcResult {
    let cmd = try commandLine(in: dir, args)
    return try await runProcess(cmd.program, cmd.args, workingDirectory: cmd.workingDirectory, input: input)
  }

  func failure(_ args: [String], _ result: ProcResult) -> ProcessError {
    ProcessError(executable, args, trim(result.stderr), result.exitCode)
  }

  @discardableResult
  func runChecked(_ dir: String, _ args: [String], label: [String]? = nil) async throws -> Data {
    let result = try await run(dir, args)
    if result.exitCode != 0 { throw failure(label ?? Array(args.prefix(1)), result) }
    return result.stdoutData
  }

  func output(_ dir: String, _ args: [String], label: [String]? = nil) async throws -> String {
    Self.decode(try await runChecked(dir, args, label: label ?? Array(args.prefix(2))))
  }

  func statusAt(_ dir: String) async throws -> (String, GitStatus)? {
    async let topRun = run(dir, ["rev-parse", "--show-toplevel"])
    async let statusRun = status(dir)
    async let configRun = run(dir, ["config", "-l", "-z"])
    let (top, status, config) = try await (topRun, statusRun, configRun)
    guard top.exitCode == 0 else { return nil }
    if status.exitCode != 0 { throw failure(["status"], status) }
    let root = trim(Self.decode(top.stdoutData))
    let parsed = parseGitStatus(Self.decode(status.stdoutData))
    let info = repositoryInfo(parseGitConfig(Self.decode(config.stdoutData)), parsed.branch)
    return (root, GitStatus(parsed.branch, parsed.entries, pushRemote: info.pushRemote, remote: info.remote, repository: info.repository ?? p.basename(root), user: info.user))
  }

  func status(_ dir: String) async throws -> ProcResult { try await run(dir, ["status", "--porcelain", "-z", "--branch"]) }

  func remotes(_ root: String) async throws -> [String] {
    splitOn(try await output(root, ["remote"], label: ["remote"]), "\n").map(trim).filter { !$0.isEmpty }
  }

  func setBranchRemote(_ root: String, _ branch: String, _ remote: String) async throws {
    try await config(root, ["branch.\(branch).remote", remote])
    if (try await run(root, ["config", "--get", "branch.\(branch).merge"])).exitCode != 0 {
      try await config(root, ["branch.\(branch).merge", "refs/heads/\(branch)"])
    }
  }

  func setBranchPushRemote(_ root: String, _ branch: String, _ remote: String?) async throws {
    if let remote { try await config(root, ["branch.\(branch).pushRemote", remote]) }
    else { try await unsetConfig(root, "branch.\(branch).pushRemote") }
  }

  func unsetBranchRemote(_ root: String, _ branch: String) async throws {
    try await unsetConfig(root, "branch.\(branch).remote")
    try await unsetConfig(root, "branch.\(branch).merge")
  }

  func unsetConfig(_ root: String, _ key: String) async throws {
    let result = try await run(root, ["config", "--unset", key])
    if result.exitCode != 0 && result.exitCode != 5 { throw failure(["config"], result) }
  }

  func config(_ root: String, _ args: [String]) async throws { try await runChecked(root, ["config"] + args, label: ["config"]) }
  func add(_ root: String, _ paths: [String]) async throws { try await change(root, ["add", "--"] + paths) }
  func restore(_ root: String, _ paths: [String]) async throws { try await change(root, ["restore", "--"] + paths) }

  func remove(_ dir: String, _ paths: [String], cached: Bool) async throws {
    try await change(dir, ["rm", "-r", "--quiet"] + (cached ? ["--cached"] : []) + ["--"] + paths)
  }

  func pathStates(_ dir: String, _ paths: [String]) async throws -> [String: GitPathState] {
    func literalOut(_ args: [String]) async throws -> String {
      try await output(dir, literalPathspecs + args, label: Array(args.prefix(1)))
    }
    let prefix = trim(try await literalOut(["rev-parse", "--show-prefix"]))
    let status = parsePathStatus(try await literalOut(["status", "--porcelain", "-z", "--"] + paths))
    let tracked = splitOn(try await literalOut(["ls-files", "--full-name", "-z", "--"] + paths), "\0").filter { !$0.isEmpty }
    return Dictionary(uniqueKeysWithValues: paths.map { ($0, GitPathState.of(PathContext.posix.normalize("\(prefix)\($0)"), status, tracked)) })
  }

  func restoreStaged(_ root: String, _ paths: [String]) async throws {
    let hasHead = (try await run(root, ["rev-parse", "--verify", "--quiet", "HEAD"])).exitCode == 0
    try await change(root, hasHead ? unstageArgs + ["--"] + paths : ["rm", "--cached", "-r", "--quiet", "--"] + paths)
  }

  func diff(_ root: String, _ paths: [String], staged: Bool) async throws -> [DiffFile] {
    parseGitDiff(try await output(root, literalPathspecs + rawPathNames + ["diff", "--no-color", "--no-ext-diff"] + (staged ? ["--cached"] : []) + ["--"] + paths, label: ["diff"]))
  }

  func diffUntracked(_ root: String, _ paths: [String]) async throws -> [DiffFile] {
    let listed = try await output(root, literalPathspecs + ["ls-files", "--others", "--exclude-standard", "-z", "--"] + paths, label: ["ls-files"])
    var result: [DiffFile] = []
    for file in splitOn(listed, "\0").filter({ !$0.isEmpty }) {
      let diff = try await run(root, rawPathNames + ["diff", "--no-index", "--no-color", "--no-ext-diff", "--", "/dev/null", file])
      if diff.exitCode > 1 { throw failure(["diff"], diff) }
      result += diff.exitCode == 0 ? [DiffFile(file)] : parseGitDiff(Self.decode(diff.stdoutData))
    }
    return result
  }

  func commit(_ root: String, _ message: String) async throws {
    let result = try await runInput(root, ["commit", "--file=-"], Data(message.utf8))
    if result.exitCode != 0 {
      throw ProcessError(executable, ["commit"], trim([result.stderr, result.stdout].joined(separator: "\n")), result.exitCode)
    }
  }

  func isValidBranchName(_ root: String, _ name: String) async throws -> Bool { try await run(root, ["check-ref-format", "--branch", name]).exitCode == 0 }
  func merging(_ root: String) async throws -> Bool { try await run(root, ["rev-parse", "-q", "--verify", "MERGE_HEAD"]).exitCode == 0 }
  func mergeAbort(_ root: String) async throws { try await change(root, ["merge", "--abort"]) }

  func rebasing(_ root: String) async throws -> Bool {
    if let remote = ssh {
      let script = "cd -- \(shQuote(root)) && d=$(git rev-parse --git-dir 2>/dev/null) && { [ -d \"$d/rebase-merge\" ] || [ -d \"$d/rebase-apply\" ]; }"
      return try await remote.exec(script).exitCode == 0
    }
    let result = try await run(root, ["rev-parse", "--git-dir"])
    guard result.exitCode == 0 else { return false }
    let raw = trim(Self.decode(result.stdoutData))
    let dir = p.isAbsolute(raw) ? raw : p.join(root, raw)
    return statPath(p.join(dir, "rebase-merge")).type == .directory || statPath(p.join(dir, "rebase-apply")).type == .directory
  }

  func rebaseAbort(_ root: String) async throws { try await change(root, ["rebase", "--abort"]) }
  func renameBranch(_ root: String, _ from: String, _ to: String) async throws { try await runChecked(root, ["branch", "-m", "--", from, to], label: ["branch"]) }
  func isValidTagName(_ root: String, _ name: String) async throws -> Bool { try await run(root, ["check-ref-format", "refs/tags/\(name)"]).exitCode == 0 }
  func createTag(_ root: String, _ name: String, at target: String? = nil) async throws {
    try await runChecked(root, ["tag", "-a", "-m", name, "--", name] + (target.map { [$0] } ?? []), label: ["tag"])
  }
  func deleteTags(_ root: String, _ names: [String]) async throws { try await runChecked(root, ["tag", "-d", "--"] + names, label: ["tag"]) }
  func localBranches(_ root: String) async throws -> [String] { try await refs(root, "refs/heads/") }

  func branches(_ root: String) async throws -> [GitBranch] {
    let fields = [
      "refname:short", "HEAD", "upstream:short", "upstream:track", "objectname", "objectname:short",
      "committerdate:format:%Y-%m-%d %H:%M", "authorname", "subject",
    ]
    async let listOut = output(root, ["for-each-ref", "--sort=-committerdate", "--format=" + fields.map { "%(\($0))" }.joined(separator: "%1f") + "%00", "refs/heads/"], label: ["for-each-ref"])
    async let mergedRun = run(root, ["for-each-ref", "--merged=HEAD", "--format=%(refname:short)", "refs/heads/"])
    let (list, merged) = try await (listOut, mergedRun)
    let mergedNames = merged.exitCode == 0 ? Set(splitOn(Self.decode(merged.stdoutData), "\n").map(trim)) : []
    return parseGitBranches(list, mergedNames)
  }

  func deleteBranches(_ root: String, _ names: [String], force: Bool) async throws {
    try await runChecked(root, ["branch", force ? "-D" : "-d", "--"] + names, label: ["branch"])
  }

  func remoteBranches(_ root: String, _ remote: String) async throws -> [String] {
    try await refs(root, "refs/remotes/\(remote)/").filter { $0 != "\(remote)/HEAD" && $0 != remote }
  }

  private func refs(_ root: String, _ prefix: String) async throws -> [String] {
    splitOn(try await output(root, ["for-each-ref", "--format=%(refname:short)", prefix], label: ["for-each-ref"]), "\n").map(trim).filter { !$0.isEmpty }
  }

  func switchBranch(_ root: String, _ name: String, track: String? = nil, create: Bool = false) async throws {
    let target = track.map { ["--create", name, "--track", $0] } ?? (create ? ["--create", name] : [name])
    try await runChecked(root, ["switch"] + target, label: ["switch"])
  }

  func log(_ root: String, limit: Int = 1000) async throws -> [GitCommit] {
    let result = try await run(root, ["log", "-z", "-n", "\(limit)", dateOption, "--format=%H%x1f%h%x1f%ad%x1f%an%x1f%s\(recordEnd)"])
    return result.exitCode == 0 ? parseGitLog(Self.decode(result.stdoutData)) : []
  }

  func rangeLog(_ root: String, _ oldest: String, _ newest: String) async throws -> [GitCommit] {
    parseGitLog(try await output(root, ["log", "-z", dateOption, "--format=%H%x1f%h%x1f%ad%x1f%an%x1f%s\(recordEnd)", "\(oldest)..\(newest)"], label: ["log"]))
  }

  func tags(_ root: String) async throws -> [GitTag] {
    let fields = ["objectname", "authordate:iso", "authorname", "subject"]
    let format = "%(refname:short)%1f" + fields.flatMap { ["%(\($0))", "%(*\($0))"] }.joined(separator: "%1f") + "%00"
    let out = try await output(root, ["for-each-ref", "--sort=-creatordate", "--format=\(format)", "refs/tags/"], label: ["for-each-ref"])
    return splitOn(out, "\0").compactMap { record in
      let f = splitOn(trim(record), "\u{1f}")
      guard f.count == 9 else { return nil }
      let annotated = !f[2].isEmpty
      func pick(_ i: Int) -> String { annotated ? f[i + 1] : f[i] }
      let hash = pick(1)
      return GitTag(name: f[0], commit: GitCommit(hash, String(hash.prefix(7)), String(pick(3).prefix(16)), pick(5), pick(7)))
    }
  }

  func fileLog(_ dir: String, _ path: String, limit: Int = 1000) async throws -> [FileCommit] {
    let result = try await run(
      dir,
      literalPathspecs + ["log", "--follow", "-z", "--name-status"] + followFirstParent
        + ["-n", "\(limit)", dateOption, "--format=%x1e%H%x1f%h%x1f%ad%x1f%an%x1f%s\(recordEnd)", "--", path]
    )
    return result.exitCode == 0 ? parseFileLog(Self.decode(result.stdoutData)) : []
  }

  func fileDiff(_ root: String, _ hash: String, _ file: CommitFile) async throws -> [DiffFile] {
    let args = literalPathspecs + rawPathNames + ["show", "--no-color", "--no-ext-diff", noHeader] + firstParentDiff + ["-M", hash, "--"] + (file.from.map { [$0] } ?? []) + [file.path]
    return parseGitDiff(try await output(root, args, label: ["show"]))
  }

  private func rangeBase(_ root: String, _ oldest: String) async throws -> String {
    let parent = try await run(root, ["rev-parse", "--verify", "-q", "\(oldest)^"])
    if parent.exitCode == 0 { return trim(Self.decode(parent.stdoutData)) }
    return trim(Self.decode(try await runInput(root, ["hash-object", "-t", "tree", "--stdin"], Data()).stdoutData))
  }

  func rangeFiles(_ root: String, _ oldest: String, _ newest: String) async throws -> [CommitFile] {
    let base = try await rangeBase(root, oldest)
    return parseNameStatus(try await output(root, ["diff", "-z", "--name-status", "-M", base, newest]))
  }

  func rangeDiff(_ root: String, _ oldest: String, _ newest: String, paths: [String] = []) async throws -> [DiffFile] {
    let base = try await rangeBase(root, oldest)
    let args = literalPathspecs + rawPathNames + ["diff", "--no-color", "--no-ext-diff", "-M", base, newest] + (paths.isEmpty ? [] : ["--"] + paths)
    return parseGitDiff(try await output(root, args, label: ["diff"]))
  }

  func prepareAuthorRewrite(_ root: String, _ hash: String) async throws -> AuthorRewrite {
    async let headRun = output(root, ["rev-parse", "--verify", "HEAD"])
    async let refRun = run(root, ["symbolic-ref", "-q", "HEAD"])
    async let afterRun = descendants(root, hash)
    let (head, ref, after) = try await (headRun, refRun, afterRun)
    guard try await isAncestor(root, hash) else { throw GitException(tr("git.rewrite.not_in_history")) }
    let hashes = [hash] + after
    let read = try await runInput(root, ["cat-file", "--batch"], Data((hashes.joined(separator: "\n") + "\n").utf8))
    if read.exitCode != 0 { throw failure(["cat-file"], read) }
    let commits = parseCatFileBatch([UInt8](read.stdoutData))
    guard commits.count == hashes.count else { throw GitException(tr("git.rewrite.unreadable")) }
    return AuthorRewrite(head: trim(head), ref: ref.exitCode == 0 ? trim(Self.decode(ref.stdoutData)) : nil, target: commits[0], after: Array(commits[1...]))
  }

  func descendants(_ root: String, _ hash: String) async throws -> [String] {
    splitOn(try await output(root, ["rev-list", "--ancestry-path", "--topo-order", "--reverse", "\(hash)..HEAD"]), "\n").map(trim).filter { !$0.isEmpty }
  }

  func isAncestor(_ root: String, _ hash: String) async throws -> Bool {
    try await run(root, ["merge-base", "--is-ancestor", hash, "HEAD"]).exitCode == 0
  }

  func rewriteAuthor(_ root: String, _ rewrite: AuthorRewrite, name: String, email: String, message: String? = nil) async throws {
    var renamed: [String: String] = [:]
    func write(_ commit: RawCommit, _ text: [UInt8]) async throws {
      let result = try await runInput(root, ["hash-object", "-t", "commit", "-w", "--stdin"], Data(text))
      if result.exitCode != 0 { throw failure(["hash-object"], result) }
      renamed[commit.hash] = trim(Self.decode(result.stdoutData))
    }
    try await write(rewrite.target, rewrite.target.withAuthor(name, email, message: message))
    for commit in rewrite.after { try await write(commit, commit.withParents(renamed)) }
    guard let newHead = renamed[rewrite.head] else { throw GitException(tr("git.rewrite.unreadable")) }
    let target = rewrite.ref.map { [$0] } ?? ["--no-deref", "HEAD"]
    try await change(root, ["update-ref", "-m", "fm-ee2e: コミットの作者を書き換え"] + target + [newHead, rewrite.head])
  }

  func isPushed(_ root: String, _ hash: String) async throws -> Bool {
    !trim(try await output(root, ["branch", "-r", "--contains", hash])).isEmpty
  }

  func commitFiles(_ root: String, _ hash: String) async throws -> [CommitFile] {
    parseNameStatus(try await output(root, ["show", "-z", "--name-status", noHeader] + firstParentDiff + [hash], label: ["show"]))
  }

  func commitDiff(_ root: String, _ hash: String) async throws -> [DiffFile] {
    parseGitDiff(try await output(root, rawPathNames + ["show", "--no-color", "--no-ext-diff", noHeader] + firstParentDiff + [hash], label: ["show"]))
  }

  func change(_ root: String, _ args: [String]) async throws {
    try await runChecked(root, literalPathspecs + args, label: Array(args.prefix(2)))
  }

  static func decode(_ bytes: Data) -> String { String(decoding: bytes, as: UTF8.self) }
}

// ---- git 2.31 より古い git（git 1.7.1 まで） ----

final class LegacyGit: Git {
  override var literalPathspecs: [String] { [] }
  override var rawPathNames: [String] { [] }
  override var dateOption: String { "--date=iso" }
  override var noHeader: String { "--pretty=format:" }
  override var recordEnd: String { "%x00" }
  override var firstParentDiff: [String] { ["-m", "--first-parent"] }
  override var followFirstParent: [String] { [] }
  override var unstageArgs: [String] { ["reset", "-q"] }

  override func status(_ dir: String) async throws -> ProcResult {
    async let statusRun = run(dir, ["status", "--porcelain", "-z"])
    async let refRun = run(dir, ["symbolic-ref", "-q", "HEAD"])
    let (status, ref) = try await (statusRun, refRun)
    guard status.exitCode == 0 else { return status }
    let name = trim(Git.decode(ref.stdoutData))
    let branch = ref.exitCode == 0 && name.hasPrefix("refs/heads/") ? String(name.dropFirst("refs/heads/".count)) : "HEAD (no branch)"
    return ProcResult(exitCode: 0, stdoutData: Data("## \(branch)\0".utf8) + status.stdoutData, stderrData: status.stderrData)
  }

  override func restore(_ root: String, _ paths: [String]) async throws { try await change(root, ["checkout", "--"] + paths) }

  override func switchBranch(_ root: String, _ name: String, track: String? = nil, create: Bool = false) async throws {
    let target = track.map { ["-b", name, "--track", $0] } ?? (create ? ["-b", name] : [name])
    try await runChecked(root, ["checkout"] + target + ["--"], label: ["checkout"])
  }

  override func descendants(_ root: String, _ hash: String) async throws -> [String] {
    let listed = try await output(root, ["rev-list", "--topo-order", "--reverse", "--parents", "\(hash)..HEAD"])
    var reached: Set<String> = [hash], result: [String] = []
    for line in listed.components(separatedBy: "\n") {
      let ids = line.split(separator: " ").map(String.init)
      if let id = ids.first, ids.dropFirst().contains(where: reached.contains) {
        reached.insert(id)
        result.append(id)
      }
    }
    return result
  }

  override func isAncestor(_ root: String, _ hash: String) async throws -> Bool {
    let full = try await run(root, ["rev-parse", "--verify", "--quiet", hash])
    let base = try await run(root, ["merge-base", hash, "HEAD"])
    return full.exitCode == 0 && base.exitCode == 0 && trim(Git.decode(full.stdoutData)) == trim(Git.decode(base.stdoutData))
  }
}

func isLegacyVersion(_ output: String) -> Bool { gitVersion(output).map { $0 < (2, 31) } ?? false }
func isUnsupportedVersion(_ output: String) -> Bool { gitVersion(output).map { $0 < (1, 7) } ?? false }

private func gitVersion(_ output: String) -> (Int, Int)? {
  guard let range = output.range(of: "git version ") else { return nil }
  let numbers = output[range.upperBound...].prefix { $0.isNumber || $0 == "." }.split(separator: ".").compactMap { Int($0) }
  return numbers.count >= 2 ? (numbers[0], numbers[1]) : nil
}

// ---- Git モデル・パーサー ----

struct GitStatus {
  init(_ branch: String?, _ entries: [GitStatusEntry], pushRemote: String? = nil, remote: String? = nil, repository: String? = nil, user: String? = nil) {
    self.branch = branch; self.entries = entries; self.pushRemote = pushRemote; self.remote = remote; self.repository = repository; self.user = user
  }

  let branch: String?
  let entries: [GitStatusEntry]
  let pushRemote: String?
  let remote: String?
  let repository: String?
  let user: String?
}

func parseGitConfig(_ output: String) -> [String: String] {
  var config: [String: String] = [:]
  for item in splitOn(output, "\0") where !item.isEmpty {
    if let at = indexOf(item, "\n") { config[slice(item, 0, at)] = slice(item, at + 1) } else { config[item] = "" }
  }
  return config
}

typealias RepositoryInfo = (remote: String?, pushRemote: String?, repository: String?, user: String?)

func repositoryInfo(_ config: [String: String], _ branch: String?) -> RepositoryInfo {
  func value(_ key: String) -> String? { config[key].map(trim).flatMap { $0.isEmpty ? nil : $0 } }
  let onBranch = branch != nil && branch != "HEAD"
  let b = branch ?? ""
  let hasRemote = config.keys.contains { starts($0, "remote.") && indexOf($0, ".", from: 7) != nil }
  let remote = !onBranch ? nil : value("branch.\(b).remote") ?? (hasRemote ? "(no upstream)" : "(no remote)")
  let url = (remote == nil || starts(remote!, "(") || remote == ".") ? nil : value("remote.\(remote!).url")
  let repository = url.map(repositoryNameFromUrl) ?? ""
  let name = value("user.name") ?? "", email = value("user.email") ?? ""
  return (
    remote: remote,
    pushRemote: !onBranch ? nil : value("branch.\(b).pushremote") ?? "<no branch.pushRemote>",
    repository: repository.isEmpty ? nil : repository,
    user: name.isEmpty && email.isEmpty ? nil : email.isEmpty ? name : "\(name.isEmpty ? "" : "\(name) ")<\(email)>"
  )
}

func repositoryNameFromUrl(_ url: String) -> String {
  var path = trim(url)
  while ends(path, "/") { path = slice(path, 0, path.utf8.count - 1) }
  if ends(path, ".git") { path = slice(path, 0, path.utf8.count - 4) }
  if let scheme = indexOf(path, "://") {
    path = indexOf(path, "/", from: scheme + 3).map { slice(path, $0 + 1) } ?? ""
  } else if hasHostPrefix(path) {
    path = slice(path, indexOf(path, ":")! + 1)
  }
  let parts = splitOn(path, "/").filter { !$0.isEmpty }
  return parts.count >= 2 ? "\(parts[parts.count - 2])/\(parts[parts.count - 1])" : parts.joined()
}

private func hasHostPrefix(_ path: String) -> Bool {
  for (i, byte) in path.utf8.enumerated() {
    if byte == UInt8(ascii: "/") { return false }
    if byte == UInt8(ascii: ":") && i >= 1 { return true }
  }
  return false
}

struct GitStatusEntry {
  init(_ code: String, _ path: String, from: String? = nil) { self.code = code; self.path = path; self.from = from }
  let code: String, path: String, from: String?
  var staged: Bool { let x = unit(code, 0); return x != " " && x != "?" && x != "!" }
}

enum GitLineKind { case repository, pushRemote, remote, branch, heading, file, note }
typealias PathStatus = (path: String, staged: Bool, modified: Bool, untracked: Bool)

func parsePathStatus(_ out: String) -> [PathStatus] {
  parseGitStatus(out).entries.compactMap { entry in
    let (x, y) = (unit(entry.code, 0), unit(entry.code, 1))
    guard x != "!" else { return nil }
    return (entry.path, x != " " && x != "?", y != " " && y != "?", x == "?")
  }
}

struct GitPathState {
  var staged = false, modified = false, untracked = false, tracked = false

  static func of(_ path: String, _ status: [PathStatus], _ tracked: [String]) -> GitPathState {
    func covers(_ other: String) -> Bool { same(other, path) || starts(other, "\(path)/") || (ends(other, "/") && starts(path, other)) }
    let matched = status.filter { covers($0.path) }
    return GitPathState(
      staged: matched.contains(where: \.staged),
      modified: matched.contains(where: \.modified),
      untracked: matched.contains(where: \.untracked),
      tracked: tracked.contains(where: covers)
    )
  }
}

struct GitStatusLine {
  init(_ kind: GitLineKind, _ text: String, label: String = "", section: String = "", path: String = "", from: String? = nil) {
    self.kind = kind; self.text = text; self.label = label; self.section = section; self.path = path; self.from = from
  }

  let kind: GitLineKind, section: String, path: String, from: String?, text: String, label: String
  var paths: [String] { (from.map { [$0] } ?? []) + [path] }
  var statusKey: String { section == "unmerged" ? "conflict" : label.replacingOccurrences(of: " ", with: "_") }
  var selectable: Bool { [.pushRemote, .remote, .branch, .file].contains(kind) }
}

func gitRepositoryText(_ status: GitStatus) -> String? {
  status.repository.map { repo in status.user.map { "\(repo)  \($0)" } ?? repo }
}

private let statusLabels = ["M": "modified", "A": "new file", "D": "deleted", "R": "renamed", "C": "copied", "T": "type"]
private let unmergedLabels = ["UU": "both mod", "AA": "both add", "DD": "both del", "AU": "add us", "UA": "add them", "DU": "del us", "UD": "del them"]

func gitStatusLines(_ status: GitStatus) -> [GitStatusLine] {
  var staged: [GitStatusLine] = [], unmerged: [GitStatusLine] = [], unstaged: [GitStatusLine] = [], untracked: [GitStatusLine] = []
  func file(_ path: String, _ label: String, from: String? = nil) -> GitStatusLine {
    GitStatusLine(.file, from.map { "\($0) -> \(path)" } ?? path, label: label, path: path, from: from)
  }
  for e in status.entries {
    let x = unit(e.code, 0), y = unit(e.code, 1)
    if e.code == "??" { untracked.append(file(e.path, "")) }
    else if x == "U" || y == "U" || e.code == "AA" || e.code == "DD" { unmerged.append(file(e.path, unmergedLabels[e.code] ?? "conflict")) }
    else {
      if x != " " && x != "!" { staged.append(file(e.path, statusLabels[x] ?? x, from: e.from)) }
      if y != " " && y != "!" { unstaged.append(file(e.path, statusLabels[y] ?? y)) }
    }
  }
  var lines = [GitStatusLine(.note, "")]
  if let pushRemote = status.pushRemote { lines.append(GitStatusLine(.pushRemote, pushRemote)) }
  if let remote = status.remote { lines.append(GitStatusLine(.remote, remote)) }
  lines.append(GitStatusLine(.branch, (status.branch == nil || status.branch == "HEAD") ? "(no branch)" : status.branch!))
  for (title, items) in [("staged", staged), ("unmerged", unmerged), ("not staged", unstaged), ("untracked", untracked)] where !items.isEmpty {
    lines += [GitStatusLine(.note, ""), GitStatusLine(.heading, title)]
      + items.map { GitStatusLine($0.kind, $0.text, label: $0.label, section: title, path: $0.path, from: $0.from) }
  }
  if status.entries.isEmpty { lines += [GitStatusLine(.note, ""), GitStatusLine(.note, tr("git.status.no_changes"))] }
  return lines
}

func parseGitStatus(_ output: String) -> GitStatus {
  let fields = splitOn(output, "\0")
  var branch: String?, entries: [GitStatusEntry] = [], i = 0
  while i < fields.count {
    defer { i += 1 }
    let field = fields[i]
    if starts(field, "## ") {
      var head = slice(field, 3)
      if starts(head, "No commits yet on ") { head = slice(head, "No commits yet on ".utf8.count) }
      branch = starts(head, "HEAD (") ? "HEAD" : splitOn(indexOf(head, "...").map { slice(head, 0, $0) } ?? head, " ")[0]
      continue
    }
    guard field.utf16.count >= 4 else { continue }
    let code = slice(field, 0, 2), path = slice(field, 3)
    if code.contains("R") || code.contains("C") {
      let from = (i + 1 < fields.count) ? { i += 1; return fields[i] }() : nil
      entries.append(GitStatusEntry(code, path, from: from))
    } else {
      entries.append(GitStatusEntry(code, path))
    }
  }
  return GitStatus(branch, entries)
}

final class DiffFile {
  init(_ path: String, from: String? = nil) { self.path = path; self.from = from }
  var path: String, from: String?, binary = false, lines: [DiffLine] = []
  var added: Int { lines.count { $0.kind == .added } }
  var removed: Int { lines.count { $0.kind == .removed } }
}

enum DiffLineKind { case hunk, context, added, removed, note }

struct DiffLine {
  init(_ kind: DiffLineKind, _ text: String, oldNumber: Int? = nil, newNumber: Int? = nil) {
    self.kind = kind; self.text = text; self.oldNumber = oldNumber; self.newNumber = newNumber
  }
  let kind: DiffLineKind, text: String, oldNumber: Int?, newNumber: Int?
}

private func hunkHeader(_ line: String) -> (Int, Int, String)? {
  let bytes = Array(line.utf8)
  var at = 0
  func literal(_ s: String) -> Bool {
    let u = Array(s.utf8)
    guard bytes.count - at >= u.count, Array(bytes[at..<at + u.count]) == u else { return false }
    at += u.count
    return true
  }
  func digits() -> Int? {
    let start = at
    while at < bytes.count && bytes[at] >= UInt8(ascii: "0") && bytes[at] <= UInt8(ascii: "9") { at += 1 }
    return at > start ? Int(String(decoding: bytes[start..<at], as: UTF8.self)) ?? 0 : nil
  }
  func count() { let start = at; if literal(","), digits() == nil { at = start } }
  guard literal("@@ -"), let old = digits() else { return nil }
  count()
  guard literal(" +"), let new = digits() else { return nil }
  count()
  guard literal(" @@") else { return nil }
  _ = literal(" ")
  let rest = String(decoding: bytes[at...], as: UTF8.self)
  return rest.unicodeScalars.contains { "\r\n\u{2028}\u{2029}".unicodeScalars.contains($0) } ? nil : (old, new, rest)
}

func parseGitDiff(_ output: String) -> [DiffFile] {
  var files: [DiffFile] = [], file: DiffFile?, inHunk = false, oldNumber = 0, newNumber = 0
  func strip(_ raw: String, _ prefix: String) -> String {
    var path = ends(raw, "\t") ? slice(raw, 0, raw.utf8.count - 1) : raw
    path = unquoted(path)
    return starts(path, prefix) ? slice(path, prefix.utf8.count) : path
  }
  for line in splitOn(output, "\n") {
    if starts(line, "diff --git ") {
      let rest = slice(line, "diff --git ".utf8.count)
      file = DiffFile(lastIndexOf(rest, " b/").map { slice(rest, $0 + 3) } ?? rest)
      files.append(file!)
      inHunk = false
      continue
    }
    guard let current = file else { continue }
    if inHunk {
      if starts(line, "+") { current.lines.append(DiffLine(.added, slice(line, 1), newNumber: newNumber)); newNumber += 1; continue }
      if starts(line, "-") { current.lines.append(DiffLine(.removed, slice(line, 1), oldNumber: oldNumber)); oldNumber += 1; continue }
      if starts(line, " ") { current.lines.append(DiffLine(.context, slice(line, 1), oldNumber: oldNumber, newNumber: newNumber)); oldNumber += 1; newNumber += 1; continue }
      if starts(line, "\\") { current.lines.append(DiffLine(.note, trim(slice(line, 1)))); continue }
    }
    if let (old, new, rest) = hunkHeader(line) {
      oldNumber = old; newNumber = new
      current.lines.append(DiffLine(.hunk, rest, oldNumber: oldNumber, newNumber: newNumber))
      inHunk = true
    } else if starts(line, "+++ ") && line != "+++ /dev/null" {
      current.path = strip(slice(line, 4), "b/")
    } else if starts(line, "--- ") && line != "--- /dev/null" && current.lines.isEmpty {
      current.path = strip(slice(line, 4), "a/")
    } else if starts(line, "rename from ") {
      current.from = unquoted(slice(line, "rename from ".utf8.count))
    } else if starts(line, "rename to ") {
      current.path = unquoted(slice(line, "rename to ".utf8.count))
    } else if starts(line, "Binary files ") {
      current.binary = true
    }
  }
  return files
}

private func unquoted(_ path: String) -> String {
  path.utf8.count >= 2 && starts(path, "\"") && ends(path, "\"") ? unquoteGitPath(slice(path, 1, path.utf8.count - 1)) : path
}

func unquoteGitPath(_ s: String) -> String {
  let escapes: [UInt8: UInt8] = [
    UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "t"): 9, UInt8(ascii: "n"): 10,
    UInt8(ascii: "v"): 11, UInt8(ascii: "f"): 12, UInt8(ascii: "r"): 13,
  ]
  let bytes = Array(s.utf8)
  var out: [UInt8] = [], i = 0
  func octal(_ b: UInt8) -> Bool { b >= UInt8(ascii: "0") && b <= UInt8(ascii: "7") }
  while i < bytes.count {
    guard bytes[i] == UInt8(ascii: "\\"), i + 1 < bytes.count else { out.append(bytes[i]); i += 1; continue }
    let next = bytes[i + 1]
    if i + 3 < bytes.count, octal(next), octal(bytes[i + 2]), octal(bytes[i + 3]) {
      out.append((next - 48) << 6 | (bytes[i + 2] - 48) << 3 | (bytes[i + 3] - 48))
      i += 4
    } else {
      out.append(escapes[next] ?? next)
      i += 2
    }
  }
  return String(decoding: out, as: UTF8.self)
}

struct GitCommit {
  init(_ hash: String, _ shortHash: String, _ date: String, _ author: String, _ subject: String) {
    self.hash = hash; self.shortHash = shortHash; self.date = date; self.author = author; self.subject = subject
  }
  let hash: String, shortHash: String, date: String, author: String, subject: String
}

struct GitBranch {
  let name: String, current: Bool, upstream: String, gone: Bool, merged: Bool, commit: GitCommit
}

func parseGitBranches(_ output: String, _ merged: Set<String>) -> [GitBranch] {
  splitOn(output, "\0").compactMap { record in
    let f = splitOn(trim(record), "\u{1f}")
    guard f.count == 9 else { return nil }
    return GitBranch(name: f[0], current: f[1] == "*", upstream: f[2], gone: f[3] == "[gone]", merged: merged.contains(f[0]), commit: GitCommit(f[4], f[5], f[6], f[7], f[8]))
  }
}

struct GitTag { let name: String, commit: GitCommit }

func parseGitLog(_ output: String) -> [GitCommit] {
  splitOn(output, "\0").compactMap { record in
    let f = splitOn(record, "\u{1f}")
    guard f.count == 5 else { return nil }
    return GitCommit(trim(f[0]), f[1], String(f[2].prefix(16)), f[3], f[4])
  }
}

struct GitException: Error, CustomStringConvertible {
  init(_ message: String) { self.message = message }
  let message: String
  var description: String { message }
}

struct AuthorRewrite {
  let head: String, ref: String?, target: RawCommit, after: [RawCommit]
  var signed: RawCommit? { ([target] + after).first(where: \.signed) }
}

struct RawCommit {
  init(_ hash: String, _ text: [UInt8]) { self.hash = hash; self.text = text }
  let hash: String, text: [UInt8]

  private var end: Int { indexOfBytes(text, Array("\n\n".utf8)) ?? text.count }
  private var headers: [ArraySlice<UInt8>] { text[..<end].split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) }
  var signed: Bool { headers.contains { $0.starts(with: "gpgsig ".utf8) || $0.starts(with: "gpgsig-sha256 ".utf8) } }

  private static func authorLine(_ header: ArraySlice<UInt8>) -> (ArraySlice<UInt8>, ArraySlice<UInt8>, ArraySlice<UInt8>)? {
    let prefix = Array("author ".utf8)
    guard header.starts(with: prefix) else { return nil }
    let body = header.dropFirst(prefix.count), cr = UInt8(ascii: "\r")
    var at = body.endIndex - 1
    while at > body.startIndex {
      defer { at -= 1 }
      guard body[at - 1] == UInt8(ascii: " ") && body[at] == UInt8(ascii: "<") else { continue }
      let name = body[body.startIndex..<at - 1]
      if name.contains(cr) { continue }
      guard let close = body[(at + 1)...].firstIndex(of: UInt8(ascii: ">")),
        close + 1 < body.endIndex, body[close + 1] == UInt8(ascii: " ")
      else { continue }
      let date = body[(close + 2)...]
      if !date.contains(cr) { return (name, body[(at + 1)..<close], date) }
    }
    return nil
  }

  var author: (String, String) {
    for header in headers {
      if let (name, email, _) = Self.authorLine(header) { return (Self.utf8(name), Self.utf8(email)) }
    }
    return ("", "")
  }

  var message: String { trimTrailingWhitespace(Self.utf8(text.count > end + 2 ? text[(end + 2)...] : [])) }

  func withAuthor(_ name: String, _ email: String, message: String? = nil) -> [UInt8] {
    var lines: [[UInt8]] = []
    for header in headers {
      if let (_, _, date) = Self.authorLine(header) {
        lines.append(Array("author \(name) <\(email)> ".utf8) + date)
      } else if message == nil || !header.starts(with: "encoding ".utf8) {
        lines.append(Array(header))
      }
    }
    let body = message.map { Array("\n\n\(trimTrailingWhitespace($0))\n".utf8) } ?? Array(text[end...])
    return Array(lines.joined(separator: [UInt8(ascii: "\n")])) + body
  }

  func withParents(_ renamed: [String: String]) -> [UInt8] {
    let prefix = Array("parent ".utf8)
    let lines: [[UInt8]] = headers.map { header in
      guard header.starts(with: prefix) else { return Array(header) }
      let parent = Self.utf8(header.dropFirst(prefix.count))
      return prefix + Array((renamed[parent] ?? parent).utf8)
    }
    return Array(lines.joined(separator: [UInt8(ascii: "\n")])) + text[end...]
  }

  private static func utf8(_ bytes: ArraySlice<UInt8>) -> String { String(decoding: bytes, as: UTF8.self) }
}

func parseCatFileBatch(_ output: [UInt8]) -> [RawCommit] {
  var commits: [RawCommit] = [], at = 0
  while at < output.count, let lineEnd = output[at...].firstIndex(of: UInt8(ascii: "\n")) {
    let header = output[at..<lineEnd].split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false)
    guard header.count == 3, header[1].elementsEqual("commit".utf8),
      let size = Int(String(decoding: header[2], as: UTF8.self)),
      lineEnd + 1 + size <= output.count
    else { break }
    commits.append(RawCommit(String(decoding: header[0], as: UTF8.self), Array(output[(lineEnd + 1)..<(lineEnd + 1 + size)])))
    at = lineEnd + 1 + size + 1
  }
  return commits
}

struct FileCommit {
  init(_ commit: GitCommit, _ file: CommitFile) { self.commit = commit; self.file = file }
  let commit: GitCommit, file: CommitFile
}

func parseFileLog(_ output: String) -> [FileCommit] {
  splitOn(output, "\u{1e}").compactMap { record in
    guard let end = indexOf(record, "\0") else { return nil }
    let commits = parseGitLog(slice(record, 0, end))
    guard commits.count == 1, let file = parseNameStatus(slice(record, end + 1)).first else { return nil }
    return FileCommit(commits[0], file)
  }
}

struct CommitFile {
  init(_ status: String, _ path: String, from: String? = nil) { self.status = status; self.path = path; self.from = from }
  let status: String, path: String, from: String?
}

func parseNameStatus(_ output: String) -> [CommitFile] {
  let fields = splitOn(output, "\0")
  var files: [CommitFile] = [], i = 0
  while i < fields.count {
    defer { i += 1 }
    let status = trim(fields[i])
    guard !status.isEmpty, i + 1 < fields.count else { continue }
    if (starts(status, "R") || starts(status, "C")) && i + 2 < fields.count {
      files.append(CommitFile(unit(status, 0), fields[i + 2], from: fields[i + 1]))
      i += 2
    } else {
      files.append(CommitFile(unit(status, 0), fields[i + 1]))
      i += 1
    }
  }
  return files
}

// ---- UTF-8 バイト基準の文字列操作 ----

private func splitOn(_ s: String, _ separator: Unicode.Scalar) -> [String] {
  s.utf8.split(separator: UInt8(separator.value), omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
}

private func starts(_ s: String, _ prefix: String) -> Bool { s.utf8.starts(with: prefix.utf8) }
private func ends(_ s: String, _ suffix: String) -> Bool { s.utf8.reversed().starts(with: suffix.utf8.reversed()) }
func sameUtf8(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
private func same(_ a: String, _ b: String) -> Bool { sameUtf8(a, b) }

private func slice(_ s: String, _ from: Int, _ to: Int? = nil) -> String {
  let u = s.utf8, start = u.index(u.startIndex, offsetBy: from)
  let end = to.map { u.index(u.startIndex, offsetBy: $0) } ?? u.endIndex
  return String(decoding: u[start..<end], as: UTF8.self)
}

private func indexOf(_ s: String, _ needle: String, from: Int = 0) -> Int? {
  indexOfBytes(Array(s.utf8), Array(needle.utf8), from: from)
}

private func lastIndexOf(_ s: String, _ needle: String) -> Int? {
  let bytes = Array(s.utf8), n = Array(needle.utf8)
  var i = bytes.count - n.count
  while i >= 0 {
    if bytes[i..<i + n.count].elementsEqual(n) { return i }
    i -= 1
  }
  return nil
}

private func indexOfBytes(_ bytes: [UInt8], _ needle: [UInt8], from: Int = 0) -> Int? {
  if needle.isEmpty || bytes.count < needle.count { return needle.isEmpty ? min(from, bytes.count) : nil }
  var i = from
  while i <= bytes.count - needle.count {
    if bytes[i] == needle[0] && bytes[i..<i + needle.count].elementsEqual(needle) { return i }
    i += 1
  }
  return nil
}

private func unit(_ s: String, _ index: Int) -> String { slice(s, index, index + 1) }
private func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

func trimTrailingWhitespace(_ s: String) -> String {
  var scalars = Substring(s).unicodeScalars
  while let last = scalars.last, CharacterSet.whitespacesAndNewlines.contains(last) { scalars.removeLast() }
  return String(scalars)
}
