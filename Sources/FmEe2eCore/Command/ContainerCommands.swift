final class ContainerEnter: Command {
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async { if !c.pane.loading { await (c.pane as! ContainerPane).enter() } }
}

final class ContainerTransfer: Command {
  init(upload: Bool) { self.upload = upload }
  let upload: Bool
  override var label: String { "Container G" }
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async {
    let other = c.workspace.active === c.workspace.left ? c.workspace.right : c.workspace.left
    guard let containerPane = (c.pane as? ContainerPane) ?? (other as? ContainerPane),
      let localPane = (c.pane as? LocalPane) ?? (other as? LocalPane)
    else { c.app.showStatus(tr("container.transfer_local_only")); return }
    guard containerPane.ready, localPane.ready, let conn = containerPane.ssh as? ContainerConnection, await containerPane.checkWritable() else { return }
    let cmd = StagedTransferCommand(label: "Container G", title: tr(upload ? "transfer.upload" : "transfer.download")) { _ in
      self.upload
        ? (.local(localPane), .remote(containerPane, conn), localPane, { try await conn.copyTar($0, $1, upload: true) })
        : (.remote(containerPane, conn), .local(localPane), localPane, { try await conn.copyTar($0, $1, upload: false) })
    }
    await runCommand(cmd, c.workspace)
  }
}

final class ContainerAction: Command {
  init(_ action: String) { self.action = action }
  let action: String
  override var label: String { ["create": "Create", "start": "Up", "stop": "Stop", "delete": "Delete"][action] ?? "" }
  override var needsReady: Bool { false }
  override func available(_ pane: Pane) -> Bool { (pane as? ContainerPane)?.canPerformContainerAction(action) ?? false }
  override func run(_ c: CommandContext) async { await (c.pane as! ContainerPane).containerAction(action, targets: c.targets) }
}

final class ComposeFiles: Command {
  override var label: String { "Compose" }
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async { await (c.pane as! ContainerPane).chooseComposeFiles() }
}

final class ContainerSettingsCommand: Command {
  override var label: String { "Attr" }
  override var needsReady: Bool { false }
  override func available(_ pane: Pane) -> Bool { (pane as? ContainerPane)?.canEditSettings ?? false }
  override func run(_ c: CommandContext) async { await (c.pane as! ContainerPane).editSettings() }
}

final class ContainerMenuFromLocal: Command {
  override var label: String { "Container" }
  override var needsReady: Bool { false }
  override func run(_ c: CommandContext) async {
    if let container = (c.workspace.left as? ContainerPane) ?? (c.workspace.right as? ContainerPane) { await container.showServiceMenu() }
  }
}

final class ContainerLogs: Command {
  override var label: String { "Container" }
  override var needsReady: Bool { false }
  override func available(_ pane: Pane) -> Bool { (pane as? ContainerPane)?.canShowMenu ?? false }
  override func run(_ c: CommandContext) async { await (c.pane as! ContainerPane).showMenu() }
}
