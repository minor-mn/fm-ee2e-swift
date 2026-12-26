import AppKit
import Foundation
import Testing

@testable import FmEe2eCore

/// UML のタブ: 設定ファイルに書いたときだけ出し、リポジトリの一番上の .uml の図を並べる。
struct UmlTabTests {
  @Test("right_tabs に uml を書かなければ使わず、書けば使う")
  func optIn() throws {
    #expect(!AppConfig().rightTabs.contains(.uml))
    #expect(!(try AppConfig.parse(Data("{}".utf8))).rightTabs.contains(.uml))
    #expect(!(try AppConfig.parse(Data("{ right_tabs: { local: 1 } }".utf8))).rightTabs.contains(.uml))
    #expect(try AppConfig.parse(Data("{ right_tabs: { local: 1, uml: 2 } }".utf8)).rightTabs.contains(.uml))
    #expect(try AppConfig.parse(Data("{ right_tabs: { uml: 1, local: 2 } }".utf8)).rightTabs.first == .uml)
    #expect(try AppConfig.parse(Data("{ right_tabs: { uml: true } }".utf8)).rightTabs.last == .uml)
    #expect(!(try AppConfig.parse(Data("{ right_tabs: { uml: 0 } }".utf8))).rightTabs.contains(.uml))
  }

  @Test("下のフォルダーからでも、リポジトリの一番上の .uml の図を種類つきで並べる")
  func files() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fm-uml-" + UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: root) }
    for dir in [".git", ".uml/sequence", ".uml/class", "src/app"] {
      try FileManager.default.createDirectory(atPath: p.join(root, dir), withIntermediateDirectories: true)
    }
    try "@startuml\nA -> B : hi\n@enduml".write(toFile: p.join(root, ".uml/sequence/01.puml"), atomically: true, encoding: .utf8)
    try "@startuml\nclass A\n@enduml".write(toFile: p.join(root, ".uml/class/01.puml"), atomically: true, encoding: .utf8)
    try "memo".write(toFile: p.join(root, ".uml/README.md"), atomically: true, encoding: .utf8)
    let found = umlFiles(p.join(root, "src/app"))
    #expect(found.root.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == URL(fileURLWithPath: root).resolvingSymlinksInPath().path)
    #expect(found.files?.map(\.path) == ["class/01.puml", "sequence/01.puml"])
    #expect(found.files?.map(\.kind) == [.classDiagram, .sequence])
    // .uml がなければ files は nil、リポジトリの外なら root も nil。
    try FileManager.default.removeItem(atPath: p.join(root, ".uml"))
    #expect(umlFiles(root).files == nil && umlFiles(root).root != nil)
    try FileManager.default.removeItem(atPath: p.join(root, ".git"))
    #expect(umlFiles(p.join(root, "src")).root == nil)
  }

  @MainActor
  @Test(".uml がある場所でのみ UML ペインを表示でき、移動や削除で無くなったら次のペイン（末尾なら先頭ペイン）へ移る")
  func visibilityAndFallbackOnMissingUml() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("fm-uml-vis-" + UUID().uuidString).path
    let withUml = p.join(temp, "with-uml")
    let withoutUml = p.join(temp, "without-uml")
    defer { try? FileManager.default.removeItem(atPath: temp) }
    try FileManager.default.createDirectory(atPath: p.join(withUml, ".uml"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: withoutUml, withIntermediateDirectories: true)

    // 1. uml の後ろに次のペイン (.ssh) がある設定: [.container, .uml, .ssh, .local]
    let mainMiddle = MainView(App(CanvasHost()), config: AppConfig(rightTabs: [.container, .uml, .ssh, .local], leftTabs: [.local]))
    await mainMiddle.local.goTo(withoutUml)
    mainMiddle.notifyLeftChanged()
    // .uml が無いディレクトリでは Tab を一周回しても .uml にならない。
    for _ in 0..<5 {
      mainMiddle.switchRightTab()
      #expect(mainMiddle.rightMode != .uml)
    }

    // .uml があるディレクトリへ移動すると Tab で .uml に入れる。
    await mainMiddle.local.goTo(withUml)
    mainMiddle.notifyLeftChanged()
    while mainMiddle.rightMode != .uml { mainMiddle.switchRightTab() }
    #expect(mainMiddle.rightMode == .uml)

    // UML 表示のまま .uml が無いディレクトリへ移動すると、次のペイン (.ssh) に切り替わる。
    await mainMiddle.local.goTo(withoutUml)
    mainMiddle.notifyLeftChanged()
    #expect(mainMiddle.rightMode == .ssh)

    // 2. uml が設定の末尾にある場合: [.container, .ssh, .local, .uml] → .uml を削除すると最も若いペイン (.container) に切り替わる。
    let mainLast = MainView(App(CanvasHost()), config: AppConfig(rightTabs: [.container, .ssh, .local, .uml], leftTabs: [.local]))
    await mainLast.local.goTo(withUml)
    mainLast.notifyLeftChanged()
    while mainLast.rightMode != .uml { mainLast.switchRightTab() }
    #expect(mainLast.rightMode == .uml)

    try FileManager.default.removeItem(atPath: p.join(withUml, ".uml"))
    mainLast.notifyLeftChanged()
    #expect(mainLast.rightMode == .container)
  }
}

/// UML の窓: 参加者・クラスの [[パス]] を E で開く（メインの窓に渡すパス）。
struct UmlWindowLinkTests {
  @Test("選んだ参加者・飛んできたクラスのリンクを、リポジトリの一番上からのパスで渡す")
  func openCode() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fm-uml-link-" + UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: root) }
    for dir in [".git", ".uml/class", ".uml/sequence", "app/models", "app/controllers"] {
      try FileManager.default.createDirectory(atPath: p.join(root, dir), withIntermediateDirectories: true)
    }
    try "".write(toFile: p.join(root, "app/models/user.rb"), atomically: true, encoding: .utf8)
    try "".write(toFile: p.join(root, "app/controllers/users_controller.rb"), atomically: true, encoding: .utf8)
    try "@startuml\nclass User [[app/models/user.rb]]\nclass Missing [[app/models/missing.rb]]\nUser --> Missing\n@enduml"
      .write(toFile: p.join(root, ".uml/class/a.puml"), atomically: true, encoding: .utf8)
    try "@startuml\nparticipant \"UsersController\" as Ctrl [[app/controllers/users_controller.rb]]\nparticipant User\nparticipant Missing\nCtrl -> User : find\nUser -> Missing : x\n@enduml"
      .write(toFile: p.join(root, ".uml/sequence/b.puml"), atomically: true, encoding: .utf8)
    let view = UmlView(p.join(root, ".uml"))
    view.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
    var opened: [String] = []
    view.openCode = { path in
      opened.append(path)
      return nil
    }
    view.reload()
    func key(_ code: UInt16) {
      view.keyDown(
        with: NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: code)!)
    }
    view.open("sequence/b.puml")
    key(48)  // Tab で図へ
    key(124)  // → で一番左の参加者（UsersController）
    key(14)  // E
    key(124)  // → で User
    key(36)  // Enter で、ただ1つのクラス図の User へ飛ぶ
    key(14)  // E
    key(51)  // Backspace でシーケンス図へ戻る（User を選んだまま）
    key(124)  // → で Missing
    key(36)  // Enter で Missing へ
    key(14)  // E（ファイルがないので渡さない）
    let real = { (path: String) in URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
    #expect(opened.map(real) == [real(p.join(root, "app/controllers/users_controller.rb")), real(p.join(root, "app/models/user.rb"))])
  }
}

/// UML の窓: クラス図の矢印キーで、その向きの隣の箱に移る。
struct UmlWindowClassNavigationTests {
  @Test("↑↓←→ で隣の箱を選び、E・Enter でその箱のリンクを開く")
  func navigate() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fm-uml-nav-" + UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: root) }
    for dir in [".git", ".uml/class", "app"] {
      try FileManager.default.createDirectory(atPath: p.join(root, dir), withIntermediateDirectories: true)
    }
    for name in ["a", "b", "c"] {
      try "".write(toFile: p.join(root, "app/\(name).rb"), atomically: true, encoding: .utf8)
    }
    // A の下に B と C が横に並ぶ。
    try "@startuml\nclass A [[app/a.rb]]\nclass B [[app/b.rb]]\nclass C [[app/c.rb]]\nA --> B\nA --> C\n@enduml"
      .write(toFile: p.join(root, ".uml/class/x.puml"), atomically: true, encoding: .utf8)
    let view = UmlView(p.join(root, ".uml"))
    view.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
    var opened: [String] = []
    view.openCode = { path in
      opened.append(p.basename(path))
      return nil
    }
    view.reload()
    func key(_ code: UInt16) {
      view.keyDown(
        with: NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: code)!)
    }
    view.open("class/x.puml")
    key(48)  // Tab で図へ
    key(126); key(126); key(126)  // ↑ で選び、上の端の A まで
    key(14)
    key(125)  // ↓ で B か C
    key(14)
    key(124); key(14)  // → と E
    key(123); key(14)  // ← と E
    #expect(opened.first == "a.rb")
    #expect(Set(opened.dropFirst()) == ["b.rb", "c.rb"])
    // 下の段から ↑ で A に戻る。Enter でも開く。
    key(126); key(36)
    #expect(opened.last == "a.rb")
  }
}

/// UML の窓: 一覧と図を行き来するのは Tab と ←→ だけ。
struct UmlWindowFocusTests {
  @Test("一覧の Enter では一覧のまま。→ で図へ、図の左端の ← で一覧へ")
  func focus() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fm-uml-focus-" + UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: root) }
    for dir in [".git", ".uml/sequence", "app"] {
      try FileManager.default.createDirectory(atPath: p.join(root, dir), withIntermediateDirectories: true)
    }
    try "".write(toFile: p.join(root, "app/a.rb"), atomically: true, encoding: .utf8)
    try "@startuml\nparticipant A [[app/a.rb]]\nparticipant B\nA -> B : x\n@enduml"
      .write(toFile: p.join(root, ".uml/sequence/s.puml"), atomically: true, encoding: .utf8)
    let view = UmlView(p.join(root, ".uml"))
    view.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
    var opened = 0
    view.openCode = { _ in
      opened += 1
      return nil
    }
    view.reload()
    func key(_ code: UInt16) {
      view.keyDown(
        with: NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: code)!)
    }
    key(36)  // 一覧で Enter（図を出すが、一覧のまま）
    key(14)  // E は図を選んでいないので効かない
    #expect(opened == 0)
    key(124)  // → で図へ
    key(124)  // → で一番左の参加者 A
    key(14)
    #expect(opened == 1)
    key(123)  // A が左端なので ← で一覧へ
    key(14)
    #expect(opened == 1)
    key(124)  // → で図へ戻ると、A を選んだまま
    key(14)
    #expect(opened == 2)
  }
}
