/// 右の窓に出す git status。左ペインで開いているフォルダーのリポジトリに自動追従する。
/// 左がローカル（またはコンテナのバインドマウント）ならこの Mac の git、SSH やコンテナ内なら接続先の git を使う。
final class GitPane: RightPane {
  init(_ app: App, _ localGit: Git?) {
    self.localGit = localGit
    super.init(app)
  }

  private(set) var localGit: Git?
  private var currentGit: Git?
  var git: Git { currentGit ?? localGit! }
  private(set) var ssh: (any RemoteShell)?
  var dir: String?
  var root: String?
  private var message: [String]?
  private var notice: [String]?
  private var repositoryText: String?

  override var title: String { loading && !entries.isEmpty ? tr("git_pane.loading") : "Git" }
  override var keepsEntriesWhileLoading: Bool { true }

  override var location: String {
    guard let path = root ?? dir else { return "" }
    if let remote = ssh {
      return "\(remote.host):\(path)"
    }
    return path
  }

  override var accent: Rgb { colors.accent ?? colors.orange }
  override var selection: Rgb { colors.selection ?? colors.orangeDark }
  override var themeKey: ThemeKey { .git }
  override var placeholder: [String]? { message }
  override var headerText: String? { repositoryText ?? "" }
  override var canGoUp: Bool { false }
  override var folderKey: String { root ?? "" }

  override func fetch() async throws -> [Entry] {
    if let notice {
      root = nil
      repositoryText = nil
      message = notice
      return []
    }
    guard let current = dir else {
      return []
    }
    let remote = ssh
    func moved() -> Bool { dir != current || ssh !== remote }
    var git = currentGit
    if git == nil {
      if let remote {
        git = try await Git.overSsh(remote)
      } else {
        if localGit == nil {
          localGit = try await Git.locate()
        }
        git = localGit
      }
      if moved() { return [] }
      if git == nil {
        root = nil
        repositoryText = nil
        message = [tr(remote == nil ? "git_pane.no_local_git" : "git_pane.no_git")]
        return []
      }
      currentGit = git
    }
    let found = try await git!.statusAt(current)
    if moved() { return [] }
    root = found?.0
    repositoryText = found.flatMap { gitRepositoryText($0.1) }
    guard let found else {
      message = [tr("git_pane.not_repository")]
      return []
    }
    message = nil
    return gitStatusLines(found.1).map { Entry(name: $0.text, isDir: false, data: $0) }
  }

  override func onLeftChanged(_ left: LeftPane) async {
    if left is LeftTransfersPane { return }
    if let hostDir = left.followerLocalDir {
      await show(hostDir)
    } else if let (remote, remoteDir) = left.followerRemoteDir {
      await showRemote(remote, remoteDir)
    } else if let key = left.followerWaitingNoticeKey {
      await showNotice([tr(key)])
    }
  }

  override func commandFromLeft(_ left: LeftPane, in workspace: Workspace) -> Command? {
    notice == nil ? GitCommand() : nil
  }

  override func commandOnRight(with left: LeftPane, in workspace: Workspace) -> Command? {
    notice == nil ? GitCommand() : nil
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    super.buildKeyMap(&map, in: workspace)
    guard notice == nil else { return }
    map.bind(.enter, command: GitEnter())
    map.bind(.char("l"), command: GitReload(), label: "reLoad")
    map.bind(.char("e"), .function(8), command: GitEdit(), label: "Edit", highlight: "E")
    map.bind(.char("d"), .function(4), .delete, command: GitDelete(), label: "Delete", highlight: "D")
    map.bindShell(ssh == nil ? LocalShell() : GitSshShell(), in: workspace)
  }

  var branch: String? { lineText(.branch) }
  var remote: String? { lineText(.remote) }
  var pushRemote: String? { lineText(.pushRemote) }
  var hasChanges: Bool { entries.contains { ($0.data as? GitStatusLine)?.kind == .file } }
  var hasStaged: Bool { entries.contains { ($0.data as? GitStatusLine)?.section == "staged" } }

  private func lineText(_ kind: GitLineKind) -> String? {
    entries.lazy.compactMap { $0.data as? GitStatusLine }.first { $0.kind == kind }?.text
  }

  override func selectable(_ entry: Entry) -> Bool { (entry.data as? GitStatusLine)?.selectable ?? true }
  override func markable(_ entry: Entry) -> Bool { (entry.data as? GitStatusLine)?.kind == .file }

  override func keyOf(_ entry: Entry) -> String {
    if let line = entry.data as? GitStatusLine {
      return "\(folderKey)/\(line.section)/\(line.text)"
    }
    return super.keyOf(entry)
  }

  func show(_ folder: String) async { await show(nil, folder) }
  func showRemote(_ ssh: any RemoteShell, _ folder: String) async { await show(ssh, folder) }

  func showNotice(_ notice: [String]) async {
    if self.notice == nil {
      marks.clear()
      resetCursor()
    }
    self.notice = notice
    await load()
  }

  private func show(_ ssh: (any RemoteShell)?, _ folder: String) async {
    if ssh !== self.ssh || notice != nil {
      self.ssh = ssh
      currentGit = ssh == nil ? localGit : nil
      notice = nil
      marks.clear()
      dir = nil
    }
    if folder != dir {
      dir = folder
      entries = []
      resetCursor()
    }
    await load()
  }

  override func drawRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    guard let line = entry.data as? GitStatusLine else {
      super.drawRow(screen, entry, x, y, width, style, marked: marked)
      return
    }
    switch line.kind {
    case .pushRemote, .remote:
      screen.text(x + 2, y, truncate(line.text, width - 3), style.copyWith(fg: accent))
    case .branch:
      screen.text(x + 2, y, truncate(line.text, width - 3), style.copyWith(fg: accent, bold: true))
    case .repository:
      screen.text(x, y, truncate(line.text, width - 1), style.copyWith(fg: Palette.muted, bold: true))
    case .heading:
      let key = line.text.replacingOccurrences(of: " ", with: "_")
      let colors = Theme.active.colors
      screen.text(
        x, y, truncate(line.text, width - 1),
        style.copyWith(
          fg: colors.gitSectionColor[key] ?? Palette.muted,
          bold: colors.gitSectionBold[key] ?? true,
          underline: colors.gitSectionUnderline[key] ?? false
        )
      )
    case .note:
      screen.text(x + 2, y, truncate(line.text, width - 3), style.copyWith(fg: Palette.muted))
    case .file:
      let nameWidth = width - 2 - 1 - 9 - 1
      screen.text(x, y, marked ? "*" : " ", style.copyWith(fg: Palette.marked, bold: true))
      screen.text(x + 2, y, truncate(line.text, nameWidth), style.copyWith(fg: marked ? Palette.marked : accent, bold: marked))
      let labelColor = Theme.active.colors.gitStatus[line.statusKey] ?? Palette.muted
      screen.text(x + 2 + nameWidth + 1, y, padLeft(line.label, 9), style.copyWith(fg: labelColor))
    }
  }
}
