import Foundation

/// [primary] が今のペイン状態で使えればそちらを、使えなければ [fallback] を実行するコマンド（F・F9 の Format / Find 切り替え用）。
final class ConditionalCommand: Command {
  init(_ primary: Command, otherwise fallback: Command) {
    self.primary = primary
    self.fallback = fallback
  }

  let primary: Command
  let fallback: Command

  private func chosen(in pane: Pane) -> Command {
    if !(primary.writes && pane.readOnly) && primary.available(pane) {
      return primary
    }
    return fallback
  }

  override var needsReady: Bool { false }

  override func label(in pane: Pane) -> String {
    chosen(in: pane).label(in: pane)
  }

  override func available(_ pane: Pane) -> Bool {
    let cmd = chosen(in: pane)
    return !(cmd.writes && pane.readOnly) && cmd.available(pane)
  }

  override func run(_ c: CommandContext) async {
    await runCommand(chosen(in: c.pane), c.workspace)
  }
}

/// クロージャで定義できる軽量コマンド。
final class BlockCommand: Command {
  init(
    _ label: String = "",
    writes: Bool = false,
    needsReady: Bool = false,
    available: @escaping (Pane) -> Bool = { _ in true },
    body: @escaping (CommandContext) async -> Void
  ) {
    text = label
    isWrite = writes
    requiresReady = needsReady
    predicate = available
    self.body = body
  }

  private let text: String
  private let isWrite: Bool
  private let requiresReady: Bool
  private let predicate: (Pane) -> Bool
  private let body: (CommandContext) async -> Void

  override var label: String { text }
  override var writes: Bool { isWrite }
  override var needsReady: Bool { requiresReady }
  override func available(_ pane: Pane) -> Bool { predicate(pane) }
  override func run(_ c: CommandContext) async { await body(c) }
}

/// キーに割り当てる1つの動作。非同期の [Command] か、その場で完結する同期処理。
struct KeyBinding {
  enum Kind {
    case command(Command)
    case immediate((_ pane: Pane, _ workspace: Workspace) -> Void)
  }

  let kind: Kind
  private let labelProvider: (Pane) -> String
  let highlight: String
  private let isAvailable: (Pane) -> Bool

  init(
    command: Command,
    label: String = "",
    highlight: String = "",
    available: @escaping (Pane) -> Bool = { _ in true }
  ) {
    kind = .command(command)
    labelProvider = { pane in
      let dynamic = command.label(in: pane)
      return dynamic.isEmpty ? label : dynamic
    }
    self.highlight = highlight
    isAvailable = available
  }

  init(
    label: @escaping (Pane) -> String,
    highlight: String = "",
    available: @escaping (Pane) -> Bool = { _ in true },
    action: @escaping (_ pane: Pane, _ workspace: Workspace) -> Void
  ) {
    kind = .immediate(action)
    labelProvider = label
    self.highlight = highlight
    isAvailable = available
  }

  init(
    label: String = "",
    highlight: String = "",
    available: @escaping (Pane) -> Bool = { _ in true },
    action: @escaping (_ pane: Pane, _ workspace: Workspace) -> Void
  ) {
    self.init(label: { _ in label }, highlight: highlight, available: available, action: action)
  }

  var command: Command? {
    if case let .command(cmd) = kind { return cmd }
    return nil
  }

  func label(in pane: Pane) -> String {
    labelProvider(pane)
  }

  func available(in pane: Pane) -> Bool {
    guard isAvailable(pane) else { return false }
    if let cmd = command {
      if cmd.writes && pane.readOnly {
        return false
      }
      return cmd.available(pane)
    }
    return true
  }
}

/// ペイン階層（基底ペイン → 左右ペイン → 個別ペイン／表示モード）が積み上げるキーマップ。
/// 上位層が同じキーに再登録すると親の割り当てを上書きし、clear() でモード専用マップに切り替えられる。
struct KeyMap {
  private var bindings: [Key: KeyBinding] = [:]

  init() {}

  mutating func clear() {
    bindings.removeAll()
  }

  mutating func bind(_ keys: [Key], _ binding: KeyBinding) {
    for key in keys {
      bindings[key] = binding
    }
  }

  mutating func bind(
    _ keys: Key...,
    command: Command,
    label: String = "",
    highlight: String = "",
    available: @escaping (Pane) -> Bool = { _ in true }
  ) {
    bind(keys, KeyBinding(command: command, label: label, highlight: highlight, available: available))
  }

  mutating func bind(
    _ keys: Key...,
    label: String = "",
    highlight: String = "",
    available: @escaping (Pane) -> Bool = { _ in true },
    action: @escaping (_ pane: Pane, _ workspace: Workspace) -> Void
  ) {
    bind(keys, KeyBinding(label: label, highlight: highlight, available: available, action: action))
  }

  mutating func bindDynamic(
    _ keys: Key...,
    label: @escaping (Pane) -> String,
    highlight: String = "",
    available: @escaping (Pane) -> Bool = { _ in true },
    action: @escaping (_ pane: Pane, _ workspace: Workspace) -> Void
  ) {
    bind(keys, KeyBinding(label: label, highlight: highlight, available: available, action: action))
  }

  mutating func unbind(_ keys: Key...) {
    for key in keys {
      bindings.removeValue(forKey: key)
    }
  }

  /// シェル（S）と、それに連動するブックマーク（B・Shift+F6）をまとめて載せる。
  mutating func bindShell(_ shell: ShellCommand, in workspace: Workspace) {
    let available: (Pane) -> Bool = { [weak workspace] pane in
      guard let workspace else { return false }
      return shell.available(CommandContext(workspace, pane, []))
    }
    bind(.char("s"), command: shell, label: "Shell", highlight: "S", available: available)
    bind(.char("b"), .function(6, shift: true), command: BookmarksCommand(shell), label: "Bookmark", highlight: "B", available: available)
  }

  /// クリップボード選択（C/F2 コピー・M/F3 移動）を載せる。
  mutating func bindClip() {
    bind(.char("c"), .function(2), label: "Copy", highlight: "C", available: { $0.canClip }) { _, w in
      w.setClip(move: false)
    }
    bind(.char("m"), .function(3), label: "Move", highlight: "M", available: { $0.canClip }) { _, w in
      w.setClip(move: true)
    }
  }

  /// タイル表示切替（Ctrl+T・Shift+F3）とプレビュー切替（V・Shift+F4）を載せる。
  mutating func bindTileAndPreview(in workspace: Workspace) {
    bindDynamic(.ctrl("t"), .function(3, shift: true), label: { "Tile [\($0.tiled ? "On" : "Off")]" }, available: { $0.canTile }) { pane, _ in
      pane.toggleTiles()
    }
    bindDynamic(.char("v"), .function(4, shift: true), label: { [weak workspace] _ in
      "View [\((workspace?.previewOn ?? false) ? "On" : "Off")]"
    }, highlight: "V") { _, w in
      w.previewOn.toggle()
    }
  }

  func resolve(_ key: Key, in pane: Pane) -> KeyBinding? {
    guard let binding = bindings[key] ?? bindings[key.normalized], binding.available(in: pane) else {
      return nil
    }
    return binding
  }

  func canPress(_ key: Key, in pane: Pane) -> Bool {
    resolve(key, in: pane) != nil
  }

  func label(for key: Key, in pane: Pane, fallback: String) -> String {
    guard let binding = bindings[key] ?? bindings[key.normalized] else { return fallback }
    let text = binding.label(in: pane)
    return text.isEmpty ? fallback : text
  }

  /// F1〜F12（または Shift+F1〜F12）の12枠の表示を導出する。
  func functionKeySlots(in pane: Pane, shifted: Bool) -> [(String, String)?] {
    (1...12).map { number in
      let key = Key.function(number, shift: shifted)
      guard let binding = resolve(key, in: pane) else { return nil }
      let text = binding.label(in: pane)
      return text.isEmpty ? nil : (text, binding.highlight)
    }
  }
}
