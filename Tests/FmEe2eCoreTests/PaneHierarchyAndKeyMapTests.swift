import Foundation
import Testing

@testable import FmEe2eCore

/// テスト用のダミーリモート接続。SSH を継承しない独立した RemoteShell 実装。
private final class StubRemoteShell: RemoteShell {
  init(host: String = "stub-host") {
    self.host = host
  }

  let host: String
  var historyNamespace: String { "stub" }
  var executionPath: String { "/usr/bin/true" }

  func alive() async throws -> Bool { true }
  func exec(_ command: String) async throws -> ProcResult { ProcResult(exitCode: 0, stdoutData: Data(), stderrData: Data()) }
  func run(_ script: String) async throws -> Data { Data() }
  func commandArgs(_ dir: String, _ command: String) throws -> [String] { [] }
  func interactiveArgs(_ dir: String, file: String) throws -> [String] { [] }
  func gitArgs(_ args: [String], dir: String?, tty: Bool) throws -> [String] { [] }
  func downloadArgs(_ path: String) throws -> [String] { [] }
  func download(_ remotePath: String, to localPath: String, onCancel: (@escaping () -> Void) -> Void) async throws {}
  func close() async throws {}
}

@MainActor
struct PaneHierarchyAndKeyMapTests {
  private func makeWorkspace(
    leftTabs: [LeftMode] = [.local, .ssh, .container],
    rightTabs: [RightMode] = [.local, .ssh, .git, .container, .icloud, .drive, .uml]
  ) -> MainView {
    let host = CanvasHost()
    let app = App(host)
    let config = AppConfig(rightTabs: rightTabs, leftTabs: leftTabs)
    return MainView(app, config: config)
  }

  @Test("すべてのペインが Pane → LeftPane / RightPane → 個別ペインの階層に属し、Container は SshPane を継承しない")
  func hierarchyAndDecoupling() {
    let main = makeWorkspace()
    let browser = TransfersBrowser(main.transfers)
    let leftTransfers = LeftTransfersPane(main.app, browser)
    let rightTransfers = RightTransfersPane(main.app, browser)
    let gitPane = GitPane(main.app, nil)

    let leftPanes: [LeftPane] = [main.local, main.sshLeft, main.containerLeft, leftTransfers]
    for pane in leftPanes {
      #expect(pane.side == .left)
      #expect(!((pane as Any) is RightPane))
    }

    let rightPanes: [RightPane] = [
      main.localRight, main.ssh, main.container, gitPane, main.umlPane, main.drive, main.icloud, rightTransfers,
    ]
    for pane in rightPanes {
      #expect(pane.side == .right)
      #expect(!((pane as Any) is LeftPane))
    }

    // Container は Ssh / SshPane のサブクラスではなく、RemoteShell / RemotePane だけを共有する。
    #expect(!((main.containerLeft as Any) is SshPane))
    #expect(!((main.container as Any) is SshPane))
    #expect((main.containerLeft as Any) is RemotePane)
    #expect((main.container as Any) is RemotePane)

    let connection = ContainerConnection("app", client: ContainerClient())
    #expect(!((connection as Any) is Ssh))
    #expect((connection as Any) is RemoteShell)
  }

  @Test("左右ローカルペインの KeyMap から F1〜F12 と Shift+F1〜F12、および G の転送向きが正しく導出される")
  func localKeyMapAndFunctionKeySlots() {
    let main = makeWorkspace()
    main.rightMode = .local

    let leftMap = main.local.keyMap(in: main)
    let slots = leftMap.functionKeySlots(in: main.local, shifted: false)
    #expect(slots.count == 12)
    #expect(slots[0]?.0 == "Attr")
    #expect(slots[1]?.0 == "Copy")
    #expect(slots[2]?.0 == "Move")
    #expect(slots[3]?.0 == "Delete")
    #expect(slots[4]?.0 == "Touch")
    #expect(slots[5]?.0 == "Mkdir")
    #expect(slots[6]?.0 == "Rename")
    #expect(slots[7]?.0 == "Edit")
    #expect(slots[8]?.0 == "Find")
    #expect(slots[9] == nil)
    #expect(slots[10] == nil)
    #expect(slots[11]?.0 == "Copy G →")
    #expect(leftMap.resolve(.char("g"), in: main.local)?.label(in: main.local) == "Copy G →")

    let shiftedSlots = leftMap.functionKeySlots(in: main.local, shifted: true)
    #expect(shiftedSlots[0]?.0 == "Zip")
    #expect(shiftedSlots[1]?.0 == "Unzip")
    #expect(shiftedSlots[2]?.0 == "Tile [Off]")
    #expect(shiftedSlots[3]?.0 == "View [Off]")
    #expect(shiftedSlots[4]?.0 == "Location")
    #expect(shiftedSlots[5]?.0 == "Bookmark")

    // 右ローカルペインにフォーカスがあるときは G・F12 が逆向き（←）になる。
    let rightMap = main.localRight.keyMap(in: main)
    let rightSlots = rightMap.functionKeySlots(in: main.localRight, shifted: false)
    #expect(rightSlots[11]?.0 == "Copy G ←")
    #expect(rightMap.resolve(.char("g"), in: main.localRight)?.label(in: main.localRight) == "Copy G ←")
  }

  @Test("未接続の SSH ペインと接続中の RemotePane、検索結果サブモードで有効キーが正しく切り替わる")
  func modeIsolatedKeyMaps() async {
    let main = makeWorkspace()

    // 1. 未接続の SSH ペイン: ホスト選択と移動・タブ切替・ヘルプのみ有効で、ファイル変更キーは無効。
    let disconnectedMap = main.sshLeft.keyMap(in: main)
    #expect(disconnectedMap.canPress(.up, in: main.sshLeft))
    #expect(disconnectedMap.canPress(.enter, in: main.sshLeft))
    #expect(disconnectedMap.canPress(.char("l"), in: main.sshLeft))
    #expect(disconnectedMap.canPress(.char("h"), in: main.sshLeft))
    #expect(disconnectedMap.canPress(.tab, in: main.sshLeft))
    #expect(!disconnectedMap.canPress(.char("d"), in: main.sshLeft))
    #expect(!disconnectedMap.canPress(.char("k"), in: main.sshLeft))
    #expect(!disconnectedMap.canPress(.char("o"), in: main.sshLeft))
    #expect(disconnectedMap.functionKeySlots(in: main.sshLeft, shifted: false).allSatisfy { $0 == nil })

    // 2. 接続中の Container ペイン: RemotePane のファイル操作一式と clOse(O) が載る。
    main.container.ssh = ContainerConnection("web", client: ContainerClient())
    let connectedContainerMap = main.container.keyMap(in: main)
    #expect(connectedContainerMap.canPress(.char("k"), in: main.container))
    #expect(connectedContainerMap.canPress(.char("t"), in: main.container))
    #expect(connectedContainerMap.canPress(.char("o"), in: main.container))
    #expect(connectedContainerMap.canPress(.char("f"), in: main.container))
    #expect(connectedContainerMap.resolve(.function(12), in: main.container)?.label(in: main.container) == "Container G")

    // 3. ローカル検索結果モード（found != nil）: Esc で検索終了でき、削除や Mkdir や Tab は無効化される。
    let query = FindQuery(root: "/tmp", content: "", names: ["sample"], extensions: [], ignored: [])
    await main.local.showFound(query, [FoundItem(path: "/tmp/sample.txt", size: 10, modified: nil, mode: 0o644, lines: [])])
    let foundMap = main.local.keyMap(in: main)
    #expect(foundMap.canPress(.escape, in: main.local))
    #expect(foundMap.canPress(.enter, in: main.local))
    #expect(foundMap.canPress(.char("e"), in: main.local))
    #expect(foundMap.canPress(.char(" "), in: main.local))
    #expect(!foundMap.canPress(.char("*"), in: main.local))
    #expect(!foundMap.canPress(.char("d"), in: main.local))
    #expect(!foundMap.canPress(.char("k"), in: main.local))
    #expect(!foundMap.canPress(.tab, in: main.local))
  }

  @Test("右ペインの追従フックが左ペインの種類とバインドマウントを正しく判別する")
  func rightPaneFollowsLeftPane() async throws {
    let main = makeWorkspace()
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("fm-follow-" + UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: p.join(temp, ".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: p.join(temp, ".uml"), withIntermediateDirectories: true)
    try "@startuml\nAlice -> Bob: Hi\n@enduml\n".write(
      toFile: p.join(temp, ".uml", "seq.puml"), atomically: true, encoding: .utf8
    )
    defer { try? FileManager.default.removeItem(atPath: temp) }

    await main.local.goTo(temp)

    // UML ペイン: 左がローカルなら図を並べ、左が SSH に変わるとローカル専用の案内を出す。
    await main.umlPane.onLeftChanged(main.local)
    #expect(main.umlPane.entries.map(\.name) == ["seq.puml"])
    await main.umlPane.onLeftChanged(main.sshLeft)
    #expect(main.umlPane.entries.isEmpty)
    #expect(main.umlPane.placeholder == [tr("uml_pane.local_only")])

    // Container 左ペイン: バインドマウント内はホスト側パスを返し、マウント外はリモート接続を返す。
    main.containerLeft.ssh = ContainerConnection(
      "app",
      client: ContainerClient(),
      binds: [ContainerBind(source: temp, destination: "/workspace")]
    )
    main.containerLeft.dir = "/workspace/sub"
    #expect(main.containerLeft.followerLocalDir == p.join(temp, "sub"))
    #expect(main.containerLeft.followerRemoteDir == nil)

    main.containerLeft.dir = "/etc"
    #expect(main.containerLeft.followerLocalDir == nil)
    #expect(main.containerLeft.followerRemoteDir?.dir == "/etc")

    // Git ペイン: 左の SSH が未接続なら待機案内を出し、その間は G・F12 の Git メニューを無効にする。
    let gitPane = GitPane(main.app, nil)
    main.gitPane = gitPane
    await gitPane.onLeftChanged(main.sshLeft)
    #expect(gitPane.placeholder == [tr("main_view.choose_left_ssh")])
    #expect(gitPane.commandFromLeft(main.sshLeft, in: main) == nil)
    #expect(gitPane.commandOnRight(with: main.sshLeft, in: main) == nil)

    // 左の SSH が接続されるとリモート追従に切り替わる。
    main.sshLeft.ssh = StubRemoteShell(host: "devbox")
    main.sshLeft.dir = "/srv/repo"
    await gitPane.onLeftChanged(main.sshLeft)
    #expect(gitPane.dir == "/srv/repo")
    #expect(gitPane.ssh?.host == "devbox")
  }

  @Test("Shift+S でファイル名昇順と日付降順を切り替えても常にフォルダーが先になり、下部案内から Tab・Shift+Tab・←→・Shift+S が出ない")
  func shiftSSortAndBottomKeyHints() {
    let main = makeWorkspace()
    let pane = main.local
    pane.loading = false
    let t1 = Date(timeIntervalSince1970: 1_000)
    let t2 = Date(timeIntervalSince1970: 2_000)
    let t3 = Date(timeIntervalSince1970: 3_000)
    pane.entries = pane.sortEntries([
      Entry.parent,
      Entry(name: "z-file.txt", isDir: false, modified: t3, data: ()),
      Entry(name: "a-file.txt", isDir: false, modified: t1, data: ()),
      Entry(name: "b-dir", isDir: true, modified: t2, data: ()),
      Entry(name: "a-dir", isDir: true, modified: t1, data: ()),
    ])
    pane.cursor = 3  // a-file.txt
    #expect(pane.entries.map(\.name) == ["..", "a-dir", "b-dir", "a-file.txt", "z-file.txt"])

    // 小文字 s は Shell のまま、大文字 S（Shift+S）は Sort として独立に解決される。
    let map = pane.keyMap(in: main)
    #expect(map.resolve(.char("s"), in: pane)?.label(in: pane) == "Shell")
    #expect(map.resolve(.char("S"), in: pane)?.label(in: pane) == "Sort")

    // Shift+S 1回目: 日付降順（.. が先頭、ファイルの方が新しくてもフォルダーが常に先、その中で新しい順）になり、カーソル対象も追従する。
    main.handleKey(.char("S"))
    #expect(pane.entries.map(\.name) == ["..", "b-dir", "a-dir", "z-file.txt", "a-file.txt"])
    #expect(pane.current?.name == "a-file.txt")

    // Shift+S 2回目: デフォルトのファイル名昇順に戻る。
    main.handleKey(.char("S"))
    #expect(pane.entries.map(\.name) == ["..", "a-dir", "b-dir", "a-file.txt", "z-file.txt"])
    #expect(pane.current?.name == "a-file.txt")

    // 画面下のキー案内行（h - 3）に Tab / Shift+Tab / ←→ / Shift+S が描画されない。
    let screen = Screen(160, 24)
    main.draw(screen)
    let infoLine = (0..<screen.width).compactMap { screen.cell($0, 21)?.text }.joined()
    #expect(infoLine.contains("H:Help"))
    #expect(!infoLine.contains("Tab"))
    #expect(!infoLine.contains("←→"))
    #expect(!infoLine.contains("Sort"))
  }
}
