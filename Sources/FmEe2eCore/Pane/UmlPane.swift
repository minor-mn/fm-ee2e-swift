import FmEe2eUml
import Foundation

/// 右の窓の UML のタブ。左で開いているフォルダーのリポジトリの、一番上の .uml にある図（.puml）を並べる。
/// Enter で、図を大きく出す別の窓を開く。左がローカルのときだけ使える（SSH・Container は案内を出す）。
final class UmlPane: Pane {
  /// 見るフォルダー（左で開いているフォルダー）。
  private var dir: String?

  /// リポジトリの一番上のフォルダー。リポジトリの外なら nil。
  private(set) var root: String?

  /// 図を置くフォルダー（[root]/.uml）。
  var umlDir: String? { root.map { p.join($0, ".uml") } }

  private var message: [String]?

  /// 一覧の代わりに出す案内（左が SSH のときなど）。
  private var notice: [String]?

  override var title: String { "UML" }

  override var keepsEntriesWhileLoading: Bool { true }

  override var location: String { umlDir ?? dir ?? "" }

  override var accent: Rgb { colors.accent ?? colors.cyan }

  override var themeKey: ThemeKey { .uml }

  override var placeholder: [String]? { notice ?? message }

  override var headerText: String? { root.map { p.basename($0) } ?? "" }

  override var canGoUp: Bool { false }

  override var folderKey: String { umlDir ?? "" }

  override func fetch() async throws -> [Entry] {
    guard notice == nil, let current = dir else {
      return []
    }
    let found = await Task.detached { umlFiles(current) }.value
    // 待っている間に別のフォルダーに移っていたら、前の結果で上書きしない。
    if dir != current {
      return []
    }
    root = found.root
    switch found.files {
    case nil:
      message = [tr(found.root == nil ? "uml_pane.not_repository" : "uml_pane.no_uml")]
      return []
    case let files?:
      message = files.isEmpty ? [tr("uml_pane.empty")] : nil
      return files.map { Entry(name: $0.path, isDir: false, size: nil, modified: $0.modified, data: $0) }
    }
  }

  /// この Mac の [folder] を見る。
  func show(_ folder: String) async {
    if notice != nil || folder != dir {
      notice = nil
      dir = folder
      entries = []
      marks.clear()
      resetCursor()
    }
    await load()
  }

  /// 一覧の代わりに [notice] を出す。
  func showNotice(_ notice: [String]) async {
    if self.notice == nil {
      marks.clear()
      resetCursor()
    }
    self.notice = notice
    root = nil
    await load()
  }

  override var commands: [Operation: Command] {
    notice != nil || root == nil ? [:] : [.enter: UmlOpen(), .reload: UmlReload()]
  }

  private static let blockedKeys: Set<String> = ["backspace", "f2", "f3", "char:c", "char:m", "char: ", "char:　", "char:*"]

  /// 読むだけのタブなので、ファイルの操作・クリップボード・マークは使わない。
  override func allowsKey(_ id: String) -> Bool { !Self.blockedKeys.contains(id) }

  override var canMark: Bool { false }

  /// 一覧の行は、.uml からのパス・図の種類・更新日時。
  override func drawRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    guard let file = entry.data as? UmlFile else {
      super.drawRow(screen, entry, x, y, width, style, marked: marked)
      return
    }
    let showDate = width >= 50
    let nameWidth = width - 2 - 1 - 9 - (showDate ? 15 : 0) - 1
    screen.text(x + 2, y, truncate(file.path, nameWidth), style.copyWith(fg: fileColor))
    let kind = file.kind.map { tr($0 == .sequence ? "uml_pane.kind.sequence" : "uml_pane.kind.class") } ?? ""
    var col = x + 2 + nameWidth + 1
    screen.text(col, y, padLeft(kind, 9), style.copyWith(fg: accent))
    col += 10
    if showDate, let modified = file.modified {
      screen.text(col, y, formatDate(modified), style.copyWith(fg: Palette.muted))
    }
  }
}

/// .uml の中の図のファイル。
nonisolated struct UmlFile: Sendable {
  /// .uml からのパス（class/01_user.puml など）。
  let path: String
  let modified: Date?

  /// 中身から決めた図の種類。読めなければ nil。
  let kind: UmlKind?
}

/// [folder] を含むリポジトリの一番上のフォルダー（.git のあるフォルダー）と、その .uml の図。
/// リポジトリの外なら root は nil、.uml がなければ files は nil。
nonisolated func umlFiles(_ folder: String) -> (root: String?, files: [UmlFile]?) {
  let manager = FileManager.default
  var current = URL(fileURLWithPath: folder).standardizedFileURL
  var root: URL?
  while true {
    if manager.fileExists(atPath: current.appendingPathComponent(".git").path) {
      root = current
      break
    }
    let parent = current.deletingLastPathComponent()
    if parent.path == current.path {
      break
    }
    current = parent
  }
  guard let root else {
    return (nil, nil)
  }
  let uml = root.appendingPathComponent(".uml")
  var isDir: ObjCBool = false
  guard manager.fileExists(atPath: uml.path, isDirectory: &isDir), isDir.boolValue else {
    return (root.path, nil)
  }
  return (root.path, listUmlFiles(uml.path))
}

/// [directory]（.uml）の中の図のファイル（下のフォルダーも含む。パスの順）。
nonisolated func listUmlFiles(_ directory: String) -> [UmlFile] {
  let manager = FileManager.default
  let uml = URL(fileURLWithPath: directory).standardizedFileURL
  var files: [UmlFile] = []
  let enumerator = manager.enumerator(at: uml, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
  let base = uml.path.hasSuffix("/") ? uml.path : uml.path + "/"
  while let url = enumerator?.nextObject() as? URL {
    guard url.pathExtension.lowercased() == "puml" || url.pathExtension.lowercased() == "plantuml" else { continue }
    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
    guard values?.isRegularFile == true else { continue }
    let path = url.standardizedFileURL.path
    let kind = (try? String(contentsOf: url, encoding: .utf8)).map { umlKind($0) }
    files.append(UmlFile(path: path.hasPrefix(base) ? String(path.dropFirst(base.count)) : url.lastPathComponent, modified: values?.contentModificationDate, kind: kind))
  }
  files.sort { compareCodeUnits($0.path.lowercased(), $1.path.lowercased()) < 0 }
  return files
}

/// UML のタブで Enter。カーソルの図を、別の窓に出す。
final class UmlOpen: EnterCommand {
  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? UmlPane, let directory = pane.umlDir else {
      return
    }
    let file = (c.targets.first?.entry.data as? UmlFile)?.path
    // 図の [[パス]] のリンクは、メインの窓の左のローカルで開く。
    let main = c.workspace as? MainView
    UmlWindows.shared.open(directory, file: file) { [weak main] path in main?.openFromUml(path) }
  }
}

/// UML のタブで L。一覧を読み直す（開いている図の窓も読み直す）。
final class UmlReload: Command {
  override var needsReady: Bool { false }

  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? UmlPane else {
      return
    }
    await pane.reload()
    if let directory = pane.umlDir {
      UmlWindows.shared.reload(directory)
    }
  }
}
