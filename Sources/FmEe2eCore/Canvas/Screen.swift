import AppKit

nonisolated struct Rgb: Hashable, Sendable {
  init(_ value: Int) { self.value = value }
  let value: Int

  var r: Int { (value >> 16) & 0xff }
  var g: Int { (value >> 8) & 0xff }
  var b: Int { value & 0xff }

  func mix(_ other: Rgb, _ t: Double) -> Rgb {
    func ch(_ a: Int, _ b: Int) -> Int { Int((Double(a) + Double(b - a) * t).rounded()) }
    return Rgb((ch(r, other.r) << 16) | (ch(g, other.g) << 8) | ch(b, other.b))
  }

  func withOpacity(_ opacity: Double) -> Rgb {
    value < 0 ? self : Rgb((value & 0xFFFFFF) | Int(((1 - opacity) * 255).rounded()) << 24)
  }

  var opacity: Double { value < 0 ? 1 : 1 - Double((value >> 24) & 0xff) / 255 }
  var opaque: Rgb { value < 0 ? self : Rgb(value & 0xFFFFFF) }
  static let defaultForeground = Rgb(-1)
  static let defaultBackground = Rgb(-2)
}

nonisolated enum Palette {
  private static var c: ThemeColors { Theme.active.colors }
  static var background: Rgb { c.background }
  static var surface: Rgb { c.surface }
  static var surfaceHigh: Rgb { c.surfaceHigh }
  static var outline: Rgb { c.outline }
  static var text: Rgb { c.text }
  static var muted: Rgb { c.muted }
  static var lime: Rgb { c.lime }
  static var yellowGreen: Rgb { c.yellowGreen }
  static var purple: Rgb { c.purple }
  static var purpleDeep: Rgb { c.purpleDeep }
  static var green: Rgb { c.green }
  static var greenDeep: Rgb { c.greenDeep }
  static var error: Rgb { c.error }
  static var red: Rgb { c.red }
  static var cyan: Rgb { c.cyan }
  static var orange: Rgb { c.orange }
  static var yellow: Rgb { c.yellow }
  static var greenDark: Rgb { c.greenDark }
  static var orangeDark: Rgb { c.orangeDark }
  static var cyanDark: Rgb { c.cyanDark }
  static var addedLine: Rgb { c.addedLine }
  static var removedLine: Rgb { c.removedLine }
  static var selected: Rgb { c.selected }
  static var location: Rgb { c.location }
  static var statusbar: Rgb { c.statusbar }
  static var directory: Rgb { c.directory }
  static var executable: Rgb { c.executable }
  static var hidden: Rgb { c.hidden }
  static var marked: Rgb { c.marked }
  static var symlink: Rgb { c.symlink }
  static var diffAdded: Rgb { c.diffAdded }
  static var diffRemoved: Rgb { c.diffRemoved }
  static var findMatch: Rgb { c.findMatch }
}

nonisolated struct Style: Hashable, Sendable {
  init(fg: Rgb = Palette.text, bg: Rgb = Palette.background, bold: Bool = false, underline: Bool = false, link: String? = nil) {
    self.fg = fg; self.bg = bg; self.bold = bold; self.underline = underline; self.link = link
  }

  var fg: Rgb, bg: Rgb, bold: Bool, underline: Bool, link: String?

  func copyWith(fg: Rgb? = nil, bg: Rgb? = nil, bold: Bool? = nil, underline: Bool? = nil, link: String? = nil) -> Style {
    Style(fg: fg ?? self.fg, bg: bg ?? self.bg, bold: bold ?? self.bold, underline: underline ?? self.underline, link: link ?? self.link)
  }

  func withLink(_ link: String?) -> Style { Style(fg: fg, bg: bg, bold: bold, underline: underline, link: link) }
}

private nonisolated struct Cell: Equatable {
  var text: String
  var style: Style
  var clear = false

  static func == (a: Cell, b: Cell) -> Bool {
    a.style == b.style && a.clear == b.clear && a.text.unicodeScalars.elementsEqual(b.text.unicodeScalars)
  }
}

protocol GridSizer: AnyObject {
  func gridSize(_ width: Int, _ height: Int, from: ThemeKey, to: ThemeKey) -> (Int, Int)
}

protocol SelectionSource: AnyObject {
  var lineCount: Int { get }
  var firstVisibleLine: Int { get }
  func lineCells(_ line: Int) -> (cells: [String], continues: Bool)
  func scrollLines(_ delta: Int)
}

final class ScreenLayer {
  init(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ screen: Screen, selection: SelectionSource?, framed: Bool, fill: Rgb?, dim: Double = 0) {
    self.x = x; self.y = y; self.w = w; self.h = h; self.screen = screen
    self.selection = selection; self.framed = framed; self.fill = fill; self.dim = dim
  }

  let x: Int, y: Int, w: Int, h: Int
  let screen: Screen
  let framed: Bool, fill: Rgb?, dim: Double
  private(set) weak var selection: SelectionSource?
}

struct ScreenImage {
  init(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ image: NSImage, badge: String? = nil) {
    self.x = x; self.y = y; self.w = w; self.h = h; self.image = image; self.badge = badge
  }
  let x: Int, y: Int, w: Int, h: Int, image: NSImage, badge: String?
}

/// 1画面分のセル格子描画バッファ。GridView が描き、どこからでも範囲選択コピーできる。
final class Screen {
  init(_ width: Int, _ height: Int, theme: ThemeKey = .window, sizer: GridSizer? = nil, clear: Bool = false) {
    self.width = width; self.height = height; self.theme = theme; self.sizer = sizer; self.clear = clear
    cells = Array(repeating: Cell(text: " ", style: Style(), clear: clear), count: max(0, width * height))
  }

  let width: Int, height: Int, theme: ThemeKey, sizer: GridSizer?, clear: Bool
  private var cells: [Cell]
  var cursor: (x: Int, y: Int)?
  var images: [ScreenImage] = []
  private(set) var layers: [ScreenLayer] = []
  var filesAt: ((Int, Int) -> [String]?)?
  var fileDrop: (([String]) async -> Void)?
  /// タイトルバーと同様にマウスドラッグでウインドウを動かす領域か。
  var dragsWindow = false

  func clearFileTargets() { filesAt = nil; fileDrop = nil }
  private func index(_ x: Int, _ y: Int) -> Int { y * width + x }

  func cell(_ x: Int, _ y: Int) -> (text: String, style: Style)? {
    let c = cells[index(x, y)]
    return c.clear ? nil : (c.text, c.style)
  }

  func layer(
    _ x: Int, _ y: Int, _ w: Int, _ h: Int, theme: ThemeKey, clear: Bool = false,
    selection: SelectionSource? = nil, framed: Bool = false, fill: Rgb? = nil, dim: Double = 0,
    dragsWindow: Bool = false, _ draw: (Screen) -> Void
  ) {
    let w = max(0, min(w, width - x)), h = max(0, min(h, height - y))
    let previous = Theme.active
    Theme.active = Appearance.current.theme(theme)
    defer { Theme.active = previous }
    let (columns, rows) = sizer?.gridSize(w, h, from: self.theme, to: theme) ?? (w, h)
    let sub = Screen(max(0, columns), max(0, rows), theme: theme, sizer: sizer, clear: clear)
    sub.dragsWindow = dragsWindow
    draw(sub)
    layers.append(ScreenLayer(x, y, w, h, sub, selection: selection, framed: framed, fill: fill, dim: dim))
  }

  func removeCursors() { cursor = nil; for l in layers { l.screen.removeCursors() } }
  func removeImages() { images = []; for l in layers { l.screen.removeImages() } }

  private func put(_ col: Int, _ y: Int, _ text: String, _ style: Style, _ w: Int) {
    if col > 0 && cells[index(col, y)].text.isEmpty { cells[index(col - 1, y)].text = " " }
    cells[index(col, y)] = Cell(text: text, style: style)
    if w == 2 && col + 1 < width { cells[index(col + 1, y)] = Cell(text: "", style: style) }
    let next = col + w
    if next < width && cells[index(next, y)].text.isEmpty { cells[index(next, y)].text = " " }
  }

  func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ style: Style, _ ch: String = " ") {
    guard max(0, y) < min(height, y + h), max(0, x) < min(width, x + w) else { return }
    for row in max(0, y)..<min(height, y + h) {
      for col in max(0, x)..<min(width, x + w) { put(col, row, ch, style, 1) }
    }
  }

  @discardableResult
  func text(_ x: Int, _ y: Int, _ s: String, _ style: Style, maxWidth: Int? = nil) -> Int {
    guard y >= 0, y < height else { return 0 }
    let limit = maxWidth.map { min(max(x + $0, 0), width) } ?? width
    var col = x
    for cell in FmEe2eCore.cells(s) {
      let w = cellWidth(cell)
      if col + w > limit { break }
      if col >= 0 { put(col, y, cell, style, w) }
      col += w
    }
    return col - x
  }

  @discardableResult
  func gradientText(_ x: Int, _ y: Int, _ s: String, _ colors: [Rgb], _ style: Style) -> Int {
    let list = FmEe2eCore.cells(s)
    var col = x
    for i in 0..<list.count {
      let t = list.count < 2 ? 0.0 : Double(i) / Double(list.count - 1) * Double(colors.count - 1)
      let idx = min(max(Int(t.rounded(.down)), 0), max(colors.count - 2, 0))
      let color = colors.count == 1 ? colors[0] : colors[idx].mix(colors[idx + 1], t - Double(idx))
      col += text(col, y, list[i], style.copyWith(fg: color))
    }
    return col - x
  }

  func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ style: Style, title: String? = nil, titleStyle: Style? = nil) {
    guard w >= 2, h >= 2 else { return }
    let line = String(repeating: "─", count: w - 2)
    text(x, y, "╭\(line)╮", style)
    for row in (y + 1)..<(y + h - 1) { text(x, row, "│", style); text(x + w - 1, row, "│", style) }
    text(x, y + h - 1, "╰\(line)╯", style)
    if let title { text(x + 2, y, " \(truncate(title, w - 6)) ", titleStyle ?? style, maxWidth: w - 4) }
  }
}
