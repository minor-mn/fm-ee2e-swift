import AppKit

final class MarkdownScroll: SelectionSource {
  init(_ app: App) {
    self.app = app
  }

  let app: App
  var lines: [MarkdownLine] = []
  var top = 0
  var rows = 0

  var lineCount: Int { lines.count }

  var firstVisibleLine: Int { top }

  /// 全角の文字は、右半分のセルを空文字にする。
  func lineCells(_ line: Int) -> (cells: [String], continues: Bool) {
    guard line >= 0 && line < lines.count else { return ([], false) }
    var cells: [String] = []
    for span in lines[line] {
      for character in span.text {
        cells.append(String(character))
        if textWidth(String(character)) > 1 {
          cells.append("")
        }
      }
    }
    return (cells, false)
  }

  func scrollLines(_ delta: Int) {
    top = min(max(top + delta, 0), max(0, lines.count - rows))
    app.requestRender()
  }
}

/// ローカルの窓のカーソルの画像・動画（SSH の窓では画像だけ、Google Drive の窓では動画は小さいものだけ）を、反対側の窓の上に重ねて出す。
final class PreviewOverlay {
  init(_ app: App) {
    self.app = app
  }

  let app: App

  /// V でオン・オフを切り替える。最初はオフ。
  var on = false

  /// 重ねているプレビュー（[previewId]）。
  private var id: String?
  private var timer: OneShotTimer?

  /// 作ったプレビュー。作れなかったものは nil。
  private var previews = OrderedMap<String, NSImage?>()

  /// 大きすぎてプレビューしないと案内した Google Drive の動画（[previewId]）。カーソルが離れるまで、案内し直さない。
  private var tooLargeId: String?

  /// プレビューがオンで、窓 [pane] のカーソルがプレビューできるファイルに乗っていれば、その項目と種類。
  /// SSH の窓では、画像だけ（動画は大きく、ファイルをまるごと読まないと1コマも出せないため）。
  /// Google Drive の窓では、動画は [DrivePane.videoPreviewLimit] 以下のものだけ。大きいものは、出さずにステータスに案内する。
  /// Markdown は、ローカルの窓の、圧縮ファイルの中でないものだけ。
  func target(_ pane: Pane) -> (Entry, PreviewKind)? {
    var tooLarge: String?
    defer {
      if let tooLarge, tooLarge != tooLargeId {
        app.showStatus(tr("preview_overlay.too_large", ["size": formatBytes(DrivePane.videoPreviewLimit)]))
      }
      tooLargeId = tooLarge
    }
    if !on || !pane.ready {
      return nil
    }
    guard let entry = pane.current, !entry.isDir else {
      return nil
    }
    if isMarkdownName(entry.name) {
      return (pane as? LocalPane).map { !$0.inArchive } == true ? (entry, .markdown) : nil
    }
    guard let kind = previewKindOf(entry.name) else {
      return nil
    }
    if let remote = pane as? RemotePane {
      return kind == .image && remote.ssh != nil && entry.data is RemoteEntry ? (entry, kind) : nil
    }
    if let drive = pane as? DrivePane {
      if drive.tooLargeToPreview(entry, kind) {
        tooLarge = previewId(pane, entry)
        return nil
      }
      return (entry, kind)
    }
    return pane is LocalPane ? (entry, kind) : nil
  }

  /// [pane] の [entry] のプレビューの窓を描く。画像はカーソルが少し止まってから作る。
  func draw(_ screen: Screen, _ pane: Pane, _ entry: Entry, _ kind: PreviewKind, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
    if kind == .markdown, let local = pane as? LocalPane {
      drawMarkdown(screen, p.absolute(local.pathOf(entry)), entry.name, x, y, w, h)
      return
    }
    let bg = Style()
    let id = previewId(pane, entry)
    if id != self.id {
      self.id = id
      timer?.cancel()
      if !previews.containsKey(id) {
        timer = OneShotTimer(milliseconds: 150) { [weak self] in
          Task { await self?.load(pane, id, entry, kind) }
        }
      }
    }
    screen.fill(x, y, w, h, bg)
    screen.box(x, y, w, h, bg.copyWith(fg: Palette.outline), title: "Preview", titleStyle: bg.copyWith(fg: Palette.lime))
    screen.text(x + 1, y + 1, truncate(entry.name, w - 2), bg.copyWith(fg: Palette.muted))
    if let image = previews[id] ?? nil {
      screen.images.append(ScreenImage(x + 1, y + 2, w - 2, h - 3, image))
    } else {
      screen.text(x + 2, y + 2, previews.containsKey(id) ? tr("preview_overlay.unavailable") : tr("preview_overlay.loading"), bg.copyWith(fg: Palette.muted))
    }
  }

  /// 読んだ Markdown。[stamp]（更新日時と大きさ）か幅が変われば読み直す。読めなければ [lines] は nil。
  private var markdown: (path: String, stamp: String, width: Int, lines: [MarkdownLine]?)?

  private lazy var markdownView = MarkdownScroll(app)

  /// Markdown のファイル [path] を、整えて描く。描くたびに更新日時を見るので、エディタで保存すれば描き直す。
  private func drawMarkdown(_ screen: Screen, _ path: String, _ name: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
    let bg = Style()
    // 枠の内側に1桁ずつ空ける。
    let width = max(1, w - 4)
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    let stamp = "\((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\((attributes?[.size] as? Int) ?? -1)"
    if markdown == nil || markdown!.path != path || markdown!.stamp != stamp || markdown!.width != width {
      if markdown?.path != path {
        markdownView.top = 0
      }
      // 大きすぎるファイルは読まない。
      let size = (attributes?[.size] as? Int) ?? 0
      let data = size <= 4 * 1024 * 1024 ? FileManager.default.contents(atPath: path) : nil
      markdown = (path, stamp, width, data.map { renderMarkdown(String(decoding: $0, as: UTF8.self), width: width) })
    }
    screen.fill(x, y, w, h, bg)
    screen.box(x, y, w, h, bg.copyWith(fg: Palette.outline), title: "Preview", titleStyle: bg.copyWith(fg: Palette.lime))
    screen.text(x + 1, y + 1, truncate(name, w - 2), bg.copyWith(fg: Palette.muted))
    guard let lines = markdown?.lines else {
      screen.text(x + 2, y + 2, tr("preview_overlay.unavailable"), bg.copyWith(fg: Palette.muted))
      return
    }
    let view = markdownView
    view.lines = lines
    view.rows = max(0, h - 3)
    view.top = min(max(view.top, 0), max(0, lines.count - view.rows))
    screen.layer(x + 2, y + 2, width, view.rows, theme: screen.theme, selection: view) { s in
      s.fill(0, 0, s.width, s.height, bg)
      for (row, line) in lines.dropFirst(view.top).prefix(s.height).enumerated() {
        var col = 0
        for span in line where col < s.width {
          col += s.text(col, row, span.text, markdownStyle(span, bg), maxWidth: s.width - col)
        }
      }
    }
  }

  /// [entry] のプレビュー用の名前。変わったら作り直す。
  private func previewId(_ pane: Pane, _ entry: Entry) -> String {
    if let local = pane as? LocalPane {
      return local.previewId(entry)
    }
    let modified = entry.modified.map { "\($0.timeIntervalSince1970)" } ?? "null"
    return "\(pane.location)/\(entry.name)|\(entry.size.map(String.init) ?? "null")|\(modified)"
  }

  private func load(_ pane: Pane, _ id: String, _ entry: Entry, _ kind: PreviewKind) async {
    // 作れなければ「プレビューできません」と出す。
    var image: NSImage?
    if let local = pane as? LocalPane {
      image = (try? await local.preview(entry) { path in await makePreview(path, kind) }) ?? nil
    } else if let drive = pane as? DrivePane {
      image = (try? await drive.preview(entry) { path in await makePreview(path, kind) }) ?? nil
    } else if let remote = pane as? RemotePane, let connection = remote.ssh {
      image = (try? await connection.run("cat -- \(shQuote(remote.pathOf(entry)))")).flatMap(makePreview)
    }
    // 古いものから捨て、最近の分だけ覚えておく。
    previews.removeValue(forKey: id)
    previews[id] = .some(image)
    if previews.count > 30, let first = previews.keys.first {
      previews.removeValue(forKey: first)
    }
    app.requestRender()
  }
}
