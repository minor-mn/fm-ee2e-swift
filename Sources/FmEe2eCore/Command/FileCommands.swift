import Foundation

// ---- Enter・再読込・移動・接続切断 ----

/// Enter。マークにかかわらずカーソルの項目に対して行う。
class EnterCommand: Command {
  override var needsReady: Bool { false }
  override var includesParent: Bool { true }
  override var cursorOnly: Bool { true }

  override func run(_ c: CommandContext) async {
    let pane = c.pane
    guard let target = c.targets.first, !pane.loading else { return }
    if target.entry.isParent {
      await pane.up()
    } else if let local = pane as? LocalPane, c.workspace.previewsMarkdown(local, target.entry) {
      await local.open(target.entry, editFrame: .pane(left: local === c.workspace.left))
    } else {
      await pane.open(target.entry)
    }
  }
}

final class ReloadCommand: Command {
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async { await c.pane.reload() }
}

final class ToggleHiddenCommand: Command {
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async {
    let pane = c.pane as! PathPane
    pane.showHidden.toggle()
    await pane.load()
  }
}

final class SshDisconnect: Command {
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async {
    guard let pane = c.pane as? RemotePane, let remote = pane.ssh else { return }
    let title = tr("sign_out.title")
    guard await c.app.confirm(title, tr("sign_out.confirm", ["host": remote.host]), yes: title) else { return }
    await pane.disconnect()
  }
}

final class GoHomeCommand: Command {
  init(_ home: @escaping (CommandContext) async throws -> String) { self.home = home }
  private let home: (CommandContext) async throws -> String
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async {
    do { await (c.pane as! PathPane).goToDir(try await home(c)) } catch { await c.app.showError(error) }
  }
}

func LocalGoHome() -> Command { GoHomeCommand { _ in homeDir } }
func SshGoHome() -> Command { GoHomeCommand { try await ($0.pane as! RemotePane).ssh!.home() } }

/// パスを聞いて移る（Ctrl+L・Shift+F5）。
final class GoToPathCommand: Command {
  init(
    promptKey: String,
    historyKey: @escaping (CommandContext) -> String,
    home: @escaping (CommandContext) async throws -> String,
    isDirectory: @escaping (CommandContext, String) async throws -> Bool
  ) {
    self.promptKey = promptKey; self.historyKey = historyKey; self.home = home; self.isDirectory = isDirectory
  }

  private let promptKey: String
  private let historyKey: (CommandContext) -> String
  private let home: (CommandContext) async throws -> String
  private let isDirectory: (CommandContext, String) async throws -> Bool
  override var needsReady: Bool { false }

  override func run(_ c: CommandContext) async {
    let pane = c.pane as! PathPane, key = historyKey(c)
    guard let input = await c.app.input(tr("navigation.go_to_title"), message: tr(promptKey), initial: pane.dirPath, history: LocationHistory.load(key)),
      !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return }
    do {
      var path = input.trimmingCharacters(in: .whitespacesAndNewlines)
      if path == "~" || path.hasPrefix("~/") { path = expandHome(path, try await home(c)) }
      let ctx = pane.context
      let target = ctx.normalize(ctx.isAbsolute(path) ? path : ctx.join(pane.dirPath, path))
      guard try await isDirectory(c, target) else { c.app.showStatus(tr("navigation.not_found", ["path": target])); return }
      await pane.goToDir(target)
      do { try LocationHistory.remember(key, target) } catch { c.app.showStatus(tr("navigation.history_save_failed", ["error": errorMessage(error)])) }
    } catch { await c.app.showError(error) }
  }
}

func LocalGoToPath() -> Command {
  GoToPathCommand(promptKey: "navigation.local_prompt", historyKey: { _ in "local" }, home: { _ in homeDir }) { _, path in
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
  }
}

func SshGoToPath() -> Command {
  GoToPathCommand(
    promptKey: "navigation.ssh_prompt",
    historyKey: { let r = $0.pane as! RemotePane; return "\(r.ssh?.historyNamespace ?? "ssh"):\(r.ssh?.host ?? "")" },
    home: { try await ($0.pane as! RemotePane).ssh!.home() },
    isDirectory: { c, path in try await (c.pane as! RemotePane).ssh!.isDirectory(path) }
  )
}

enum LocationHistory {
  static var file: String { p.join(homeDir, ".config", "fm-ee2e", "location_history.json") }
  static let limit = 100

  private static func loadAll(_ file: String) -> [String: [String]] {
    guard let data = FileManager.default.contents(atPath: file),
      let all = try? JSONSerialization.jsonObject(with: data) as? [String: [String]]
    else { return [:] }
    return all
  }

  static func load(_ key: String, file: String = file) -> [String] { loadAll(file)[key] ?? [] }

  static func remember(_ key: String, _ path: String, file: String = file) throws {
    var all = loadAll(file)
    var list = (all[key] ?? []).filter { $0 != path } + [path]
    if list.count > limit { list.removeFirst(list.count - limit) }
    all[key] = list
    let data = try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try FileManager.default.createDirectory(atPath: p.dirname(file), withIntermediateDirectories: true)
    try data.write(to: URL(fileURLWithPath: file), options: .atomic)
  }
}

// ---- 確認・名前入力ダイアログ ----

final class ConflictDialog: Modal {
  init(_ path: String, _ close: @escaping (ConflictDecision?) -> Void) {
    self.path = path; self.close = close
    super.init(tr("prompts.conflict.title"), accent: Palette.lime)
  }

  let path: String
  let close: (ConflictDecision?) -> Void
  private var applyToAll = false

  override func bodyHeight(_ innerWidth: Int) -> Int { wrap(path, innerWidth).count + 2 }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let bg = background, lines = wrap(path, innerWidth)
    for (i, line) in lines.enumerated() { screen.text(x, y + i, line, bg) }
    screen.text(x, y + lines.count + 1, "[\(applyToAll ? "x" : " ")] " + tr("prompts.conflict.apply_to_rest"), bg.copyWith(fg: applyToAll ? Palette.lime : Palette.muted))
  }

  override var hints: [(String, String)] {
    [("O", tr("prompts.conflict.overwrite")), ("N", tr("prompts.conflict.rename")), ("S", tr("prompts.conflict.skip")),
      ("A", tr("prompts.conflict.apply_to_all")), ("Esc", tr("prompts.conflict.cancel"))]
  }

  override func handleKey(_ key: Key) {
    if key.isLetter("a") || key.char == " " { applyToAll.toggle() }
    else if key.isLetter("o") { close(ConflictDecision(.overwrite, applyToAll: applyToAll)) }
    else if key.isLetter("n") { close(ConflictDecision(.rename, applyToAll: applyToAll)) }
    else if key.isLetter("s") { close(ConflictDecision(.skip, applyToAll: applyToAll)) }
    else if key.name == "escape" { close(nil) }
  }
}

func askConflict(_ app: App, _ path: String) async -> ConflictDecision? {
  await app.showModal { (close: @escaping (ConflictDecision?) -> Void) in ConflictDialog(path, close) }
}

func askName(_ app: App, _ title: String, message: String? = nil, initial: String = "", selectStem: Bool = false, existing: Set<String> = []) async -> String? {
  let input = await app.input(title, message: message, initial: initial, selectStem: selectStem) { value in
    let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.contains("/") { return tr("prompts.name.slash") }
    if existing.contains(name) { return tr("prompts.name.exists") }
    return nil
  }
  let name = input?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  return name.isEmpty ? nil : name
}

// ---- Touch・Chmod・Mkdir・Rename・Edit・Delete ----

final class TouchCommand: Command {
  init(_ perform: @escaping (CommandContext, String) async throws -> Void) { self.perform = perform }
  private let perform: (CommandContext, String) async throws -> Void
  override var label: String { "Touch" }
  override var writes: Bool { true }
  override func run(_ c: CommandContext) async {
    await applyName(c.pane, await askName(c.app, "touch", message: tr("touch.message"))) { try await self.perform(c, $0) }
  }
}

func LocalTouch() -> Command { TouchCommand { c, name in try await runOrThrow("/usr/bin/touch", [p.join(p.absolute((c.pane as! LocalPane).dir), name)]) } }
func SshTouch() -> Command { TouchCommand { c, name in let r = c.pane as! RemotePane; try await r.ssh!.touch(PathContext.posix.join(r.dir, name)) } }
func DriveTouch() -> Command {
  TouchCommand { c, name in
    let pane = c.pane as! DrivePane, dir = pane.dirPath
    if let existing = try await pane.itemsIn(dir)[name] {
      try await runOrThrow("/usr/bin/touch", [existing.path])
    } else {
      let temp = try makeTempDir("fm-ee2e-touch-")
      defer { try? FileManager.default.removeItem(atPath: temp) }
      let empty = p.join(temp, "empty")
      FileManager.default.createFile(atPath: empty, contents: nil)
      pane.evictLater([try await pane.place(dir, name, isFolder: false) { try await pane.encryptFile(empty, $0) }])
    }
  }
}

final class ChmodCommand: Command {
  init(_ setMode: @escaping (CommandContext, Mark, Int) async throws -> Void) { self.setMode = setMode }
  private let setMode: (CommandContext, Mark, Int) async throws -> Void
  override var label: String { "Attr" }
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    let targets = c.targets
    guard let first = targets.first?.entry else { return }
    let label = targets.count == 1 ? first.name : tr("command.items", ["count": targets.count])
    guard let bits = await c.app.askMode(label, first.mode ?? 0x1a4, isDir: first.isDir) else { return }
    let editable = first.isDir ? 0x200 : 0xc00
    var errors: [String] = []
    for mark in targets {
      let entry = mark.entry
      let keep = (entry.mode ?? 0) & 0xe00 & (entry.isDir == first.isDir ? ~editable : 0xe00)
      let set = entry.isDir == first.isDir ? bits & editable : 0
      do { try await setMode(c, mark, keep | set | (bits & 0x1ff)) } catch { errors.append("\(entry.name): \(errorMessage(error))") }
    }
    if !errors.isEmpty { await c.app.showError(errors.joined(separator: "\n")) }
    c.pane.marks.clear()
    await c.pane.load()
  }
}

func LocalChmod() -> Command { ChmodCommand { c, mark, mode in try await runOrThrow("/bin/chmod", [String(mode, radix: 8), p.absolute((c.pane as! LocalPane).pathOfMark(mark))]) } }
func SshChmod() -> Command { ChmodCommand { c, mark, mode in let r = c.pane as! RemotePane; try await r.ssh!.chmod(mode, r.pathOfMark(mark)) } }

final class MkdirCommand: Command {
  init(existingNames: @escaping (CommandContext) async throws -> Set<String>, create: @escaping (CommandContext, String) async throws -> Void) {
    self.existingNames = existingNames; self.create = create
  }
  private let existingNames: (CommandContext) async throws -> Set<String>
  private let create: (CommandContext, String) async throws -> Void
  override var label: String { "Mkdir" }
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    let existing: Set<String>
    do { existing = try await existingNames(c) } catch { await c.app.showError(error); return }
    guard let name = await askName(c.app, tr("mkdir.title"), message: tr("mkdir.message"), existing: existing) else { return }
    do { try await create(c, name) } catch { await c.app.showError(error) }
    await c.pane.load(focus: name)
  }
}

private func createLocalDirectory(_ path: String) throws {
  var isDir: ObjCBool = false
  if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue { return }
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
}

func LocalMkdir() -> Command { MkdirCommand(existingNames: { try await dirNames(($0.pane as! LocalPane).dir) }) { c, name in try createLocalDirectory(p.join((c.pane as! LocalPane).dir, name)) } }
func SshMkdir() -> Command { MkdirCommand(existingNames: { ($0.pane as! RemotePane).names }) { c, name in let r = c.pane as! RemotePane; try await r.ssh!.mkdir(PathContext.posix.join(r.dir, name)) } }
func DriveMkdir() -> Command {
  MkdirCommand(existingNames: { let d = $0.pane as! DrivePane; return Set(try await d.itemsIn(d.dirPath).keys) }) { c, name in
    let d = c.pane as! DrivePane
    try await d.place(d.dirPath, name, isFolder: true) { try createLocalDirectory($0) }
  }
}

final class RenameCommand: Command {
  init(siblingNames: @escaping (CommandContext, Mark) async throws -> Set<String>, rename: @escaping (CommandContext, Mark, String) async throws -> Void) {
    self.siblingNames = siblingNames; self.rename = rename
  }
  private let siblingNames: (CommandContext, Mark) async throws -> Set<String>
  private let rename: (CommandContext, Mark, String) async throws -> Void
  override var label: String { "Rename" }
  override var writes: Bool { true }
  override var single: Bool { true }

  override func run(_ c: CommandContext) async {
    guard let target = c.targets.first else { return }
    let current = target.entry.name
    let existing: Set<String>
    do { existing = try await siblingNames(c, target).subtracting([current]) } catch { await c.app.showError(error); return }
    let name = await askName(c.app, tr("rename.title"), initial: current, selectStem: true, existing: existing)
    if name != current { await applyName(c.pane, name) { try await self.rename(c, target, $0) } }
  }
}

func LocalRename() -> Command { RenameCommand(siblingNames: { _, t in try await dirNames(t.parent) }) { c, t, n in try await movePath((c.pane as! LocalPane).pathOfMark(t), p.join(t.parent, n)) } }
func SshRename() -> Command {
  RenameCommand(siblingNames: { c, t in Set(try await (c.pane as! RemotePane).ssh!.list(t.parent).map(\.name)) }) { c, t, n in
    let r = c.pane as! RemotePane; try await r.ssh!.move(r.pathOfMark(t), PathContext.posix.join(t.parent, n))
  }
}
func DriveRename() -> Command {
  RenameCommand(siblingNames: { c, t in Set(try await (c.pane as! DrivePane).itemsIn(t.parent).keys) }) { c, t, n in
    let d = c.pane as! DrivePane, from = d.pathOfMark(t)
    try await d.place(t.parent, n, isFolder: t.entry.isDir) { try await movePath(from, $0) }
    d.removeNameFile(of: from)
  }
}

final class EditCommand: Command {
  init(available: @escaping (Pane) -> Bool = { _ in true }, open: @escaping (CommandContext, Mark) async throws -> Void) {
    predicate = available; self.open = open
  }
  private let predicate: (Pane) -> Bool
  private let open: (CommandContext, Mark) async throws -> Void
  override var label: String { "Edit" }
  override var writes: Bool { true }
  override var single: Bool { true }
  override func available(_ pane: Pane) -> Bool { predicate(pane) }

  override func run(_ c: CommandContext) async {
    guard let target = c.targets.first, !target.entry.isDir else { return }
    do { try await open(c, target) } catch { await c.app.showError(error) }
  }
}

func PathEdit() -> Command {
  EditCommand(available: { pane in
    guard let path = pane as? PathPane, path.found != nil else { return true }
    return path.current?.isDir != true
  }) { c, target in
    let pane = c.pane as! PathPane
    if let local = pane as? LocalPane, c.workspace.previewsMarkdown(local, target.entry) {
      await local.editFile(local.pathOfMark(target), frame: .pane(left: local === c.workspace.left))
    } else {
      await pane.editFile(pane.pathOfMark(target))
    }
  }
}

func GitEdit() -> Command {
  EditCommand { c, target in
    let pane = c.pane as! GitPane
    guard let folder = pane.dir, let line = target.entry.data as? GitStatusLine, line.kind == .file else { return }
    if let ssh = pane.ssh {
      let path = PathContext.posix.join(target.parent, line.path)
      let isDir = try await ssh.isDirectory(path)
      let missing = isDir ? false : !(try await ssh.exists(path))
      if isDir || missing { await c.app.showError(isDir ? tr("edit.is_folder") : tr("edit.missing")); return }
      _ = await runInTerminal(c.app, "\(ssh.host):\(path)", ssh.executionPath, try ssh.interactiveArgs(folder, file: path), waitAfterExit: { _ in false })
      return
    }
    let path = p.join(target.parent, line.path)
    var isDir: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
    if !exists || isDir.boolValue { await c.app.showError(exists && isDir.boolValue ? tr("edit.is_folder") : tr("edit.missing")); return }
    await editInTerminal(c.app, path, workingDirectory: folder)
  }
}

func DriveEdit() -> Command {
  EditCommand { c, target in let pane = c.pane as! DrivePane; try await editOnDrive(pane, pane.pathOfMark(target), target.entry.name) }
}

final class DeleteCommand: Command {
  struct Prompt { let title: String, message: String, yes: String, progress: String }
  init(prompt: @escaping (CommandContext, String) -> Prompt, remove: @escaping (CommandContext, [Mark]) async throws -> Void) {
    self.prompt = prompt; self.remove = remove
  }
  private let prompt: (CommandContext, String) -> Prompt
  private let remove: (CommandContext, [Mark]) async throws -> Void
  override var label: String { "Delete" }
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    let targets = c.targets
    guard !targets.isEmpty else { return }
    let text = prompt(c, quotedLabel(targets))
    guard await c.app.confirm(text.title, text.message, yes: text.yes) else { return }
    do { try await c.app.withProgress(text.progress) { try await self.remove(c, targets) } } catch { await c.app.showError(error) }
    c.pane.marks.clear()
    await c.pane.load()
  }
}

private func trashDeletePrompt(_ label: String) -> DeleteCommand.Prompt {
  .init(title: tr("delete.trash_title"), message: tr("delete.trash_confirm", ["label": label]), yes: tr("delete.trash_yes"), progress: tr("delete.trash_progress"))
}

func LocalDelete() -> Command {
  DeleteCommand(prompt: { _, label in trashDeletePrompt(label) }) { c, targets in
    let pane = c.pane as! LocalPane
    for mark in targets { try Task.checkCancellation(); try await moveToTrash(pane.pathOfMark(mark)) }
  }
}

func SshDelete() -> Command {
  DeleteCommand(
    prompt: { c, label in .init(title: tr("delete.ssh_title"), message: tr("delete.ssh_confirm", ["label": label, "host": (c.pane as! RemotePane).ssh!.host]), yes: tr("delete.ssh_yes"), progress: tr("delete.ssh_progress")) },
    remove: { c, targets in let r = c.pane as! RemotePane; try await r.ssh!.remove(targets.map(r.pathOfMark)) }
  )
}

func DriveDelete() -> Command {
  DeleteCommand(prompt: { _, label in trashDeletePrompt(label) }) { c, targets in
    let pane = c.pane as! DrivePane
    for mark in targets { try await pane.trash(pane.pathOfMark(mark)) }
  }
}

final class GitDelete: Command {
  override var label: String { "Delete" }
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    let remote = (c.pane as! GitPane).ssh
    var seen = Set<String>()
    var targets = c.targets.compactMap { mark -> String? in
      guard let line = mark.entry.data as? GitStatusLine, line.kind == .file else { return nil }
      let path = remote == nil ? p.join(mark.parent, line.path) : PathContext.posix.join(mark.parent, line.path)
      return seen.insert(path).inserted ? path : nil
    }
    if remote == nil {
      targets = targets.filter { FileManager.default.fileExists(atPath: $0) || (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) != nil }
    }
    guard !targets.isEmpty else { return }
    let label = targets.count == 1 ? tr("command.quoted_name", ["name": PathContext.posix.basename(targets[0])]) : tr("command.items", ["count": targets.count])
    let ok = remote == nil
      ? await c.app.confirm(tr("delete.trash_title"), tr("delete.trash_confirm", ["label": label]), yes: tr("delete.trash_yes"))
      : await c.app.confirm(tr("delete.ssh_title"), tr("delete.ssh_confirm", ["label": label, "host": remote!.host]), yes: tr("delete.ssh_yes"))
    guard ok else { return }
    do {
      try await c.app.withProgress(tr(remote == nil ? "delete.trash_progress" : "delete.ssh_progress")) {
        if let remote {
          try await remote.remove(targets)
        } else {
          for path in targets { try Task.checkCancellation(); try await moveToTrash(path) }
        }
      }
    } catch { await c.app.showError(error) }
    c.pane.marks.clear()
    await c.workspace.reloadAll()
  }
}

// ---- Paste（C/M で選んだ項目の貼り付け） ----

private func withPasteErrors(_ c: CommandContext, _ move: Bool, _ body: (_ conflicts: Conflicts, _ errors: inout [String]) async throws -> String?) async throws -> String? {
  let conflicts = Conflicts { path in await askConflict(c.app, path) }
  var errors: [String] = []
  var first: String?
  do {
    first = try await c.app.withProgress(move ? tr("paste.moving") : tr("paste.copying")) { try await body(conflicts, &errors) }
  } catch is PlanCancelled {
  } catch is CancellationError {
    c.app.showStatus(tr("dialogs.aborted"))
    return first
  }
  if !errors.isEmpty { await c.app.showError(errors.joined(separator: "\n")) }
  return first
}

private func pastePaths(
  _ c: CommandContext, paths: [String], move: Bool, context: PathContext, dest: String,
  existingNames: () async throws -> Set<String>, display: (String) -> String,
  replace: (String) async throws -> Void, moveItem: (String, String) async throws -> Void, copyItem: (String, String) async throws -> Void
) async throws -> String? {
  try await withPasteErrors(c, move) { conflicts, errors in
    var first: String?
    var existing = try await existingNames()
    for from in paths {
      try Task.checkCancellation()
      let name = context.basename(from)
      if move && context.equals(context.dirname(from), dest) { continue }
      if context.equals(from, dest) || context.isWithin(from, dest) {
        errors.append(tr(move ? "paste.cannot_move_into_itself" : "paste.cannot_copy_into_itself", ["name": name]))
        continue
      }
      var target = name, replaced: String?
      if existing.contains(name) {
        let destPath = context.join(dest, name)
        switch try await conflicts.ask(display(destPath)) {
        case .skip: continue
        case .overwrite:
          if context.equals(from, destPath) { continue }
          replaced = destPath
        case .rename: target = uniqueName(name, existing)
        }
      }
      do {
        if let replaced { try await replace(replaced) }
        let to = context.join(dest, target)
        if move { try await moveItem(from, to) } else { try await copyItem(from, to) }
        existing.insert(target)
        first = first ?? target
      } catch { errors.append("\(name): \(errorMessage(error))") }
    }
    return first
  }
}

func pasteLocalPaths(_ c: CommandContext, _ paths: [String], move: Bool) async throws -> String? {
  let dir = (c.pane as! LocalPane).dir
  return try await pastePaths(
    c, paths: paths, move: move, context: p, dest: dir, existingNames: { try await dirNames(dir) },
    display: { $0 }, replace: moveToTrash, moveItem: movePath, copyItem: copyPath)
}

final class PasteCommand: Command {
  init(_ perform: @escaping (CommandContext, Clip) async throws -> String??) { self.perform = perform }
  /// 外側 nil = 受け付けない / チェック失敗（ステータス表示済み）、内側 String? = フォーカスする名前。
  private let perform: (CommandContext, Clip) async throws -> String??
  override var writes: Bool { true }

  override func run(_ c: CommandContext) async {
    guard let clip = c.workspace.clip else { return }
    let focus: String?
    do {
      guard let accepted = try await perform(c, clip) else { return }
      focus = accepted
    } catch { await c.app.showError(error); return }
    if clip.move { c.workspace.clip = nil }
    await c.pane.load(focus: focus)
  }
}

func LocalPaste() -> Command {
  PasteCommand { c, clip in
    guard case let .local(paths) = clip.source else { c.app.showStatus(tr("paste.use_transfer")); return nil }
    return .some(try await pasteLocalPaths(c, paths, move: clip.move))
  }
}

func SshPaste() -> Command {
  PasteCommand { c, clip in
    guard case let .remote(ssh, paths) = clip.source else { c.app.showStatus(tr("paste.use_transfer")); return nil }
    let pane = c.pane as! RemotePane
    guard ssh === pane.ssh else { c.app.showStatus(tr("paste.other_connection")); return nil }
    let focus = try await pastePaths(
      c, paths: paths, move: clip.move, context: .posix, dest: pane.dir, existingNames: { pane.names },
      display: { "\(ssh.host):\($0)" }, replace: { try await ssh.remove([$0]) }, moveItem: ssh.move, copyItem: ssh.copy)
    return .some(focus)
  }
}

func DrivePaste() -> Command {
  PasteCommand { c, clip in
    guard case let .drive(items) = clip.source else { c.app.showStatus(tr("paste.use_transfer")); return nil }
    let pane = c.pane as! DrivePane, dest = pane.dirPath, move = clip.move
    let focus = try await withPasteErrors(c, move) { conflicts, errors in
      var first: String?
      var existing = try await pane.itemsIn(dest)
      for item in items {
        try Task.checkCancellation()
        let name = item.name
        if move && p.equals(p.dirname(item.path), dest) { continue }
        if item.isDir && (p.equals(item.path, dest) || p.isWithin(item.path, dest)) {
          errors.append(tr(move ? "paste.cannot_move_into_itself" : "paste.cannot_copy_into_itself", ["name": name]))
          continue
        }
        var target = name, replaced: String?
        if let source = existing[name] {
          let sourcePath = source.path
          switch try await conflicts.ask("Google Drive / \(await pane.displayOf(dest)) / \(name)") {
          case .skip: continue
          case .overwrite:
            if p.equals(sourcePath, item.path) { continue }
            replaced = sourcePath
          case .rename: target = uniqueName(name, Set(existing.keys))
          }
        }
        do {
          let to = try await pane.place(dest, target, isFolder: item.isDir) { to in
            if move { try await movePath(item.path, to) } else { try await copyPath(item.path, to) }
          }
          if move { pane.removeNameFile(of: item.path) } else { pane.evictLater([item.path, to]) }
          if let replaced { try await pane.trash(replaced) }
          existing[target] = item.isDir ? .dir(to) : .file(to, 0)
          first = first ?? target
        } catch { errors.append("\(name): \(errorMessage(error))") }
      }
      return first
    }
    return .some(focus)
  }
}
