import Foundation

final class GitCommand: Command {
  override var label: String { "Git" }
  override func paneIn(_ workspace: Workspace) -> Pane? { workspace.gitPane }

  override func run(_ c: CommandContext) async {
    let pane = c.pane as! GitPane, git = GitActions(c)
    do {
      if c.workspace.active === pane { try await git.command(pane) }
      else { try await git.leftCommand(pane, c.workspace.left) }
    } catch { await c.app.showError(error) }
  }
}

final class GitReload: Command {
  override var needsReady: Bool { false }

  override func run(_ c: CommandContext) async {
    let pane = c.pane as! GitPane
    if let root = pane.root, pane.ready {
      do { _ = try await GitActions(c).fetch(pane, root) } catch { await c.app.showError(error) }
    }
    await pane.reload()
  }
}

final class GitEnter: EnterCommand {
  override func run(_ c: CommandContext) async {
    let pane = c.pane as! GitPane
    guard !pane.loading else { return }
    let git = GitActions(c), line = c.targets.first?.entry.data as? GitStatusLine
    do {
      switch line?.kind {
      case .remote: try await git.chooseRemote(pane)
      case .pushRemote: try await git.choosePushRemote(pane)
      case .branch: try await git.chooseBranch(pane)
      default: try await git.gitDiff(pane)
      }
    } catch { await c.app.showError(error) }
  }
}

private func distinct(_ items: [String]) -> [String] {
  var seen = Set<String>()
  return items.filter { seen.insert($0).inserted }
}

private final class GitActions {
  init(_ c: CommandContext) { self.c = c }
  let c: CommandContext
  var app: App { c.app }

  func onFilesChanged() async { await c.workspace.left.load() }
  private static func currentMark(_ option: String, _ current: String?) -> String { "\(option == current ? "*" : " ") \(option)" }

  private func askRequired(_ title: String, message: String, initial: String = "", allowNewlines: Bool = false, errorKey: String) async -> String? {
    let entered = await app.input(title, message: message, initial: initial, allowNewlines: allowNewlines) {
      $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tr(errorKey) : nil
    }
    let trimmed = entered?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }

  private func runProgress<T>(_ command: String, _ body: () async throws -> T) async throws -> T {
    try await app.withProgress(tr("git_commands.running", ["command": command]), body)
  }

  func chooseRemote(_ pane: GitPane) async throws {
    guard let root = pane.root, let branch = pane.branch, pane.ready else { return }
    guard branch != "(no branch)" else { app.showStatus(tr("git_commands.remote.no_branch")); return }
    let remotes = try await pane.git.remotes(root)
    guard !remotes.isEmpty else { app.showStatus(tr("git_commands.remote.none_registered")); return }
    let none = "(no upstream)", options = remotes + [none], current = pane.remote
    guard let choice = await app.askChoice(tr("git_commands.remote.title", ["branch": branch]), options.map { Self.currentMark($0, current) }),
      options[choice] != current
    else { return }
    if options[choice] == none { try await pane.git.unsetBranchRemote(root, branch) }
    else { try await pane.git.setBranchRemote(root, branch, options[choice]) }
  }

  func fetch(_ pane: GitPane, _ root: String) async throws -> Bool {
    guard let remote = pane.remote, !remote.hasPrefix("(") else { return false }
    app.showStatus("$ git fetch --prune \(remote)")
    let result = try await pane.git.run(root, ["fetch", "--prune", remote])
    if result.exitCode != 0 { await app.showError(pane.git.failure(["fetch", "--prune", remote], result)); return false }
    return true
  }

  func chooseBranch(_ pane: GitPane) async throws {
    guard let root = pane.root, pane.ready else { return }
    let current = pane.branch, remote = pane.remote, git = pane.git
    let fetched = try await fetch(pane, root)
    let branches = try await git.localBranches(root)
    let remoteOnly = fetched ? (try await git.remoteBranches(root, remote!)).filter { !branches.contains(String($0.dropFirst(remote!.count + 1))) } : []
    let create = tr("git_commands.branch.create")
    let options = [create, ""] + branches + (remoteOnly.isEmpty ? [] : [""]) + remoteOnly
    guard let choice = await app.askChoice(tr("git_commands.branch.switch_title"), options.map { $0.isEmpty ? "" : Self.currentMark($0, current) }),
      options[choice] != current
    else { return }
    let chosen = options[choice]
    if chosen == create { try await createBranch(pane, root, create); return }
    if pane.hasChanges, !(await app.confirm(tr("git_commands.branch.switch_title"), tr("git_commands.branch.switch_with_changes"), yes: tr("git_commands.branch.switch_yes"))) {
      return
    }
    try await runProgress("git switch") {
      if remoteOnly.contains(chosen) { try await git.switchBranch(root, String(chosen.dropFirst(remote!.count + 1)), track: chosen) }
      else { try await git.switchBranch(root, chosen) }
    }
    await onFilesChanged()
  }

  func createBranch(_ pane: GitPane, _ root: String, _ title: String) async throws {
    guard let name = await askRequired(title, message: tr("git_commands.branch.new_name"), errorKey: "git_commands.branch.name_required") else { return }
    guard try await pane.git.isValidBranchName(root, name) else {
      await app.showError(tr("git_commands.branch.invalid_name", ["name": name]))
      return
    }
    try await runProgress("git switch") { try await pane.git.switchBranch(root, name, create: true) }
  }

  func choosePushRemote(_ pane: GitPane) async throws {
    guard let root = pane.root, let branch = pane.branch, pane.ready else { return }
    guard branch != "(no branch)" else { app.showStatus(tr("git_commands.push_remote.no_branch")); return }
    let current = pane.pushRemote, none = "<no branch.pushRemote>", options = (try await pane.git.remotes(root)) + [none]
    guard let choice = await app.askChoice(tr("git_commands.push_remote.title", ["branch": branch]), options.map { Self.currentMark($0, current) }, note: tr("git_commands.push_remote.note")),
      options[choice] != current
    else { return }
    try await pane.git.setBranchPushRemote(root, branch, options[choice] == none ? nil : options[choice])
  }

  func gitDiff(_ pane: GitPane) async throws {
    guard let root = pane.root, pane.ready else { return }
    let lines = c.targets.compactMap { mark -> GitStatusLine? in
      guard let line = mark.entry.data as? GitStatusLine, line.kind == .file, mark.parent == pane.folderKey, line.section != "unmerged" else { return nil }
      return line
    }
    guard !lines.isEmpty else { return }
    let pages = try await runProgress("git diff") { () async throws -> [DiffPage] in
      var pages: [DiffPage] = []
      for section in ["staged", "not staged", "untracked"] {
        let paths = distinct(lines.filter { $0.section == section }.flatMap(\.paths))
        guard !paths.isEmpty else { continue }
        let files = section == "untracked" ? try await pane.git.diffUntracked(root, paths) : try await pane.git.diff(root, paths, staged: section == "staged")
        pages += files.map { ($0, section) }
      }
      return pages
    }
    guard !pages.isEmpty else { app.showStatus(tr("git_commands.no_diff")); return }
    await app.showModal { (close: @escaping (()) -> Void) in DiffView(pages, close) }
  }

  func command(_ pane: GitPane) async throws {
    guard let root = pane.root, pane.ready else { return }
    let selected = c.targets.compactMap { mark -> GitStatusLine? in
      guard let line = mark.entry.data as? GitStatusLine, mark.parent == pane.folderKey else { return nil }
      return line
    }
    let lines = selected.filter { $0.kind == .file }
    let onBranch = selected.count == 1 && selected[0].kind == .branch
    let allStaged = !lines.isEmpty && lines.allSatisfy { $0.section == "staged" }
    let onFile = selected.count == 1 && lines.count == 1 && lines[0].section != "untracked"
    let onNamedBranch = onBranch && selected[0].text != "(no branch)"
    let merging = onNamedBranch ? try await pane.git.merging(root) : false
    let rebasing = onBranch && !merging ? try await pane.git.rebasing(root) : false

    var commands: [String] = []
    if !lines.isEmpty { commands.append(allStaged ? "git restore --staged" : "git add") }
    if pane.hasStaged { commands.append(pane.marks.isEmpty ? "git commit" : "git commit" + tr("git_commands.commit.marks_ignored")) }
    if onFile { commands.append("git log") }
    if onBranch {
      commands.insert("git branch", at: 0)
      commands.append("git log")
      if onNamedBranch { commands.append("git pull") }
      if merging { commands += ["git merge --continue", "git merge --abort"] }
      if rebasing { commands += ["git rebase --continue", "git rebase --abort"] }
      commands += ["git push", "git push --force-with-lease", "git switch -c", "git tag", "git tag -a", "git push tag", "git push --delete tag"]
    }
    if onNamedBranch { commands += (merging || rebasing ? [] : ["git merge", "git rebase"]) + ["git branch -m"] }
    if !lines.isEmpty && lines.allSatisfy({ $0.section == "staged" || $0.section == "not staged" }) { commands.append("git restore") }
    if !lines.isEmpty && lines.allSatisfy({ ($0.section == "staged" && $0.label != "deleted") || $0.section == "not staged" }) {
      commands.append("git rm --cached")
    }
    guard !commands.isEmpty,
      let choice = await app.askChoice("Git", commands, closeKey: { ($0.name == "f12" && !$0.shift) || $0.isLetter("g") }, closeAtEdges: true)
    else { return }
    let command = commands[choice]

    if command.hasPrefix("git commit") {
      guard let message = await askRequired("git commit", message: tr("git_commands.commit.message"), allowNewlines: true, errorKey: "git_commands.commit.message_required") else { return }
      try await runProgress("git commit") { try await pane.git.commit(root, message) }
      pane.marks.clear()
      return
    }
    if (command.hasPrefix("git push") || command == "git pull"), (pane.remote == nil || pane.remote!.hasPrefix("(")) {
      await app.showMessage(command, tr("git_commands.push.no_remote"))
      return
    }

    let pushRemote = (pane.pushRemote.flatMap { $0.hasPrefix("<") ? nil : $0 }) ?? (pane.remote.flatMap { $0.hasPrefix("(") ? nil : $0 })
    switch command {
    case "git branch":
      let branches = try await runProgress("git branch") { try await pane.git.branches(root) }
      let hasChanges = pane.hasChanges
      await app.showModal { (close: @escaping (()) -> Void) in
        BranchView(self.app, close, pane.git, root, branches, hasChanges: hasChanges) { [weak self] in await self?.onFilesChanged() }
      }
    case "git log" where onFile:
      try await fileLog(pane.git, root, root, lines[0].from ?? lines[0].path)
    case "git log":
      let branch = selected[0].text
      let (commits, tags) = try await runProgress("git log") {
        async let c = pane.git.log(root)
        async let t = pane.git.tags(root)
        return try await (c, t)
      }
      await app.showModal { (close: @escaping (()) -> Void) in LogView(self.app, close, pane.git, root, branch, commits, tags: tags, remote: pushRemote) }
    case "git switch -c":
      try await createBranch(pane, root, command)
    case "git merge":
      let names = (try await runProgress("git branch") { try await pane.git.branches(root) }).filter { !$0.current }.map(\.name)
      guard !names.isEmpty else { app.showStatus(tr("git_commands.merge.no_branches")); return }
      if let idx = await app.askChoice("git merge", names) {
        try await gitInTerminal(pane.git, root, ["merge", names[idx]])
        await onFilesChanged()
      }
    case "git merge --continue":
      try await gitInTerminal(pane.git, root, ["merge", "--continue"])
      await onFilesChanged()
    case "git merge --abort":
      guard await app.confirm("git merge --abort", tr("git_commands.merge.abort_message"), yes: tr("git_commands.merge.abort_yes")) else { return }
      try await runProgress("git merge --abort") { try await pane.git.mergeAbort(root) }
      await onFilesChanged()
    case "git rebase":
      let names = (try await runProgress("git branch") { try await pane.git.branches(root) }).filter { !$0.current }.map(\.name)
      guard !names.isEmpty else { app.showStatus(tr("git_commands.rebase.no_branches")); return }
      if let idx = await app.askChoice("git rebase", names) {
        try await gitInTerminal(pane.git, root, ["rebase", names[idx]])
        await onFilesChanged()
      }
    case "git rebase --continue":
      try await gitInTerminal(pane.git, root, ["rebase", "--continue"])
      await onFilesChanged()
    case "git rebase --abort":
      guard await app.confirm("git rebase --abort", tr("git_commands.rebase.abort_message"), yes: tr("git_commands.rebase.abort_yes")) else { return }
      try await runProgress("git rebase --abort") { try await pane.git.rebaseAbort(root) }
      await onFilesChanged()
    case "git branch -m":
      try await renameBranch(pane, root, selected[0].text)
    case "git tag":
      let tags = try await runProgress("git tag") { try await pane.git.tags(root) }
      await app.showModal { (close: @escaping (()) -> Void) in TagView(self.app, close, pane.git, root, tags, remote: pushRemote) }
    case "git tag -a":
      try await createTag(pane, root)
    case "git pull":
      if pane.hasChanges, !(await app.confirm("git pull", tr("git_commands.pull.with_changes"), yes: tr("git_commands.pull.yes"))) { return }
      try await gitInTerminal(pane.git, root, ["pull"])
    case "git push":
      try await gitInTerminal(pane.git, root, ["push"])
    case "git push tag":
      try await pushTag(pane, root, pane.remote!)
    case "git push --delete tag":
      try await deleteRemoteTag(pane, root, pane.remote!)
    case "git push --force-with-lease":
      let branch = pane.branch.map { tr("git_commands.force_push.branch", ["branch": $0]) } ?? ""
      if await app.confirm("git push --force-with-lease", tr("git_commands.force_push.message", ["branch": branch]), yes: tr("git_commands.force_push.yes")) {
        try await gitInTerminal(pane.git, root, ["push", "--force-with-lease"])
      }
    case "git restore":
      let paths = distinct(lines.map(\.path))
      let label = paths.count == 1 ? tr("git_commands.label.one", ["path": paths[0]]) : tr("git_commands.label.files", ["count": paths.count])
      if await app.confirm("git restore", tr("git_commands.restore.message", ["label": label]), yes: tr("git_commands.restore.yes")) {
        try await runProgress("git restore") { try await pane.git.restore(root, paths) }
        pane.marks.clear()
        await onFilesChanged()
      }
    case "git rm --cached":
      let paths = distinct(lines.map(\.path))
      try await runProgress("git rm --cached") { try await pane.git.remove(root, paths, cached: true) }
      pane.marks.clear()
      await onFilesChanged()
    default:
      let add = command == "git add"
      let paths = distinct(lines.flatMap { add ? [$0.path] : $0.paths })
      try await runProgress(command) {
        if add { try await pane.git.add(root, paths) } else { try await pane.git.restoreStaged(root, paths) }
      }
      pane.marks.clear()
    }
  }

  func leftCommand(_ pane: GitPane, _ left: Pane) async throws {
    guard let dir = pane.dir, pane.root != nil, pane.ready, let left = left as? PathPane, left.ready, !left.readOnly else { return }
    let targets = left.targetsFor()
    guard !targets.isEmpty else { return }
    let paths = distinct(targets.map { mark in
      let raw = left.pathOfMark(mark)
      let mapped = pane.ssh == nil ? ((left as? ContainerPane)?.containerConnection?.hostPath(raw) ?? raw) : raw
      return (pane.ssh == nil ? p : left.context).relative(mapped, from: dir)
    })
    let git = pane.git
    let states = try await runProgress("git status") { try await git.pathStates(dir, paths) }
    func matching(_ test: (GitPathState) -> Bool) -> [String] { paths.filter { test(states[$0]!) } }
    let choices: [(command: String, paths: [String])] = [
      ("git add", matching { $0.untracked || $0.modified }),
      ("git restore --staged", matching(\.staged)),
      ("git log", targets.count == 1 && !targets[0].entry.isDir && states[paths[0]]!.tracked ? [paths[0]] : []),
      ("git restore", matching(\.modified)),
      ("git rm", matching(\.tracked)),
      ("git rm --cached", matching(\.tracked)),
    ].filter { !$0.paths.isEmpty }
    guard !choices.isEmpty else { app.showStatus(tr("git_commands.left.nothing")); return }
    guard let choice = await app.askChoice(
      "Git",
      choices.map { $0.paths.count == paths.count ? $0.command : tr("git_commands.left.command_with_count", ["command": $0.command, "count": $0.paths.count]) },
      closeKey: { ($0.name == "f12" && !$0.shift) || $0.isLetter("g") },
      closeAtEdges: true
    ) else { return }
    let command = choices[choice].command, chosen = choices[choice].paths
    let label = chosen.count == 1 ? tr("git_commands.label.one", ["path": chosen[0]]) : tr("git_commands.label.items", ["count": chosen.count])
    switch command {
    case "git add":
      try await runProgress("git add") { try await git.add(dir, chosen) }
    case "git restore --staged":
      try await runProgress("git restore --staged") { try await git.restoreStaged(dir, chosen) }
    case "git log":
      try await fileLog(git, pane.root!, dir, chosen[0])
      return
    case "git restore":
      guard await app.confirm("git restore", tr("git_commands.restore.message", ["label": label]), yes: tr("git_commands.restore.yes")) else { return }
      try await runProgress("git restore") { try await git.restore(dir, chosen) }
    case "git rm":
      guard await app.confirm("git rm", tr("git_commands.rm.message", ["label": label]), yes: tr("git_commands.rm.yes")) else { return }
      try await runProgress("git rm") { try await git.remove(dir, chosen, cached: false) }
    case "git rm --cached":
      try await runProgress("git rm --cached") { try await git.remove(dir, chosen, cached: true) }
    default: break
    }
    left.marks.clear()
    await onFilesChanged()
  }

  private func fileLog(_ git: Git, _ root: String, _ dir: String, _ path: String) async throws {
    let commits = try await runProgress("git log") { try await git.fileLog(dir, path) }
    await app.showModal { (close: @escaping (()) -> Void) in FileLogView(self.app, close, git, root, dir, path, commits) }
  }

  private func renameBranch(_ pane: GitPane, _ root: String, _ current: String) async throws {
    guard let to = await askRequired("git branch -m", message: tr("git_commands.rename.new_name"), initial: current, errorKey: "git_commands.branch.name_required"),
      to != current
    else { return }
    guard try await pane.git.isValidBranchName(root, to) else {
      await app.showError(tr("git_commands.branch.invalid_name", ["name": to]))
      return
    }
    try await runProgress("git branch -m") { try await pane.git.renameBranch(root, current, to) }
  }

  private func createTag(_ pane: GitPane, _ root: String) async throws {
    let latest = try await pane.git.tags(root).first?.name ?? ""
    guard let name = await askRequired("git tag -a", message: tr("git_commands.tag.new_name"), initial: latest, errorKey: "git_commands.tag.name_required") else { return }
    guard try await pane.git.isValidTagName(root, name) else {
      await app.showError(tr("git_commands.tag.invalid_name", ["name": name]))
      return
    }
    try await runProgress("git tag -a") { try await pane.git.createTag(root, name) }
  }

  private func pushTag(_ pane: GitPane, _ root: String, _ remote: String) async throws {
    let latest = try await pane.git.tags(root).first?.name ?? ""
    guard let name = await askRequired("git push tag", message: tr("git_commands.push_tag.name"), initial: latest, errorKey: "git_commands.tag.name_required") else { return }
    try await gitInTerminal(pane.git, root, ["push", remote, "tag", name])
  }

  private func deleteRemoteTag(_ pane: GitPane, _ root: String, _ remote: String) async throws {
    guard let name = await askRequired("git push --delete tag", message: tr("git_commands.delete_remote_tag.name"), errorKey: "git_commands.tag.name_required") else { return }
    guard await app.confirm("git push --delete tag", tr("git_commands.delete_remote_tag.message", ["remote": remote, "name": name]), yes: tr("git_commands.delete_remote_tag.yes")) else { return }
    try await gitInTerminal(pane.git, root, ["push", remote, "--delete", "tag", name])
  }

  private func gitInTerminal(_ git: Git, _ root: String, _ args: [String]) async throws {
    try await runGitInTerminal(app, git, root, args)
  }
}

func runGitInTerminal(_ app: App, _ git: Git, _ root: String, _ args: [String]) async throws {
  let cmd = try git.commandLine(in: root, args, tty: true)
  _ = await runInTerminal(app, "\(git.placeOf(root)) $ \((["git"] + args).joined(separator: " "))", cmd.program, cmd.args, workingDirectory: cmd.workingDirectory)
}
