import AppKit

/// キー入力。NSEvent やテストから直接組み立てる型付きのイベント。
struct Key: Hashable, CustomStringConvertible {
  enum Kind: Hashable { case special(String), char(String), ctrl(String), paste(String) }

  let kind: Kind
  let shift: Bool
  private init(_ kind: Kind, shift: Bool = false) { self.kind = kind; self.shift = shift }

  static func named(_ name: String, shift: Bool = false) -> Key { Key(.special(name), shift: shift) }
  static func char(_ char: String) -> Key { Key(.char(char)) }
  static func ctrl(_ ctrl: String) -> Key { Key(.ctrl(ctrl.lowercased())) }
  static func paste(_ paste: String) -> Key { Key(.paste(paste)) }
  static func function(_ number: Int, shift: Bool = false) -> Key { Key.named("f\(number)", shift: shift) }

  static let enter = Key.named("enter"), escape = Key.named("escape"), tab = Key.named("tab"), backTab = Key.named("backTab")
  static let backspace = Key.named("backspace"), delete = Key.named("delete")
  static let up = Key.named("up"), down = Key.named("down"), left = Key.named("left"), right = Key.named("right")
  static let home = Key.named("home"), end = Key.named("end"), pageUp = Key.named("pageUp"), pageDown = Key.named("pageDown")
  static let selectAll = Key.named("selectAll")

  var name: String {
    switch kind {
    case let .special(name): name
    case .char: "char"
    case .ctrl: "ctrl"
    case .paste: "paste"
    }
  }

  var char: String? { if case let .char(v) = kind { return v } else { return nil } }
  var ctrl: String? { if case let .ctrl(v) = kind { return v } else { return nil } }
  var paste: String? { if case let .paste(v) = kind { return v } else { return nil } }
  var isChar: Bool { char != nil }

  func isLetter(_ letter: String) -> Bool { char?.lowercased() == letter.lowercased() }

  var normalized: Key {
    switch kind {
    case let .char(c): Key(.char(c.lowercased()))
    case let .ctrl(c): Key(.ctrl(c.lowercased()))
    case let .special(n): Key(.special(n), shift: shift)
    case .paste: self
    }
  }

  var description: String { char ?? (ctrl.map { "Ctrl+\($0)" } ?? (shift ? "Shift+\(name)" : name)) }
}

/// 組み込み端末（TerminalModal）が稼働している間の PTY 入力の受け口。
struct TerminalSink {
  let terminal: ShellTerminal
  let write: ([UInt8]) -> Void
}

/// 見た目ごとの文字と、セルの大きさ。
final class FontSet {
  init(_ spec: FontSpec, zoom: Double) {
    let size = CGFloat(spec.size * zoom)
    regular = spec.family.flatMap { NSFont(name: $0, size: size) } ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    let converted = NSFontManager.shared.convert(regular, toHaveTrait: .boldFontMask)
    bold = converted == regular ? .monospacedSystemFont(ofSize: size, weight: .bold) : converted
    monospaced = regular.isFixedPitch
    cellWidth = ("M" as NSString).size(withAttributes: [.font: regular]).width
    ascent = CTFontGetAscent(regular)
    cellHeight = (ascent + CTFontGetDescent(regular) + max(0, CTFontGetLeading(regular))).rounded(.up)
    let twoCells = cellWidth * 2
    func fitted(_ name: String, _ fallback: NSFont) -> NSFont {
      guard let base = NSFont(name: name, size: size) else { return fallback }
      let advance = ("あ" as NSString).size(withAttributes: [.font: base]).width
      return NSFont(name: name, size: min(size * 1.3, size * twoCells * 0.96 / advance)) ?? fallback
    }
    wide = fitted("HiraginoSans-W3", regular)
    wideBold = fitted("HiraginoSans-W6", bold)
  }

  let regular: NSFont, bold: NSFont, wide: NSFont, wideBold: NSFont
  let monospaced: Bool
  let cellWidth: CGFloat, cellHeight: CGFloat, ascent: CGFloat
}

/// セル格子キャンバス（GridView）と画面描画・キー入力をつなぐホスト。
final class CanvasHost: GridSizer {
  var onKey: ((Key) -> Void)?
  var onResize: (() -> Void)?
  var onShiftChange: (() -> Void)?
  private var fontSets: [ThemeKey: FontSet] = [:]
  private(set) var shiftHeld = false
  weak var view: GridView?
  private(set) var screen: Screen?
  var terminalSink: TerminalSink?
  var focusedField: (() -> InputField?)?

  func setShiftHeld(_ held: Bool) {
    guard held != shiftHeld else { return }
    shiftHeld = held
    onShiftChange?()
  }

  func sendKey(_ key: Key) { onKey?(key) }
  func activateWindow() { view?.window?.makeKeyAndOrderFront(nil) }

  var zoom = 1.0 {
    didSet { fontSets.removeAll(); view?.fontsChanged() }
  }

  var width: Int { view?.columns ?? 80 }
  var height: Int { view?.rows ?? 24 }
  var sizer: GridSizer? { view == nil ? nil : self }

  func appearanceChanged() { fontSets.removeAll(); view?.appearanceChanged() }

  func fonts(_ key: ThemeKey) -> FontSet {
    if let found = fontSets[key] { return found }
    let made = FontSet(Appearance.current.theme(key).font, zoom: zoom)
    fontSets[key] = made
    return made
  }

  func gridSize(_ width: Int, _ height: Int, from: ThemeKey, to: ThemeKey) -> (Int, Int) {
    let outer = fonts(from), inner = fonts(to)
    return (
      Int((CGFloat(width) * outer.cellWidth / inner.cellWidth + 0.001).rounded(.down)),
      Int((CGFloat(height) * outer.cellHeight / inner.cellHeight + 0.001).rounded(.down))
    )
  }

  func present(_ screen: Screen) { self.screen = screen; view?.needsDisplay = true }
  func resized() { onResize?() }
}
