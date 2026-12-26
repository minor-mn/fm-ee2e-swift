import Foundation
import Testing

@testable import FmEe2eCore

/// 作成設定は ~/.config/fm-ee2e/containers/<名前>.json5 に置く。HOME を一時フォルダーに替えて確かめる。
@Suite(.serialized)
struct ContainerProjectStorageTests {
  private func withTemporaryHome(_ body: (_ home: String, _ root: String) throws -> Void) throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("fm-test-" + UUID().uuidString).path
    let home = p.join(base, "home")
    let root = p.join(base, "project")
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    let original = ProcessInfo.processInfo.environment["HOME"]!
    setenv("HOME", home, 1)
    defer {
      setenv("HOME", original, 1)
      try? FileManager.default.removeItem(atPath: base)
    }
    try body(home, root)
  }

  private func definition(_ service: String, _ name: String) -> String {
    """
    {
      create: ["create", "--name", "\(name)", "busybox"],
      image: "busybox",
      name: "\(name)",
      notes: [],
      prepare: [],
      service: "\(service)",
    }
    """
  }

  @Test("プロジェクトの作成設定を ~/.config に名前で保存して読み戻せる")
  func savesAndReadsProject() throws {
    try withTemporaryHome { home, root in
      let defs = [
        NativeContainerDefinition(service: "app", name: "app", image: "busybox", create: ["create", "--name", "app", "busybox"], prepare: [], problem: nil),
        NativeContainerDefinition(service: "redis", name: "career-redis", image: "redis:7", create: ["create", "--name", "career-redis", "redis:7"], prepare: [], problem: nil),
      ]
      try NativeContainerProject(root: root, definitions: defs, awsProfile: "dev").save()
      let loaded = try NativeContainerProject.read(root)
      #expect(loaded.definitions.map(\.name) == ["app", "career-redis"])
      #expect(loaded.definitions.map(\.service) == ["app", "redis"])
      #expect(loaded.awsProfile == "dev")
      #expect(NativeContainerProject.definitionFile("app") == p.join(home, ".config", "fm-ee2e", "containers", "app.json5"))
    }
  }

  @Test("プロジェクトにないコンテナの設定も名前で引ける")
  func savedDefinitionByName() throws {
    try withTemporaryHome { _, _ in
      try FileManager.default.createDirectory(atPath: NativeContainerProject.containersDirectory, withIntermediateDirectories: true)
      try definition("redis", "redis").write(toFile: NativeContainerProject.definitionFile("redis"), atomically: true, encoding: .utf8)
      #expect(NativeContainerProject.savedDefinition("redis")?.image == "busybox")
      #expect(NativeContainerProject.savedDefinition("missing") == nil)
      #expect(NativeContainerProject.savedDefinition("../redis") == nil)
    }
  }
}
