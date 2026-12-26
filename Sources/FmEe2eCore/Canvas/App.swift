import Foundation

protocol View: AnyObject {
  func draw(_ screen: Screen)
  func handleKey(_ key: Key)
  var focusedField: InputField? { get }
}

extension View { var focusedField: InputField? { nil } }

/// 描画とキー入力の振り分け。ダイアログは積み重ね、最前面だけがキーを受け取る。
final class App {
  init(_ host: CanvasHost = CanvasHost()) { self.host = host }

  let host: CanvasHost
  var root: View!
  private var modals: [View] = []
  private var scheduled = false
  private var done = false
  private var doneWaiters: [CheckedContinuation<Void, Never>] = []
  private var status: String?
  private var statusTimer: OneShotTimer?

  var hasModal: Bool { !modals.isEmpty }
  var topModal: View? { modals.last }
  var modalCount: Int { modals.count }
  var activeTheme = ThemeKey.defaults

  func gridSize(_ width: Int, _ height: Int, theme: ThemeKey) -> (Int, Int) {
    host.sizer?.gridSize(width, height, from: .window, to: theme) ?? (width, height)
  }

  func run(_ initial: View) async {
    root = initial
    host.focusedField = { [unowned self] in (modals.last ?? root)?.focusedField }
    host.onKey = { [unowned self] key in
      (modals.last ?? root!).handleKey(key)
      requestRender()
    }
    host.onResize = { [unowned self] in requestRender() }
    host.onShiftChange = { [unowned self] in requestRender() }
    requestRender()
    if !done { await withCheckedContinuation { doneWaiters.append($0) } }
  }

  func quit() {
    guard !done else { return }
    done = true
    for waiter in doneWaiters { waiter.resume() }
    doneWaiters.removeAll()
  }

  func showModal<T>(_ build: (@escaping (T) -> Void) -> View) async -> T {
    await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
      var completed = false
      weak var shown: View?
      let view = build { [unowned self] result in
        if let shown { modals.removeAll { $0 === shown } }
        requestRender()
        if !completed { completed = true; continuation.resume(returning: result) }
      }
      shown = view
      modals.append(view)
      requestRender()
    }
  }

  func openModal(_ view: View) -> () -> Void {
    modals.append(view)
    requestRender()
    return { [unowned self] in modals.removeAll { $0 === view }; requestRender() }
  }

  func showStatus(_ text: String) {
    status = text
    statusTimer?.cancel()
    statusTimer = OneShotTimer(milliseconds: 4000) { [weak self] in self?.status = nil; self?.requestRender() }
    requestRender()
  }

  func requestRender() {
    guard !scheduled else { return }
    scheduled = true
    DispatchQueue.main.async { MainActor.assumeIsolated { self.render() } }
  }

  private func render() {
    scheduled = false
    guard !done, root != nil else { return }
    Theme.active = Appearance.current.window
    let screen = Screen(host.width, host.height, sizer: host.sizer)
    screen.fill(0, 0, screen.width, screen.height, Style())
    root.draw(screen)
    if !modals.isEmpty { screen.removeImages() }
    for modal in modals {
      screen.removeCursors()
      screen.layer(0, 0, screen.width, screen.height, theme: .window, clear: true) { modal.draw($0) }
    }
    if let status {
      screen.layer(0, 0, screen.width, screen.height, theme: .window, clear: true) { s in
        let text = " \(truncate(status, max(0, s.width - 4))) "
        s.text(max(0, s.width - 1 - textWidth(text)), s.height - 2, text, Style(fg: Palette.statusbar, bg: Palette.surfaceHigh))
      }
    }
    host.present(screen)
  }
}
