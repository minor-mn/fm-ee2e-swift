import Foundation
import Testing

@testable import FmEe2eUml

/// クラス図の読み込み・並べ方と、シーケンス図の参加者からクラスへのリンクの名前。
struct ClassDiagramTests {
  private let source = """
    @startuml 01
    title ユーザー
    package "Concerns" {
      interface "Authority::Abilities" as AuthorityAbilities <<Concern>>
      interface Profile <<Concern>> {
        +age()
      }
    }
    package "User & Auth" {
      class User <<ActiveRecord>> {
        +email: string
        --
        +confirm!()
      }
      abstract class PortalEntry
      package "Inner" {
        class UserProfile
      }
    }
    database "MySQL 5.5" as MySQL
    User ..|> AuthorityAbilities
    User "1" *-- "0..1" UserProfile : profile
    PortalEntry <|-- Basic
    User --> MySQL
    User o-left- PortalEntry
    UserProfile : +full_name()
    @enduml
    """

  @Test("箱・パッケージ・関係を読む")
  func parse() throws {
    let document = parseUml(source)
    #expect(document.kind == .classDiagram)
    #expect(document.unsupported.isEmpty)
    let diagram = try #require(document.classDiagram)
    #expect(diagram.packages == [ClassPackage(name: "Concerns", parent: nil), ClassPackage(name: "User & Auth", parent: nil), ClassPackage(name: "Inner", parent: 1)])
    let names = diagram.nodes.map(\.id)
    #expect(names == ["AuthorityAbilities", "Profile", "User", "PortalEntry", "UserProfile", "MySQL", "Basic"])
    let user = diagram.nodes[2]
    #expect(user.stereotype == "ActiveRecord" && user.fields == ["+email: string"] && user.methods == ["+confirm!()"] && user.package == 1)
    #expect(diagram.nodes[0].name == "Authority::Abilities" && diagram.nodes[0].kind == .interface)
    #expect(diagram.nodes[3].kind == .abstractClass && diagram.nodes[5].kind == .database && diagram.nodes[4].package == 2)
    #expect(diagram.nodes[4].methods == ["+full_name()"])
    // 宣言していない名前は、その場でクラスにする（パッケージの外）。
    #expect(diagram.nodes[6].package == nil)
    let relations = diagram.relations
    #expect(relations[0] == ClassRelation(from: 2, to: 0, fromHead: nil, toHead: .triangle, dashed: true, length: 2, direction: nil, fromLabel: "", toLabel: "", label: ""))
    #expect(relations[1] == ClassRelation(from: 2, to: 4, fromHead: .filledDiamond, toHead: nil, dashed: false, length: 2, direction: nil, fromLabel: "1", toLabel: "0..1", label: "profile"))
    #expect(relations[2].fromHead == .triangle && relations[3].toHead == .arrow)
    #expect(relations[4].fromHead == .hollowDiamond && relations[4].direction == "left")
  }

  @Test("並べた箱は重ならず、パッケージの中に収まる")
  func layout() throws {
    let document = parseUml(source)
    let layout = ClassLayout(document.classDiagram!, title: document.title, font: UmlFont())
    let scene = layout.scene()
    let rects = layout.nodeRects
    for i in rects.indices {
      #expect(CGRect(origin: .zero, size: scene.size).contains(rects[i]))
      for j in rects.indices where j > i {
        #expect(!rects[i].intersects(rects[j]))
      }
      if let package = document.classDiagram!.nodes[i].package {
        #expect(layout.packageRects[package].contains(rects[i]))
      }
    }
    // 入れ子のパッケージは、外のパッケージの中。
    #expect(layout.packageRects[1].contains(layout.packageRects[2]))
    #expect(!layout.packageRects[0].intersects(layout.packageRects[1]))
    // 上下の関係（User *-- UserProfile）は、左に書いた箱を上に置く。
    #expect(rects[2].maxY <= rects[4].minY)
    #expect(scene.anchors.count == rects.count)
  }

  @Test("[[パス]] のリンクを、クラス図の箱とシーケンス図の参加者から読む")
  func links() throws {
    let classes = try #require(
      parseUml(
        """
        @startuml
        class User <<ActiveRecord>> [[app/models/user.rb]] {
          +email: string
        }
        class "Admin::Base" as AdminBase [[app/controllers/admin/base_controller.rb{管理画面}]]
        class Forms [[app/forms]]
        database MySQL
        @enduml
        """
      ).classDiagram)
    #expect(classes.nodes.map(\.link) == ["app/models/user.rb", "app/controllers/admin/base_controller.rb", "app/forms", nil])
    #expect(classes.nodes[0].fields == ["+email: string"] && classes.nodes[0].stereotype == "ActiveRecord" && classes.nodes[1].name == "Admin::Base")
    let sequence = try #require(
      parseUml(
        """
        @startuml
        participant "UsersController" as Users [[app/controllers/users_controller.rb]]
        actor User
        Users -> User : hi
        @enduml
        """
      ).sequence)
    #expect(sequence.participants.map(\.link) == ["app/controllers/users_controller.rb", nil])
    #expect(sequence.participants[0].label == "UsersController")
  }

  @Test("参加者の表示名から、クラス名の候補を取り出す")
  func participantNames() {
    func names(_ label: String, _ id: String = "X") -> [String] {
      participantClassNames(Participant(id: id, label: label, kind: .participant))
    }
    // 折り返して書いた1つの名前はつなげ、/ や & で並べた名前は分ける。
    #expect(names("Users::OmniauthCallbacks\nController", "OmniCtrl") == ["Users::OmniauthCallbacksController", "OmniCtrl"])
    #expect(names("User / UserProfile /\nUserRegistrationTemporary", "UserModel") == ["User", "UserProfile", "UserRegistrationTemporary", "UserModel"])
    #expect(names("Feed::Converter &\nFeed::Target::*", "Target") == ["Feed::Converter", "Feed::Target", "Target"])
    #expect(names("JobOfferSearch\n(ActiveModel)", "SearchModel") == ["JobOfferSearch", "ActiveModel", "SearchModel"])
    #expect(classNodeNames(ClassNode(id: "AdminBaseController", name: "Admin::BaseController", kind: .class, package: nil)) == ["Admin::BaseController", "AdminBaseController"])
  }
}
