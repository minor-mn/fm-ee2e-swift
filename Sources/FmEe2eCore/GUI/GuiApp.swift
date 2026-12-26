import AppKit

func loadConfig() async -> (AppConfig, String?) {
  do { return (try await AppConfig.load(), nil) }
  catch { return (AppConfig(), tr("run_app.config_unreadable", ["error": errorMessage(error)])) }
}

func showMissingFonts(_ app: App, _ appearance: Appearance) {
  guard !appearance.missingFonts.isEmpty else { return }
  app.showStatus(tr("run_app.missing_fonts", ["fonts": appearance.missingFonts.joined(separator: tr("run_app.font_separator"))]))
}

func runMain(_ host: CanvasHost, _ config: AppConfig, _ configError: String?, started: (MainView) -> Void) async {
  Appearance.current = config.appearance
  let app = App(host)
  let main = MainView(app, config: config)
  if let configError { Task { await app.showError(configError) } }
  showMissingFonts(app, config.appearance)
  started(main)
  await app.run(main)
  await deleteOpenTemps()
}

public func runFmEe2eGUI() -> Never {
  importLoginEnvironment()
  // 左の窓は今いるフォルダーで始まる。Finder や Dock から起動すると、今いるフォルダーが / になるので、
  // 前回終了したときの左のローカルのフォルダーにする。シェルの今いるフォルダーが消えていると空になるので、
  // シェルが PWD に残したフォルダーにする。どちらも、なくなっていれば、あるところまで上のフォルダーへさかのぼる。
  let current = FileManager.default.currentDirectoryPath
  let start: String? =
    current == "/" ? GuiState.load().lastLocalDir ?? NSHomeDirectory()
    : current.isEmpty ? ProcessInfo.processInfo.environment["PWD"] ?? NSHomeDirectory()
    : nil
  if let start {
    FileManager.default.changeCurrentDirectoryPath(nearestExistingDirectory(start))
  }
  let application = NSApplication.shared
  application.setActivationPolicy(.regular)
  let delegate = GuiAppDelegate()
  application.delegate = delegate
  withExtendedLifetime(delegate) {
    application.run()
  }
  ChildProcesses.terminateAll()
  exit(0)
}

/// [path] がフォルダーとしてあればそのまま、なければあるところまで上のフォルダー。絶対パスでなければホーム。
private func nearestExistingDirectory(_ path: String) -> String {
  guard path.hasPrefix("/") else { return NSHomeDirectory() }
  var dir = (path as NSString).standardizingPath
  while true {
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue {
      return dir
    }
    if dir == "/" {
      return NSHomeDirectory()
    }
    dir = (dir as NSString).deletingLastPathComponent
  }
}

/// 窓を作り、メイン画面を出す。
/// ウインドウのメニューの、出し分ける項目の印。
private enum WindowMenuTag {
  static let filer = 1
  static let uml = 2
  static let separator = 3
}

private final class GuiAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation, NSMenuDelegate {
  private var window: NSWindow?

  /// 終了する（⌘Q・窓を閉じる・メニューや Dock の終了）。
  private var requestQuit: (() -> Void)?

  private var host: CanvasHost?
  private var main: MainView?

  /// 窓の後ろをぼかす view（appearance.window.blur）。
  private var blurView: NSVisualEffectView?

  /// 設定ファイル・文言ファイルの最終更新メタデータ（前面復帰のたびに全文を読むのを避ける）。
  private struct FileStamp: Equatable {
    let exists: Bool
    let size: Int
    let modified: Date?

    static func of(_ path: String) -> FileStamp {
      let s = statPath(path)
      return FileStamp(exists: s.type != .notFound, size: s.size, modified: s.modified)
    }
  }

  private var configStamp = FileStamp(exists: false, size: 0, modified: nil)
  private var stringsStamp = FileStamp(exists: false, size: 0, modified: nil)

  /// 今の画面の言葉（設定の language）。
  private var language = "ja"

  func applicationDidFinishLaunching(_ notification: Notification) {
    Task { await start() }
  }

  /// 前面に戻るたびに、設定ファイルが変わっていれば読み直して反映する。
  func applicationDidBecomeActive(_ notification: Notification) {
    reloadConfigIfChanged()
  }

  private func start() async {
    // 設定ファイルの誤りの文も文言のファイルから作るので、先に日本語を読み、設定の言葉が違えば読み直す。
    var stringsError = Strings.load(language)
    configStamp = FileStamp.of(AppConfig.file)
    let (config, loadError) = await loadConfig()
    if config.language != language {
      language = config.language
      stringsError = Strings.load(language)
    }
    stringsStamp = FileStamp.of(Strings.file(language))
    // メニューの文言は文言のファイルから作るので、読んでから作る。
    NSApplication.shared.mainMenu = makeMainMenu()
    let configError = [stringsError, loadError].compactMap { $0 }.joined(separator: "\n\n")
    Appearance.current = config.appearance
    let host = CanvasHost()
    self.host = host
    let window = makeWindow(host)
    self.window = window
    host.view?.yenToBackslash = config.yenToBackslash
    var shown: MainView?
    await runMain(host, config, configError.isEmpty ? nil : configError) { main in
      shown = main
      self.main = main
      requestQuit = { Task { await main.quit() } }
    }
    if let shown {
      GuiState(lastLocalDir: shown.local.dir).save()
    }
    // 圧縮の tar など、まだ動いている子プロセスを止めてから終わる。
    ChildProcesses.terminateAll()
    exit(0)
  }

  private func makeWindow(_ host: CanvasHost) -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.title = "fm-ee2e-swift"
    // 背景を、タイトルバーの下まで描く。
    window.titlebarAppearsTransparent = true
    window.appearance = NSAppearance(named: .darkAqua)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.delegate = self
    window.center()
    window.setFrameAutosaveName("fm-ee2e-main")
    let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
    container.autoresizingMask = [.width, .height]
    let effect = NSVisualEffectView(frame: container.bounds)
    effect.autoresizingMask = [.width, .height]
    effect.material = .underWindowBackground
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.isHidden = !Appearance.current.blur
    container.addSubview(effect)
    blurView = effect
    let view = GridView(host)
    view.frame = container.bounds
    view.autoresizingMask = [.width, .height]
    container.addSubview(view)
    host.view = view
    window.contentView = container
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(view)
    NSApp.activate()
    return window
  }

  /// 設定ファイル・文言のファイルが前回読んだときから変わっていれば、読み直して反映する。
  /// 設定ファイルを読めなければエラーを出し、今の設定のままにする。
  private func reloadConfigIfChanged() {
    guard let host, let main else { return }
    var languageChanged = false
    let nextConfigStamp = FileStamp.of(AppConfig.file)
    if nextConfigStamp != configStamp {
      configStamp = nextConfigStamp
      let data = FileManager.default.contents(atPath: AppConfig.file)
      do {
        // ファイルがなくなったときは、既定の設定にする。
        let config = try AppConfig.parse(data ?? Data())
        Appearance.current = config.appearance
        blurView?.isHidden = !config.appearance.blur
        host.view?.yenToBackslash = config.yenToBackslash
        host.appearanceChanged()
        main.apply(config)
        showMissingFonts(main.app, config.appearance)
        languageChanged = config.language != language
        language = config.language
      } catch {
        Task { await main.app.showError(tr("gui_app.config_reload_failed", ["error": errorMessage(error)])) }
      }
    }
    let stringsPath = Strings.file(language)
    let nextStringsStamp = FileStamp.of(stringsPath)
    if languageChanged || nextStringsStamp != stringsStamp {
      stringsStamp = nextStringsStamp
      if let error = Strings.load(language) {
        Task { await main.app.showError(error) }
      }
      NSApplication.shared.mainMenu = makeMainMenu()
      main.app.requestRender()
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let requestQuit else {
      return .terminateNow
    }
    requestQuit()
    return .terminateCancel
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    requestQuit?()
    return false
  }

  /// 窓が選ばれた・外れた（ほかのアプリに移ったときを含む）。選ばれていない間は暗く描くので、描き直す。
  /// 選ばれていない間の Shift の押し離しは届かないので、選ばれたときは今の状態に合わせ、外れたときは離したことにする。
  func windowDidBecomeKey(_ notification: Notification) {
    host?.setShiftHeld(NSEvent.modifierFlags.contains(.shift))
    host?.view?.needsDisplay = true
  }

  func windowDidResignKey(_ notification: Notification) {
    host?.setShiftHeld(false)
    host?.view?.needsDisplay = true
  }

  /// ファイラー（メインの窓）を前に出す（ウインドウのメニュー）。
  @objc func showFiler(_ sender: Any?) {
    window?.makeKeyAndOrderFront(nil)
  }

  /// 最後に使った UML の窓を前に出す（ウインドウのメニュー）。
  @objc func showUml(_ sender: Any?) {
    _ = UmlWindows.shared.showLast()
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(showUml(_:)): UmlWindows.shared.hasWindow
    case #selector(showFiler(_:)): window != nil
    default: true
    }
  }

  /// ウインドウのメニューを開くとき。UML の窓がなければ Filer・UML（と区切り）を隠し、前にある方に印を付ける。
  func menuNeedsUpdate(_ menu: NSMenu) {
    let shown = UmlWindows.shared.hasWindow
    let front = NSApp.keyWindow ?? NSApp.mainWindow
    for item in menu.items {
      switch item.tag {
      case WindowMenuTag.filer:
        item.isHidden = !shown
        item.state = front === window ? .on : .off
      case WindowMenuTag.uml:
        item.isHidden = !shown
        item.state = front != nil && front !== window && UmlWindows.shared.owns(front!) ? .on : .off
      case WindowMenuTag.separator:
        item.isHidden = !shown
      default:
        break
      }
    }
  }

  /// このアプリをもう1つ起動して、新しい窓を開く（メニューの「fm-ee2e-swift を開く」・⌘S）。
  @objc func openNewInstance(_ sender: Any?) {
    let bundle = Bundle.main.bundleURL
    if bundle.pathExtension == "app" {
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.createsNewApplicationInstance = true
      NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
    } else if let executable = Bundle.main.executableURL {
      // .app にまとめずに動かしているとき（swift run など）は、実行ファイルをそのまま起動する。
      _ = try? Process.run(executable, arguments: [])
    }
  }
}

private func makeMainMenu() -> NSMenu {
  let main = NSMenu()
  func submenu(_ title: String, _ items: [NSMenuItem]) {
    let item = NSMenuItem()
    let menu = NSMenu(title: title)
    for child in items {
      menu.addItem(child)
    }
    item.submenu = menu
    main.addItem(item)
  }
  func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
    NSMenuItem(title: title, action: action, keyEquivalent: key)
  }
  submenu(
    "fm-ee2e-swift",
    [
      item(tr("gui_app.menu.open"), #selector(GuiAppDelegate.openNewInstance(_:)), "s"),
      .separator(),
      item(tr("gui_app.menu.quit"), #selector(NSApplication.terminate(_:)), "q"),
    ]
  )
  submenu(
    tr("gui_app.menu.edit"),
    [
      item(tr("gui_app.menu.copy"), #selector(GridView.copy(_:)), "c"),
      item(tr("gui_app.menu.paste"), #selector(GridView.paste(_:)), "v"),
      item(tr("gui_app.menu.select_all"), #selector(GridView.selectAll(_:)), "a"),
    ]
  )
  submenu(
    tr("gui_app.menu.view"),
    [
      item(tr("gui_app.menu.zoom_in"), #selector(GridView.zoomIn(_:)), "+"),
      item(tr("gui_app.menu.zoom_out"), #selector(GridView.zoomOut(_:)), "-"),
      item(tr("gui_app.menu.zoom_reset"), #selector(GridView.zoomReset(_:)), "0"),
    ]
  )
  // Filer・UML は、UML の窓を開いているときだけ出し、前にある方に印を付ける（開くたびに [GuiAppDelegate.menuNeedsUpdate] で決める）。
  let filer = item(tr("gui_app.menu.filer"), #selector(GuiAppDelegate.showFiler(_:)), "")
  filer.tag = WindowMenuTag.filer
  let uml = item(tr("gui_app.menu.uml"), #selector(GuiAppDelegate.showUml(_:)), "")
  uml.tag = WindowMenuTag.uml
  let separator = NSMenuItem.separator()
  separator.tag = WindowMenuTag.separator
  let windowItems = [
    filer, uml, separator,
    item(tr("gui_app.menu.minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
    item(tr("gui_app.menu.close"), #selector(NSWindow.performClose(_:)), "w"),
  ]
  // 印の分を、どの項目も先に空けておく（印のない項目には、印と同じ幅の何も描かない絵を付ける）。
  // 印の幅は、印を付けたときに広がるメニューの幅から測る。
  let probe = NSMenu()
  probe.addItem(NSMenuItem(title: "x", action: nil, keyEquivalent: ""))
  let plainWidth = probe.size.width
  probe.items[0].state = .on
  let blank = NSImage(size: NSSize(width: max(1, probe.size.width - plainWidth - 1), height: 1))
  for child in windowItems where !child.isSeparatorItem {
    child.offStateImage = blank
  }
  submenu(tr("gui_app.menu.window"), windowItems)
  main.items.last?.submenu?.delegate = NSApp.delegate as? NSMenuDelegate
  return main
}

/// Finder などから起動すると、ログインシェルで設定した環境変数（PATH・EDITOR・LANG など）がないので、
/// ログインシェルから読み込む。端末から起動したとき（TERM がある）はそのまま使う。
private func importLoginEnvironment() {
  let environment = ProcessInfo.processInfo.environment
  if environment["TERM"] == nil {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh")
    let marker = "__FM_EE2E_ENV__"
    process.arguments = ["-l", "-i", "-c", "printf '%s' \(marker); /usr/bin/env -0"]
    let output = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    if (try? process.run()) != nil {
      // シェルの設定が止まっても待ち続けない。
      DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        if process.isRunning {
          process.terminate()
        }
      }
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      let text = String(decoding: data, as: UTF8.self)
      if let range = text.range(of: marker) {
        for entry in text[range.upperBound...].split(separator: "\0") {
          guard let equal = entry.firstIndex(of: "=") else { continue }
          let name = String(entry[..<equal])
          if ["PWD", "OLDPWD", "SHLVL", "_", "TERM"].contains(name) {
            continue
          }
          setenv(name, String(entry[entry.index(after: equal)...]), 1)
        }
      }
    }
  }
  if ProcessInfo.processInfo.environment["LANG"] == nil {
    let language = Locale.current.language
    let code = [language.languageCode?.identifier, language.region?.identifier].compactMap { $0 }.joined(separator: "_")
    setenv("LANG", (code.contains("_") ? code : "en_US") + ".UTF-8", 1)
  }
}

/// 終了したときの状態。~/Library/Application Support/fm-ee2e/state.json に置く。
private struct GuiState: Codable {
  /// 左のローカルの窓で開いていたフォルダー。
  var lastLocalDir: String?

  enum CodingKeys: String, CodingKey {
    case lastLocalDir = "last_local_dir"
  }

  private static var file: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("fm-ee2e").appendingPathComponent("state.json")
  }

  /// 読めなければ空の状態。
  static func load() -> GuiState {
    guard let file, let data = try? Data(contentsOf: file), let state = try? JSONDecoder().decode(GuiState.self, from: data) else {
      return GuiState()
    }
    return state
  }

  /// 書けなくても終了は止めない。
  func save() {
    guard let file = Self.file else { return }
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    try? encoder.encode(self).write(to: file, options: .atomic)
  }
}
