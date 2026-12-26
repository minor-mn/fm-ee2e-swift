import Foundation

/// 図の種類。
public enum UmlKind: Sendable {
  case sequence
  case classDiagram
}

/// 読んだ .puml の1つの図。
public struct UmlDocument {
  /// @startuml の後ろに書いた名前。なければ nil。
  public var name: String?

  /// title の文。なければ nil。
  public var title: String?

  public var kind: UmlKind

  /// シーケンス図なら、その中身。
  public var sequence: SequenceDiagram?

  /// クラス図なら、その中身。
  public var classDiagram: ClassDiagram?

  /// 読めなかった（まだ対応していない）行。
  public var unsupported: [UnsupportedLine] = []
}

/// 読めなかった行（1から数えた行番号と、その行の文）。
public struct UnsupportedLine: Equatable, Sendable {
  public let number: Int
  public let text: String
}

/// コメント・空行・設定（skinparam など）を除いた、1行の文と行番号。
struct UmlLine {
  let number: Int
  let text: String
}

private func preprocessUmlLines(_ source: String) -> (name: String?, title: String?, lines: [UmlLine]) {
  var name: String?
  var title: String?
  var lines: [UmlLine] = []
  var inBlockComment = false
  // skinparam X { ... } のように中括弧で囲んだ設定の深さ。
  var settingDepth = 0
  for (index, raw) in source.components(separatedBy: .newlines).enumerated() {
    let text = raw.trimmingCharacters(in: .whitespaces)
    if inBlockComment {
      if text.hasSuffix("'/") {
        inBlockComment = false
      }
      continue
    }
    if text.hasPrefix("/'") {
      inBlockComment = !text.dropFirst(2).hasSuffix("'/")
      continue
    }
    if settingDepth > 0 {
      settingDepth += text.filter { $0 == "{" }.count - text.filter { $0 == "}" }.count
      continue
    }
    if text.isEmpty || text.hasPrefix("'") {
      continue
    }
    if text.hasPrefix("@startuml") {
      let rest = text.dropFirst("@startuml".count).trimmingCharacters(in: .whitespaces)
      name = rest.isEmpty ? nil : rest
      continue
    }
    if text.hasPrefix("@enduml") {
      break
    }
    if let rest = keywordRest(text, "title") {
      title = unescape(rest)
      continue
    }
    if keywordRest(text, "skinparam") != nil {
      if text.hasSuffix("{") {
        settingDepth = 1
      }
      continue
    }
    if ["hide", "show", "left to right direction", "top to bottom direction"].contains(where: { keywordRest(text, $0) != nil }) {
      continue
    }
    lines.append(UmlLine(number: index + 1, text: text))
  }
  return (name, title, lines)
}

/// PlantUML の書き方の [source] を読む。対応していない書き方の行は飛ばして [UmlDocument.unsupported] に入れる。
public func parseUml(_ source: String) -> UmlDocument {
  let (name, title, lines) = preprocessUmlLines(source)
  let kind = detectKind(lines)
  var document = UmlDocument(name: name, title: title, kind: kind)
  switch kind {
  case .sequence:
    let (diagram, unsupported) = parseSequence(lines)
    document.sequence = diagram
    document.unsupported = unsupported
  case .classDiagram:
    let (diagram, unsupported) = parseClass(lines)
    document.classDiagram = diagram
    document.unsupported = unsupported
  }
  return document
}

/// [source] の図の種類。全構文の AST 構築を省き、行の前処理とキーワード判定だけで高速に返す。
public func umlKind(_ source: String) -> UmlKind {
  detectKind(preprocessUmlLines(source).lines)
}

/// クラス図の要素（class・interface・package など）があればクラス図、なければシーケンス図。
private func detectKind(_ lines: [UmlLine]) -> UmlKind {
  let classWords = ["class", "abstract", "interface", "enum", "package", "namespace"]
  for line in lines where classWords.contains(where: { keywordRest(line.text, $0) != nil }) {
    return .classDiagram
  }
  return .sequence
}

/// [text] が [keyword] で始まり、その後ろが空白か行末なら、後ろの文（前後の空白を除く）。そうでなければ nil。
func keywordRest(_ text: String, _ keyword: String) -> String? {
  guard text.hasPrefix(keyword) else {
    return nil
  }
  let rest = text.dropFirst(keyword.count)
  guard rest.isEmpty || rest.first!.isWhitespace else {
    return nil
  }
  return rest.trimmingCharacters(in: .whitespaces)
}

/// 宣言の行から [[リンク]] を取り出し、それを除いた行と、リンクの先（{…} の説明や後ろの表示名は除く）を返す。
func extractLink(_ text: String) -> (String, String?) {
  guard let range = text.range(of: #"\s*\[\[([^\]]*)\]\]"#, options: .regularExpression) else {
    return (text, nil)
  }
  let inside = text[range].trimmingCharacters(in: .whitespaces).dropFirst(2).dropLast(2)
  let target = inside.prefix { $0 != " " && $0 != "{" }
  var rest = text
  rest.removeSubrange(range)
  return (rest, target.isEmpty ? nil : String(target))
}

/// 文の中の「\n」を改行にする。
func unescape(_ text: String) -> String {
  text.replacingOccurrences(of: "\\n", with: "\n")
}

/// 前後の「"」を外す。
func unquote(_ text: String) -> String {
  if text.count >= 2 && text.hasPrefix("\"") && text.hasSuffix("\"") {
    return String(text.dropFirst().dropLast())
  }
  return text
}

/// `"表示名" as 名前` と `名前 as "表示名"` の両方から `(id, label)` を決める。
func resolveUmlAlias(_ first: String, _ alias: String?) -> (id: String, label: String) {
  guard let alias else { return (unquote(first), unquote(first)) }
  return first.hasPrefix("\"") ? (unquote(alias), unquote(first)) : (unquote(first), unquote(alias))
}
