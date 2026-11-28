import Foundation
import Testing

@testable import FmEe2eUml

struct SequenceParseTests {
  private let source = """
    @startuml 01_sample
    title 会員登録\\nシーケンス図

    skinparam shadowing false
    ' コメント
    actor "求職者 (Browser)" as User
    participant "UsersController\\n/ Users" as RegCtrl
    database "MySQL" as DB
    queue "Delayed::Job" as DJ

    == パターンA ==
    User -> RegCtrl : GET /users/new
    RegCtrl --> User : 画面を表示
    activate RegCtrl
    RegCtrl -> RegCtrl : 自分を呼ぶ
    alt コード誤り
      RegCtrl -> DB : INSERT
    else 認証成功
      DB <-- RegCtrl
    end
    deactivate RegCtrl
    RegCtrl ->> DJ : enqueue
    autonumber
    Undeclared -> DB : 宣言なし
    @enduml
    """

  @Test("参加者・メッセージ・枠・区切りを読む")
  func parse() {
    let document = parseUml(source)
    #expect(document.kind == .sequence)
    #expect(document.name == "01_sample")
    #expect(document.title == "会員登録\nシーケンス図")
    let diagram = document.sequence!
    #expect(diagram.participants.map(\.id) == ["User", "RegCtrl", "DB", "DJ", "Undeclared"])
    #expect(diagram.participants.map(\.kind) == [.actor, .participant, .database, .queue, .participant])
    #expect(diagram.participants[1].label == "UsersController\n/ Users")
    #expect(diagram.events.first == .divider("パターンA"))
    #expect(diagram.events[1] == .message(Message(from: 0, to: 1, text: "GET /users/new", dashed: false, open: false)))
    #expect(diagram.events[2] == .message(Message(from: 1, to: 0, text: "画面を表示", dashed: true, open: false)))
    #expect(diagram.events.contains(.fragmentStart(kind: "alt", label: "コード誤り")))
    #expect(diagram.events.contains(.fragmentElse("認証成功")))
    // 左向きの矢印は、右の参加者から左へ。
    #expect(diagram.events.contains(.message(Message(from: 1, to: 2, text: "", dashed: true, open: false))))
    #expect(diagram.events.contains(.message(Message(from: 1, to: 3, text: "enqueue", dashed: false, open: true))))
    #expect(document.unsupported == [UnsupportedLine(number: 23, text: "autonumber")])
  }

  @Test("class などがあればクラス図")
  func classKind() {
    #expect(parseUml("@startuml\nclass User\n@enduml").kind == .classDiagram)
    #expect(layoutUml(parseUml("@startuml\nclass User\n@enduml"))?.anchors.count == 1)
  }

  @Test("並べた図は、すべての部品が図の大きさに収まる")
  func layoutFits() throws {
    let scene = try #require(layoutUml(parseUml(source)))
    #expect(scene.size.width > 0 && scene.size.height > 0)
    let bounds = CGRect(origin: .zero, size: scene.size)
    for shape in scene.shapes {
      switch shape {
      case let .rect(rect, _, _, _, _, _), let .ellipse(rect, _, _):
        #expect(bounds.contains(rect))
      case let .line(points, _, _, _):
        #expect(points.allSatisfy { bounds.contains($0) })
      default:
        break
      }
    }
    #expect(scene.png(palette: .light) != nil)
  }
}
