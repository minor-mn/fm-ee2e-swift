func wrap(_ text: String, _ width: Int) -> [String] {
  var lines: [String] = []
  for paragraph in text.components(separatedBy: "\n") {
    var line = "", used = 0
    for cell in cells(paragraph) {
      let w = cellWidth(cell)
      if used + w > width { lines.append(line); line = ""; used = 0 }
      line += cell; used += w
    }
    lines.append(line)
  }
  return lines
}

final class MessageDialog: Modal {
  init(_ title: String, _ message: String, _ close: @escaping (()) -> Void, accent: Rgb = Palette.purple, maxWidth: Int = 68) {
    self.message = message; self.close = close; self.maxWidth = maxWidth
    super.init(title, accent: accent)
  }

  let message: String, close: (()) -> Void, maxWidth: Int
  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, maxWidth) }
  override func bodyHeight(_ innerWidth: Int) -> Int { wrap(message, innerWidth).count + 1 }
  override var hints: [(String, String)] { [("Enter", tr("dialogs.hint.close"))] }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let lines = wrap(message, innerWidth)
    for i in 0..<min(lines.count, max(bodyRows, 0)) { screen.text(x, y + i, lines[i], background) }
  }

  override func handleKey(_ key: Key) {
    if key.name == "enter" || key.name == "escape" || key.char == " " { close(()) }
  }
}

final class ConfirmDialog: Modal {
  init(_ title: String, _ message: String, _ yesLabel: String, _ close: @escaping (Bool) -> Void, accent: Rgb = Palette.purple, maxWidth: Int = 68, showHints: Bool = true) {
    self.message = message; self.yesLabel = yesLabel; self.close = close; self.maxWidth = maxWidth; self.showHints = showHints
    super.init(title, accent: accent)
  }

  let message: String, yesLabel: String, close: (Bool) -> Void, maxWidth: Int, showHints: Bool
  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, maxWidth) }
  override func bodyHeight(_ innerWidth: Int) -> Int { wrap(message, innerWidth).count + (showHints ? 1 : 0) }
  override var hints: [(String, String)] { showHints ? [("Y", yesLabel), ("N", tr("dialogs.cancel"))] : [] }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let lines = wrap(message, innerWidth)
    for i in 0..<min(lines.count, max(bodyRows, 0)) { screen.text(x, y + i, lines[i], background) }
  }

  override func handleKey(_ key: Key) {
    if key.isLetter("y") || key.name == "enter" { close(true) }
    else if key.isLetter("n") || key.name == "escape" { close(false) }
  }
}

/// 入力欄。[rows] が 2 以上なら幅で折り返して複数行で表示する。
final class InputField {
  init(initial: String = "", masked: Bool = false, allowNewlines: Bool = false, selectStem: Bool = false, rows: Int = 1) {
    self.masked = masked; self.allowNewlines = allowNewlines; self.rows = max(1, rows); original = initial
    cellList = Self.fieldCells(initial, allowNewlines: allowNewlines)
    cursor = cellList.count
    if selectStem {
      if let dot = initial.lastIndex(of: "."), dot != initial.startIndex { cursor = cells(String(initial[..<dot])).count }
      anchor = cursor > 0 ? 0 : nil
    }
  }

  let masked: Bool, allowNewlines: Bool, rows: Int
  private let original: String
  private var cellList: [String]
  private(set) var cursor: Int
  private var anchor: Int?
  private var edited = false
  private var scroll = 0
  private var rowScroll = 0

  var selection: Range<Int>? {
    guard let anchor, anchor != cursor else { return nil }
    return min(anchor, cursor)..<max(anchor, cursor)
  }

  var selectedText: String? { masked ? nil : selection.map { cellList[$0].joined() } }
  var value: String { edited ? cellList.joined() : original }
  var isEdited: Bool { edited }
  var beforeCursor: String { cellList[0..<cursor].joined() }
  var afterCursor: String { cellList[cursor...].joined() }

  func clear() { set("") }
  func set(_ text: String) { setAround(text, "") }
  func selectAll() { anchor = 0; cursor = cellList.count }

  private static func fieldCells(_ text: String, allowNewlines: Bool) -> [String] {
    var result: [String] = []
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    for (i, line) in normalized.components(separatedBy: "\n").enumerated() {
      if i > 0 { result.append(allowNewlines ? "\n" : " ") }
      result.append(contentsOf: cells(line))
    }
    return result
  }

  func setAround(_ before: String, _ after: String) {
    let head = Self.fieldCells(before, allowNewlines: allowNewlines)
    cellList = head + Self.fieldCells(after, allowNewlines: allowNewlines)
    cursor = head.count; anchor = nil; edited = true
  }

  @discardableResult
  private func deleteSelection() -> Bool {
    guard let selection else { anchor = nil; return false }
    cellList.removeSubrange(selection)
    cursor = selection.lowerBound; anchor = nil; edited = true
    return true
  }

  private func move(to: Int, extend: Bool) {
    if extend { if anchor == nil { anchor = cursor } } else { anchor = nil }
    cursor = min(max(to, 0), cellList.count)
  }

  private func insert(_ text: String) {
    deleteSelection()
    let inserted = Self.fieldCells(text, allowNewlines: allowNewlines)
    cellList.insert(contentsOf: inserted, at: cursor)
    cursor += inserted.count
    edited = true
  }

  @discardableResult
  func handleKey(_ key: Key) -> Bool {
    if let ch = key.char { insert(ch); return true }
    if let paste = key.paste { insert(paste); return true }
    switch key.name == "ctrl" ? "ctrl+\(key.ctrl!)" : key.name {
    case "enter" where key.shift && allowNewlines:
      insert("\n")
    case "left", "ctrl+b":
      if !key.shift, let selection { move(to: selection.lowerBound, extend: false) } else { move(to: cursor - 1, extend: key.shift) }
    case "right", "ctrl+f":
      if !key.shift, let selection { move(to: selection.upperBound, extend: false) } else { move(to: cursor + 1, extend: key.shift) }
    case "home", "ctrl+a": move(to: 0, extend: key.shift)
    case "end", "ctrl+e": move(to: cellList.count, extend: key.shift)
    case "selectAll": selectAll()
    case "backspace", "ctrl+h":
      edited = true
      if !deleteSelection() && cursor > 0 { cursor -= 1; cellList.remove(at: cursor) }
    case "delete", "ctrl+d":
      edited = true
      if !deleteSelection() && cursor < cellList.count { cellList.remove(at: cursor) }
    case "ctrl+u":
      edited = true; anchor = nil; cellList.removeSubrange(0..<cursor); cursor = 0
    case "ctrl+k":
      edited = true; anchor = nil; cellList.removeSubrange(cursor..<cellList.count)
    default: return false
    }
    return true
  }

  private func layoutRows(_ width: Int) -> (lines: [[(index: Int, text: String, x: Int)]], cursorX: Int, cursorRow: Int) {
    let limit = max(width, 1)
    var lines: [[(index: Int, text: String, x: Int)]] = [[]]
    var col = 0
    var cursorPos: (Int, Int)?
    for (i, raw) in cellList.enumerated() {
      if raw == "\n" {
        if i == cursor { cursorPos = (col, lines.count - 1) }
        lines.append([])
        col = 0
        continue
      }
      let shown = masked ? "•" : raw
      let w = textWidth(shown)
      if col > 0 && col + w > limit {
        lines.append([])
        col = 0
      }
      if i == cursor { cursorPos = (col, lines.count - 1) }
      lines[lines.count - 1].append((i, shown, col))
      col += w
    }
    if cursorPos == nil {
      if col >= limit { lines.append([]); col = 0 }
      cursorPos = (col, lines.count - 1)
    }
    return (lines, cursorPos!.0, cursorPos!.1)
  }

  func draw(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int, focused: Bool = true) {
    let style = Style(bg: Palette.background)
    screen.fill(x, y, width, rows, style)
    let sel = selection
    if rows > 1 {
      let layout = layoutRows(width)
      rowScroll = fitScroll(cursor: layout.cursorRow, scroll: rowScroll, length: layout.lines.count, rows: rows)
      for r in 0..<min(rows, layout.lines.count - rowScroll) {
        for cell in layout.lines[rowScroll + r] {
          screen.text(x + cell.x, y + r, cell.text, (sel?.contains(cell.index) ?? false) ? style.copyWith(bg: Palette.selected) : style)
        }
      }
      if focused { screen.cursor = (x + layout.cursorX, y + layout.cursorRow - rowScroll) }
      return
    }
    let shown = cellList.map { masked ? "•" : ($0 == "\n" ? "⏎" : $0) }
    let room = max(width - 1, 1)
    scroll = min(scroll, cursor, shown.count)
    while scroll < cursor && textWidth(shown[scroll..<cursor].joined()) > room { scroll += 1 }
    while scroll > 0 && textWidth(shown[(scroll - 1)...].joined()) <= room { scroll -= 1 }
    var col = x
    for i in scroll..<shown.count {
      let w = textWidth(shown[i])
      if col + w > x + width { break }
      col += screen.text(col, y, shown[i], (sel?.contains(i) ?? false) ? style.copyWith(bg: Palette.selected) : style)
    }
    if focused { screen.cursor = (x + textWidth(shown[scroll..<cursor].joined()), y) }
  }
}

typealias Completer = (String) async throws -> (String, [String])?

final class InputDialog: Modal {
  init(
    _ title: String, _ close: @escaping (String?) -> Void, message: String? = nil, initial: String = "",
    masked: Bool = false, allowNewlines: Bool = false, selectStem: Bool = false, rows: Int = 1, validate: ((String) -> String?)? = nil,
    history: [String] = [], complete: Completer? = nil, onChange: (() -> Void)? = nil,
    ctrlEnter: String? = nil, width: Int? = nil, accent: Rgb = Palette.purple
  ) {
    self.close = close; self.ctrlEnter = ctrlEnter; self.width = width; self.message = message
    self.validate = validate; self.history = history; self.complete = complete; self.onChange = onChange
    field = InputField(initial: initial, masked: masked, allowNewlines: allowNewlines, selectStem: selectStem, rows: rows)
    historyIndex = history.count
    super.init(title, accent: accent)
  }

  let complete: Completer?, onChange: (() -> Void)?, message: String?, field: InputField
  let ctrlEnter: String?, width: Int?, history: [String], validate: ((String) -> String?)?, close: (String?) -> Void
  private var candidates: [String] = []
  private static let maxCandidateLines = 6
  static let defaultWidth = 100
  private(set) var ctrlEntered = false
  private var historyIndex: Int
  private var searchPrefix: String?
  private var draft = ""
  private var error: String?

  override var focusedField: InputField? { field }
  private func messageLines(_ width: Int) -> [String] { message.map { wrap($0, width) } ?? [] }

  private func candidateLines(_ width: Int) -> [String] {
    var lines: [String] = [], line = ""
    for (i, item) in candidates.enumerated() {
      let next = line.isEmpty ? item : "\(line)  \(item)"
      if textWidth(next) <= width || line.isEmpty { line = next; continue }
      lines.append(line)
      line = item
      if lines.count == Self.maxCandidateLines - 1 {
        lines.append(truncate("\(item)  " + tr("dialogs.more_candidates", ["count": candidates.count - i - 1]), width))
        return lines
      }
    }
    if !line.isEmpty { lines.append(truncate(line, width)) }
    return lines
  }

  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, max(width ?? Self.defaultWidth, hintsWidth + 4)) }
  override func bodyHeight(_ innerWidth: Int) -> Int { messageLines(innerWidth).count + field.rows + 1 + (error == nil ? 0 : 1) + candidateLines(innerWidth).count }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let lines = messageLines(innerWidth)
    for (i, line) in lines.enumerated() { screen.text(x, y + i, line, background.copyWith(fg: Palette.muted)) }
    var row = y + lines.count
    field.draw(screen, x, row, innerWidth)
    row += field.rows
    if let error { screen.text(x, row, truncate(error, innerWidth), background.copyWith(fg: Palette.error)); row += 1 }
    for line in candidateLines(innerWidth) { screen.text(x, row, line, background.copyWith(fg: Palette.muted)); row += 1 }
  }

  override var hints: [(String, String)] {
    [("Esc", tr("dialogs.cancel"))]
      + (complete != nil ? [("Tab", tr("dialogs.hint.complete"))] : [])
      + (!history.isEmpty ? [("↑↓", tr("dialogs.hint.history"))] : [])
      + (field.allowNewlines ? [("Shift+Enter", tr("dialogs.hint.newline"))] : [])
      + (ctrlEnter.map { [("Ctrl+Enter", $0)] } ?? [])
      + [("Enter", tr("dialogs.hint.decide"))]
  }

  override func handleKey(_ key: Key) {
    if key.name == "escape" { close(nil); return }
    if key == .ctrl("enter"), ctrlEnter != nil {
      let value = field.value
      if let err = validate?(value) { error = err }
      else { ctrlEntered = true; close(value) }
      return
    }
    if key.name == "enter" {
      if key.shift && field.allowNewlines {
        candidates = []; searchPrefix = nil; error = nil
        field.handleKey(key)
        return
      }
      let value = field.value
      if let err = validate?(value) { error = err }
      else { close(value) }
      return
    }
    if key.name == "tab", let complete {
      let before = field.beforeCursor, after = field.afterCursor
      Task {
        guard let result = try? await complete(before), field.beforeCursor == before, field.afterCursor == after else { return }
        field.setAround(result.0, after); candidates = result.1; onChange?()
      }
      return
    }
    candidates = []
    if (key.name == "up" || key.name == "down") && !history.isEmpty { searchHistory(up: key.name == "up"); return }
    searchPrefix = nil
    if field.handleKey(key) { error = nil }
  }

  private func searchHistory(up: Bool) {
    let prefix: String
    if let searchPrefix { prefix = searchPrefix }
    else {
      draft = field.value; historyIndex = history.count
      prefix = field.isEdited ? field.beforeCursor : ""; searchPrefix = prefix
    }
    var i = historyIndex
    while true {
      i += up ? -1 : 1
      if i < 0 { return }
      if i >= history.count {
        historyIndex = history.count
        if prefix.isEmpty { field.set(draft) } else { field.setAround(prefix, String(draft.dropFirst(prefix.count))) }
        return
      }
      if history[i].hasPrefix(prefix) && history[i] != field.value { break }
    }
    historyIndex = i
    if prefix.isEmpty { field.set(history[i]) } else { field.setAround(prefix, String(history[i].dropFirst(prefix.count))) }
  }
}

final class ModeDialog: Modal {
  init(_ label: String, _ mode: Int, _ close: @escaping (Int?) -> Void, isDir: Bool) {
    self.label = label; self.close = close; bits = mode & 0xfff
    special = isDir ? [(0x200, "Sticky")] : [(0x800, "SUID"), (0x400, "SGID")]
    super.init(tr("dialogs.mode.title"))
  }

  let label: String, close: (Int?) -> Void, special: [(Int, String)]
  private var bits: Int, row = 0, col = 0
  private static var rows: [String] { [tr("dialogs.mode.owner"), tr("dialogs.mode.group"), tr("dialogs.mode.other"), tr("dialogs.mode.special")] }
  private static var cols: [String] { [tr("dialogs.mode.read"), tr("dialogs.mode.write"), tr("dialogs.mode.execute")] }
  private static let labelWidth = 10

  private func bit(_ row: Int, _ col: Int) -> Int { row == 3 ? special[col].0 : 1 << (8 - row * 3 - col) }
  private func colCount(_ row: Int) -> Int { row == 3 ? special.count : 3 }

  static func symbolic(_ bits: Int) -> String {
    let rwx = Array("rwx")
    var chars: [Character] = (0...8).map { i in (bits >> (8 - i)) & 1 == 1 ? rwx[i % 3] : "-" }
    for (idx, flag, letter) in [(2, 0x800, "s"), (5, 0x400, "s"), (8, 0x200, "t")] where bits & flag != 0 {
      chars[idx] = Character(chars[idx] == "x" ? letter : letter.uppercased())
    }
    return String(chars)
  }

  override func bodyHeight(_ innerWidth: Int) -> Int { 8 }
  override var hints: [(String, String)] { [("←↑↓→", tr("dialogs.hint.move")), ("Space", tr("dialogs.hint.toggle")), ("Enter", tr("dialogs.hint.apply")), ("Esc", tr("dialogs.cancel"))] }

  private func drawCheck(_ screen: Screen, _ x: Int, _ y: Int, _ r: Int, _ c: Int) {
    drawCheckbox(screen, x, y, checked: bits & bit(r, c) != 0, selected: r == row && c == col)
  }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    screen.text(x, y, truncate(label, innerWidth), background.copyWith(bold: true))
    for c in 0..<Self.cols.count { screen.text(x + Self.labelWidth + c * 7, y + 2, Self.cols[c], background.copyWith(fg: Palette.muted)) }
    for r in 0..<3 {
      screen.text(x, y + 3 + r, Self.rows[r], background.copyWith(fg: Palette.muted))
      for c in 0..<Self.cols.count { drawCheck(screen, x + Self.labelWidth + c * 7, y + 3 + r, r, c) }
    }
    screen.text(x, y + 7, Self.rows[3], background.copyWith(fg: Palette.muted))
    var column = x + Self.labelWidth
    for c in 0..<special.count {
      drawCheck(screen, column, y + 7, 3, c)
      column += 4 + screen.text(column + 4, y + 7, special[c].1, background.copyWith(fg: Palette.muted)) + 3
    }
    let digits = String(bits, radix: 8)
    let octal = String(repeating: "0", count: max(0, (bits > 0x1ff ? 4 : 3) - digits.count)) + digits
    screen.text(x + Self.labelWidth + 21, y + 4, "\(octal)  \(Self.symbolic(bits))", background.copyWith(fg: Palette.text, bold: true))
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape": close(nil)
    case "enter": close(bits)
    case "up": row = cycled(row, by: -1, in: 4)
    case "down": row = cycled(row, by: 1, in: 4)
    case "left": col = cycled(col, by: -1, in: colCount(row))
    case "right", "tab": col = cycled(col, by: 1, in: colCount(row))
    case "char" where key.char == " ": bits ^= bit(row, col)
    default: break
    }
    col = min(max(col, 0), colCount(row) - 1)
  }
}

final class ChoiceDialog: Modal {
  init(_ title: String, _ options: [String], _ close: @escaping (Int?) -> Void, note: String? = nil, closeKey: ((Key) -> Bool)? = nil, closeAtEdges: Bool = false) {
    self.options = options; self.close = close; self.note = note; self.closeKey = closeKey; self.closeAtEdges = closeAtEdges
    index = options.firstIndex { !$0.isEmpty } ?? -1
    pageSize = options.count
    super.init(title)
  }

  let options: [String], close: (Int?) -> Void, closeKey: ((Key) -> Bool)?, closeAtEdges: Bool, note: String?
  private var index: Int, pageSize: Int

  private var pages: Int { (options.count + pageSize - 1) / max(pageSize, 1) }
  private var page: Int { index / max(pageSize, 1) }
  private func noteLines(_ innerWidth: Int) -> [String] { note.map { wrap($0, innerWidth - 1) } ?? [] }
  private func fit(_ rows: Int, _ innerWidth: Int) -> Int { max(1, min(options.count, rows - (bodyHeight(innerWidth) - options.count))) }

  override func preferredWidth(_ screen: Screen) -> Int {
    let width = max(note == nil ? 0 : 64, textWidth(title) + 8, (options.map(textWidth).max() ?? 0) + 8)
    pageSize = fit(screen.height - 6, width - 4)
    return min(screen.width - 4, max(width, hintsWidth + (status.map { textWidth($0.0) + 1 } ?? 0) + 4))
  }

  override func bodyHeight(_ innerWidth: Int) -> Int { options.count + 1 + (note == nil ? 0 : noteLines(innerWidth).count + 1) }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    pageSize = fit(bodyRows, innerWidth)
    let first = page * pageSize, shown = min(pageSize, options.count - first)
    for row in 0..<max(shown, 0) where !options[first + row].isEmpty {
      drawListRow(screen, x, y + row, innerWidth, options[first + row], selected: first + row == index)
    }
    for (i, line) in noteLines(innerWidth).enumerated() {
      screen.text(x + 1, y + pageSize + 1 + i, line, background.copyWith(fg: Palette.muted))
    }
  }

  override var hints: [(String, String)] {
    [("↑↓", tr("dialogs.hint.select"))] + (pages > 1 ? [("←→", tr("dialogs.hint.page"))] : []) + [("Enter", tr("dialogs.hint.decide")), ("Esc", tr("dialogs.cancel"))]
  }

  override var status: (String, Rgb)? { pages > 1 ? ("\(page + 1)/\(pages)", Palette.muted) : nil }

  private func selectable(_ from: Int, _ step: Int) -> Int {
    guard !options.isEmpty else { return -1 }
    var i = cycled(from, by: 0, in: options.count)
    for _ in 0..<options.count {
      if !options[i].isEmpty { return i }
      i = cycled(i, by: step, in: options.count)
    }
    return -1
  }

  private func toPage(_ target: Int) {
    let first = min(max(target, 0), pages - 1) * pageSize
    index = options.indices.first { $0 >= first && !options[$0].isEmpty } ?? selectable(first, -1)
  }

  override func handleKey(_ key: Key) {
    if closeKey?(key) ?? false { close(nil); return }
    switch key.name {
    case "escape": close(nil)
    case "enter": close(index >= 0 && index < options.count && !options[index].isEmpty ? index : nil)
    case "up" where closeAtEdges && index == 0, "down" where closeAtEdges && index == options.count - 1: close(nil)
    case "up": index = selectable(index - 1, -1)
    case "down", "tab": index = selectable(index + 1, 1)
    case "left" where pages > 1: toPage(page - 1)
    case "right" where pages > 1: toPage(page + 1)
    default: break
    }
  }
}

final class CheckListDialog: Modal {
  init(_ title: String, _ options: [String], checked: Set<Int>, toggle: @escaping (Int, Set<Int>) -> Set<Int>, _ close: @escaping (Set<Int>?) -> Void) {
    self.options = options; self.checked = checked; self.toggle = toggle; self.close = close
    super.init(title)
  }

  let options: [String], toggle: (Int, Set<Int>) -> Set<Int>, close: (Set<Int>?) -> Void
  private var checked: Set<Int>, index = 0

  override func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, max(textWidth(title) + 8, (options.map(textWidth).max() ?? 0) + 12, 40)) }
  override func bodyHeight(_ innerWidth: Int) -> Int { options.count }
  override var hints: [(String, String)] { [("↑↓", tr("dialogs.hint.select")), ("Space", tr("dialogs.hint.toggle")), ("Enter", tr("dialogs.hint.decide")), ("Esc", tr("dialogs.cancel"))] }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    for (i, option) in options.enumerated() {
      let style = fillListRow(screen, x, y + i, innerWidth, selected: i == index)
      screen.text(x + 1, y + i, checked.contains(i) ? "[x]" : "[ ]", style.copyWith(fg: checked.contains(i) ? Palette.lime : Palette.muted))
      screen.text(x + 5, y + i, truncate(option, max(0, innerWidth - 5)), style)
    }
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape": close(nil)
    case "enter": close(checked)
    case "up": index = cycled(index, by: -1, in: options.count)
    case "down", "tab": index = cycled(index, by: 1, in: options.count)
    case "char" where key.char == " ": checked = toggle(index, checked)
    default: break
    }
  }
}

final class ProgressDialog: Modal {
  init(_ message: String, onEscape: (() -> Void)? = nil) {
    self.message = message; self.onEscape = onEscape
    super.init(tr("dialogs.progress_title"), accent: Palette.green)
  }

  var onEscape: (() -> Void)?, message: String
  private var widest = 0

  override func preferredWidth(_ screen: Screen) -> Int { widest = max(widest, textWidth(message)); return min(screen.width - 4, max(30, widest + 6)) }
  override func bodyHeight(_ innerWidth: Int) -> Int { 1 }
  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) { screen.text(x, y, truncate(message, innerWidth), background) }
  override var hints: [(String, String)] { onEscape == nil ? [] : [("Esc", tr("dialogs.hint.abort"))] }
  override func handleKey(_ key: Key) { if key.name == "escape" { onEscape?() } }
}

extension App {
  func showMessage(_ title: String, _ message: String, maxWidth: Int = 68) async {
    await showModal { (close: @escaping (()) -> Void) in MessageDialog(title, message, close, maxWidth: maxWidth) }
  }

  func showError(_ error: Any) async {
    if error is CancellationError { showStatus(tr("dialogs.aborted")); return }
    let message = (error as? any Error).map(errorMessage) ?? "\(error)"
    await showModal { (close: @escaping (()) -> Void) in MessageDialog(tr("dialogs.error_title"), message, close, accent: Palette.error) }
  }

  func confirm(_ title: String, _ message: String, yes: String = tr("dialogs.yes"), maxWidth: Int = 68, showHints: Bool = true) async -> Bool {
    await showModal { ConfirmDialog(title, message, yes, $0, maxWidth: maxWidth, showHints: showHints) }
  }

  func input(
    _ title: String, message: String? = nil, initial: String = "", masked: Bool = false, allowNewlines: Bool = false,
    selectStem: Bool = false, validate: ((String) -> String?)? = nil, history: [String] = [], complete: Completer? = nil
  ) async -> String? {
    await showModal { close in
      InputDialog(title, close, message: message, initial: initial, masked: masked, allowNewlines: allowNewlines,
        selectStem: selectStem, validate: validate, history: history, complete: complete, onChange: { [unowned self] in requestRender() })
    }
  }

  func inputWithCtrlEnter(
    _ title: String, ctrlEnter: String, width: Int? = nil, rows: Int = 1, allowNewlines: Bool = false,
    message: String? = nil, initial: String = "", history: [String] = [], complete: Completer? = nil
  ) async -> (String, Bool)? {
    var dialog: InputDialog?
    let value: String? = await showModal { close in
      let shown = InputDialog(title, close, message: message, initial: initial, allowNewlines: allowNewlines, rows: rows,
        history: history, complete: complete, onChange: { [unowned self] in requestRender() }, ctrlEnter: ctrlEnter, width: width)
      dialog = shown
      return shown
    }
    return value.map { ($0, dialog?.ctrlEntered ?? false) }
  }

  func askChoice(_ title: String, _ options: [String], note: String? = nil, closeKey: ((Key) -> Bool)? = nil, closeAtEdges: Bool = false) async -> Int? {
    await showModal { ChoiceDialog(title, options, $0, note: note, closeKey: closeKey, closeAtEdges: closeAtEdges) }
  }

  func askMode(_ label: String, _ mode: Int, isDir: Bool) async -> Int? { await showModal { ModeDialog(label, mode, $0, isDir: isDir) } }

  func withProgress<T>(_ message: String, _ action: () async throws -> T) async throws -> T {
    try await withUpdatingProgress(message) { _ in try await action() }
  }

  func withUpdatingProgress<T>(_ message: String, onEscape: (() -> Void)? = nil, _ action: (_ update: @escaping (String) -> Void) async throws -> T) async throws -> T {
    let dialog = ProgressDialog(message, onEscape: onEscape)
    let close = openModal(dialog)
    defer { close() }
    let interval = Duration.milliseconds(100), clock = ContinuousClock()
    var lastRender = clock.now - interval, pendingRender: OneShotTimer?
    let update: (String) -> Void = { [unowned self] next in
      dialog.message = next
      guard pendingRender == nil else { return }
      let elapsed = clock.now - lastRender
      if elapsed >= interval {
        lastRender = clock.now; requestRender()
      } else {
        let wait = interval - elapsed
        let ms = Int(wait.components.seconds * 1000 + wait.components.attoseconds / 1_000_000_000_000_000) + 1
        pendingRender = OneShotTimer(milliseconds: ms) { pendingRender = nil; lastRender = clock.now; self.requestRender() }
      }
    }
    return onEscape != nil ? try await action(update) : try await cancellableOnEscape(dialog) { try await action(update) }
  }

  private func cancellableOnEscape<T>(_ dialog: ProgressDialog, _ action: () async throws -> T) async throws -> T {
    let (escapes, escape) = AsyncStream<Void>.makeStream()
    dialog.onEscape = { escape.yield() }
    return try await withoutActuallyEscaping(action) { action in
      try await withThrowingTaskGroup(of: ProgressOutcome<T>.self) { group in
        group.addTask { @MainActor in .done(try await action()) }
        group.addTask { @MainActor in for await _ in escapes { return .escaped }; return .escaped }
        let first: ProgressOutcome<T>
        do { first = try await group.next()! } catch { group.cancelAll(); throw error }
        group.cancelAll()
        guard case let .done(value) = first else {
          dialog.onEscape = nil; dialog.message = tr("dialogs.aborting"); requestRender()
          while (try? await group.next()) != nil {}
          throw CancellationError()
        }
        return value
      }
    }
  }
}

private enum ProgressOutcome<T> { case done(T), escaped }
