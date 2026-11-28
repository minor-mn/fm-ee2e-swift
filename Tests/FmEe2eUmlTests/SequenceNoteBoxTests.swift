import Foundation
import Testing

@testable import FmEe2eUml

/// シーケンス図の note と box。
struct SequenceNoteBoxTests {
  private let source = """
    @startuml
    actor User
    box "社内サービス" #LightBlue
      participant Web
      participant "Job API" as Api
    end box
    box 外部
      database DB
    end box
    User -> Web : 応募
    note right : 1行のノート
    note over Web, Api : 非同期の境界
    Web -> Api : enqueue
    note left of Web #aqua
      ビジネスルール
      複数行
    end note
    hnote over DB : 六角形
    rnote right of DB
      四角
    endnote
    note across : 全体
    @enduml
    """

  @Test("ノートの位置・文・形と、box の参加者を読む")
  func parse() throws {
    let document = parseUml(source)
    #expect(document.unsupported.isEmpty)
    let diagram = try #require(document.sequence)
    #expect(diagram.boxes == [ParticipantBox(title: "社内サービス"), ParticipantBox(title: "外部")])
    #expect(diagram.participants.map(\.box) == [nil, 0, 0, 1])
    let notes = diagram.events.compactMap { if case .note(let note) = $0 { note } else { nil } }
    #expect(
      notes == [
        // 位置を書かない note right は、直前のメッセージの右側の参加者の右。
        Note(position: .right(1), text: "1行のノート", shape: .folded),
        Note(position: .over([1, 2]), text: "非同期の境界", shape: .folded),
        Note(position: .left(1), text: "ビジネスルール\n複数行", shape: .folded),
        Note(position: .over([3]), text: "六角形", shape: .hexagon),
        Note(position: .right(3), text: "四角", shape: .rectangle),
        Note(position: .over([0, 3]), text: "全体", shape: .folded),
      ])
  }

  @Test("ノートと box も図の大きさに収まり、左端の参加者の左のノートは余白の内側に置く")
  func layout() throws {
    let scene = try #require(layoutUml(parseUml("@startuml\nparticipant A\nparticipant B\nnote left of A : とても長い左のノートの文\nA -> B : x\n@enduml")))
    let bounds = CGRect(origin: .zero, size: scene.size)
    var paths = 0
    for shape in scene.shapes {
      switch shape {
      case let .rect(rect, _, _, _, _, _):
        #expect(bounds.contains(rect))
      case let .path(path, _, _):
        paths += 1
        #expect(bounds.contains(path.boundingBox))
      case let .text(_, origin, _, _, _):
        #expect(origin.x >= 0)
      default:
        break
      }
    }
    #expect(paths >= 2)
    let full = try #require(layoutUml(parseUml(source)))
    let fullBounds = CGRect(origin: .zero, size: full.size).insetBy(dx: -0.5, dy: -0.5)
    for case let .rect(rect, _, _, _, _, _) in full.shapes {
      #expect(fullBounds.contains(rect))
    }
  }
}
