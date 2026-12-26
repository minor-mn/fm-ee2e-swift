import AppKit
import FmEe2eUml

/// UML の図を出す窓。.uml のフォルダーごとに1つ（同じフォルダーをもう一度開けば、その窓を前に出す）。
final class UmlWindows {
  static let shared = UmlWindows()

  private var windows: [String: UmlWindowController] = [:]

  /// 最後に前に出した窓のフォルダー（ウインドウのメニューの「UML」で前に出す）。
  fileprivate var lastDirectory: String?

  var hasWindow: Bool { !windows.isEmpty }

  /// [window] が UML の窓か。
  func owns(_ window: NSWindow) -> Bool { windows.values.contains { $0.window === window } }

  /// 最後に使った UML の窓を前に出す。開いていなければ false。
  func showLast() -> Bool {
    guard let controller = lastDirectory.flatMap({ windows[$0] }) ?? windows.values.first else { return false }
    controller.window.makeKeyAndOrderFront(nil)
    return true
  }

  /// [directory]（.uml）の窓を開き、[file]（.uml からのパス）の図を出す。
  /// 図のリンク（[[パス]]）は [openCode] で開く（開けなければ理由を返す）。
  func open(_ directory: String, file: String?, openCode: @escaping (String) -> String?) {
    if let controller = windows[directory] {
      controller.view.openCode = openCode
      controller.show(file)
      return
    }
    let controller = UmlWindowController(directory) { [weak self] in self?.windows[directory] = nil }
    controller.view.openCode = openCode
    windows[directory] = controller
    controller.show(file)
  }

  /// [directory] の窓を開いていれば、一覧と図を読み直す。
  func reload(_ directory: String) {
    windows[directory]?.view.reload()
  }
}

/// 1つの窓。閉じたら [onClose] を呼ぶ。
final class UmlWindowController: NSObject, NSWindowDelegate {
  init(_ directory: String, onClose: @escaping () -> Void) {
    self.onClose = onClose
    view = UmlView(directory)
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    super.init()
    let root = URL(fileURLWithPath: directory).deletingLastPathComponent().lastPathComponent
    window.title = tr("uml_window.title", ["name": root])
    window.appearance = NSAppearance(named: .darkAqua)
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.setFrameAutosaveName("fm-ee2e-uml")
    window.contentView = view
    window.makeFirstResponder(view)
  }

  let window: NSWindow
  let view: UmlView
  private let onClose: () -> Void

  /// 窓を前に出し、[file] の図を出す（図を窓の幅に合わせるので、窓を出してから）。
  func show(_ file: String?) {
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(view)
    view.reload()
    if let file {
      view.open(file)
    }
  }

  /// 前に戻ってきたら、書き換わった図を読み直す。
  func windowDidBecomeKey(_ notification: Notification) {
    UmlWindows.shared.lastDirectory = view.directory
    view.reload()
  }

  func windowWillClose(_ notification: Notification) {
    onClose()
  }
}

/// 左に図の一覧、右に図。キーで操作する。
///
/// - 一覧: ↑↓ で選び、Enter で右に出す。
/// - 図: 矢印キー・PageUp/PageDown・Home/End で動かし、+・- で拡大・縮小、0 で幅に合わせる。
/// - シーケンス図では ←→ で参加者を選び（横に動かすのは Shift+←→）、Enter かクリックで、その参加者のクラスがあるクラス図に飛ぶ。
/// - [[パス]] のリンクは、クラス図の箱のクリック・Enter か、選んでいる参加者・縁取ったクラスの E で、メインの窓で開く。
/// - 一覧と図を行き来するのは、Tab と、一覧での →・図の左端での ← だけ（一覧で選んだり、クリックしたりしても変えない）。
/// - Backspace で前に出していた図に戻る。
final class UmlView: NSView {
  init(_ directory: String) {
    self.directory = directory
    super.init(frame: .zero)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }

  let directory: String

  /// リンクのパスを開く（メインの窓の左のローカル）。開けなければ理由を返す。
  var openCode: ((String) -> String?)?

  /// 一覧の行。見出し（図の種類）と図のファイル。
  private enum Row {
    case heading(String)
    case file(UmlFile)
  }

  private var rows: [Row] = []

  /// 一覧のカーソル（[rows] の位置。図の行だけに乗る）。
  private var cursor = 0
  private var listScroll: CGFloat = 0

  /// 読んだ図（パスごと）。更新日時が変わったら読み直す。
  private struct Loaded {
    let modified: Date?
    let document: UmlDocument?
    let scene: UmlScene?
    let error: String?
  }

  private var loaded: [String: Loaded] = [:]

  /// 右に出している図のパスと、見ている位置・倍率。
  private struct Place {
    let path: String
    var offset: CGPoint
    var zoom: CGFloat

    /// 選んでいるシーケンス図の参加者。
    var selected: Int?

    /// リンクで飛んできたクラス図の箱（縁取りする）。
    var highlight: Int?
  }

  /// リンクの飛び先（クラス図のパスと、箱の位置・名前）。
  private struct LinkTarget {
    let path: String
    let node: Int
    let name: String
  }

  /// クラス図の箱の名前から、飛び先。読み直したら作り直す。
  private var linkIndex: [String: [LinkTarget]]?

  /// 飛び先が何か所かあるときに出す、選ぶための一覧とカーソル。
  private var chooser: (targets: [LinkTarget], cursor: Int)?

  /// 下の帯に出す知らせ（次の操作で消す）。
  private var notice: String?

  private var shown: Place?

  /// Backspace で戻る先。
  private var history: [Place] = []

  private enum Focus {
    case list
    case diagram
  }

  private var focus = Focus.list

  private var listWidth: CGFloat { min(320, max(200, bounds.width * 0.25)) }
  private var statusHeight: CGFloat { rowHeight + 8 }
  private var rowHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) + 6 }
  private var diagramArea: CGRect {
    CGRect(x: listWidth, y: 0, width: max(0, bounds.width - listWidth), height: max(0, bounds.height - statusHeight))
  }

  private var theme: Theme { Appearance.current.theme(.uml) }
  private var colors: ThemeColors { theme.colors }
  private var accent: Rgb { colors.accent ?? colors.cyan }

  private var font: NSFont {
    let spec = theme.font
    return spec.family.flatMap { NSFont(name: $0, size: CGFloat(spec.size)) } ?? .monospacedSystemFont(ofSize: CGFloat(spec.size), weight: .regular)
  }

  private var boldFont: NSFont { NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }

  /// 図の配色（設定ファイルの appearance.uml）。
  private var palette: UmlPalette {
    UmlPalette(colors: [
      .background: colors.background.nsColor(),
      .text: colors.text.nsColor(),
      .muted: colors.muted.nsColor(),
      .title: colors.text.nsColor(),
      .boxFill: colors.surfaceHigh.nsColor(),
      .boxStroke: accent.nsColor(),
      .line: colors.text.nsColor(0.85),
      .lifeline: colors.muted.nsColor(),
      .fragmentStroke: colors.muted.nsColor(),
      .fragmentTab: colors.surfaceHigh.nsColor(),
      .activationFill: colors.surface.nsColor(),
      .dividerFill: colors.surfaceHigh.nsColor(),
      .noteFill: colors.limeDark.nsColor(),
      .noteStroke: colors.lime.nsColor(0.8),
      .groupFill: colors.surface.nsColor(0.9),
      .groupStroke: colors.outline.nsColor(),
      .packageFill: colors.surface.nsColor(0.35),
      .packageStroke: colors.muted.nsColor(),
      .iconClass: colors.greenDeep.nsColor(),
      .iconAbstract: colors.cyanDark.nsColor(),
      .iconInterface: colors.purpleDeep.nsColor(),
      .iconEnum: colors.orangeDark.nsColor(),
      .iconText: colors.text.nsColor(),
      .highlight: colors.yellow.nsColor(),
    ])
  }

  // ---- 読み込み ----

  /// 一覧を読み直し、出している図が書き換わっていれば読み直す。
  func reload() {
    let files = listUmlFiles(directory)
    let selected = currentFile?.path
    var next: [Row] = []
    for (kind, key) in [(UmlKind.classDiagram, "uml_window.section.class"), (.sequence, "uml_window.section.sequence")] {
      let matched = files.filter { $0.kind == kind }
      if !matched.isEmpty {
        next.append(.heading(tr(key)))
        next += matched.map { .file($0) }
      }
    }
    let unread = files.filter { $0.kind == nil }
    if !unread.isEmpty {
      next.append(.heading(tr("uml_window.section.unread")))
      next += unread.map { .file($0) }
    }
    rows = next
    cursor = rows.firstIndex { if case .file(let f) = $0 { f.path == selected } else { false } } ?? firstFileRow(from: 0, step: 1) ?? 0
    for file in files where loaded[file.path].map({ $0.modified != file.modified }) == true {
      loaded[file.path] = nil
    }
    linkIndex = nil
    needsDisplay = true
  }

  private var currentFile: UmlFile? {
    guard cursor >= 0, cursor < rows.count, case .file(let file) = rows[cursor] else { return nil }
    return file
  }

  /// [path] の図を読んで並べる（読んであればそれを使う）。
  private func document(_ path: String) -> Loaded {
    if let found = loaded[path] {
      return found
    }
    let full = p.join(directory, path)
    let modified = (try? FileManager.default.attributesOfItem(atPath: full))?[.modificationDate] as? Date
    let result: Loaded
    do {
      let document = parseUml(try String(contentsOfFile: full, encoding: .utf8))
      result = Loaded(modified: modified, document: document, scene: layoutUml(document), error: nil)
    } catch {
      result = Loaded(modified: modified, document: nil, scene: nil, error: errorMessage(error))
    }
    loaded[path] = result
    return result
  }

  // ---- 図を出す・戻る ----

  /// [path] の図を右に出す。[remember] なら、今の図を Backspace で戻れるように覚える。
  func open(_ path: String, remember: Bool = true) {
    if let index = rows.firstIndex(where: { if case .file(let f) = $0 { f.path == path } else { false } }) {
      cursor = index
    }
    if shown?.path == path {
      needsDisplay = true
      return
    }
    if remember, let shown {
      history.append(shown)
    }
    shown = Place(path: path, offset: .zero, zoom: fitZoom(path))
    needsDisplay = true
  }

  private func back() {
    chooser = nil
    guard let previous = history.popLast() else { return }
    shown = previous
    if let index = rows.firstIndex(where: { if case .file(let f) = $0 { f.path == previous.path } else { false } }) {
      cursor = index
    }
    needsDisplay = true
  }

  /// 図の幅が窓に収まる倍率。大きくはせず、文字が読めないほどには小さくしない（はみ出す分は動かして見る）。
  private func fitZoom(_ path: String) -> CGFloat {
    guard let scene = document(path).scene, scene.size.width > 0 else { return 1 }
    return min(1, max(0.75, (diagramArea.width - 24) / scene.size.width))
  }

  // ---- リンク ----

  /// 出している図の、[target] の場所（シーケンス図の参加者は上下の箱の2つ）。
  private func anchors(_ target: UmlAnchor.Target) -> [CGRect] {
    guard let place = shown, let scene = document(place.path).scene else { return [] }
    return scene.anchors.filter { $0.target == target }.map(\.rect)
  }

  /// 出しているシーケンス図の参加者。シーケンス図でなければ nil。
  private var participants: [Participant]? {
    guard let place = shown else { return nil }
    return document(place.path).document?.sequence?.participants
  }

  /// クラス図の箱の名前から飛び先を引く表（.uml のクラス図をすべて読む）。
  private func links() -> [String: [LinkTarget]] {
    if let linkIndex {
      return linkIndex
    }
    var index: [String: [LinkTarget]] = [:]
    for case .file(let file) in rows where file.kind == .classDiagram {
      guard let diagram = document(file.path).document?.classDiagram else { continue }
      for (i, node) in diagram.nodes.enumerated() {
        for name in classNodeNames(node) {
          index[name, default: []].append(LinkTarget(path: file.path, node: i, name: node.name))
        }
      }
    }
    linkIndex = index
    return index
  }

  /// 参加者 [i] の飛び先（同じクラス図の同じ箱は1つにまとめる）。
  private func targets(_ i: Int) -> [LinkTarget] {
    guard let participants, i < participants.count else { return [] }
    let index = links()
    var found: [LinkTarget] = []
    for name in participantClassNames(participants[i]) {
      for target in index[name] ?? [] where !found.contains(where: { $0.path == target.path && $0.node == target.node }) {
        found.append(target)
      }
    }
    return found
  }

  /// 参加者を選ぶ。[delta] だけ左右に動かす（まだ選んでいなければ、見えている一番左の参加者）。
  /// 選べたら（選んでいる参加者が変わったら）true。
  @discardableResult
  private func selectParticipant(_ delta: Int) -> Bool {
    guard var place = shown, let participants, !participants.isEmpty else { return false }
    if let current = place.selected {
      let next = min(max(current + delta, 0), participants.count - 1)
      if next == current {
        return false
      }
      place.selected = next
    } else {
      let left = place.offset.x / place.zoom
      place.selected = participants.indices.first { i in anchors(.participant(i)).first.map { $0.maxX >= left } ?? false } ?? 0
    }
    shown = place
    reveal(anchors(.participant(place.selected!)).first, vertically: false)
    needsDisplay = true
    return true
  }

  /// 出しているクラス図の箱の数（クラス図でなければ 0）。
  private var classNodeCount: Int {
    guard let place = shown else { return 0 }
    return document(place.path).document?.classDiagram?.nodes.count ?? 0
  }

  /// クラス図の箱を、[dx]・[dy] の向きで一番近い箱に移す（まだ選んでいなければ、見えている範囲の真ん中に一番近い箱）。
  /// 近さは、向きに沿った距離に、横へのずれを2倍して足したもの。その向きに箱がなければそのまま。
  /// 選べたら（選んでいる箱が変わったら）true。
  @discardableResult
  private func selectClass(_ dx: CGFloat, _ dy: CGFloat) -> Bool {
    guard var place = shown, let scene = document(place.path).scene else { return false }
    let rects = scene.anchors.compactMap { anchor -> (Int, CGRect)? in
      if case .classNode(let i) = anchor.target { (i, anchor.rect) } else { nil }
    }
    guard !rects.isEmpty else { return false }
    let center = { (r: CGRect) in CGPoint(x: r.midX, y: r.midY) }
    if let current = place.highlight, let from = rects.first(where: { $0.0 == current })?.1 {
      let c = center(from)
      let best = rects.filter { $0.0 != current }.compactMap { (i, r) -> (Int, CGFloat)? in
        let p = center(r)
        let along = (p.x - c.x) * dx + (p.y - c.y) * dy
        let across = abs((p.x - c.x) * dy) + abs((p.y - c.y) * dx)
        // 向きに沿って前にある箱だけ（斜め45度より向きに近いもの）。
        guard along > 1, across <= along * 2 else { return nil }
        return (i, along + across * 2)
      }.min { $0.1 < $1.1 }
      guard let best else { return false }
      place.highlight = best.0
    } else {
      let area = diagramArea
      let middle = CGPoint(x: (place.offset.x + (area.width - 24) / 2) / place.zoom, y: (place.offset.y + (area.height - 24) / 2) / place.zoom)
      place.highlight = rects.min { hypot(center($0.1).x - middle.x, center($0.1).y - middle.y) < hypot(center($1.1).x - middle.x, center($1.1).y - middle.y) }!.0
    }
    shown = place
    reveal(rects.first { $0.0 == place.highlight }?.1, vertically: true)
    needsDisplay = true
    return true
  }

  /// 参加者 [i] のクラスに飛ぶ。飛び先が何か所かあれば、選ぶ一覧を出す。
  private func follow(_ i: Int) {
    guard var place = shown else { return }
    place.selected = i
    shown = place
    let found = targets(i)
    switch found.count {
    case 0:
      notice = tr("uml_window.no_link", ["name": participants?[i].label.replacingOccurrences(of: "\n", with: " ") ?? ""])
    case 1:
      jump(found[0])
    default:
      chooser = (found, 0)
    }
    needsDisplay = true
  }

  /// クラス図 [target] に飛び、その箱を縁取って真ん中に出す。今の図は Backspace で戻れるように覚える。
  private func jump(_ target: LinkTarget) {
    chooser = nil
    if let shown {
      history.append(shown)
    }
    if let index = rows.firstIndex(where: { if case .file(let f) = $0 { f.path == target.path } else { false } }) {
      cursor = index
    }
    let zoom = shown?.path == target.path ? shown!.zoom : fitZoom(target.path)
    shown = Place(path: target.path, offset: .zero, zoom: zoom, highlight: target.node)
    reveal(anchors(.classNode(target.node)).first, vertically: true, center: true)
    needsDisplay = true
  }

  /// 図の中の [rect] が見えるように動かす。
  private func reveal(_ rect: CGRect?, vertically: Bool, center: Bool = false) {
    guard var place = shown, let rect else { return }
    let area = diagramArea
    let r = CGRect(x: rect.minX * place.zoom, y: rect.minY * place.zoom, width: rect.width * place.zoom, height: rect.height * place.zoom)
    let visible = CGRect(x: place.offset.x, y: place.offset.y, width: area.width - 24, height: area.height - 24)
    if center {
      place.offset = CGPoint(x: r.midX - visible.width / 2, y: r.midY - visible.height / 2)
    } else {
      if r.minX < visible.minX || r.maxX > visible.maxX {
        place.offset.x = r.midX - visible.width / 2
      }
      if vertically, r.minY < visible.minY || r.maxY > visible.maxY {
        place.offset.y = r.midY - visible.height / 2
      }
    }
    clamp(&place)
    shown = place
  }

  /// 図のリンク（リポジトリの一番上からのパス）をメインの窓で開く。リンクがない・見つからないときは下の帯に出す。
  private func openLink(_ link: String?, name: String) {
    guard let link else {
      notice = tr("uml_window.no_file_link", ["name": name.replacingOccurrences(of: "\n", with: " ")])
      return
    }
    let relative = link.replacingOccurrences(of: #"^(\./|/)+"#, with: "", options: .regularExpression)
    let path = p.join(p.dirname(directory), relative)
    guard FileManager.default.fileExists(atPath: path) else {
      notice = tr("uml_window.file_missing", ["path": relative])
      return
    }
    notice = openCode?(path)
  }

  /// 選んでいる参加者か、縁取っているクラスのリンクを開く（E）。
  private func openSelected() {
    guard let place = shown, let document = document(place.path).document else { return }
    if let selected = place.selected, let participant = document.sequence?.participants[selected] {
      openLink(participant.link, name: participant.label)
    } else if let highlight = place.highlight, let node = document.classDiagram?.nodes[highlight] {
      openLink(node.link, name: node.name)
    }
  }

  /// 窓の中の [point] にある、図の選べる場所。
  private func anchor(at point: CGPoint) -> UmlAnchor.Target? {
    guard let place = shown, let scene = document(place.path).scene, diagramArea.contains(point) else { return nil }
    let area = diagramArea
    let p = CGPoint(x: (point.x - area.minX - 12 + place.offset.x) / place.zoom, y: (point.y - area.minY - 12 + place.offset.y) / place.zoom)
    return scene.anchors.last { $0.rect.contains(p) }?.target
  }

  /// 見ている位置を、図の外に出すぎないようにする。
  private func clamp(_ place: inout Place) {
    guard let scene = document(place.path).scene else { return }
    let area = diagramArea
    let maxX = max(0, scene.size.width * place.zoom - area.width + 24)
    let maxY = max(0, scene.size.height * place.zoom - area.height + 24)
    place.offset.x = min(max(place.offset.x, 0), maxX)
    place.offset.y = min(max(place.offset.y, 0), maxY)
  }

  private func pan(_ dx: CGFloat, _ dy: CGFloat) {
    guard var place = shown else { return }
    place.offset.x += dx
    place.offset.y += dy
    clamp(&place)
    shown = place
    needsDisplay = true
  }

  /// 倍率を [factor] 倍にする。[anchor]（窓の中の点）の下の図の位置を動かさない。
  private func zoom(_ factor: CGFloat, anchor: CGPoint? = nil) {
    guard var place = shown else { return }
    let area = diagramArea
    let point = anchor ?? CGPoint(x: area.midX, y: area.midY)
    let next = min(4, max(0.1, place.zoom * factor))
    let local = CGPoint(x: point.x - area.minX - 12, y: point.y - area.minY - 12)
    place.offset.x = (place.offset.x + local.x) / place.zoom * next - local.x
    place.offset.y = (place.offset.y + local.y) / place.zoom * next - local.y
    place.zoom = next
    clamp(&place)
    shown = place
    needsDisplay = true
  }

  // ---- キー・マウス ----

  override func keyDown(with event: NSEvent) {
    let shift = event.modifierFlags.contains(.shift)
    let step: CGFloat = shift ? 300 : 60
    let page = diagramArea.height * 0.9
    notice = nil
    // 飛び先を選ぶ一覧を出している間は、その一覧だけを動かす。
    if let (found, current) = chooser {
      switch event.keyCode {
      case 126: chooser = (found, max(0, current - 1))
      case 125: chooser = (found, min(found.count - 1, current + 1))
      case 36, 76: jump(found[current])
      case 53, 51: chooser = nil
      default: break
      }
      needsDisplay = true
      return
    }
    switch event.keyCode {
    case 48:  // Tab
      focus = focus == .list ? .diagram : .list
      needsDisplay = true
      return
    case 51:  // Backspace
      back()
      return
    case 14 where focus == .diagram:  // E
      openSelected()
      needsDisplay = true
      return
    case 36, 76:  // Enter
      if focus == .list, let file = currentFile {
        // 一覧で選んでも、一覧を選んだままにする（図に移るのは Tab と →）。
        open(file.path)
      } else if focus == .diagram, let selected = shown?.selected, participants != nil {
        follow(selected)
      } else if focus == .diagram, shown?.highlight != nil, classNodeCount > 0 {
        // クラス図では、選んでいる箱をクリックしたときと同じく、コードを開く。
        openSelected()
      }
      return
    default:
      break
    }
    if focus == .list {
      switch event.keyCode {
      case 126: moveCursor(-1)
      case 125: moveCursor(1)
      case 116: moveCursor(-10)
      case 121: moveCursor(10)
      case 115: moveCursor(-rows.count)
      case 119: moveCursor(rows.count)
      case 124:  // → で図へ
        focus = .diagram
        needsDisplay = true
      default: diagramKey(event, step: step, page: page)
      }
      return
    }
    // ← で左の端まで来ていれば（それより左に選べるものがなければ）、一覧へ。
    func leftOrList(_ moved: Bool) {
      if !moved {
        focus = .list
        needsDisplay = true
      }
    }
    // シーケンス図の ←→ は参加者を選ぶ。横に動かすのは Shift+←→。
    // クラス図の矢印キーは、その向きの一番近い箱を選ぶ。動かすのは Shift+矢印。
    let sequence = participants.map { !$0.isEmpty } ?? false
    let classes = !shift && classNodeCount > 0
    switch event.keyCode {
    case 123 where sequence && !shift: leftOrList(selectParticipant(-1))
    case 124 where sequence && !shift: selectParticipant(1)
    case 123 where classes: leftOrList(selectClass(-1, 0))
    case 124 where classes: selectClass(1, 0)
    case 126 where classes: selectClass(0, -1)
    case 125 where classes: selectClass(0, 1)
    case 123 where !shift && shown.map({ document($0.path).scene == nil }) ?? true: leftOrList(false)
    case 123: pan(sequence || classNodeCount > 0 ? -60 : -step, 0)
    case 124: pan(sequence || classNodeCount > 0 ? 60 : step, 0)
    case 126: pan(0, classNodeCount > 0 ? -60 : -step)
    case 125: pan(0, classNodeCount > 0 ? 60 : step)
    case 116: pan(0, -page)
    case 121: pan(0, page)
    case 115: pan(-.infinity, -.infinity)
    case 119: pan(0, .infinity)
    default: diagramKey(event, step: step, page: page)
    }
  }

  /// どちらを選んでいても効く、図の倍率のキー。
  private func diagramKey(_ event: NSEvent, step: CGFloat, page: CGFloat) {
    switch event.charactersIgnoringModifiers {
    case "+", "=", ";": zoom(1.25)
    case "-": zoom(0.8)
    case "0":
      if var place = shown {
        place.zoom = fitZoom(place.path)
        place.offset = .zero
        shown = place
        needsDisplay = true
      }
    default: break
    }
  }

  private func moveCursor(_ delta: Int) {
    guard !rows.isEmpty else { return }
    let target = min(max(cursor + delta, 0), rows.count - 1)
    cursor = firstFileRow(from: target, step: delta < 0 ? -1 : 1) ?? firstFileRow(from: target, step: delta < 0 ? 1 : -1) ?? cursor
    needsDisplay = true
  }

  /// [from] から [step] の向きにある、最初の図の行。
  private func firstFileRow(from: Int, step: Int) -> Int? {
    var i = from
    while i >= 0 && i < rows.count {
      if case .file = rows[i] { return i }
      i += step
    }
    return nil
  }

  override func mouseDown(with event: NSEvent) {
    // クリックでは、選んでいる側（一覧・図）を変えない（変えるのは Tab と ←→）。
    let point = convert(event.locationInWindow, from: nil)
    dragging = point.x >= listWidth
    if point.x < listWidth {
      let index = Int((point.y - 8 + listScroll) / rowHeight)
      if index >= 0, index < rows.count, case .file(let file) = rows[index] {
        cursor = index
        open(file.path)
      }
    } else {
      notice = nil
      if let found = chooser {
        // 一覧の行をクリックしたらそこへ飛び、外なら閉じる。
        if let row = chooserRow(at: point), row < found.targets.count {
          jump(found.targets[row])
        } else {
          chooser = nil
        }
      } else {
        switch anchor(at: point) {
        case .participant(let i)?:
          follow(i)
        case .classNode(let i)?:
          // クラス図の箱は、縁取ってリンクを開く。
          shown?.highlight = i
          openSelected()
        case nil:
          break
        }
      }
    }
    needsDisplay = true
  }

  /// 図の上で押したまま動かしている。
  private var dragging = false

  override func mouseDragged(with event: NSEvent) {
    if dragging {
      pan(-event.deltaX, -event.deltaY)
    }
  }

  override func scrollWheel(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if point.x < listWidth {
      let total = CGFloat(rows.count) * rowHeight + 16
      listScroll = min(max(0, listScroll - event.scrollingDeltaY), max(0, total - (bounds.height - statusHeight)))
      needsDisplay = true
      return
    }
    // ⌘ を押しながらのスクロールは拡大・縮小。
    if event.modifierFlags.contains(.command) {
      zoom(event.scrollingDeltaY > 0 ? 1.1 : 1 / 1.1, anchor: point)
      return
    }
    let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
    pan(-event.scrollingDeltaX * scale, -event.scrollingDeltaY * scale)
  }

  override func magnify(with event: NSEvent) {
    zoom(1 + event.magnification, anchor: convert(event.locationInWindow, from: nil))
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    needsDisplay = true
  }

  // ---- 描画 ----

  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    colors.background.nsColor().setFill()
    bounds.fill()
    drawDiagram(context)
    drawList()
    drawStatus()
    drawChooser()
  }

  /// 飛び先を選ぶ一覧の枠（図の上の真ん中）。
  private var chooserRect: CGRect? {
    guard let chooser else { return nil }
    let area = diagramArea
    let width = min(area.width - 40, 640)
    let height = CGFloat(chooser.targets.count + 1) * rowHeight + 16
    return CGRect(x: area.midX - width / 2, y: max(20, area.midY - height / 2), width: width, height: height)
  }

  /// 一覧の [point] の行（見出しの下から 0）。
  private func chooserRow(at point: CGPoint) -> Int? {
    guard let rect = chooserRect, rect.contains(point) else { return nil }
    let row = Int((point.y - rect.minY - 8) / rowHeight) - 1
    return row >= 0 ? row : nil
  }

  private func drawChooser() {
    guard let chooser, let rect = chooserRect else { return }
    colors.surfaceHigh.nsColor().setFill()
    NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
    accent.nsColor().setStroke()
    NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).stroke()
    text(tr("uml_window.choose_link"), CGPoint(x: rect.minX + 12, y: rect.minY + 8 + 3), colors.muted, bold: true, width: rect.width - 24)
    for (i, target) in chooser.targets.enumerated() {
      let y = rect.minY + 8 + CGFloat(i + 1) * rowHeight
      if i == chooser.cursor {
        let selection = colors.selection ?? colors.selected
        selection.nsColor(colors.cursorAlpha(selection)).setFill()
        CGRect(x: rect.minX + 6, y: y, width: rect.width - 12, height: rowHeight).fill()
      }
      text("\(target.name)   \(target.path)", CGPoint(x: rect.minX + 14, y: y + 3), colors.text, width: rect.width - 28)
    }
  }

  private func text(_ string: String, _ point: CGPoint, _ color: Rgb, bold: Bool = false, width: CGFloat? = nil) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingTail
    let attributed = NSAttributedString(
      string: string, attributes: [.font: bold ? boldFont : font, .foregroundColor: color.nsColor(), .paragraphStyle: paragraph]
    )
    if let width {
      attributed.draw(with: CGRect(x: point.x, y: point.y, width: max(0, width), height: rowHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    } else {
      attributed.draw(at: point)
    }
  }

  private func drawList() {
    let area = CGRect(x: 0, y: 0, width: listWidth, height: bounds.height - statusHeight)
    colors.surface.nsColor().setFill()
    area.fill()
    // 選んでいる側の境目を、タブの色にする。
    (focus == .list ? accent : colors.outline).nsColor().setFill()
    CGRect(x: area.maxX - 1, y: 0, width: 1, height: area.height).fill()
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: area).addClip()
    // カーソルが見える位置までずらす。
    let cursorTop = CGFloat(cursor) * rowHeight
    if cursorTop - listScroll < 0 {
      listScroll = cursorTop
    } else if cursorTop + rowHeight - listScroll > area.height - 16 {
      listScroll = cursorTop + rowHeight - area.height + 16
    }
    if rows.isEmpty {
      text(tr("uml_pane.empty"), CGPoint(x: 12, y: 8), colors.muted, width: area.width - 24)
    }
    for (index, row) in rows.enumerated() {
      let y = 8 + CGFloat(index) * rowHeight - listScroll
      if y + rowHeight < 0 || y > area.height {
        continue
      }
      switch row {
      case .heading(let title):
        text(title, CGPoint(x: 10, y: y + 3), colors.muted, bold: true, width: area.width - 20)
      case .file(let file):
        if index == cursor {
          let selection = colors.selection ?? colors.selected
          selection.nsColor(colors.cursorAlpha(selection, focused: focus == .list)).setFill()
          CGRect(x: 4, y: y, width: area.width - 9, height: rowHeight).fill()
        }
        let name = (file.path as NSString).lastPathComponent
        text(name, CGPoint(x: 20, y: y + 3), file.path == shown?.path ? accent : colors.text, bold: file.path == shown?.path, width: area.width - 32)
      }
    }
    NSGraphicsContext.restoreGraphicsState()
  }

  private func drawDiagram(_ context: CGContext) {
    let area = diagramArea
    guard let place = shown else {
      text(tr("uml_window.choose"), CGPoint(x: area.minX + 16, y: 16), colors.muted, width: area.width - 32)
      return
    }
    let loaded = document(place.path)
    if let error = loaded.error {
      text(tr("uml_window.read_failed", ["error": error]), CGPoint(x: area.minX + 16, y: 16), colors.error, width: area.width - 32)
      return
    }
    guard let scene = loaded.scene else {
      return
    }
    context.saveGState()
    context.clip(to: area)
    context.translateBy(x: area.minX + 12 - place.offset.x, y: area.minY + 12 - place.offset.y)
    context.scaleBy(x: place.zoom, y: place.zoom)
    scene.draw(in: context, palette: palette)
    // 選んでいる参加者と、飛んできたクラスの縁取り。
    var marked: [CGRect] = []
    if let selected = place.selected {
      marked += anchors(.participant(selected))
    }
    if let highlight = place.highlight {
      marked += anchors(.classNode(highlight))
    }
    context.setStrokeColor(palette[.highlight].cgColor)
    context.setLineWidth(max(2, 3 / place.zoom))
    for rect in marked {
      context.stroke(rect.insetBy(dx: -3, dy: -3))
    }
    context.restoreGState()
  }

  private func drawStatus() {
    let y = bounds.height - statusHeight
    colors.surface.nsColor().setFill()
    CGRect(x: 0, y: y, width: bounds.width, height: statusHeight).fill()
    colors.outline.nsColor().setFill()
    CGRect(x: 0, y: y, width: bounds.width, height: 1).fill()
    let keys = participants?.isEmpty == false ? "uml_window.keys_sequence" : classNodeCount > 0 ? "uml_window.keys_class" : "uml_window.keys"
    var parts = [tr(keys)]
    if let place = shown {
      parts.insert(loaded[place.path]?.scene == nil ? place.path : "\(place.path)  \(Int((place.zoom * 100).rounded()))%", at: 0)
      let count = loaded[place.path]?.document?.unsupported.count ?? 0
      if count > 0 {
        parts.append(tr("uml_window.unsupported", ["count": count]))
      }
      // 選んでいる参加者の飛び先の数。
      if let selected = place.selected, let participant = participants?[selected] {
        parts.insert(tr("uml_window.selected", ["name": participant.label.replacingOccurrences(of: "\n", with: " "), "count": targets(selected).count]), at: 1)
      }
      // 選んでいるクラスと、そのコードのリンク。
      if let highlight = place.highlight, let node = loaded[place.path]?.document?.classDiagram?.nodes[highlight] {
        parts.insert(node.link.map { "\(node.name) → \($0)" } ?? node.name, at: 1)
      }
    }
    if let notice {
      parts.insert(notice, at: 0)
    }
    text(parts.joined(separator: "   "), CGPoint(x: 12, y: y + 4), notice == nil ? colors.muted : colors.statusbar, width: bounds.width - 24)
  }
}
