// swift-tools-version: 6.2
import PackageDescription

let settings: [SwiftSetting] = [
  // すべて1つのスレッド（メインアクター）で動かす。
  .defaultIsolation(MainActor.self)
]

let package = Package(
  name: "fm-ee2e-swift",
  platforms: [.macOS(.v15)],
  products: [
    .executable(name: "fm-ee2e", targets: ["fm-ee2e"]),
  ],
  dependencies: [
    // Markdown のプレビュー（V）で、Markdown を読む（GitHub と同じ cmark-gfm）。
    .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.9.0"),
    .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.2"),
  ],
  targets: [
    // UML（PlantUML の書き方）を読んで描く。AppKit だけを使い、ほかのパッケージにも FmEe2eCore にもよらない。
    // 一覧を作るときに裏のスレッドでも読むので、メインアクターに縛らない。
    .target(name: "FmEe2eUml"),
    .target(
      name: "FmEe2eCore",
      dependencies: ["FmEe2eUml", .product(name: "Markdown", package: "swift-markdown"), .product(name: "Yams", package: "Yams")],
      swiftSettings: settings
    ),
    .executableTarget(name: "fm-ee2e", dependencies: ["FmEe2eCore"], swiftSettings: settings),
    .testTarget(name: "FmEe2eCoreTests", dependencies: ["FmEe2eCore"], swiftSettings: settings),
    .testTarget(name: "FmEe2eUmlTests", dependencies: ["FmEe2eUml"]),
  ],
  swiftLanguageModes: [.v5]
)
