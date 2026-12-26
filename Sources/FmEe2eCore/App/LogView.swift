import Foundation

/// 全画面の一覧（コミットの一覧・ファイルの一覧）の共通基底。
class LogListView: Modal {
  init(_ app: App, _ close: @escaping (()) -> Void, _ title: String) {
    self.app = app; self.close = close
    super.init(title, accent: Appearance.current.theme(.git).colors.accent(or: \.orange))
  }

  override var themeKey: ThemeKey { .git }
  override var frame: ModalFrame { .page }

  let app: App
  let close: (()) -> Void
  var cursor = 0
  fileprivate var scroll = 0
  fileprivate var busy = false
  var marks: Set<Int> = []

  var length: Int { 0 }
  var empty: String { "" }
  var openable: Bool { true }
  var openHint: String { tr("log_view.hints.open") }
  var markable: Bool { false }
  var editable: Bool { false }
  var taggable: Bool { false }
  var deletable: Bool { false }
  var deleteUsesCursorOnly: Bool { false }
  var pushable: Bool { false }
  var heading: String { title }

  func drawRow(_ screen: Screen, _ y: Int, _ w: Int, _ index: Int, _ style: Style) {}
  func open(_ index: Int) async throws {}
  func openRange(_ first: Int, _ last: Int) async throws {}
  func edit(_ index: Int) async throws {}
  func tag(_ index: Int) async throws {}
  func push(_ index: Int) async throws {}
  func delete(_ indices: [Int]) async throws {}

  override func drawTitle(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int) {
    screen.text(x, y, truncate(heading, width), Modal.bar.copyWith(fg: titleColor, bold: true))
  }

  override var hints: [(String, String)] {
    [("↑↓ PgUp PgDn", tr("log_view.hints.move"))]
      + (markable ? [("Space", tr("log_view.hints.mark"))] : [])
      + (openable ? [("Enter", openHint)] : [])
      + (editable ? [("E", tr("log_view.hints.edit"))] : [])
      + (taggable ? [("T", tr("log_view.hints.tag"))] : [])
      + (deletable ? [("D", tr("log_view.hints.delete"))] : [])
      + (pushable ? [("P", tr("log_view.hints.push_tag"))] : [])
      + [("Esc / q", tr("log_view.hints.back"))]
  }

  private func start(_ action: @escaping () async throws -> Void) {
    busy = true
    Task {
      do { try await action() } catch { await app.showError(error) }
      busy = false
      app.requestRender()
    }
  }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int) {
    cursor = min(max(cursor, 0), max(0, length - 1))
    scroll = fitScroll(cursor: cursor, scroll: scroll, length: length, rows: bodyRows)
    if length == 0 { screen.text(x + 2, y + 1, empty, background.copyWith(fg: Palette.muted)) }
    let colors = Theme.active.colors
    let cursorBg = colors.cursorBackground(colors.selection ?? Palette.orangeDark)
    for i in 0..<min(bodyRows, max(0, length - scroll)) {
      let index = scroll + i
      let style = index == cursor ? background.copyWith(bg: cursorBg) : background
      screen.fill(x, y + i, width, 1, style)
      if marks.contains(index) { screen.text(x, y + i, "*", style.copyWith(fg: Palette.lime, bold: true)) }
      drawRow(screen, y + i, width, index, style)
    }
  }

  override func handleKey(_ key: Key) {
    guard !busy else { return }
    switch key.name {
    case "up": cursor -= 1
    case "down": cursor += 1
    case "pageUp": cursor -= bodyRows
    case "pageDown": cursor += bodyRows
    case "home": cursor = 0
    case "end": cursor = length - 1
    case "escape": close(())
    case "enter" where openable && length > 0:
      let marked = marks.sorted()
      let index = marked.count == 1 ? marked[0] : cursor
      start { [unowned self] in
        if marked.count >= 2 { try await openRange(marked.first!, marked.last!) } else { try await open(index) }
      }
    case "char":
      if markable && length > 0 && (key.char == " " || key.char == "　") {
        if marks.remove(cursor) == nil { marks.insert(cursor) }
        cursor += 1
      } else if key.isLetter("q") {
        close(())
      } else if key.isLetter("e") && editable && length > 0 {
        let index = cursor
        start { [unowned self] in try await edit(index) }
      } else if key.isLetter("t") && taggable && length > 0 {
        let index = cursor
        start { [unowned self] in try await tag(index) }
      } else if key.isLetter("d") && deletable && length > 0 {
        let indices = deleteUsesCursorOnly ? [cursor] : (marks.isEmpty ? [cursor] : marks.sorted())
        start { [unowned self] in try await delete(indices) }
      } else if key.isLetter("p") && pushable && length > 0 {
        let index = cursor
        start { [unowned self] in try await push(index) }
      }
    default: break
    }
    cursor = min(max(cursor, 0), max(0, length - 1))
  }
}

/// コミット行の共通カラム（ハッシュ・任意タグ列・日時・作者・任意リネーム表記・件名）を描画する。
private func drawCommitColumns(
  _ screen: Screen, startX: Int = 2, _ y: Int, _ w: Int, _ c: GitCommit, _ style: Style,
  tag: (text: String, width: Int)? = nil, extra: String? = nil
) {
  var x = startX
  x += screen.text(x, y, c.shortHash, style.copyWith(fg: Palette.orange)) + 2
  if let tag, tag.width > 0 {
    x += screen.text(x, y, padRight(truncate(tag.text, tag.width), tag.width), style.copyWith(fg: Palette.lime, bold: true)) + 2
  }
  x += screen.text(x, y, c.date, style.copyWith(fg: Palette.muted)) + 2
  x += screen.text(x, y, truncate(c.author, 14), style.copyWith(fg: Palette.cyan)) + 2
  if let extra { x += screen.text(x, y, truncate(extra, max(0, w - x - 1)), style.copyWith(fg: Palette.cyan)) + 2 }
  screen.text(x, y, truncate(c.subject, max(0, w - x - 1)), style)
}

private func openCommitFiles(_ app: App, _ git: Git, _ root: String, _ commit: GitCommit, heading: String) async throws {
  let files = try await app.withProgress(tr("log_view.running", ["command": "git show"])) { try await git.commitFiles(root, commit.hash) }
  await app.showModal { (close: @escaping (()) -> Void) in
    CommitFilesView(app, close, heading, files, { try await git.commitDiff(root, commit.hash) }, commit.shortHash)
  }
}

private func editCommit(_ app: App, _ git: Git, _ root: String, _ hash: String) async throws -> Bool {
  let rewrite = try await app.withProgress(tr("log_view.running", ["command": "git cat-file"])) { try await git.prepareAuthorRewrite(root, hash) }
  if rewrite.signed != nil { app.showStatus(tr("log_view.edit.signed")); return false }
  let (oldName, oldEmail) = rewrite.target.author
  let oldMessage = rewrite.target.message
  func check(_ value: String, _ what: String) -> String? {
    value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? tr("log_view.edit.required", ["what": what])
      : value.unicodeScalars.contains(where: { $0 == "<" || $0 == ">" || $0 == "\n" })
      ? tr("log_view.edit.no_angle_brackets", ["what": what]) : nil
  }
  guard let name = (await app.input(tr("log_view.edit.author_name"), initial: oldName, validate: { check($0, tr("log_view.edit.name")) }))?.trimmingCharacters(in: .whitespacesAndNewlines),
    let email = (await app.input(tr("log_view.edit.author_email"), initial: oldEmail, validate: { check($0, tr("log_view.edit.email")) }))?.trimmingCharacters(in: .whitespacesAndNewlines)
  else { return false }
  let message = (await app.input(tr("log_view.edit.message"), initial: oldMessage, allowNewlines: true) {
    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tr("log_view.edit.message_required") : nil
  }).map(trimTrailingWhitespace)
  guard let message, !(sameUtf8(name, oldName) && sameUtf8(email, oldEmail) && sameUtf8(message, oldMessage)) else { return false }
  let later = rewrite.after.count
  if try await app.withProgress(tr("log_view.running", ["command": "git branch"]), { try await git.isPushed(root, hash) }),
    !(await app.confirm(
      tr("log_view.edit.rewrite_title"),
      tr("log_view.edit.pushed") + "\n" + (later == 0 ? "" : tr("log_view.edit.later", ["count": later]) + "\n") + tr("log_view.edit.continue"),
      yes: tr("log_view.edit.rewrite_yes")
    ))
  { return false }
  try await app.withProgress(tr("log_view.edit.rewriting")) {
    try await git.rewriteAuthor(root, rewrite, name: name, email: email, message: sameUtf8(message, oldMessage) ? nil : message)
  }
  return true
}

private func confirmAndPushTag(_ app: App, _ git: Git, _ root: String, tag name: String, defaultRemote: String?) async throws {
  let remote: String
  if let defaultRemote {
    remote = defaultRemote
  } else {
    let remotes = try await git.remotes(root)
    if remotes.isEmpty {
      await app.showMessage("git push tag", tr("git_commands.push.no_remote"))
      return
    }
    guard let chosen = remotes.count == 1 ? remotes[0] : (await app.askChoice("git push tag", remotes)).map({ remotes[$0] }) else { return }
    remote = chosen
  }
  guard await app.confirm("git push tag", tr("log_view.push_tag.message", ["remote": remote, "name": name]), yes: tr("log_view.push_tag.yes")) else {
    return
  }
  try await runGitInTerminal(app, git, root, ["push", remote, "tag", name])
}

final class LogView: LogListView {
  init(
    _ app: App, _ close: @escaping (()) -> Void, _ git: Git, _ root: String, _ branch: String,
    _ commits: [GitCommit], tags: [GitTag] = [], remote: String? = nil
  ) {
    self.git = git; self.root = root; self.branch = branch; self.commits = commits; self.defaultRemote = remote
    super.init(app, close, "git log  \(branch)")
    applyTags(tags)
  }

  let git: Git, root: String, branch: String, defaultRemote: String?
  var commits: [GitCommit]
  private(set) var tags: [GitTag] = []
  private(set) var tagNamesByCommit: [String: [String]] = [:]
  private(set) var commitTags: [String: String] = [:]
  private(set) var tagWidth = 0

  func tagsAt(_ index: Int) -> [String] {
    guard index >= 0, index < commits.count else { return [] }
    return tagNamesByCommit[commits[index].hash] ?? []
  }

  private var cursorHasTag: Bool { !tagsAt(cursor).isEmpty }

  override var heading: String { tr("log_view.heading_count", ["title": title, "count": commits.count]) }
  override var length: Int { commits.count }
  override var editable: Bool { true }
  override var taggable: Bool { !cursorHasTag }
  override var deletable: Bool { cursorHasTag }
  override var deleteUsesCursorOnly: Bool { true }
  override var pushable: Bool { cursorHasTag }
  override var markable: Bool { true }
  override var empty: String { tr("log_view.empty.commits") }

  private func applyTags(_ list: [GitTag]) {
    tags = list
    var grouped: [String: [String]] = [:]
    for t in list { grouped[t.commit.hash, default: []].append(t.name) }
    tagNamesByCommit = grouped
    commitTags = grouped.mapValues { $0.joined(separator: ", ") }
    tagWidth = min(24, commits.compactMap { commitTags[$0.hash] }.map(textWidth).max() ?? 0)
  }

  private func pickTag(at index: Int, title: String) async -> String? {
    let names = tagsAt(index)
    guard !names.isEmpty else { return nil }
    if names.count == 1 { return names[0] }
    return (await app.askChoice(title, names)).map { names[$0] }
  }

  override func edit(_ index: Int) async throws {
    if try await editCommit(app, git, root, commits[index].hash) {
      let (newCommits, newTags) = try await app.withProgress(tr("log_view.running", ["command": "git log"])) {
        async let c = self.git.log(self.root)
        async let t = self.git.tags(self.root)
        return try await (c, t)
      }
      commits = newCommits
      applyTags(newTags)
      marks.removeAll()
    }
  }

  override func tag(_ index: Int) async throws {
    let commit = commits[index]
    let existing = Set(tags.map(\.name))
    let raw = await app.input(
      "git tag -a",
      message: "\(commit.shortHash)  \(commit.subject)\n" + tr("log_view.tag_prompt"),
      initial: tags.first?.name ?? "",
      validate: { value in
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return tr("git_commands.tag.name_required") }
        if existing.contains(trimmed) { return tr("git_commands.tag.already_exists", ["name": trimmed]) }
        return nil
      }
    )
    guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
    guard try await git.isValidTagName(root, name) else {
      await app.showError(tr("git_commands.tag.invalid_name", ["name": name]))
      return
    }
    let updated = try await app.withProgress(tr("log_view.running", ["command": "git tag -a"])) {
      try await self.git.createTag(self.root, name, at: commit.hash)
      return try await self.git.tags(self.root)
    }
    applyTags(updated)
  }

  override func delete(_ indices: [Int]) async throws {
    guard let index = indices.first, let name = await pickTag(at: index, title: "git tag -d") else { return }
    guard await app.confirm("git tag -d", [tr("log_view.delete_tags.message"), name].joined(separator: "\n"), yes: tr("log_view.delete_tags.yes")) else {
      return
    }
    let updated = try await app.withProgress(tr("log_view.running", ["command": "git tag -d"])) {
      try await self.git.deleteTags(self.root, [name])
      return try await self.git.tags(self.root)
    }
    applyTags(updated)
  }

  override func push(_ index: Int) async throws {
    guard let name = await pickTag(at: index, title: "git push tag") else { return }
    try await confirmAndPushTag(app, git, root, tag: name, defaultRemote: defaultRemote)
  }

  override func openRange(_ first: Int, _ last: Int) async throws {
    let (app, git, root) = (app, git, root), newest = commits[first], oldest = commits[last]
    let files = try await app.withProgress(tr("log_view.running", ["command": "git diff"])) { try await git.rangeFiles(root, oldest.hash, newest.hash) }
    let range = "\(oldest.shortHash)..\(newest.shortHash)"
    await app.showModal { (close: @escaping (()) -> Void) in
      CommitFilesView(app, close, tr("log_view.heading_count", ["title": range, "count": last - first + 1]), files, { try await git.rangeDiff(root, oldest.hash, newest.hash) }, range)
    }
  }

  override func drawRow(_ screen: Screen, _ y: Int, _ w: Int, _ index: Int, _ style: Style) {
    let c = commits[index]
    drawCommitColumns(screen, y, w, c, style, tag: (commitTags[c.hash] ?? "", tagWidth))
  }

  override func open(_ index: Int) async throws {
    let c = commits[index], prefix = commitTags[c.hash].map { "\($0)  " } ?? ""
    try await openCommitFiles(app, git, root, c, heading: "\(prefix)\(c.shortHash)  \(c.subject)")
  }
}

final class TagView: LogListView {
  init(_ app: App, _ close: @escaping (()) -> Void, _ git: Git, _ root: String, _ tags: [GitTag], remote: String? = nil) {
    self.git = git; self.root = root; self.tags = tags; self.defaultRemote = remote
    super.init(app, close, "git tag")
  }

  let git: Git, root: String, defaultRemote: String?
  var tags: [GitTag]
  private var nameWidth: Int { min(24, tags.map { textWidth($0.name) }.max() ?? 0) }

  override var heading: String { tr("log_view.heading_tags", ["title": title, "count": tags.count]) }
  override var length: Int { tags.count }
  override var markable: Bool { true }
  override var deletable: Bool { !tags.isEmpty }
  override var pushable: Bool { !tags.isEmpty }
  override var empty: String { tr("log_view.empty.tags") }

  override func push(_ index: Int) async throws {
    try await confirmAndPushTag(app, git, root, tag: tags[index].name, defaultRemote: defaultRemote)
  }

  override func delete(_ indices: [Int]) async throws {
    let names = indices.map { tags[$0].name }
    guard await app.confirm("git tag -d", ([tr("log_view.delete_tags.message")] + names).joined(separator: "\n"), yes: tr("log_view.delete_tags.yes")) else { return }
    let (git, root) = (git, root)
    tags = try await app.withProgress(tr("log_view.running", ["command": "git tag -d"])) {
      try await git.deleteTags(root, names)
      return try await git.tags(root)
    }
    marks.removeAll()
  }

  override func openRange(_ first: Int, _ last: Int) async throws {
    let (app, git, root) = (app, git, root), newest = tags[first], oldest = tags[last]
    let commits = try await app.withProgress(tr("log_view.running", ["command": "git log"])) {
      try await git.rangeLog(root, oldest.commit.hash, newest.commit.hash)
    }
    await app.showModal { (close: @escaping (()) -> Void) in RangeLogView(app, close, "\(oldest.name)..\(newest.name)", commits) }
  }

  override func drawRow(_ screen: Screen, _ y: Int, _ w: Int, _ index: Int, _ style: Style) {
    let tag = tags[index]
    let x = 2 + screen.text(2, y, padRight(truncate(tag.name, nameWidth), nameWidth), style.copyWith(fg: Palette.lime, bold: true)) + 2
    drawCommitColumns(screen, startX: x, y, w, tag.commit, style)
  }

  override func open(_ index: Int) async throws {
    let tag = tags[index], c = tag.commit
    try await openCommitFiles(app, git, root, c, heading: "\(tag.name)  \(c.shortHash)  \(c.subject)")
  }
}

final class BranchView: LogListView {
  init(_ app: App, _ close: @escaping (()) -> Void, _ git: Git, _ root: String, _ branches: [GitBranch], hasChanges: Bool, onSwitched: @escaping () async -> Void) {
    self.git = git; self.root = root; self.branches = branches; self.hasChanges = hasChanges; self.onSwitched = onSwitched
    super.init(app, close, "git branch")
  }

  let git: Git, root: String, hasChanges: Bool, onSwitched: () async -> Void
  var branches: [GitBranch]
  private var nameWidth: Int { min(32, branches.map { textWidth($0.name) }.max() ?? 0) }

  override var heading: String { tr("log_view.heading_count", ["title": title, "count": branches.count]) }
  override var length: Int { branches.count }
  override var markable: Bool { true }
  override var deletable: Bool { true }
  override var openHint: String { tr("log_view.hints.switch") }
  override var empty: String { tr("log_view.empty.branches") }

  private func reloadBranches() async throws {
    let (git, root) = (git, root)
    branches = try await app.withProgress(tr("log_view.running", ["command": "git branch"])) { try await git.branches(root) }
    marks.removeAll()
  }

  override func delete(_ indices: [Int]) async throws {
    let names = indices.map { branches[$0] }.filter { !$0.current }.map(\.name)
    guard !names.isEmpty else { app.showStatus(tr("log_view.delete_branches.current")); return }
    guard await app.confirm("git branch -d", ([tr("log_view.delete_branches.message")] + names).joined(separator: "\n"), yes: tr("log_view.delete_branches.yes")) else { return }
    let (git, root) = (git, root)
    _ = try? await app.withProgress(tr("log_view.running", ["command": "git branch -d"])) { try await git.deleteBranches(root, names, force: false) }
    try await reloadBranches()
    let left = names.filter { name in branches.contains { $0.name == name } }
    guard !left.isEmpty,
      await app.confirm("git branch -D", ([tr("log_view.delete_branches.unmerged")] + left).joined(separator: "\n"), yes: tr("log_view.delete_branches.force_yes"))
    else { return }
    try await app.withProgress(tr("log_view.running", ["command": "git branch -D"])) { try await git.deleteBranches(root, left, force: true) }
    try await reloadBranches()
  }

  override func open(_ index: Int) async throws {
    let branch = branches[index]
    guard !branch.current else { return }
    if hasChanges, !(await app.confirm(tr("git_commands.branch.switch_title"), tr("git_commands.branch.switch_with_changes"), yes: tr("git_commands.branch.switch_yes"))) {
      return
    }
    let (git, root) = (git, root)
    try await app.withProgress(tr("log_view.running", ["command": "git switch"])) { try await git.switchBranch(root, branch.name) }
    await onSwitched()
    try await reloadBranches()
  }

  override func drawRow(_ screen: Screen, _ y: Int, _ w: Int, _ index: Int, _ style: Style) {
    let branch = branches[index], c = branch.commit
    var x = 2
    x += screen.text(x, y, padRight(truncate(branch.name, nameWidth), nameWidth), style.copyWith(fg: branch.current ? Palette.lime : Palette.text, bold: branch.current)) + 2
    x += screen.text(x, y, c.shortHash, style.copyWith(fg: Palette.orange)) + 2
    x += screen.text(x, y, c.date, style.copyWith(fg: Palette.muted)) + 2
    let flags = (branch.current ? [tr("log_view.branch_flags.current")] : branch.merged ? [tr("log_view.branch_flags.merged")] : [])
      + (branch.gone ? [tr("log_view.branch_flags.gone")] : [])
    if !flags.isEmpty {
      x += screen.text(x, y, flags.joined(separator: " "), style.copyWith(fg: branch.gone ? Palette.red : Palette.green)) + 2
    }
    screen.text(x, y, truncate(c.subject, max(0, w - x - 1)), style)
  }
}

final class RangeLogView: LogListView {
  init(_ app: App, _ close: @escaping (()) -> Void, _ title: String, _ commits: [GitCommit]) {
    self.commits = commits
    super.init(app, close, title)
  }

  let commits: [GitCommit]
  override var heading: String { tr("log_view.heading_count", ["title": title, "count": commits.count]) }
  override var length: Int { commits.count }
  override var openable: Bool { false }
  override var empty: String { tr("log_view.empty.range_commits") }

  override func drawRow(_ screen: Screen, _ y: Int, _ w: Int, _ index: Int, _ style: Style) {
    drawCommitColumns(screen, y, w, commits[index], style)
  }
}

final class FileLogView: LogListView {
  init(_ app: App, _ close: @escaping (()) -> Void, _ git: Git, _ root: String, _ dir: String, _ path: String, _ commits: [FileCommit]) {
    self.git = git; self.root = root; self.dir = dir; self.path = path; self.commits = commits
    super.init(app, close, "git log  \(path)")
  }

  let git: Git, root: String, dir: String, path: String
  var commits: [FileCommit]

  override var heading: String { tr("log_view.heading_count", ["title": title, "count": commits.count]) }
  override var length: Int { commits.count }
  override var editable: Bool { true }
  override var markable: Bool { true }
  override var empty: String { tr("log_view.empty.file_commits") }

  override func edit(_ index: Int) async throws {
    if try await editCommit(app, git, root, commits[index].commit.hash) {
      commits = try await app.withProgress(tr("log_view.running", ["command": "git log"])) { try await git.fileLog(dir, path) }
      marks.removeAll()
    }
  }

  override func openRange(_ first: Int, _ last: Int) async throws {
    let newest = commits[first], oldest = commits[last]
    var paths = [oldest.file.from ?? oldest.file.path]
    if !sameUtf8(newest.file.path, paths[0]) { paths.append(newest.file.path) }
    let diff = try await app.withProgress(tr("log_view.running", ["command": "git diff"])) {
      try await git.rangeDiff(root, oldest.commit.hash, newest.commit.hash, paths: paths)
    }
    guard !diff.isEmpty else { app.showStatus(tr("log_view.no_diff")); return }
    let range = "\(oldest.commit.shortHash)..\(newest.commit.shortHash)"
    await app.showModal { (close: @escaping (()) -> Void) in DiffView(diff.map { ($0, range) }, close) }
  }

  override func drawRow(_ screen: Screen, _ y: Int, _ w: Int, _ index: Int, _ style: Style) {
    let item = commits[index], file = item.file
    let renamed = file.status == "R" ? file.from.map { "\($0) → \(file.path)" } : nil
    drawCommitColumns(screen, y, w, item.commit, style, extra: renamed)
  }

  override func open(_ index: Int) async throws {
    let item = commits[index]
    let diff = try await app.withProgress(tr("log_view.running", ["command": "git show"])) { try await git.fileDiff(root, item.commit.hash, item.file) }
    guard !diff.isEmpty else { app.showStatus(tr("log_view.no_diff")); return }
    await app.showModal { (close: @escaping (()) -> Void) in DiffView(diff.map { ($0, item.commit.shortHash) }, close) }
  }
}

final class CommitFilesView: LogListView {
  init(_ app: App, _ close: @escaping (()) -> Void, _ title: String, _ files: [CommitFile], _ loadDiff: @escaping () async throws -> [DiffFile], _ section: String) {
    self.files = files; self.loadDiff = loadDiff; self.section = section
    super.init(app, close, title)
  }

  let files: [CommitFile]
  let loadDiff: () async throws -> [DiffFile]
  let section: String
  private var diff: [DiffFile]?

  override var length: Int { files.count }
  override var empty: String { tr("log_view.empty.files") }

  override func drawRow(_ screen: Screen, _ y: Int, _ w: Int, _ index: Int, _ style: Style) {
    let file = files[index]
    let color: Rgb = switch file.status {
    case "A": Palette.green
    case "D": Palette.red
    case "R", "C": Palette.cyan
    default: Palette.orange
    }
    screen.text(2, y, file.status, style.copyWith(fg: color, bold: true))
    screen.text(5, y, truncate(file.from.map { "\($0) -> \(file.path)" } ?? file.path, max(0, w - 6)), style)
  }

  override func open(_ index: Int) async throws {
    let loaded: [DiffFile]
    if let existing = diff { loaded = existing }
    else { loaded = try await app.withProgress(tr("log_view.running", ["command": "git diff"]), loadDiff); diff = loaded }
    guard !loaded.isEmpty else { app.showStatus(tr("log_view.no_diff")); return }
    let path = files[index].path
    let page = loaded.firstIndex { sameUtf8($0.path, path) } ?? 0
    let sec = section
    await app.showModal { (close: @escaping (()) -> Void) in DiffView(loaded.map { ($0, sec) }, close, page: page) }
  }
}

// ---- Unified 差分表示（DiffView） ----

typealias DiffPage = (file: DiffFile, section: String)

final class DiffView: Modal {
  init(_ pages: [DiffPage], _ close: @escaping (()) -> Void, page: Int = 0) {
    self.pages = pages; self.close = close
    self.page = min(max(page, 0), pages.count - 1)
    super.init("git diff", accent: Appearance.current.theme(.git).colors.accent(or: \.orange))
  }

  override var themeKey: ThemeKey { .git }
  override var frame: ModalFrame { .page }

  let pages: [DiffPage]
  let close: (()) -> Void
  private var page: Int
  private var scroll = 0
  private var file: DiffFile { pages[page].file }

  override var hints: [(String, String)] {
    [("↑↓ PgUp PgDn", tr("diff_view.hints.scroll")), ("n / p", tr("diff_view.hints.next_prev"))]
      + (pages.count > 1 ? [("← →", tr("diff_view.hints.files"))] : [])
      + [("Esc / q", tr("diff_view.hints.back"))]
  }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int) {
    let lines = file.lines
    scroll = min(max(scroll, 0), max(0, lines.count - bodyRows))
    if file.binary || lines.isEmpty {
      let msg = file.binary ? tr("diff_view.binary") : pages[page].section == "untracked" ? tr("diff_view.empty_file") : tr("diff_view.no_content_diff")
      screen.text(x + 2, y + 1, msg, background.copyWith(fg: Palette.muted))
    }
    let biggest = lines.reduce(0) { max($0, max($1.oldNumber ?? 0, $1.newNumber ?? 0)) }
    let numberWidth = max(3, "\(biggest)".count)
    for i in 0..<min(bodyRows, max(0, lines.count - scroll)) {
      drawLine(screen, y + i, width, lines[scroll + i], numberWidth)
    }
  }

  override func drawTitle(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int) {
    let bar = Modal.bar, current = pages[page], end = x + width
    var col = x
    if pages.count > 1 { col += screen.text(col, y, "\(page + 1)/\(pages.count)  ", bar.copyWith(fg: Palette.muted)) }
    let name = current.file.from.map { "\($0) -> \(current.file.path)" } ?? current.file.path
    let tail = "  +\(current.file.added) -\(current.file.removed)  \(current.section)"
    col += screen.text(col, y, truncateLeft(name, max(1, end - col - textWidth(tail))), bar.copyWith(fg: accent, bold: true))
    col += screen.text(col, y, "  ", bar)
    col += screen.text(col, y, "+\(current.file.added)", bar.copyWith(fg: Palette.diffAdded, bold: true))
    col += screen.text(col, y, " ", bar)
    col += screen.text(col, y, "-\(current.file.removed)", bar.copyWith(fg: Palette.diffRemoved, bold: true))
    screen.text(col + 2, y, current.section, bar.copyWith(fg: Palette.muted))
  }

  private func drawLine(_ screen: Screen, _ y: Int, _ w: Int, _ line: DiffLine, _ numberWidth: Int) {
    if line.kind == .hunk {
      let style = Style(fg: Palette.muted, bg: Palette.surface)
      screen.fill(0, y, w, 1, style)
      let x = 1 + screen.text(1, y, tr("diff_view.hunk_from", ["line": line.newNumber ?? 0]), style.copyWith(bold: true))
      if !line.text.isEmpty { screen.text(x + 2, y, truncate(Self.plain(line.text), max(0, w - x - 3)), style) }
      return
    }
    let (sign, bg): (String, Rgb) = switch line.kind {
    case .added: ("+", Palette.addedLine)
    case .removed: ("-", Palette.removedLine)
    default: (" ", Palette.background)
    }
    let style = Style(bg: bg), numbers = style.copyWith(fg: Palette.muted)
    screen.fill(0, y, w, 1, style)
    var x = 1
    x += screen.text(x, y, padLeft(line.oldNumber.map(String.init) ?? "", numberWidth), numbers) + 1
    x += screen.text(x, y, padLeft(line.newNumber.map(String.init) ?? "", numberWidth), numbers) + 1
    if line.kind == .note { screen.text(x + 2, y, truncate(line.text, max(0, w - x - 3)), numbers); return }
    x += screen.text(x, y, sign, style.copyWith(fg: sign == "+" ? Palette.diffAdded : Palette.diffRemoved, bold: true)) + 1
    screen.text(x, y, truncate(Self.plain(line.text), max(0, w - x - 1)), style)
  }

  private static func plain(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    for s in text.unicodeScalars {
      if s == "\t" { out.append(contentsOf: "    ".unicodeScalars) }
      else if !(s.value <= 0x08 || (0x0b...0x1f).contains(s.value) || s.value == 0x7f) { out.append(s) }
    }
    return String(out)
  }

  override func handleKey(_ key: Key) {
    let lines = file.lines
    switch key.name {
    case "up": scroll -= 1
    case "down": scroll += 1
    case "pageUp": scroll -= bodyRows
    case "pageDown": scroll += bodyRows
    case "home": scroll = 0
    case "end": scroll = lines.count
    case "left": turn(-1)
    case "right": turn(1)
    case "escape": close(())
    case "char":
      if key.isLetter("q") { close(()) }
      else if key.isLetter("n") { jump(1) }
      else if key.isLetter("p") { jump(-1) }
    default: break
    }
    scroll = min(max(scroll, 0), max(0, lines.count - bodyRows))
  }

  private func turn(_ delta: Int) {
    let next = min(max(page + delta, 0), pages.count - 1)
    if next != page { page = next; scroll = 0 }
  }

  private func jump(_ step: Int) {
    let lines = file.lines
    var i = scroll + step
    while i >= 0 && i < lines.count {
      if lines[i].kind == .hunk { scroll = i; return }
      i += step
    }
  }
}
