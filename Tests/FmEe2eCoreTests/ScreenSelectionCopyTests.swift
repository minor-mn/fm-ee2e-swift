import AppKit
import CryptoKit
import Foundation
import Testing

@testable import FmEe2eCore

@MainActor
struct ScreenSelectionCopyTests {
  @Test("画面上のどこからでも範囲指定コピーでき、全角文字・罫線除去・重ねたレイヤー透過が正しく働く")
  func copyFromAnywhereAcrossLayers() {
    let host = CanvasHost()
    let view = GridView(host)
    view.frame = NSRect(x: 0, y: 0, width: 800, height: 480)
    host.view = view

    let root = Screen(40, 12)
    // ルート画面（下のステータス帯相当）に日本語と ASCII を混在して描く。
    root.text(0, 10, "H:Help  日本語コピーOK", Style())

    // 左ペインのレイヤー（枠線つき）。
    root.layer(0, 0, 20, 6, theme: .local, framed: true) { left in
      left.box(0, 0, 20, 6, Style(), title: "Local")
      left.text(1, 2, "alpha.swift   120B", Style())
      left.text(1, 3, "漢字ファイル.md", Style())
    }

    // 右ペインのレイヤー。
    root.layer(20, 0, 20, 6, theme: .ssh, framed: true) { right in
      right.box(0, 0, 20, 6, Style(), title: "SSH")
      right.text(1, 2, "remote.log", Style())
    }

    // 上に重なる透明モーダルレイヤー（書いたセルだけが下を覆い、書いていないセルは下が透けて見える）。
    root.layer(0, 0, 40, 12, theme: .window, clear: true) { modal in
      modal.box(10, 4, 18, 3, Style(), title: "Dialog")
      modal.text(12, 5, "確認メッセージ", Style())
    }

    host.present(root)

    // 1. ルート画面のステータス行を範囲選択してコピー（全角文字が2重にならない）。
    let rootSource = GridView.ScreenText([], view)
    view.selection = GridView.Selection(source: rootSource, text: rootSource, anchor: (0, 10), head: (39, 10))
    #expect(view.selectedText() == "H:Help  日本語コピーOK")

    // 2. 左ペインの枠内テキストを複数行まとめて範囲選択コピー（罫線は空白化されトリムされる）。
    let leftSource = GridView.ScreenText([0], view)
    view.selection = GridView.Selection(source: leftSource, text: leftSource, anchor: (0, 2), head: (19, 3))
    #expect(view.selectedText() == "alpha.swift   120B\n漢字ファイル.md")

    // 3. ルート全体からモーダルが重なった行（y=5）と重なっていない行（y=2）を横断コピー。
    view.selection = GridView.Selection(source: rootSource, text: rootSource, anchor: (0, 2), head: (39, 5))
    let across = view.selectedText()
    #expect(across?.contains("alpha.swift   120B") == true)
    #expect(across?.contains("remote.log") == true)
    #expect(across?.contains("確認メッセージ") == true)
  }

  @Test("スクロール可能な SelectionSource（Markdown プレビューと組み込み端末）で画面外の行も含めて範囲コピーできる")
  func copyFromScrollableSelectionSources() {
    let host = CanvasHost()
    let app = App(host)
    let view = GridView(host)
    view.frame = NSRect(x: 0, y: 0, width: 800, height: 480)
    host.view = view

    // MarkdownScroll: スクロール位置 top=1 でも、0行目から2行目まで範囲コピーできる。
    let markdown = MarkdownScroll(app)
    markdown.lines = renderMarkdown("1行目の見出し  \n2行目の本文 ABC  \n3行目の末尾", width: 40)
    markdown.top = 1
    markdown.rows = 2

    let screen = Screen(40, 10)
    screen.layer(0, 0, 40, 4, theme: .local, selection: markdown) { s in
      s.text(0, 0, "visible", Style())
    }
    host.present(screen)

    view.selection = GridView.Selection(source: markdown, text: nil, anchor: (0, 0), head: (30, 2))
    #expect(view.selectedText() == "1行目の見出し\n2行目の本文 ABC\n3行目の末尾")

    // TerminalModal + ShellTerminal: スクロールバックに流れた行と折り返し継続行（continues=true）を結合してコピーできる。
    let modal = TerminalModal(app, "Shell", { _ in }, waitAfterExit: { _ in true })
    modal.terminal.resize(10, 2)
    modal.terminal.write("0123456789ABCDEF\r\nXYZ")
    let termScreen = Screen(20, 6)
    termScreen.layer(0, 0, 10, 2, theme: .window, selection: modal) { _ in }
    host.present(termScreen)

    view.selection = GridView.Selection(source: modal, text: nil, anchor: (0, 0), head: (9, 2))
    #expect(view.selectedText() == "0123456789ABCDEF\nXYZ")
  }

  @Test("EncryptedFormat.decryptWithHashes が 1 パスで暗号文と平文の両方の SHA-256 を正確に返す")
  func singlePassDecryptHashesMatch() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("fm-hash-" + UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: temp) }

    let plainIn = p.join(temp, "plain.bin")
    let cipherFile = p.join(temp, "cipher.bin")
    let plainOut = p.join(temp, "out.bin")

    // 複数チャンクにまたがるデータで確認する。
    let original = Data((0..<(4096 * 3 + 137)).map { UInt8($0 & 0xff) })
    try original.write(to: URL(fileURLWithPath: plainIn))

    let key = Data((0..<32).map { UInt8($0) })
    let format = EncryptedFormat(CryptoKitAead.load(), chunkSize: 4096)
    try await format.encrypt(from: plainIn, to: cipherFile, key: key)

    let hashes = try await format.decryptWithHashes(from: cipherFile, to: plainOut, key: key)
    let cipherBytes = try Data(contentsOf: URL(fileURLWithPath: cipherFile))
    let outBytes = try Data(contentsOf: URL(fileURLWithPath: plainOut))
    #expect(outBytes == original)

    let expectedCipher = SHA256.hash(data: cipherBytes).map { String(format: "%02x", $0) }.joined()
    let expectedPlain = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
    #expect(hashes.cipherHash == expectedCipher)
    #expect(hashes.plainHash == expectedPlain)
  }

  @Test("NFD のかな濁点・半濁点の合成と、厳密な Base64 / Base64url デコードが正しく働く")
  func kanaCompositionAndCanonicalBase64() {
    #expect(composeKana("か\u{3099}き\u{3099}は\u{309a}ウ\u{3099}ワ\u{3099}") == "がぎぱヴヷ")
    #expect(textWidth("か\u{3099}は\u{309a}") == 4)

    let sample = Data([0xfb, 0xff, 0x00, 0x42])
    let urlSafe = sample.base64UrlEncodedString()
    #expect(urlSafe == "-_8AQg")
    #expect(decodeBase64(urlSafe, requirePadding: false) == sample)
    #expect(decodeBase64(urlSafe, requirePadding: true) == nil)
    #expect(decodeBase64(sample.base64EncodedString(), requirePadding: true) == sample)
    // 余りビットが 0 でない不正な Base64（"AB==" は下位4ビットが非0）や不正長は拒否する。
    #expect(decodeBase64("AB==", requirePadding: true) == nil)
    #expect(decodeBase64("AB", requirePadding: false) == nil)
    #expect(decodeBase64("A", requirePadding: false) == nil)
  }

  @Test("画面上部の容量・メモリ表示ヘッダー帯（4行分）と上端余白がウインドウ移動領域になり、ペインやモーダル上は対象外になる")
  func headerBlockActsAsWindowDragArea() {
    let host = CanvasHost()
    let app = App(host)
    let view = GridView(host)
    view.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
    host.view = view

    let main = MainView(app, config: AppConfig(rightTabs: [.local], leftTabs: [.local]))
    let root = Screen(host.width, host.height, sizer: host.sizer)
    root.fill(0, 0, root.width, root.height, Style())
    main.draw(root)
    host.present(root)

    let fonts = host.fonts(.window)
    let origin = view.gridOrigin

    // 1. タイトルバー余白（gridOrigin.y より上）およびヘッダー帯 0〜3 行目（左右余白含む）はウインドウ移動領域。
    #expect(view.isWindowDragArea(at: CGPoint(x: 100, y: origin.y - 2)))
    for row in 0..<4 {
      let y = origin.y + (CGFloat(row) + 0.5) * fonts.cellHeight
      #expect(view.isWindowDragArea(at: CGPoint(x: origin.x + 10 * fonts.cellWidth, y: y)))
      #expect(view.isWindowDragArea(at: CGPoint(x: 2, y: y)))
    }

    // 2. 4行目以降（左右ペインや下部の案内・Fキー帯）はウインドウ移動領域ではない（範囲選択コピー対象）。
    let paneY = origin.y + 4.5 * fonts.cellHeight
    let footerY = origin.y + CGFloat(host.height - 1) * fonts.cellHeight
    #expect(!view.isWindowDragArea(at: CGPoint(x: origin.x + 10 * fonts.cellWidth, y: paneY)))
    #expect(!view.isWindowDragArea(at: CGPoint(x: origin.x + 10 * fonts.cellWidth, y: footerY)))

    // 3. ヘッダー帯の上にモーダルセルが重なった場所だけはモーダル操作・選択を優先し、重なっていない横のヘッダー部分は移動領域のまま。
    root.layer(0, 0, root.width, root.height, theme: .window, clear: true) { modal in
      modal.fill(10, 1, 20, 4, Style())
      modal.box(10, 1, 20, 4, Style(), title: "Modal")
    }
    host.present(root)
    let row2Y = origin.y + 2.5 * fonts.cellHeight
    #expect(!view.isWindowDragArea(at: CGPoint(x: origin.x + 15 * fonts.cellWidth, y: row2Y)))
    #expect(view.isWindowDragArea(at: CGPoint(x: origin.x + 2 * fonts.cellWidth, y: row2Y)))
  }

  @Test("カーソル行の背景がフォーカス時に 20% 透過（不透明度 0.8）になり、設定で alpha 明示時はその値を優先する")
  func cursorRowBackgroundHasTwentyPercentTransparency() {
    let host = CanvasHost()
    let app = App(host)
    let main = MainView(app, config: AppConfig(rightTabs: [.local], leftTabs: [.local]))
    let pane = main.local
    pane.loading = false
    pane.entries = [
      Entry(name: "alpha.swift", isDir: false, size: 120, modified: nil, data: ()),
      Entry(name: "beta.swift", isDir: false, size: 240, modified: nil, data: ()),
    ]
    pane.cursor = 0

    let focusedScreen = Screen(50, 10, theme: .local)
    pane.draw(focusedScreen, 0, 0, 50, 10, focused: true, accentBorder: true)
    let focusedBg = focusedScreen.cell(2, 2)?.style.bg
    #expect(focusedBg?.opaque == pane.selection.opaque)
    #expect(abs((focusedBg?.opacity ?? 0) - 0.8) < 1e-9)
    // カーソル以外の行は通常の地のまま。
    #expect(focusedScreen.cell(2, 3)?.style.bg == Style().bg)

    let unfocusedScreen = Screen(50, 10, theme: .local)
    pane.draw(unfocusedScreen, 0, 0, 50, 10, focused: false, accentBorder: false)
    let unfocusedBg = unfocusedScreen.cell(2, 2)?.style.bg
    #expect(unfocusedBg?.opaque == pane.selection.opaque)
    #expect(abs((unfocusedBg?.opacity ?? 0) - 0.2) < 1e-9)

    // 設定ファイルで #RRGGBBAA の alpha を明示した場合は二重に 0.8 を掛けず設定値をそのまま使う。
    var customColors = ThemeColors()
    let customRgb = Rgb(0x6B3A12)
    customColors.selection = customRgb
    customColors.alphas[customRgb.value] = 0.5
    let explicit = customColors.cursorBackground(customRgb, focused: true)
    #expect(explicit.opacity == 1.0)
    #expect(customColors.cursorAlpha(customRgb, focused: true) == 0.5)
  }

  @Test("4行入力欄 (InputField rows=4) が幅での折り返し・改行・5行目以降の縦スクロールとカーソル位置を正しく計算する")
  func multiRowInputFieldWrapsAndScrolls() {
    let field = InputField(initial: "0123456789AB\nXY", allowNewlines: true, rows: 4)
    let screen = Screen(20, 8)
    // 幅 10 で描画: 0行目="0123456789", 1行目="AB", 2行目="XY"、カーソルは (2+2, 1+2) = (4, 3)。
    field.draw(screen, 2, 1, 10, focused: true)
    #expect((0..<10).compactMap { screen.cell(2 + $0, 1)?.text }.joined() == "0123456789")
    #expect((0..<2).compactMap { screen.cell(2 + $0, 2)?.text }.joined() == "AB")
    #expect((0..<2).compactMap { screen.cell(2 + $0, 3)?.text }.joined() == "XY")
    #expect(screen.cursor?.x == 4 && screen.cursor?.y == 3)

    // 4行を超える内容を追加すると縦スクロールして最下段 (y = 1 + 3 = 4) にカーソルが収まる。
    field.handleKey(.paste("\nL4\nL5\nL6"))
    field.draw(screen, 2, 1, 10, focused: true)
    #expect((0..<2).compactMap { screen.cell(2 + $0, 4)?.text }.joined() == "L6")
    #expect(screen.cursor?.x == 4 && screen.cursor?.y == 4)

    // InputDialog: Shift+Enter で改行を挿入し、Ctrl+Enter でブックマーク付き確定、Enter で通常確定になる。
    var closedValue: String?
    let dialog = InputDialog("Shell", { closedValue = $0 }, initial: "echo 1", allowNewlines: true, rows: 4, ctrlEnter: "Bookmark&OK")
    dialog.handleKey(.named("enter", shift: true))
    dialog.handleKey(.paste("echo 2"))
    #expect(closedValue == nil)
    #expect(dialog.field.value == "echo 1\necho 2")
    dialog.handleKey(.ctrl("enter"))
    #expect(closedValue == "echo 1\necho 2")
    #expect(dialog.ctrlEntered)
  }
}
