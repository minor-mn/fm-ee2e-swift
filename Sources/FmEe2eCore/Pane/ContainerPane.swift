import AppKit

struct ContainerTarget {
  let name: String
  let service: String?
  let status: String
  var details = ContainerDetails()
  var running: Bool { status.lowercased() == "running" }
}

struct ContainerSection { let title: String }

struct DockerfileTarget {
  let path: String
  let image: String
  let built: Bool

  var isContainerfile: Bool { Self.stem(p.basename(path)) == "containerfile" }

  private static func stem(_ name: String) -> String? {
    let lower = name.lowercased()
    return ["dockerfile", "containerfile"].first { lower == $0 || lower.hasPrefix("\($0).") || lower.hasSuffix(".\($0)") }
  }

  static func isDockerfile(_ name: String) -> Bool { stem(name) != nil }

  static func imageName(_ path: String) -> String {
    func clean(_ text: String) -> String {
      String(text.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" })
        .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
    }
    let base = clean(p.basename(p.dirname(path)))
    let file = p.basename(path)
    let lower = file.lowercased()
    let length = (stem(file) ?? "dockerfile").count + 1
    let suffix = lower == stem(file) ? "" : lower.hasPrefix("\(stem(file) ?? "").") ? String(file.dropFirst(length)) : String(file.dropLast(length))
    return [base.isEmpty ? "image" : base, clean(suffix)].filter { !$0.isEmpty }.joined(separator: "-") + ":latest"
  }

  static func exposedPorts(_ text: String) -> [String] {
    var ports: [String] = []
    for line in text.components(separatedBy: .newlines) {
      let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
      guard words.first?.uppercased() == "EXPOSE" else { continue }
      for word in words.dropFirst() where !word.contains("$") {
        let parts = word.split(separator: "/", maxSplits: 1).map(String.init)
        guard let port = Int(parts[0]) else { continue }
        let inside = (30001...39999).contains(port) ? port - 30000 : port
        let value = "\(port):\(inside)" + (parts.count > 1 && parts[1].lowercased() != "tcp" ? "/" + parts[1].lowercased() : "")
        if !ports.contains(value) { ports.append(value) }
      }
    }
    return ports
  }
}

final class ContainerBrowser {
  init(_ client: ContainerClient) { self.client = client }

  let client: ContainerClient
  var localDirectory: () -> String = { homeDir }
  var reloadLocal: () async -> Void = {}
  var project: ComposeProject?
  var nativeProject: NativeContainerProject?
  var selectedFiles: [String]?
  var filesDirectory: String?
  var notice: [String]?
  var serviceStopped = false
  var serviceChecked = false
  var runHistory: [String: [String]] = [:]
  var byNetwork = true
  var widestDetail = 0
  var presentImages = Set<String>()
  var defaultDNSDomain: String?
}

private enum ContainerCreateResult { case created, cancelled, failed }

/// Apple Container ペインの共通プロトコル。SshPane を一切継承せず、接続中のファイル操作だけを RemotePane で共有する。
protocol ContainerPane: RemotePane {
  var containerState: ContainerBrowser { get }
}

extension ContainerPane {
  var client: ContainerClient { containerState.client }
  var containerConnection: ContainerConnection? { ssh as? ContainerConnection }

  var localDirectory: () -> String {
    get { containerState.localDirectory }
    set { containerState.localDirectory = newValue }
  }

  var reloadLocal: () async -> Void {
    get { containerState.reloadLocal }
    set { containerState.reloadLocal = newValue }
  }

  var project: ComposeProject? { containerState.project }
  var byNetwork: Bool { containerState.byNetwork }
  var containerTitle: String { ssh.map { "Container \($0.host)" } ?? "Container" }
  var containerLocation: String { ssh == nil ? containerState.localDirectory() : remoteLocation }
  var containerUsageLabels: [String] { ssh == nil ? [] : ["Total", "Used", "Free"] }

  var containerHeaderFields: [[(String, String)]]? {
    guard ssh == nil, containerState.notice == nil else { return nil }
    if let dockerfile = current?.data as? DockerfileTarget {
      return [[(tr("container.info.image"), dockerfile.image)], [(tr("container.info.dockerfile"), dockerfile.path)]]
    }
    guard let target = current?.data as? ContainerTarget else { return nil }
    let d = target.details
    func field(_ key: String, _ value: String?) -> [(String, String)] {
      guard let value, !value.isEmpty else { return [] }
      return [(tr("container.info.\(key)"), value)]
    }
    return [
      field("image", d.image) + field("platform", d.platform.map { d.rosetta ? "\($0) (Rosetta)" : $0 }) + field("cpus", d.cpus) + field("memory", d.memory),
      field("address", d.addresses.joined(separator: ", ")) + field("ports", d.ports.joined(separator: ", ")) + field("networks", d.networks.joined(separator: ", ")),
    ]
  }

  var targetStatuses: Set<String> { Set(targetMarks.compactMap { ($0.entry.data as? ContainerTarget)?.status.lowercased() }) }

  func imageOnly(_ entry: Entry) -> String? {
    let image: String? = switch entry.data {
    case let target as ContainerTarget: target.status == "missing" ? target.details.image : nil
    case let dockerfile as DockerfileTarget: dockerfile.image
    default: nil
    }
    return image.map(ContainerClient.normalizedImage).flatMap { containerState.presentImages.contains($0) ? $0 : nil }
  }

  func canPerformContainerAction(_ action: String) -> Bool {
    guard ssh == nil && ready else { return false }
    if action == "delete" {
      let targets = targetMarks
      return !targets.isEmpty && targets.allSatisfy {
        ($0.entry.data as? ContainerTarget)?.status.lowercased() == "stopped" || imageOnly($0.entry) != nil
      }
    }
    guard targetStatuses.count == 1 else { return false }
    return switch action {
    case "create": targetStatuses.contains("missing")
    case "start": targetStatuses.contains("stopped")
    case "stop": targetStatuses.contains("running")
    default: false
    }
  }

  var canShowMenu: Bool { ssh == nil && ready }

  var canEditSettings: Bool {
    guard ssh == nil, ready, let target = current?.data as? ContainerTarget, target.service != nil else { return false }
    return containerState.nativeProject != nil || containerState.project != nil
  }

  func performContainerReload() async {
    if ssh == nil && ready && !containerState.serviceStopped {
      let directory = NativeContainerProject.findRoot(localDirectory()) ?? localDirectory()
      let files = (containerState.filesDirectory == directory ? containerState.selectedFiles : nil) ?? ComposeProject.discover(directory)
      if !files.isEmpty {
        do {
          containerState.nativeProject = try NativeContainerProject.rebuild(try ComposeProject.load(files), root: directory)
          app.showStatus(tr("container.rebuilt_from_compose"))
        } catch { app.showStatus(errorMessage(error)) }
      }
    }
    await reloadRemoteArchiveIfNeeded()
    await load()
  }

  func refreshContext() async {
    let root = NativeContainerProject.findRoot(localDirectory()) ?? localDirectory()
    if ssh == nil && containerState.filesDirectory != root { await load() }
  }

  func disconnect(reload: Bool) async {
    let current = ssh
    forgetRemoteConnection()
    if let current { try? await current.close() }
    resetCursor()
    if reload { await load(focus: current?.host) }
  }

  func performContainerFetch() async throws -> [Entry] {
    containerState.notice = nil
    containerState.serviceChecked = false
    if let current = ssh {
      if !((try? await current.alive()) ?? false) {
        forgetRemoteConnection()
        Task { await app.showError(tr("ssh_pane.disconnected", ["host": current.host])) }
        return try await performContainerFetch()
      }
      return try await fetchRemoteEntries(current)
    }
    guard #available(macOS 26, *) else { containerState.notice = [tr("container.requires_macos")]; return [] }
    guard FileManager.default.isExecutableFile(atPath: client.executable) else { containerState.notice = [tr("container.not_installed")]; return [] }
    containerState.serviceStopped = !(try await client.systemRunning())
    containerState.serviceChecked = true
    if containerState.serviceStopped { containerState.notice = [tr("container.system_stopped")]; return [] }

    let directory = NativeContainerProject.findRoot(localDirectory()) ?? localDirectory()
    if containerState.filesDirectory != directory { containerState.selectedFiles = nil; containerState.filesDirectory = directory }
    let files = containerState.selectedFiles ?? ComposeProject.discover(directory)
    containerState.project = nil
    containerState.nativeProject = nil
    var composeError: String?
    if FileManager.default.fileExists(atPath: NativeContainerProject.settings(directory)) {
      do { containerState.nativeProject = try NativeContainerProject.read(directory) } catch { composeError = errorMessage(error) }
    } else if !files.isEmpty {
      do { containerState.project = try ComposeProject.load(files, listingOnly: true) } catch { composeError = errorMessage(error) }
    }
    let containers = try await client.list()
    containerState.presentImages = (try? await client.imageNames()) ?? []
    containerState.defaultDNSDomain = await client.defaultDNSDomain()
    let dockerfileRows = dockerfileSections()
    var current: [Entry] = []
    var seen = Set<String>()
    let definitions: [(service: String, name: String, details: ContainerDetails)] =
      containerState.nativeProject?.definitions.map { ($0.service, $0.name, ContainerDetails(image: $0.image, create: $0.create)) }
      ?? containerState.project.map { proj in proj.services.keys.sorted().map { ($0, proj.containerName($0), ContainerDetails()) } }
      ?? []
    for (service, name, details) in definitions {
      seen.insert(name)
      let found = containers.first { $0.name == name }
      current.append(Entry(name: service, isDir: false,
        data: ContainerTarget(name: name, service: service, status: found?.status ?? "missing", details: found?.details ?? details)))
    }
    let other = containers.filter { !seen.contains($0.name) && $0.running }.sorted { $0.name < $1.name }.map {
      Entry(name: $0.name, isDir: false, data: ContainerTarget(name: $0.name, service: nil, status: $0.status, details: $0.details))
    }
    func missing(_ entry: Entry) -> Bool { (entry.data as? ContainerTarget)?.status == "missing" }
    func running(_ entry: Entry) -> Bool { (entry.data as? ContainerTarget)?.running == true }
    if containerState.byNetwork {
      let notCreated = current.filter(missing)
      let title = tr("container.section.not_created")
      let compose = notCreated.isEmpty ? [] : [Entry(name: title, isDir: false, data: ContainerSection(title: title))] + notCreated
      if let composeError { app.showStatus(composeError) }
      return Self.spaced(try await networkEntries(containers) + compose + dockerfileRows)
    }
    var rows: [Entry] = []
    for (key, block) in [("up", current.filter(running) + other), ("down", current.filter { !running($0) && !missing($0) }), ("not_created", current.filter(missing))]
    where !block.isEmpty {
      let title = tr("container.section.\(key)")
      rows.append(Entry(name: title, isDir: false, data: ContainerSection(title: title)))
      rows += block
    }
    if let composeError { app.showStatus(composeError) }
    return Self.spaced(rows + dockerfileRows)
  }

  private func networkEntries(_ containers: [ContainerInfo]) async throws -> [Entry] {
    let services = Dictionary((containerState.nativeProject?.definitions ?? []).map { ($0.name, $0.service) }, uniquingKeysWith: { a, _ in a })
    var rows: [Entry] = []
    for network in try await client.networks() {
      let members = containers.filter { $0.details.networks.contains(network.name) }.sorted { $0.name < $1.name }
      guard !members.isEmpty else { continue }
      let title = network.subnet.isEmpty ? network.name : "\(network.name) - \(network.subnet)"
      rows.append(Entry(name: title, isDir: false, data: ContainerSection(title: title)))
      rows += members.map { Entry(name: $0.name, isDir: false, data: ContainerTarget(name: $0.name, service: services[$0.name], status: $0.status, details: $0.details)) }
    }
    return rows
  }

  private static func spaced(_ entries: [Entry]) -> [Entry] {
    var result: [Entry] = []
    for entry in entries {
      if !result.isEmpty, let section = entry.data as? ContainerSection, !section.title.isEmpty {
        result.append(Entry(name: "", isDir: false, data: ContainerSection(title: "")))
      }
      result.append(entry)
    }
    return result
  }

  private func dockerfileSections() -> [Entry] {
    let used = Set((containerState.nativeProject?.definitions ?? []).flatMap { def in
      def.prepare.filter { $0.first == "build" }.compactMap { step in step.firstIndex(of: "--file").flatMap { $0 + 1 < step.count ? step[$0 + 1] : nil } }
    }.map { p.normalize($0) })
    let here = localDirectory()
    let targets = ((try? FileManager.default.contentsOfDirectory(atPath: here)) ?? []).filter(DockerfileTarget.isDockerfile).sorted()
      .map { p.join(here, $0) }.filter { !used.contains(p.normalize($0)) }.map { path -> Entry in
        let image = DockerfileTarget.imageName(path)
        return Entry(name: p.basename(path), isDir: false, data: DockerfileTarget(path: path, image: image, built: containerState.presentImages.contains(ContainerClient.normalizedImage(image))))
      }
    var rows: [Entry] = []
    for (key, isContainer) in [("dockerfile", false), ("containerfile", true)] {
      let block = targets.filter { (($0.data as? DockerfileTarget)?.isContainerfile == true) == isContainer }
      if !block.isEmpty {
        let title = tr("container.section.\(key)")
        rows.append(Entry(name: title, isDir: false, data: ContainerSection(title: title)))
        rows += block
      }
    }
    return rows
  }

  func performContainerOpen(_ entry: Entry) async {
    if let dockerfile = entry.data as? DockerfileTarget { await createFromDockerfile(dockerfile); return }
    guard let target = entry.data as? ContainerTarget else { await openRemoteEntry(entry); return }
    do {
      if !target.running {
        if target.status == "missing" {
          guard let definition = try currentConfiguration().definitions.first(where: { $0.name == target.name }) else {
            app.showStatus(tr("container.no_settings")); return
          }
          await createWithSettings(definition, isNew: false, prompt: tr("container.name_prompt"))
          return
        }
        guard await app.confirm(tr("container.start"), tr("container.start_confirm", ["name": target.name])),
          try await checkPortsBeforeStart(target.name) else { return }
        _ = try await app.withProgress(tr("container.starting")) { try await client.checked(["start", target.name]) }
      }
      let binds = target.running ? target.details.binds : (try await client.list().first { $0.name == target.name }?.details.binds ?? [])
      let connection = ContainerConnection(target.name, client: client, binds: binds)
      let home: String
      do { home = try await connection.home() }
      catch { throw AppError(tr("container.no_shell", ["name": target.name, "error": errorMessage(error)])) }
      await disconnect(reload: false)
      ssh = connection
      try await goToRemote(home)
    } catch { await app.showError(error); await load() }
  }

  func enter() async {
    if containerState.serviceStopped { await startService() } else if let current { await open(current) }
  }

  func startService() async {
    do { try await app.withProgress(tr("container.starting")) { try await client.startSystem() } } catch { await app.showError(error) }
    await load()
  }

  func shutdown() async {
    do { try await app.withProgress(tr("container.stopping")) { try await client.stopSystem() } } catch { await app.showError(error) }
    await load()
  }

  func showServiceMenu() async {
    guard ssh == nil, containerState.serviceChecked, !loading else { return }
    guard await app.askChoice(tr("container.menu.title"), [tr(containerState.serviceStopped ? "container.start_service" : "container.shutdown")]) != nil else { return }
    if containerState.serviceStopped { await startService() } else { await shutdown() }
  }

  func updateWidestDetail() {
    containerState.widestDetail = entries.map { textWidth(detailOf($0)) }.max() ?? 0
  }

  private func detailOf(_ entry: Entry) -> String {
    guard let target = entry.data as? ContainerTarget else { return "" }
    return (target.details.dnsDomain ?? (target.status == "missing" ? containerState.defaultDNSDomain : nil)).map { "\(target.name).\($0)" } ?? ""
  }

  func drawContainerRow(_ screen: Screen, _ entry: Entry, _ x: Int, _ y: Int, _ width: Int, _ style: Style, marked: Bool) {
    if let section = entry.data as? ContainerSection {
      guard !section.title.isEmpty else { return }
      let line = "── \(section.title) " + String(repeating: "─", count: max(0, width - textWidth(section.title) - 5))
      screen.text(x + 1, y, truncate(line, max(0, width - 1)), style.copyWith(fg: colors.muted, bold: true), maxWidth: max(0, width - 1))
      return
    }
    if entry.data is DockerfileTarget {
      drawColumns(screen, entry.name, nil, detailOf(entry), x, y, width, style, highlight: false, marked: marked)
      return
    }
    guard let target = entry.data as? ContainerTarget else {
      drawFoundOrStandardRow(screen, entry, x, y, width, style, marked: marked)
      return
    }
    drawColumns(screen, entry.name, containerState.byNetwork && target.status != "missing" ? target.status : nil,
      detailOf(entry), x, y, width, style, highlight: target.running, marked: marked)
  }

  private func drawColumns(_ screen: Screen, _ name: String, _ status: String?, _ detail: String, _ x: Int, _ y: Int, _ width: Int, _ style: Style, highlight: Bool, marked: Bool) {
    let contentWidth = max(0, width - 3)
    guard contentWidth > 0 else { return }
    let statusWidth = status == nil ? 0 : min(9, max(0, contentWidth - 5))
    let detailWidth = width >= 50 && containerState.widestDetail > 0 ? min(containerState.widestDetail, contentWidth / 2) : 0
    let right = statusWidth + (detailWidth > 0 ? 1 + detailWidth : 0)
    let nameWidth = max(0, contentWidth - right - (right > 0 ? 1 : 0))
    let rowStyle = style.copyWith(fg: marked ? Palette.marked : highlight ? accent : colors.muted, bold: marked)
    screen.text(x, y, marked ? "*" : " ", style.copyWith(fg: Palette.marked, bold: true))
    screen.text(x + 2, y, truncate(name, nameWidth), rowStyle, maxWidth: nameWidth)
    let end = x + 2 + contentWidth
    if detailWidth > 0, !detail.isEmpty { screen.text(end - detailWidth, y, truncate(detail, detailWidth), rowStyle, maxWidth: detailWidth) }
    if statusWidth > 0, let status {
      let shown = truncate(status, statusWidth)
      screen.text(end - (detailWidth > 0 ? detailWidth + 1 : 0) - textWidth(shown), y, shown, rowStyle, maxWidth: statusWidth)
    }
  }

  fileprivate func bindContainerListKeys(_ map: inout KeyMap, in workspace: Workspace) {
    map.clear()
    bindCursorMovement(&map)
    bindSideNavigation(&map, in: workspace)
    bindMarking(&map)
    map.bind(.char("h"), .char("?"), command: BlockCommand("Help") { c in await c.workspace.showHelp() }, label: "Help")
    map.bindDynamic(.char("v"), label: { [weak workspace] _ in "View [\((workspace?.previewOn ?? false) ? "On" : "Off")]" }, highlight: "V") { _, w in
      w.previewOn.toggle()
    }
    map.bind(.enter, command: ContainerEnter())
    map.bind(.char("l"), command: ReloadCommand(), label: "reLoad")
    map.bind(.char("c"), .function(1), command: ContainerAction("create"), highlight: "C")
    map.bind(.char("u"), .function(2), command: ContainerAction("start"), highlight: "U")
    map.bind(.char("s"), .function(3), command: ContainerAction("stop"), highlight: "S")
    map.bind(.char("d"), .function(4), .delete, command: ContainerAction("delete"), highlight: "D")
    map.bind(.char("a"), .function(5), command: ContainerSettingsCommand(), highlight: "A")
    map.bind(.function(12), command: ContainerLogs())
    map.bind(.ctrl("c"), command: ComposeFiles())
  }

  // ---- メニュー・作成設定・イメージ・ネットワーク管理 ----

  static func stepScript(_ executable: String, _ steps: [[String]]) -> String {
    (["set -e"] + steps.flatMap { step in
      ["printf '%s\\n' \(shQuote("$ container " + step.joined(separator: " ")))", ([executable] + step).map(shQuote).joined(separator: " ")]
    }).joined(separator: "\n")
  }

  static func composeCandidates(_ directory: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).filter {
      $0.lowercased().contains("compose") && ($0.hasSuffix(".yml") || $0.hasSuffix(".yaml"))
    }.sorted()
  }

  func showMenu() async {
    guard canShowMenu else { return }
    let target = current?.data as? ContainerTarget
    let prefix = target.map { "\($0.name) $ " } ?? ""
    func logs(_ args: [String]) -> () async -> Void {
      { [self] in _ = await runInTerminal(app, "\(prefix)container \(args.joined(separator: " "))", client.executable, args, frame: .page) }
    }
    var choices: [(String, () async -> Void)] = [
      (tr(containerState.byNetwork ? "container.logs.by_status" : "container.logs.by_network"), { [self] in
        containerState.byNetwork.toggle(); resetCursor(); await load()
      }),
      (tr("container.networks.menu"), { [self] in await manageNetworks() }),
    ]
    if let target {
      let definition = (containerState.nativeProject?.definitions.first { $0.name == target.name } ?? NativeContainerProject.savedDefinition(target.name))
        .flatMap { $0.problem == nil ? $0 : nil }
      if target.running || definition != nil {
        choices.append((tr("container.command.menu"), { [self] in await runOneOffCommand(target, definition) }))
      }
    }
    choices += [
      (tr(FileManager.default.fileExists(atPath: p.join(localDirectory(), "Containerfile")) ? "container.containerfile.menu_modify" : "container.containerfile.menu_create"),
        { [self] in await createContainerfile() }),
      (tr("container.images.pull"), { [self] in await pullImage() }),
      (tr("container.images.delete"), { [self] in await deleteImages() }),
      ("", {}),
    ]
    if let target, target.status != "missing" {
      choices += [(tr("container.logs.output"), logs(["logs", target.name])), (tr("container.logs.boot"), logs(["logs", "--boot", target.name]))]
    }
    choices += [(tr("container.logs.system"), logs(["system", "logs"])), ("", {}), (tr("container.shutdown"), { [self] in await shutdown() })]
    let title = target.map { tr("container.menu.title_for", ["name": $0.name]) } ?? tr("container.menu.title")
    if let index = await app.askChoice(title, choices.map(\.0)) { await choices[index].1() }
  }

  private func pullImage() async {
    var query = ImageSearchDialog.Query()
    while true {
      let current = query
      guard let entered: ImageSearchDialog.Query = await app.showModal({ ImageSearchDialog(current, $0) }) else { return }
      query = entered
      if query.image.isEmpty { app.showStatus(tr("container.images.search_required")); continue }
      do {
        let repos = try await app.withProgress(tr("container.images.searching")) { try await DockerHub.search(query.image) }
        if repos.isEmpty { app.showStatus(tr("container.images.no_results", ["query": query.image])); continue }
        let labels = repos.map { r in
          [r.repoName, "★\(r.starCount ?? 0)", r.isOfficial == true ? tr("container.images.official") : nil,
            r.shortDescription.flatMap { $0.isEmpty ? nil : $0 }].compactMap { $0 }.joined(separator: "  ")
        }
        guard let chosen = await app.askChoice(tr("container.images.choose_image"), labels) else { continue }
        let repo = repos[chosen].repoName
        let tags = try await app.withProgress(tr("container.images.loading_tags")) { try await DockerHub.tags(repo, name: query.tag, architecture: query.architecture) }
        if tags.isEmpty { app.showStatus(tr("container.images.no_tags", ["image": repo, "arch": query.architecture])); continue }
        guard let tagIndex = await app.askChoice(
          tr("container.images.choose_tag", ["image": repo, "arch": query.architecture]),
          tags.map { [$0.name, $0.lastUpdated.map { String($0.prefix(10)) }].compactMap { $0 }.joined(separator: "  ") }
        ) else { continue }
        let ref = "\(repo):\(tags[tagIndex].name)"
        let pulled = await runSteps(ref, [["image", "pull", "--platform", "linux/\(query.architecture)", ref]], in: localDirectory(), verb: "image pull")
        await load()
        if pulled { app.showStatus(tr("container.images.pulled", ["image": ref])) }
        return
      } catch { await app.showError(error); return }
    }
  }

  private func runOneOffCommand(_ target: ContainerTarget, _ definition: NativeContainerDefinition?) async {
    let proj = containerState.nativeProject ?? NativeContainerProject(root: NativeContainerProject.findRoot(localDirectory()) ?? localDirectory(), definitions: [])
    guard let entered = await app.input(tr("container.command.menu"),
        message: tr(target.running ? "container.command.prompt_exec" : "container.command.prompt", ["name": target.name]),
        history: containerState.runHistory[target.name] ?? []),
      !entered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    containerState.runHistory[target.name] = (containerState.runHistory[target.name] ?? []).filter { $0 != entered } + [entered]
    do {
      let steps: [[String]]
      if target.running {
        steps = [["exec", "--interactive", "--tty", target.name, "/bin/sh", "-c", entered]]
      } else if let definition {
        guard let run = definition.runArgs(entered) else { throw AppError(tr("container.invalid_saved_config", ["file": definition.service])) }
        steps = (target.status == "missing" ? Array(try await proj.createSteps(definition, client: client).dropLast()) : []) + [run]
      } else { return }
      _ = await runInTerminal(app, "\(target.name) $ \(entered)", "/bin/sh", ["-c", Self.stepScript(client.executable, steps)], workingDirectory: proj.root)
    } catch { await app.showError(error) }
    await load()
  }

  private func manageNetworks() async {
    while true {
      let networks: [(name: String, subnet: String)]
      let containers: [ContainerInfo]
      do {
        networks = try await client.networks().sorted { $0.name < $1.name }
        containers = try await client.list()
      } catch { await app.showError(error); return }
      let labels = networks.map { $0.subnet.isEmpty ? $0.name : "\($0.name)  \($0.subnet)" }
      guard let index = await app.askChoice(tr("container.networks.menu"), [tr("container.networks.create"), ""] + labels) else { return }
      if index == 0 { await createNetwork(networks); continue }
      let network = networks[index - 2]
      let parts = network.subnet.split(separator: "/").map(String.init)
      let values = NetworkDialog.Values(name: network.name, address: parts.first ?? "",
        netmask: parts.count > 1 ? Int(parts[1]).map(NetworkDialog.netmask) ?? parts[1] : "")
      let members = containers.filter { $0.details.networks.contains(network.name) }.map(\.name).sorted()
      guard let chosen: NetworkDialog.Values = await app.showModal({ NetworkDialog(showing: values, containers: members, $0) }),
        await app.confirm(tr("container.networks.delete_button"), tr("container.networks.delete_confirm", ["name": chosen.name])) else { continue }
      do {
        _ = try await app.withProgress(tr("container.progress_action")) { try await client.checked(["network", "delete", chosen.name]) }
        app.showStatus(tr("container.networks.deleted", ["name": chosen.name]))
        if containerState.byNetwork { await load() }
      } catch { await app.showError(error) }
    }
  }

  private func createNetwork(_ networks: [(name: String, subnet: String)]) async {
    let base = String(p.basename(localDirectory()).lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
    let stem = (base.isEmpty ? "network" : base) + "-net"
    let names = Set(networks.map(\.name))
    let name = names.contains(stem) ? (2...).lazy.map { "\(stem)\($0)" }.first { !names.contains($0) }! : stem
    let used = networks.compactMap { net -> Int? in
      let o = net.subnet.split(separator: "/").first?.split(separator: ".") ?? []
      return o.count == 4 && o[0] == "192" && o[1] == "168" ? Int(o[2]) : nil
    }
    var values = NetworkDialog.Values(name: name, address: "192.168.\(min((used.max().map { $0 + 1 } ?? 64), 254)).0", netmask: "255.255.255.0")
    while true {
      let current = values
      guard let entered: NetworkDialog.Values = await app.showModal({ NetworkDialog(creating: current, $0) }) else { return }
      values = entered
      guard let length = NetworkDialog.prefixLength(values.netmask) else {
        app.showStatus(tr("container.networks.invalid_netmask", ["netmask": values.netmask])); continue
      }
      do {
        _ = try await app.withProgress(tr("container.progress_action")) {
          try await client.checked(["network", "create", "--subnet", "\(values.address)/\(length)", values.name])
        }
        app.showStatus(tr("container.networks.created", ["name": values.name]))
        if containerState.byNetwork { await load() }
        return
      } catch { app.showStatus(errorMessage(error)) }
    }
  }

  private func deleteImages() async {
    while true {
      let images: [(name: String, platforms: [String])]
      let containers: [ContainerInfo]
      let layers: [String: [String: [String]]]
      do {
        images = try await client.imagePlatforms()
        containers = try await client.list()
        layers = try await client.imageLayers(images.map(\.name))
      } catch { await app.showError(error); return }
      if images.isEmpty { app.showStatus(tr("container.images.none")); return }
      let all = Set(images.flatMap(\.platforms))
      let platforms = ["linux/arm64", "linux/amd64"].filter(all.contains) + all.subtracting(["linux/arm64", "linux/amd64"]).sorted()
      var labels: [String] = []
      var rows: [(name: String, platforms: [String])?] = []
      for platform in platforms {
        if !labels.isEmpty { labels.append(""); rows.append(nil) }
        let derived = ContainerClient.derivedImages(layers, platform: platform)
        for image in images.filter({ $0.platforms.contains(platform) }).sorted(by: { $0.name < $1.name }) {
          let users = containers.filter { $0.details.image.map(ContainerClient.normalizedImage) == ContainerClient.normalizedImage(image.name) }.map(\.name).sorted()
          var label = "\(platform)  \(image.name)"
          if !users.isEmpty { label = tr("container.images.in_use", ["image": label, "names": users.joined(separator: ", ")]) }
          if let children = derived[image.name] {
            label = tr("container.images.base_of", ["image": label, "names": children.map(ContainerClient.shortImage).joined(separator: ", ")])
          }
          labels.append(label); rows.append(image)
        }
      }
      guard let index = await app.askChoice(tr("container.images.title"), labels), let chosen = rows[index] else { return }
      let msg = chosen.platforms.count > 1
        ? tr("container.images.delete_confirm_platforms", ["image": chosen.name, "platforms": chosen.platforms.joined(separator: ", ")])
        : tr("container.images.delete_confirm", ["image": chosen.name])
      guard await app.confirm(tr("container.images.delete"), msg) else { continue }
      do {
        let result = try await app.withProgress(tr("container.images.deleting")) { try await client.checked(["image", "rm", chosen.name]) }
        app.showStatus(tr("container.images.deleted", ["image": chosen.name, "detail": result.stdout.split(separator: "\n").last.map(String.init) ?? ""]))
      } catch { await app.showError(error) }
    }
  }

  func containerAction(_ action: String, targets: [Mark]) async {
    guard !loading else { return }
    var errors: [String] = []
    do {
      let existing = try await client.list()
      let selected = targets.compactMap { m in (m.entry.data as? ContainerTarget).map { (m, $0) } }
      let jobs = selected.filter { _, target in
        let found = existing.first { $0.name == target.name }
        return switch action {
        case "create": found == nil
        case "start": found?.status.lowercased() == "stopped"
        case "stop": found?.running == true
        case "delete": found?.status.lowercased() == "stopped"
        default: false
        }
      }
      if action == "create" {
        if selected.isEmpty { _ = try await createContainer(name: nil) }
        else if jobs.isEmpty { app.showStatus(tr("container.no_action_targets")); return }
        else {
          for (mark, target) in jobs {
            do {
              let res = try await createContainer(name: target.name)
              if res == .cancelled { break }
              if res == .created { marks.removeValue(forKey: keyOf(mark.entry)) }
            } catch { errors.append("\(target.name): \(errorMessage(error))") }
          }
        }
      } else {
        var imageJobs: [(marks: [Mark], image: String)] = []
        if action == "delete" {
          for mark in targets {
            guard let image = imageOnly(mark.entry) else { continue }
            if let i = imageJobs.firstIndex(where: { $0.image == image }) { imageJobs[i].marks.append(mark) } else { imageJobs.append(([mark], image)) }
          }
        }
        guard !jobs.isEmpty || !imageJobs.isEmpty else { app.showStatus(tr("container.no_action_targets")); return }
        if action != "start" {
          var sections: [String] = []
          if !jobs.isEmpty { sections.append(tr(action == "delete" ? "container.bulk_delete_confirm" : "container.bulk_stop_confirm") + "\n\n" + jobs.map { $0.1.name }.joined(separator: "\n")) }
          if !imageJobs.isEmpty { sections.append(tr("container.bulk_delete_images_confirm") + "\n\n" + imageJobs.map(\.image).joined(separator: "\n")) }
          guard await app.confirm(tr("container.\(action)"), sections.joined(separator: "\n\n"), yes: tr("container.\(action)")) else { return }
        }
        try await app.withProgress(tr("container.progress_action")) {
          for (mark, target) in jobs {
            if Task.isCancelled { break }
            do {
              if action == "start" {
                let conflicts = try await portConflicts(publishing: existing.first { $0.name == target.name }?.details.ports ?? [], container: target.name)
                if !conflicts.isEmpty { errors.append(portConflictMessage(target.name, conflicts)); continue }
              }
              try await client.checked([action, target.name])
              marks.removeValue(forKey: keyOf(mark.entry))
            } catch { if !Task.isCancelled { errors.append("\(target.name): \(errorMessage(error))") } }
          }
          for (imageMarks, image) in imageJobs {
            if Task.isCancelled { break }
            do {
              try await client.checked(["image", "rm", image])
              for mark in imageMarks { marks.removeValue(forKey: keyOf(mark.entry)) }
            } catch { if !Task.isCancelled { errors.append("\(image): \(errorMessage(error))") } }
          }
        }
      }
    } catch is CancellationError { app.showStatus(tr("dialogs.aborted")) }
    catch { errors.append(errorMessage(error)) }
    await load()
    if !errors.isEmpty { await app.showError(errors.joined(separator: "\n")) }
  }

  func editSettings() async {
    guard canEditSettings, let target = current?.data as? ContainerTarget else { return }
    do {
      let config = try currentConfiguration()
      guard let found = config.definitions.first(where: { $0.name == target.name }) else { app.showStatus(tr("container.no_settings")); return }
      let definition = reimported(found, root: config.root)
      if let problem = definition.problem { throw AppError(problem) }
      guard let updated = try await askSettings(target.name, definition),
        updated.create != definition.create || updated.prepare != definition.prepare else { return }
      let saved = try config.replacing(updated)
      containerState.nativeProject = saved
      guard let existing = try await client.list().first(where: { $0.name == target.name }),
        await app.confirm(tr("container.recreate"), tr("container.recreate_confirm", ["name": target.name]), yes: tr("container.recreate"))
      else {
        app.showStatus(tr("container.settings_saved")); await load(); return
      }
      let steps = (existing.running ? [["stop", target.name]] : []) + [["delete", target.name]]
        + (try await saved.createSteps(updated, client: client)) + (existing.running ? [["start", target.name]] : [])
      _ = await runSteps(target.name, steps, in: saved.root, verb: "delete && container create")
    } catch { await app.showError(error) }
    await load()
  }

  private func reimported(_ definition: NativeContainerDefinition, root: String) -> NativeContainerDefinition {
    guard definition.problem != nil else { return definition }
    let files = containerState.selectedFiles ?? ComposeProject.discover(root)
    guard !files.isEmpty, let compose = try? ComposeProject.load(files),
      let fresh = (try? NativeContainerProject.importDraft(compose))?.definitions.first(where: { $0.service == definition.service }),
      fresh.problem == nil else { return definition }
    return fresh.renamed(definition.name)
  }

  private func currentConfiguration() throws -> NativeContainerProject {
    if let native = containerState.nativeProject { return native }
    if let compose = containerState.project { return try NativeContainerProject.importDraft(compose) }
    return NativeContainerProject(root: NativeContainerProject.findRoot(localDirectory()) ?? localDirectory(), definitions: [])
  }

  private func createFromDockerfile(_ dockerfile: DockerfileTarget) async {
    let suggested = String(dockerfile.image.prefix { $0 != ":" })
    var draft = NativeContainerDefinition(service: suggested, name: suggested, image: dockerfile.image,
      create: ["create", "--name", suggested, "--dns-domain", "container", dockerfile.image],
      prepare: [["build", "--tag", dockerfile.image, "--file", dockerfile.path, p.dirname(dockerfile.path)]], problem: nil)
    var settings = ContainerSettings(draft)
    settings.ports = DockerfileTarget.exposedPorts((try? String(contentsOfFile: dockerfile.path, encoding: .utf8)) ?? "")
    if !settings.ports.isEmpty, let withPorts = try? settings.applied(to: draft) { draft = withPorts }
    await createWithSettings(draft, isNew: true, prompt: tr("container.dockerfile_name_prompt", ["file": p.basename(dockerfile.path)]))
  }

  func createContainerfile() async {
    let path = p.join(localDirectory(), "Containerfile")
    let original: String?
    do { original = FileManager.default.fileExists(atPath: path) ? try String(contentsOfFile: path, encoding: .utf8) : nil }
    catch { await app.showError(error); return }
    let file = Containerfile(original ?? "")
    var settings = original == nil
      ? ContainerfileSettings(packages: ["tzdata", "curl", "git"], timezone: "Asia/Tokyo", language: "ja_JP", charset: "UTF-8", workdir: "/work",
        ports: ["30080/tcp", "30443/tcp", "30022/tcp"])
      : file.settings
    var row = 0
    while true {
      let (current, currentRow) = (settings, row)
      guard let chosen: ContainerfileDialog.Choice = await app.showModal({
        ContainerfileDialog(path, current, isNew: original == nil, row: currentRow, $0)
      }) else { return }
      switch chosen {
      case .choosePlatform(let value), .chooseImage(let value):
        settings = value
        let choosingPlatform: Bool = if case .choosePlatform = chosen { true } else { false }
        row = choosingPlatform ? ContainerfileDialog.platformRow : ContainerfileDialog.imageRow
        let local: [(name: String, platforms: [String])]
        let platforms: [String]
        do {
          local = try await client.imagePlatforms()
          platforms = choosingPlatform ? try await client.runnablePlatforms() : []
        } catch { await app.showError(error); continue }
        if choosingPlatform {
          guard let i = await app.askChoice(tr("container.containerfile.choose_platform_title"), platforms) else { continue }
          if settings.platform != platforms[i],
            !local.contains(where: { ContainerClient.shortImage($0.name) == settings.image && $0.platforms.contains(platforms[i]) }) {
            settings.image = ""
          }
          settings.platform = platforms[i]; row = ContainerfileDialog.imageRow; continue
        }
        let images = local.filter { $0.platforms.contains(settings.platform) }.map { ContainerClient.shortImage($0.name) }.sorted()
        if images.isEmpty { app.showStatus(tr("container.containerfile.no_platform_images", ["platform": settings.platform])); continue }
        guard let i = await app.askChoice(tr("container.containerfile.choose_image_title", ["platform": settings.platform]), images) else { continue }
        settings.image = images[i]
        if original == nil {
          let noninteractive = "DEBIAN_FRONTEND=noninteractive"
          settings.environment.removeAll { $0 == noninteractive }
          if PackageManager.of(settings.image) == .apt { settings.environment.insert(noninteractive, at: 0) }
        }
        row = ContainerfileDialog.imageRow + 1; continue
      case .apply(let value): settings = value
      }
      if settings.platform.isEmpty { row = ContainerfileDialog.platformRow; app.showStatus(tr("container.containerfile.platform_required")); continue }
      if !settings.image.isEmpty { break }
      row = ContainerfileDialog.imageRow; app.showStatus(tr("container.containerfile.image_required"))
    }
    let text = file.text(settings)
    if text != original {
      do { try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic) }
      catch { await app.showError(error); return }
    }
    await reloadLocal()
    await load(focus: "Containerfile")
    if original == nil { app.showStatus(tr("container.containerfile.created")) }
    else if text != original { app.showStatus(tr("container.containerfile.updated")) }
  }

  private func baseImage(_ definition: NativeContainerDefinition) -> (image: String, platform: String)? {
    guard let build = definition.prepare.first(where: { $0.first == "build" }), let context = build.last else { return nil }
    let root = containerState.nativeProject?.root ?? localDirectory()
    var file = build.firstIndex(of: "--file").flatMap { $0 + 1 < build.count ? build[$0 + 1] : nil } ?? p.join(context, "Dockerfile")
    if !p.isAbsolute(file) { file = p.join(root, file) }
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
    let s = Containerfile(text).settings
    return s.image.isEmpty ? nil : (s.image, s.platform)
  }

  private func askSettings(_ name: String, _ definition: NativeContainerDefinition, fillPlatform: Bool = false) async throws -> NativeContainerDefinition? {
    var settings = ContainerSettings(definition)
    let base = baseImage(definition)
    if fillPlatform, let base, settings.platform.isEmpty {
      if !base.platform.isEmpty { settings.platform = base.platform }
      else if let platform = await client.preferredPlatform(base.image) { settings.platform = platform }
    }
    if fillPlatform && settings.networks.isEmpty { settings.networks = ["none"] }
    var row = 0
    while true {
      let (current, currentRow) = (settings, row)
      guard let choice: ContainerSettingsDialog.Choice = await app.showModal({
        ContainerSettingsDialog(name, current, baseImage: base?.image, row: currentRow, $0)
      }) else { return nil }
      switch choice {
      case .chooseNetwork(let value):
        settings = value; row = ContainerSettingsDialog.networksRow
        if let chosen = await chooseNetworks(settings.networks) { settings.networks = chosen }
      case .apply(let edited):
        let updated = try edited.applied(to: definition).withDefaults()
        let conflicts = try await portConflicts(updated.create, container: name)
        if conflicts.isEmpty { return updated }
        await app.showError(tr("container.port_conflict", ["ports": conflicts.joined(separator: "\n")]) + "\n" + tr("container.port_change_hint"))
        settings = edited
      }
    }
  }

  private func chooseNetworks(_ current: [String]) async -> [String]? {
    let known = (try? await client.networks()) ?? []
    let names = ["none", "default"] + known.map(\.name).filter { $0 != "default" }.sorted()
    let labels = names.map { n in known.first { $0.name == n && !$0.subnet.isEmpty }.map { "\(n)  \($0.subnet)" } ?? n }
    let initial = Set((current.isEmpty ? ["default"] : current).compactMap { names.firstIndex(of: $0) })
    guard let checked: Set<Int> = await app.showModal({ close in
      CheckListDialog(tr("container.info.networks"), labels, checked: initial, toggle: { i, set in
        set.contains(i) ? set.subtracting([i]) : (i == 0 ? [0] : set.subtracting([0]).union([i]))
      }, close)
    }) else { return nil }
    let ordered = names.indices.filter(checked.contains).map { names[$0] }
    return ordered.isEmpty || ordered == ["default"] ? [] : ordered
  }

  private func createWithSettings(_ saved: NativeContainerDefinition, isNew: Bool, prompt: String) async {
    do {
      let config = try currentConfiguration()
      let draft = reimported(saved, root: config.root)
      if let problem = draft.problem { throw AppError(problem) }
      var initial = draft.name
      var name = ""
      while true {
        guard let entered = await app.input(tr("container.create"), message: prompt, initial: initial), !entered.isEmpty else { return }
        name = entered.trimmingCharacters(in: .whitespaces); initial = name
        guard NativeContainerProject.validName(name) else { await app.showError(tr("container.invalid_name", ["name": name])); continue }
        let service = isNew ? name : draft.service
        let taken = config.definitions.contains { (isNew || $0.service != draft.service) && ($0.name == name || $0.service == service) }
        let inUse = taken ? true : try await client.list().contains { $0.name == name }
        if inUse {
          await app.showError(tr("container.name_in_use", ["name": name])); continue
        }
        break
      }
      let prepared = try draft.renamed(name, service: isNew ? name : draft.service).withDefaults()
      guard let definition = try await askSettings(name, prepared, fillPlatform: true) else { return }
      let savedProject = try isNew ? config.adding(definition) : config.replacing(definition)
      containerState.nativeProject = savedProject
      _ = await runSteps(name, try await savedProject.createSteps(definition, client: client), in: savedProject.root)
    } catch { await app.showError(error) }
    await load()
  }

  func portConflicts(_ create: [String], container: String) async throws -> [String] {
    try await portConflicts(publishing: ParsedCreateArgs(create).values(for: "--publish", "-p"), container: container)
  }

  func portConflicts(publishing values: [String], container: String) async throws -> [String] {
    let publishes = values.compactMap(ContainerClient.publishedHostPort)
    guard !publishes.isEmpty else { return [] }
    let containers = try await client.list()
    func held(_ info: ContainerInfo) -> [(port: Int, proto: String)] { info.running ? info.details.ports.compactMap(ContainerClient.publishedHostPort) : [] }
    let own = containers.first { $0.name == container }.map(held) ?? []
    var conflicts: [String] = []
    for (port, proto) in publishes {
      let label = proto == "tcp" ? "\(port)" : "\(port)/\(proto)"
      if let other = containers.first(where: { $0.name != container && held($0).contains { $0 == (port, proto) } }) {
        conflicts.append(tr("container.port_in_use_container", ["port": label, "name": other.name]))
      } else if !own.contains(where: { $0 == (port, proto) }), let process = await client.hostListeners(port, proto: proto).first {
        conflicts.append(tr("container.port_in_use_process", ["port": label, "name": process.name, "pid": process.pid]))
      }
    }
    return conflicts
  }

  private func checkPortsBeforeStart(_ name: String) async throws -> Bool {
    let conflicts = try await portConflicts(publishing: try await client.list().first { $0.name == name }?.details.ports ?? [], container: name)
    if conflicts.isEmpty { return true }
    await app.showError(portConflictMessage(name, conflicts))
    return false
  }

  private func portConflictMessage(_ name: String, _ conflicts: [String]) -> String {
    "\(name): " + tr("container.port_conflict", ["ports": conflicts.joined(separator: "\n")]) + "\n" + tr("container.port_fix_hint")
  }

  private func runSteps(_ name: String, _ steps: [[String]], in directory: String, verb: String = "create") async -> Bool {
    await runInTerminal(app, "\(name) $ container \(verb)", "/bin/sh", ["-c", Self.stepScript(client.executable, steps)],
      workingDirectory: directory, waitAfterExit: { $0 != 0 }) == 0
  }

  private func createContainer(name suggested: String?) async throws -> ContainerCreateResult {
    let name: String
    if let suggested { name = suggested }
    else {
      guard let entered = await app.input(tr("container.create"), message: tr("container.name_prompt")), !entered.isEmpty else { return .cancelled }
      name = entered
    }
    let config: NativeContainerProject?
    if let native = containerState.nativeProject { config = native }
    else { config = try containerState.project.map { try NativeContainerProject.importDraft($0) } }
    if var config, let found = config.definitions.first(where: { $0.name == name }) {
      let saved = reimported(found, root: config.root)
      if let problem = saved.problem { throw AppError(problem) }
      let definition = try saved.withDefaults()
      let msg = tr("container.native_create_confirm", ["name": name, "image": definition.image]) + "\n\n"
        + tr("container.saved_configuration") + "\n" + config.file(definition)
        + (definition.notes.isEmpty ? "" : "\n\n" + definition.notes.joined(separator: "\n"))
      guard await app.confirm(tr("container.create"), msg, yes: tr("container.create")) else { return .cancelled }
      let conflicts = try await portConflicts(definition.create, container: name)
      if !conflicts.isEmpty { await app.showError(portConflictMessage(name, conflicts)); return .failed }
      if definition.create != found.create { config = try config.replacing(definition) }
      else if containerState.nativeProject == nil { try config.save() }
      containerState.nativeProject = config
      if await runSteps(name, try await config.createSteps(definition, client: client), in: config.root) { return .created }
      guard let profile = config.awsProfile, !profile.isEmpty, let registry = ContainerClient.ecrRegistry(in: definition.image) else { return .failed }
      try await app.withProgress(tr("container.progress_action")) { try await client.authenticateEcr(registry.host, region: registry.region, profile: profile) }
      return await runSteps(name, try await config.createSteps(definition, client: client), in: config.root) ? .created : .failed
    }
    guard let image = await app.input(tr("container.create"), message: tr("container.image_prompt")), !image.isEmpty,
      let options = await app.input(tr("container.create"), message: tr("container.options_prompt")) else { return .cancelled }
    guard NativeContainerProject.validName(name) else { throw AppError(tr("container.invalid_saved_config", ["file": name])) }
    let args = ["create", "--name", name, "--dns-domain", "container"] + (try splitComposeCommand(options)) + [image]
    let msg = tr("container.native_create_confirm", ["name": name, "image": image]) + (options.isEmpty ? "" : "\n\n" + tr("container.native_options") + "\n" + options)
    guard await app.confirm(tr("container.create"), msg, yes: tr("container.create")) else { return .cancelled }
    let definition = try NativeContainerDefinition(service: name, name: name, image: image, create: args, prepare: [], problem: nil).withDefaults()
    let conflicts = try await portConflicts(definition.create, container: name)
    if !conflicts.isEmpty { await app.showError(portConflictMessage(name, conflicts)); return .failed }
    let saved = NativeContainerProject(root: containerState.nativeProject?.root ?? NativeContainerProject.findRoot(localDirectory()) ?? localDirectory(),
      definitions: (containerState.nativeProject?.definitions ?? []) + [definition], awsProfile: containerState.nativeProject?.awsProfile)
    try saved.save()
    containerState.nativeProject = saved
    return await runSteps(name, [definition.create], in: saved.root) ? .created : .failed
  }

  func chooseComposeFiles() async {
    let directory = NativeContainerProject.findRoot(localDirectory()) ?? localDirectory()
    let found = Self.composeCandidates(directory)
    guard !found.isEmpty else { app.showStatus(tr("container.no_compose_files")); return }
    var chosen: [String] = []
    while chosen.count < found.count {
      let remaining = found.filter { !chosen.contains($0) }
      let note = chosen.isEmpty ? tr("container.files_first") : tr("container.files_order", ["files": chosen.joined(separator: " → ")])
      guard let index = await app.askChoice(tr("container.files_title"), [tr("container.files_done"), ""] + remaining, note: note) else { return }
      if index == 0 { break }
      chosen.append(remaining[index - 2])
    }
    let files = chosen.map { p.join(directory, $0) }
    do {
      if !files.isEmpty { _ = try ComposeProject.load(files, listingOnly: true) }
      containerState.filesDirectory = directory
      containerState.selectedFiles = files.isEmpty ? nil : files
      await load()
    } catch { await app.showError(error) }
  }
}

// MARK: - 左右 Container ペイン

final class LeftContainerPane: LeftPane, ContainerPane {
  let pathState = PathBrowserState()
  let remoteFiles = RemoteFileBrowser()
  let containerState: ContainerBrowser

  init(_ app: App, client: ContainerClient = ContainerClient()) {
    containerState = ContainerBrowser(client)
    super.init(app)
  }

  override var followerLocalDir: String? { containerConnection?.hostPath(dir) }
  override var followerRemoteDir: (remote: any RemoteShell, dir: String)? {
    guard let ssh, containerConnection?.hostPath(dir) == nil else { return nil }
    return (ssh, dir)
  }
  override var followerWaitingNoticeKey: String? { ssh == nil ? "main_view.choose_left_container" : nil }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    if ssh != nil && found != nil { buildFoundKeyMap(&map); return }
    guard ssh != nil else { bindContainerListKeys(&map, in: workspace); return }
    super.buildKeyMap(&map, in: workspace)
    bindRemoteFileKeys(&map, in: workspace)
  }
}

final class RightContainerPane: RightPane, ContainerPane {
  let pathState = PathBrowserState()
  let remoteFiles = RemoteFileBrowser()
  let containerState: ContainerBrowser

  init(_ app: App, client: ContainerClient = ContainerClient()) {
    containerState = ContainerBrowser(client)
    super.init(app)
  }

  override func onLeftChanged(_ left: LeftPane) async {
    if !(left is LeftTransfersPane) { await refreshContext() }
  }

  override func commandFromLeft(_ left: LeftPane, in workspace: Workspace) -> Command? {
    left is LeftLocalPane ? (ssh == nil ? ContainerMenuFromLocal() : ContainerTransfer(upload: true)) : nil
  }

  override func commandOnRight(with left: LeftPane, in workspace: Workspace) -> Command? {
    ssh != nil && left is LeftLocalPane ? ContainerTransfer(upload: false) : nil
  }

  override func buildKeyMap(_ map: inout KeyMap, in workspace: Workspace) {
    if ssh != nil && found != nil { buildFoundKeyMap(&map); return }
    guard ssh != nil else { bindContainerListKeys(&map, in: workspace); return }
    super.buildKeyMap(&map, in: workspace)
    bindRemoteFileKeys(&map, in: workspace)
  }
}
