/// 画像の変換先のフォーマットと大きさを選ぶ小窓（F）。左の列に「幅 x 高さ」の入力欄、右の列にフォーマットの一覧を出す。
/// 幅か高さを変えると、もう片方を元の縦横比に合わせて変える。↑↓ でフォーマットを選び、Tab・Shift+Tab で幅と高さを
/// 行き来し、Enter で決める。入力欄には数字だけが入る。
final class FormatDialog: Modal {
  init(_ title: String, _ options: [String], width: Int, height: Int, _ close: @escaping (((Int, Int, Int))?) -> Void) {
    self.options = options
    self.originalWidth = width
    self.originalHeight = height
    self.close = close
    widthField = InputField(initial: String(width))
    heightField = InputField(initial: String(height))
    // 開いたときは幅を全部選んでおき、打てばそのまま置き換わるようにする。
    widthField.selectAll()
    super.init(title)
  }

  let options: [String]
  let originalWidth: Int
  let originalHeight: Int

  /// 決めたフォーマットの番号と、幅・高さ。キャンセルなら nil。
  let close: (((Int, Int, Int))?) -> Void

  private let widthField: InputField
  private let heightField: InputField
  private var editingHeight = false
  private var index = 0

  /// 幅・高さの欄の桁数。
  private static let fieldWidth = 6

  /// 左の列の幅（「[幅] x [高さ]」と、右の列との間の2桁）。
  private static let sizeColumn = fieldWidth * 2 + 3 + 2

  override var focusedField: InputField? { editingHeight ? heightField : widthField }

  override func preferredWidth(_ screen: Screen) -> Int {
    let listWidth = options.map(textWidth).max().map { $0 + 2 } ?? 2
    let hintsWidth = hints.reduce(0) { $0 + textWidth($1.0) + textWidth($1.1) + 2 }
    return min(screen.width - 4, max(textWidth(title) + 8, Self.sizeColumn + listWidth + 4, hintsWidth + 4))
  }

  override func bodyHeight(_ innerWidth: Int) -> Int { max(options.count, 1) }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ innerWidth: Int) {
    let w = Self.fieldWidth
    widthField.draw(screen, x, y, w, focused: !editingHeight)
    screen.text(x + w, y, " x ", background.copyWith(fg: Palette.muted))
    heightField.draw(screen, x + w + 3, y, w, focused: editingHeight)
    let listX = x + Self.sizeColumn
    let listWidth = max(1, innerWidth - Self.sizeColumn)
    for (i, option) in options.enumerated() where i < bodyRows {
      let selected = i == index
      let style = background.copyWith(bg: selected ? Palette.selected : Palette.surfaceHigh, bold: selected)
      screen.fill(listX, y + i, listWidth, 1, style)
      screen.text(listX + 1, y + i, truncate(option, listWidth - 1), style)
    }
  }

  override var hints: [(String, String)] {
    [
      ("↑↓", tr("dialogs.hint.select")),
      ("Tab", tr("format.hint.size")),
      ("Enter", tr("dialogs.hint.decide")),
      ("Esc", tr("dialogs.cancel")),
    ]
  }

  override func handleKey(_ key: Key) {
    switch key.name {
    case "escape":
      close(nil)
    case "enter":
      // 幅・高さのどちらかが空か0なら、決めない。
      guard let width = Int(widthField.value), let height = Int(heightField.value), width > 0, height > 0 else { return }
      close((index, width, height))
    case "up":
      index = (index + options.count - 1) % options.count
    case "down":
      index = (index + 1) % options.count
    case "tab", "backTab":
      editingHeight.toggle()
      focusedField?.selectAll()
    default:
      let field = editingHeight ? heightField : widthField
      // 数字以外の文字は入れない（貼り付けは数字だけを取り出す）。
      if let char = key.char, !char.allSatisfy(\.isASCIIDigit) {
        return
      }
      let handled: Bool
      if let paste = key.paste {
        let digits = paste.filter(\.isASCIIDigit)
        handled = digits.isEmpty ? false : field.handleKey(.paste(digits))
      } else {
        handled = field.handleKey(key)
      }
      if handled {
        follow()
      }
    }
  }

  /// 変えた方の欄の値から、もう片方を元の縦横比に合わせて決める（四捨五入、1以上）。空や0なら変えない。
  private func follow() {
    if editingHeight {
      guard let height = Int(heightField.value), height > 0 else { return }
      widthField.set(String(max(1, Int((Double(height) * Double(originalWidth) / Double(originalHeight)).rounded()))))
    } else {
      guard let width = Int(widthField.value), width > 0 else { return }
      heightField.set(String(max(1, Int((Double(width) * Double(originalHeight) / Double(originalWidth)).rounded()))))
    }
  }
}

extension Character {
  fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
