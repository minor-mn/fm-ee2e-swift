/// モーダルの置き方。
enum ModalFrame {
  /// 画面の中央の、枠で囲んだ小窓。高さは本文に合わせる。
  case dialog

  /// 左右の窓の場所（上下の帯の間）を覆う、枠で囲んだ窓。
  case panel

  /// 左か右の窓の場所だけを覆う、枠で囲んだ窓（反対側の窓は見えたまま）。
  case pane(left: Bool)

  /// 画面全体。上の帯に見出し、下の帯に案内。
  case page
}

/// 幅 [width] の画面の、左か右の窓の左端と幅（メイン画面と同じく、左は幅の半分）。
func paneColumns(_ width: Int, left: Bool) -> (x: Int, width: Int) {
  left ? (0, width / 2) : (width / 2, width - width / 2)
}

/// ダイアログや全画面の表示など、画面の上に重ねるものの共通部分。
/// 枠・見出し・案内は [frame] に合わせてここで描き、本文だけを [drawBody] で描く。
/// 継承して使う。
class Modal: View {
  init(_ title: String, accent: Rgb = Palette.purple) {
    self.title = title
    self.accent = accent
  }

  let title: String

  /// 枠と見出しの色。
  let accent: Rgb

  var frame: ModalFrame { .dialog }

  var themeKey: ThemeKey { .window }

  /// 見出しの色。
  var titleColor: Rgb { accent }

  /// 本文の地。
  var background: Style {
    switch frame {
    case .dialog: Style(bg: Palette.surfaceHigh)
    case .panel, .pane: Style(bg: Palette.surface)
    case .page: Style()
    }
  }

  /// [ModalFrame.page] の上下の帯の地。
  static var bar: Style { Style(bg: Palette.surfaceHigh) }

  /// 下に出すキーの案内。
  var hints: [(String, String)] { [] }

  /// [hints] を全部並べたときの幅（[drawHints] は収まらない案内を描かないので、枠の幅を決めるのに使う）。
  var hintsWidth: Int { hints.reduce(0) { $0 + hintWidth($1) } }

  /// いまキーを受けている入力欄。入力欄のあるものが上書きする。
  var focusedField: InputField? { nil }

  /// 案内の行の右端に出す状態と、その色（終了コードなど）。出さなければ nil。
  var status: (String, Rgb)? { nil }

  /// [ModalFrame.dialog] の枠の幅。
  func preferredWidth(_ screen: Screen) -> Int { min(screen.width - 4, 68) }

  /// [ModalFrame.dialog] の本文の行数（枠と案内を除く）。
  func bodyHeight(_ innerWidth: Int) -> Int { 0 }

  /// 本文に使える行数。前回描いたときの値（PgUp・PgDn の幅などに使う）。
  var bodyRows = 0

  /// 本文を [x]・[y] から幅 [width]、[bodyRows] 行に描く。
  func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int) {}

  /// [ModalFrame.page] の上の帯の見出し。
  func drawTitle(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int) {
    screen.text(x, y, truncate(title, width), Modal.bar.copyWith(fg: titleColor, bold: true))
  }

  func handleKey(_ key: Key) {}

  /// 一覧の1行の地を、[x]・[y] から幅 [width] で塗り、その行の書式を返す。選んでいる行（[selected]）は強調する。
  @discardableResult
  func fillListRow(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int, selected: Bool) -> Style {
    let style = background.copyWith(bg: selected ? Palette.selected : Palette.surfaceHigh, bold: selected)
    screen.fill(x, y, width, 1, style)
    return style
  }

  /// 一覧の1行。[fillListRow] で地を塗り、1桁空けて [text] を出す。
  func drawListRow(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int, _ text: String, selected: Bool) {
    let style = fillListRow(screen, x, y, width, selected: selected)
    screen.text(x + 1, y, truncate(text, width - 1), style)
  }

  /// 小窓のボタン（「[作成]」など）。黄色の文字で出し、選んでいれば（[selected]）強調する。
  func drawButton(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int, _ label: String, selected: Bool) {
    screen.text(x, y, truncate("[\(label)]", width), background.copyWith(
      fg: Palette.yellow, bg: selected ? Palette.selected : Palette.surfaceHigh, bold: selected))
  }

  /// チェックボックス（「[x]」「[ ]」）。付いていれば（[checked]）明るい色で、選んでいれば（[selected]）地を強調する。
  func drawCheckbox(_ screen: Screen, _ x: Int, _ y: Int, checked: Bool, selected: Bool) {
    screen.text(x, y, checked ? "[x]" : "[ ]", background.copyWith(
      fg: checked ? Palette.lime : Palette.muted, bg: selected ? Palette.selected : Palette.surfaceHigh, bold: checked))
  }

  /// フォーム小窓の左ラベル列と右値列の幅を計算する。
  func formColumns(_ labels: [String], innerWidth: Int) -> (labelWidth: Int, valueWidth: Int) {
    let labelWidth = min(innerWidth / 3, (labels.map(textWidth).max() ?? 0) + 2)
    return (labelWidth, max(0, innerWidth - labelWidth))
  }

  /// フォーム小窓の1行の左ラベルを描く。
  func drawFormLabel(_ screen: Screen, _ x: Int, _ y: Int, _ labelWidth: Int, _ text: String, selected: Bool) {
    screen.text(x, y, truncate(text, labelWidth), background.copyWith(fg: selected ? Palette.text : Palette.muted, bold: selected))
  }

  /// フォーム小窓のラベル＋入力欄の1行を描く。
  func drawFormField(
    _ screen: Screen, _ x: Int, _ y: Int, _ columns: (labelWidth: Int, valueWidth: Int),
    _ label: String, _ field: InputField, selected: Bool
  ) {
    drawFormLabel(screen, x, y, columns.labelWidth, label, selected: selected)
    field.draw(screen, x + columns.labelWidth, y, columns.valueWidth, focused: selected)
  }

  /// フォーム小窓の横並び選択肢（「[arm64]  amd64 」など）を描く。
  func drawFormChoices(
    _ screen: Screen, _ x: Int, _ y: Int, _ maxWidth: Int,
    _ options: [String], chosenIndex: Int, selected: Bool
  ) {
    var col = x
    for (index, option) in options.enumerated() {
      let chosen = index == chosenIndex
      let text = chosen ? "[\(option)]" : " \(option) "
      let width = min(textWidth(text), max(0, x + maxWidth - col))
      guard width > 0 else { break }
      screen.text(col, y, truncate(text, width), background.copyWith(
        fg: chosen ? Palette.lime : Palette.muted, bg: chosen && selected ? Palette.selected : nil, bold: chosen))
      col += width + 1
    }
  }

  func draw(_ screen: Screen) {
    if themeKey == .window {
      drawFrame(screen)
    } else {
      screen.layer(0, 0, screen.width, screen.height, theme: themeKey) { drawFrame($0) }
    }
  }

  private func drawFrame(_ screen: Screen) {
    switch frame {
    case .dialog:
      let w = max(20, preferredWidth(screen))
      let inner = w - 4
      // 枠の上下に加え、案内があれば本文との間の1行と案内の1行。
      let extra = hints.isEmpty ? 2 : 4
      let h = min(screen.height - 2, bodyHeight(inner) + extra)
      drawBox(screen, (screen.width - w) / 2, max(0, (screen.height - h) / 2), w, h, extra)
    case .panel:
      // 上の帯の下から、下の帯（マーク・案内・ファンクションキー）の上まで。
      drawBox(screen, 0, 1, screen.width, max(8, screen.height - 3), hints.isEmpty ? 2 : 3)
    case let .pane(left):
      // メイン画面の窓と同じ場所（上の4行の下から、下の4行の上まで。左は幅の半分）。
      let (x, w) = paneColumns(screen.width, left: left)
      drawBox(screen, x, 4, w, max(8, screen.height - 8), hints.isEmpty ? 2 : 3)
    case .page:
      let w = screen.width
      let h = screen.height
      screen.fill(0, 0, w, h, background)
      screen.fill(0, 0, w, 1, Modal.bar)
      drawTitle(screen, 1, 0, w - 2)
      bodyRows = max(1, h - 2)
      drawBody(screen, 0, 1, w)
      screen.fill(0, h - 1, w, 1, Modal.bar)
      drawHints(screen, 1, h - 1, hints, Modal.bar, maxWidth: w - 2)
      drawStatus(screen, w - 1, h - 1, Modal.bar)
    }
  }

  /// 枠で囲んだ窓。本文は枠の内側に2桁空けて描き、案内は枠の下の線の1行上に出す。
  private func drawBox(_ screen: Screen, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ extra: Int) {
    let inner = w - 4
    bodyRows = h - extra
    screen.fill(x, y, w, h, background)
    screen.box(
      x, y, w, h, background.copyWith(fg: accent),
      title: title,
      titleStyle: background.copyWith(fg: titleColor, bold: true)
    )
    drawBody(screen, x + 2, y + 1, inner)
    if !hints.isEmpty {
      drawHints(screen, x + 2, y + h - 2, hints, background, maxWidth: inner)
    }
    drawStatus(screen, x + w - 2, y + h - 2, background)
  }

  /// [status] を、[right] の桁の手前で終わるように出す。
  private func drawStatus(_ screen: Screen, _ right: Int, _ y: Int, _ base: Style) {
    if let (text, color) = status {
      screen.text(right - textWidth(text), y, text, base.copyWith(fg: color, bold: true))
    }
  }
}

/// キーの案内（「Y はい」など）。キー部分を強調する。
@discardableResult
func drawHints(_ screen: Screen, _ x: Int, _ y: Int, _ hints: [(String, String)], _ base: Style, maxWidth: Int? = nil) -> Int {
  let limit = maxWidth.map { x + $0 } ?? screen.width
  var col = x
  for (key, label) in hints {
    if col + hintWidth((key, label)) > limit {
      break
    }
    col += screen.text(col, y, key, base.copyWith(fg: Palette.lime, bold: true))
    col += screen.text(col, y, " \(label)", base.copyWith(fg: Palette.muted))
    col += screen.text(col, y, " ", base)
  }
  return col - x
}

/// [drawHints] で案内1つ（キー・空白・説明・空白）が取る幅。
func hintWidth(_ hint: (String, String)) -> Int { textWidth(hint.0) + textWidth(hint.1) + 2 }

/// [count] 個を輪にして、[index] から [step] だけ進んだ番号（末尾の次は先頭、先頭の前は末尾）。[count] が0なら0。
func cycled(_ index: Int, by step: Int, in count: Int) -> Int {
  count > 0 ? ((index + step) % count + count) % count : 0
}

/// [length] 件を [rows] 行で出すとき、[cursor] の行が見えるスクロール位置（先頭に出す番号）。
func fitScroll(cursor: Int, scroll: Int, length: Int, rows: Int) -> Int {
  var next = scroll
  if cursor < next {
    next = cursor
  } else if cursor >= next + rows {
    next = cursor - rows + 1
  }
  return min(max(next, 0), max(0, length - rows))
}
