import Foundation

/// クラス図。
public struct ClassDiagram {
  public var nodes: [ClassNode] = []

  /// パッケージ（入れ子は [ClassPackage.parent] でたどる）。
  public var packages: [ClassPackage] = []
  public var relations: [ClassRelation] = []
}

/// クラス・インターフェースなどの箱。
public struct ClassNode: Equatable, Sendable {
  public enum Kind: String, Equatable, Sendable {
    case `class`
    case abstractClass
    case interface
    case `enum`
    case annotation
    case entity
    case cloud
    case database
    case component
    case node
    case rectangle
  }

  /// 関係で使う名前（as の後ろ。なければ表示名と同じ）。
  public let id: String

  /// 箱に出す名前。
  public let name: String
  public let kind: Kind

  /// <<…>> の中身。なければ nil。
  public var stereotype: String?

  /// 属性（( を含まない行）と操作（( を含む行）。
  public var fields: [String] = []
  public var methods: [String] = []

  /// 入っているパッケージ（[ClassDiagram.packages] の位置）。
  public let package: Int?

  /// [[パス]] で付けたリンク（リポジトリの一番上からのパス。ファイルかフォルダー）。なければ nil。
  public var link: String?
}

public struct ClassPackage: Equatable, Sendable {
  public let name: String
  public let parent: Int?
}

/// 関係の端の形。
public enum RelationHead: Equatable, Sendable {
  /// 線の矢じり（関連・依存）。
  case arrow

  /// 白抜きの三角（汎化・実現）。
  case triangle

  /// 塗った菱形（コンポジション）。
  case filledDiamond

  /// 白抜きの菱形（集約）。
  case hollowDiamond
}

/// 関係。[from] は左に書いた箱、[to] は右に書いた箱（[ClassDiagram.nodes] の位置）。
public struct ClassRelation: Equatable, Sendable {
  public let from: Int
  public let to: Int
  public let fromHead: RelationHead?
  public let toHead: RelationHead?
  public let dashed: Bool

  /// 線の長さ（- や . の数）。1 なら横に並べ、2 以上なら左を上、右を下に置く（up なら逆）。
  public let length: Int

  /// -up-> などで向きを書いたとき。
  public let direction: String?

  /// 端の多重度（"1"・"0..*" など）と、真ん中の文。
  public let fromLabel: String
  public let toLabel: String
  public let label: String
}

private let nodeKeywords: [(String, ClassNode.Kind)] = [
  ("abstract class", .abstractClass),
  ("abstract", .abstractClass),
  ("class", .class),
  ("interface", .interface),
  ("enum", .enum),
  ("annotation", .annotation),
  ("entity", .entity),
  ("cloud", .cloud),
  ("database", .database),
  ("component", .component),
  ("node", .node),
  ("rectangle", .rectangle),
]

/// 箱の宣言の、キーワードの後ろ。"表示名" as 名前 <<…>> #色 { ／ 名前 as "表示名" ／ 名前<T> extends … など。
private let declarationPattern = try! NSRegularExpression(
  pattern: #"^("[^"]+"|[^\s"{]+)(?:\s+as\s+("[^"]+"|[^\s"{]+))?\s*(?:<<\s*(.*?)\s*>>)?\s*(?:#\S+)?\s*(?:(?:extends|implements)\s+[^{]*)?(\{\s*\}?)?\s*$"#
)

/// 関係。A "1" *-- "0..*" B : 文。矢印は 端・線（- か .）・向き・端。
private let relationPattern = try! NSRegularExpression(
  pattern: #"^("[^"]+"|[\w.:$]+)\s*(?:"([^"]*)"\s*)?(<\||\*|o|<|\+|#|x|\})?([-.]+)(?:\[[^\]]*\])?(?:(up|down|left|right|u|d|l|r)([-.]+))?(\|>|\*|o|>|\+|#|x|\{)?\s*(?:"([^"]*)"\s*)?("[^"]+"|[\w.:$]+)\s*(?::\s*(.*))?$"#
)

/// 箱の外で書いた属性・操作。名前 : 文。
private let memberPattern = try! NSRegularExpression(pattern: #"^("[^"]+"|[\w.:$]+)\s*:\s*(.+)$"#)

/// [lines] をクラス図として読む。読めない行は飛ばして返す。
func parseClass(_ lines: [UmlLine]) -> (ClassDiagram, [UnsupportedLine]) {
  var diagram = ClassDiagram()
  var unsupported: [UnsupportedLine] = []
  var index: [String: Int] = [:]
  // 開いている { の種類。パッケージ・箱の中身・そのほか（together など、何も描かないまとまり）。
  enum Block {
    case package(Int)
    case node(Int)
    case other
  }
  var blocks: [Block] = []
  var currentPackage: Int? {
    for block in blocks.reversed() {
      if case .package(let i) = block { return i }
    }
    return nil
  }
  func node(_ id: String) -> Int {
    if let found = index[id] {
      return found
    }
    diagram.nodes.append(ClassNode(id: id, name: id, kind: .class, package: currentPackage))
    index[id] = diagram.nodes.count - 1
    return diagram.nodes.count - 1
  }
  func addMember(_ i: Int, _ text: String) {
    let member = text.replacingOccurrences(of: #"\{(static|abstract|classifier)\}\s*"#, with: "", options: .regularExpression)
    if member.contains("(") {
      diagram.nodes[i].methods.append(member)
    } else {
      diagram.nodes[i].fields.append(member)
    }
  }
  var skippingUntil: String?
  for line in lines {
    let text = line.text
    if let end = skippingUntil {
      if text == end || text.replacingOccurrences(of: " ", with: "") == end.replacingOccurrences(of: " ", with: "") {
        skippingUntil = nil
      }
      continue
    }
    // 箱の中身。} で閉じる。区切りの線（-- .. == __）は飛ばす。
    if case .node(let i) = blocks.last {
      if text == "}" {
        blocks.removeLast()
      } else if !["--", "..", "==", "__"].contains(where: { text.hasPrefix($0) && text.allSatisfy { "-.=_ ".contains($0) } }) {
        addMember(i, text)
      }
      continue
    }
    if text == "}" {
      if blocks.popLast() == nil {
        unsupported.append(UnsupportedLine(number: line.number, text: text))
      }
      continue
    }
    if let rest = keywordRest(text, "package") ?? keywordRest(text, "namespace") {
      // package "名前" <<…>> #色 {。{ がなければ、そのあとの行はパッケージに入れない。
      var title = rest.replacingOccurrences(of: #"\s*\{\s*$"#, with: "", options: .regularExpression)
      title = title.replacingOccurrences(of: #"\s*(<<[^>]*>>|#\S+)"#, with: "", options: .regularExpression)
      title = title.replacingOccurrences(of: #"\s+as\s+\S+$"#, with: "", options: .regularExpression)
      diagram.packages.append(ClassPackage(name: unescape(unquote(title)), parent: currentPackage))
      if rest.hasSuffix("{") {
        blocks.append(.package(diagram.packages.count - 1))
      }
      continue
    }
    if keywordRest(text, "together") != nil, text.hasSuffix("{") {
      blocks.append(.other)
      continue
    }
    let (declaration, link) = extractLink(text)
    if let (keyword, kind) = nodeKeywords.first(where: { keywordRest(declaration, $0.0) != nil }),
      let g = groups(declarationPattern, keywordRest(declaration, keyword)!)
    {
      // "表示名" as 名前 と、名前 as "表示名" の両方を読む。
      let first = g[0]!
      let (id, label): (String, String) =
        if let alias = g[1] {
          first.hasPrefix("\"") ? (unquote(alias), unquote(first)) : (unquote(first), unquote(alias))
        } else {
          (unquote(first), unquote(first))
        }
      let i: Int
      if let found = index[id] {
        i = found
      } else {
        diagram.nodes.append(ClassNode(id: id, name: unescape(label), kind: kind, package: currentPackage))
        i = diagram.nodes.count - 1
        index[id] = i
      }
      if let stereotype = g[2], !stereotype.isEmpty {
        diagram.nodes[i].stereotype = stereotype
      }
      if let link {
        diagram.nodes[i].link = link
      }
      if let body = g[3], body.hasPrefix("{"), !body.hasSuffix("}") {
        blocks.append(.node(i))
      }
      continue
    }
    if let g = groups(relationPattern, text) {
      let from = node(unquote(g[0]!))
      let to = node(unquote(g[8]!))
      let line = g[3]! + (g[5] ?? "")
      var label = (g[9] ?? "").trimmingCharacters(in: .whitespaces)
      // 文の向きの印（< ・ >）は描かない。
      label = label.replacingOccurrences(of: #"^[<>]\s*|\s*[<>]$"#, with: "", options: .regularExpression)
      diagram.relations.append(
        ClassRelation(
          from: from, to: to, fromHead: head(g[2]), toHead: head(g[6]), dashed: line.contains("."),
          length: line.count, direction: g[4].map(directionName), fromLabel: g[1] ?? "", toLabel: g[7] ?? "",
          label: unescape(label)
        ))
      continue
    }
    if let g = groups(memberPattern, text), let i = index[unquote(g[0]!)] {
      addMember(i, g[1]!.trimmingCharacters(in: .whitespaces))
      continue
    }
    // 対応していない複数行のかたまりは、終わりまで読み飛ばす。
    if (keywordRest(text, "note") != nil) && !text.contains(":") && !text.contains("\"") {
      skippingUntil = "end note"
    }
    unsupported.append(UnsupportedLine(number: line.number, text: text))
  }
  return (diagram, unsupported)
}

private func head(_ token: String?) -> RelationHead? {
  switch token {
  case "<|", "|>": .triangle
  case "<", ">": .arrow
  case "*": .filledDiamond
  case "o": .hollowDiamond
  default: nil
  }
}

private func directionName(_ token: String) -> String {
  switch token {
  case "u": "up"
  case "d": "down"
  case "l": "left"
  case "r": "right"
  default: token
  }
}
