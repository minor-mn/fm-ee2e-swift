import Foundation

/// [executable] を、左右の窓の場所を覆う枠の中の端末で動かし、終わったら終了コードを返す。画面は切り替えない。
/// 終了コードで [waitAfterExit] が true なら、終わったあと出力を残して Enter を待つ（エディタなどは待たずに閉じる）。
/// 失敗したときは右下に終了コードを出す。[frame] が [ModalFrame.pane] なら、片側の窓の場所だけを覆う。
@discardableResult
func runInTerminal(
  _ app: App,
  _ title: String,
  _ executable: String,
  _ args: [String],
  workingDirectory: String? = nil,
  frame: ModalFrame = .panel,
  editor: Bool = false,
  waitAfterExit: @escaping (_ exitCode: Int) -> Bool = { _ in true }
) async -> Int {
  final class Failure {
    var error: (any Error)?
  }
  let failure = Failure()
  let code = await app.showModal { (close: @escaping (Int) -> Void) -> View in
    let modal = TerminalModal(app, title, close, frame: frame, waitAfterExit: waitAfterExit)
    modal.isEditor = editor
    // 枠を出してから始める。
    Task {
      do {
        try await modal.start(executable, args, workingDirectory: workingDirectory)
      } catch {
        failure.error = error
        modal.abort()
      }
    }
    return modal
  }
  if let failure = failure.error {
    await app.showError(failure)
    return 255
  }
  return code
}

/// プログラムを動かす枠。動いている間はキーをすべてプログラムに渡し、Ctrl+C もプログラムに届ける。
/// 終わったあとは ↑↓ PgUp PgDn で、画面から流れた出力をさかのぼれる。
final class TerminalModal: Modal, SelectionSource {
  init(
    _ app: App,
    _ title: String,
    _ close: @escaping (_ exitCode: Int) -> Void,
    frame: ModalFrame = .panel,
    waitAfterExit: @escaping (_ exitCode: Int) -> Bool
  ) {
    self.app = app
    self.close = close
    self.waitAfterExit = waitAfterExit
    modalFrame = frame
    // 枠の中の大きさ（[drawBody] で描く大きさ）で始める。
    let (width, height) =
      if case let .pane(left) = frame {
        (paneColumns(app.host.width, left: left).width - 4, app.host.height - 11)
      } else {
        (app.host.width - 4, app.host.height - 6)
      }
    let (columns, rows) = app.gridSize(width, height, theme: app.activeTheme)
    terminal = ShellTerminal(max(2, columns), max(1, rows))
    super.init(title, accent: Palette.cyan)
  }

  let app: App
  let close: (_ exitCode: Int) -> Void

  /// 覆う場所（[frame]）。
  private let modalFrame: ModalFrame

  /// 終わったあと Enter を待つか（終了コードで決める）。
  let waitAfterExit: (_ exitCode: Int) -> Bool
  let terminal: ShellTerminal
  private var session: ShellSession?
  private var input: ShellInput?

  /// 終わったときの終了コード。動いている間は nil。
  private(set) var exitCode: Int?

  /// さかのぼっている行数。0 なら今の画面。
  private var back = 0

  /// プログラムが動いている。
  var running: Bool { exitCode == nil }

  override var frame: ModalFrame { modalFrame }

  /// 失敗したときだけ、右下に終了コードを出す。
  override var status: (String, Rgb)? {
    if let code = exitCode, code != 0 {
      return (exitStatusText(code), Palette.error)
    }
    return nil
  }

  override var hints: [(String, String)] {
    running
      ? [("Ctrl+C", tr("terminal_modal.keys.interrupt"))]
      : (terminal.scrollback.isEmpty ? [] : [("↑↓ PgUp PgDn", tr("terminal_modal.keys.scroll_back"))]) + [("Enter", tr("terminal_modal.keys.back"))]
  }

  func start(_ executable: String, _ args: [String], workingDirectory: String? = nil) async throws {
    let session = ShellSession(
      terminal,
      onChange: { [weak self] in self?.outputChanged() },
      onExit: { [weak self] in self?.ended($0) }
    )
    self.session = session
    try await session.startCommand(executable, args, workingDirectory: workingDirectory)
    // すぐ終わるプログラムは、ここに来る前に終わっていることがある。
    if !running || !session.running {
      return
    }
    // キーを送ったら、さかのぼっていた画面を今の画面に戻す。
    let input = ShellInput(
      terminal,
      send: { [weak self, weak session] bytes in
        self?.back = 0
        session?.write(bytes)
      }
    )
    self.input = input
    app.host.inputFilter = { [weak self] bytes in self?.input?.filter(bytes) ?? bytes }
    app.requestRender()
  }

  /// 出力を描くのを待っている。
  private var renderPending = false

  /// 出力が届いたら、1フレーム分待ってから描く。
  /// スピナーなどが「行を消す」と「書き直す」を別々に送ってくるので、その間を描くと点滅して見える。
  private func outputChanged() {
    if renderPending {
      return
    }
    renderPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.renderPending = false
        self.app.requestRender()
      }
    }
  }

  /// 始められなかったとき。片付けて閉じる。
  func abort() {
    release()
    close(255)
  }

  /// エディタ（[editInTerminal]）を動かしている枠。
  var isEditor = false

  /// 動いているプログラムに、端末を閉じたときと同じ合図（SIGHUP）を送って終わらせ、枠を閉じる。
  func hangUp() async {
    await session?.close()
    release()
    close(exitCode ?? 129)
  }

  private func ended(_ code: Int) {
    exitCode = code
    release()
    if let session {
      Task { await session.close() }
    }
    if !waitAfterExit(code) {
      close(code)
      return
    }
    app.requestRender()
  }

  /// キーを、このアプリに戻す。
  private func release() {
    if let input {
      app.host.inputFilter = nil
      input.dispose()
      self.input = nil
    }
  }

  override func drawBody(_ screen: Screen, _ x: Int, _ y: Int, _ width: Int) {
    screen.layer(x, y, width, bodyRows, theme: app.activeTheme, selection: self) { s in
      drawTerminal(s, s.width, s.height)
    }
  }

  private func drawTerminal(_ screen: Screen, _ width: Int, _ rows: Int) {
    let x = 0
    let y = 0
    if terminal.columns != width || terminal.rows != rows {
      if let session, session.running {
        session.resize(width, rows)
      } else {
        terminal.resize(width, rows)
      }
    }
    screen.fill(x, y, width, rows, Style())
    let scrollback = terminal.scrollback
    back = min(max(back, 0), scrollback.count)
    let top = scrollback.count - back
    let visible = min(terminal.rows, rows)
    let links = self.links(top, visible)
    for row in 0..<max(0, visible) {
      let index = top + row
      let line = self.line(index)
      var col = 0
      while col < line.count && col < width {
        let cell = line[col]
        if !cell.text.isEmpty {
          let link = links[CellPosition(index, col)]
          let style = ShellTerminal.resolved(cell.style)
          screen.text(
            x + col,
            y + row,
            cell.text,
            link == nil ? style : style.copyWith(underline: true, link: link),
            maxWidth: width - col
          )
        }
        col += 1
      }
    }
    if running && back == 0 && terminal.cursorVisible {
      screen.cursor = (x + terminal.x, y + terminal.y)
    }
  }


  var lineCount: Int { terminal.scrollback.count + terminal.rows }

  var firstVisibleLine: Int { terminal.scrollback.count - min(max(back, 0), terminal.scrollback.count) }

  func lineCells(_ line: Int) -> (cells: [String], continues: Bool) {
    let cells = self.line(line)
    return (cells.map(\.text), cells.last?.continues ?? false)
  }

  func scrollLines(_ delta: Int) {
    back = min(max(back - delta, 0), terminal.scrollback.count)
    app.requestRender()
  }

  /// 流れた行と今の画面を通した [index] 行目のセル。
  private func line(_ index: Int) -> [ShellCell] {
    let scrollback = terminal.scrollback
    if index < scrollback.count {
      return scrollback[index]
    }
    return (0..<terminal.columns).map { terminal.cell($0, index - scrollback.count) }
  }

  /// 最後の列まで文字がある行（次の行へ折り返して続いているかもしれない）。
  private static func full(_ line: [ShellCell]) -> Bool { !line.isEmpty && line[line.count - 1].text != " " }

  /// 行・列の組。
  private struct CellPosition: Hashable {
    init(_ row: Int, _ col: Int) {
      self.row = row
      self.col = col
    }

    let row: Int
    let col: Int
  }

  /// [top] 行目から [count] 行に出ている URL の、セル（行・列）ごとのリンク先。
  /// 端で折り返された URL は、前後の行とつないで1本の URL にする（git push のあとの PR のリンクなど）。
  private func links(_ top: Int, _ count: Int) -> [CellPosition: String] {
    let total = terminal.scrollback.count + terminal.rows
    // 見えている行の前後へ、折り返しでつながっている行まで広げる（URL の長さとして十分な行数まで）。
    let reach = 8
    var first = top
    while first > max(0, top - reach) && TerminalModal.full(line(first - 1)) {
      first -= 1
    }
    var last = min(total, top + count) - 1
    let end = min(total, top + count + reach)
    while last + 1 < end && TerminalModal.full(line(last)) {
      last += 1
    }
    var links: [CellPosition: String] = [:]
    // 正規表現の位置は UTF-16 で数えるので、セルも UTF-16 の1単位ごとに並べる。
    var text = ""
    var cells: [CellPosition] = []
    func flush() {
      for (range, url) in TerminalModal.urls(in: text) {
        for i in range {
          links[cells[i]] = url
        }
      }
      text = ""
      cells.removeAll()
    }

    if first <= last {
      for index in first...last {
        let line = self.line(index)
        for col in 0..<line.count {
          for _ in 0..<line[col].text.utf16.count {
            cells.append(CellPosition(index, col))
          }
          text += line[col].text
        }
        if !TerminalModal.full(line) {
          flush()
        }
      }
    }
    flush()
    return links
  }

  private static let urlPattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"'`]+"#)

  /// [text] の中の URL と、その位置（UTF-16 で数えた範囲。末尾の句読点・閉じ括弧は含めない）。
  static func urls(in text: String) -> [(range: Range<Int>, url: String)] {
    let s = text as NSString
    return urlPattern.matches(in: text, range: NSRange(location: 0, length: s.length)).map { match in
      let url = trimTrailing(s.substring(with: match.range))
      return (match.range.location..<(match.range.location + url.utf16.count), url)
    }
  }

  /// URL の末尾の句読点・閉じ括弧（`[.,;:!?)\]}>]+$`）を除く。
  private static func trimTrailing(_ url: String) -> String {
    var scalars = url.unicodeScalars
    while let last = scalars.last, ".,;:!?)]}>".unicodeScalars.contains(last) {
      scalars.removeLast()
    }
    return String(scalars)
  }

  /// 終わったあとのキー（動いている間のキーはプログラムに渡している）。
  override func handleKey(_ key: Key) {
    if running {
      return
    }
    let page = max(1, terminal.rows - 1)
    switch key.name {
    case "enter", "escape":
      close(exitCode!)
    case "up":
      back += 1
    case "down":
      back -= 1
    case "pageUp":
      back += page
    case "pageDown":
      back -= page
    case "home":
      back = terminal.scrollback.count
    case "end":
      back = 0
    case "char" where key.isLetter("q"):
      close(exitCode!)
    default:
      break
    }
    back = min(max(back, 0), terminal.scrollback.count)
  }
}
