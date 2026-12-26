/// コマンドに渡す環境。[targets] は [runCommand] で確定済み。
struct CommandContext {
  init(_ workspace: Workspace, _ pane: Pane, _ targets: [Mark]) {
    self.workspace = workspace
    self.pane = pane
    self.targets = targets
  }

  let workspace: Workspace
  let pane: Pane
  let targets: [Mark]
  var app: App { workspace.app }
}

/// タブの操作。対象の確定と使えるかの確認は [runCommand] が行う。
class Command {
  init() {}
  var label: String { "" }
  func label(in pane: Pane) -> String { label }
  var writes: Bool { false }
  var needsReady: Bool { true }
  var includesParent: Bool { false }
  var cursorOnly: Bool { false }
  var single: Bool { false }
  func available(_ pane: Pane) -> Bool { true }
  func paneIn(_ workspace: Workspace) -> Pane? { workspace.active }
  func run(_ c: CommandContext) async {}
}

func runCommand(_ command: Command, _ workspace: Workspace) async {
  guard let pane = command.paneIn(workspace), command.available(pane) else { return }
  if command.writes, !(await pane.checkWritable()) { return }
  if command.needsReady && !pane.ready { return }
  let targets = command.cursorOnly
    ? pane.cursorTargets(includeParent: command.includesParent)
    : pane.targetsFor(includeParent: command.includesParent)
  if command.single && targets.count > 1 {
    workspace.app.showStatus(tr("command.select_one"))
    return
  }
  await command.run(CommandContext(workspace, pane, targets))
}

func quotedLabel(_ targets: [Mark]) -> String {
  targets.count == 1 ? tr("command.quoted_name", ["name": targets[0].entry.name]) : tr("command.items", ["count": targets.count])
}

func applyName(_ pane: Pane, _ name: String?, _ apply: (String) async throws -> Void) async {
  guard let name else { return }
  do { try await apply(name) } catch { await pane.app.showError(error) }
  await pane.load(focus: name)
}

/// 右の窓に出すもの（Tab で切り替える）。
enum RightMode: CaseIterable {
  case local, ssh, git, container, icloud, drive, uml
  static let optIn: Set<RightMode> = [.uml]
  static var defaults: [RightMode] { allCases.filter { !optIn.contains($0) } }
}

/// 左の窓に出すもの（Shift+Tab で切り替える）。
enum LeftMode: CaseIterable { case local, ssh, container }

/// コマンドから見える、メイン画面の今の状態。
protocol Workspace: AnyObject {
  var app: App { get }
  var local: LeftLocalPane { get }
  var localRight: RightLocalPane { get }
  var icloud: ICloudPane { get }
  var drive: DrivePane { get }
  var ssh: RightSshPane { get }
  var sshLeft: LeftSshPane { get }
  var gitPane: GitPane? { get }
  var leftMode: LeftMode { get }
  var rightMode: RightMode { get }
  var left: LeftPane { get }
  var active: Pane { get }
  var right: RightPane { get }
  var clip: Clip? { get set }
  var previewOn: Bool { get set }
  var canSwitchLeftTab: Bool { get }

  func switchLeftTab()
  func switchRightTab()
  func focusSide(right: Bool)
  func setClip(move: Bool)
  func clearOtherMarks(_ keep: Pane)
  func showHelp() async
  func reloadAll() async
  func previewsMarkdown(_ pane: Pane, _ entry: Entry) -> Bool
  func startTransfer(_ job: TransferJob, to destination: Pane)
  func leaveTransfers()
}

/// C（複製）・M（移動）で選んだ項目。P で開いているフォルダーに貼り付ける。
struct Clip {
  enum Source {
    case local([String])
    case remote(any RemoteShell, [String])
    case drive([(path: String, name: String, isDir: Bool)])
  }

  let source: Source
  let move: Bool

  var length: Int {
    switch source {
    case let .local(paths), let .remote(_, paths): paths.count
    case let .drive(items): items.count
    }
  }
}

func LocalClip(_ paths: [String], move: Bool) -> Clip { Clip(source: .local(paths), move: move) }
func SshClip(_ ssh: any RemoteShell, _ paths: [String], move: Bool) -> Clip { Clip(source: .remote(ssh, paths), move: move) }
func DriveClip(_ items: [(path: String, name: String, isDir: Bool)], move: Bool) -> Clip { Clip(source: .drive(items), move: move) }
