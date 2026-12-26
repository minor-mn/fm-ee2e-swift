import Foundation

/// `container create [options...] <image> [command...]` の単一パーサー。
/// 生の引数配列を4箇所で別々に再解釈していた重複と、`--name redis ... redis` のように名前とイメージが同じときに壊れる不具合を防ぐ。
struct ParsedCreateArgs {
  struct Option: Equatable {
    let flag: String
    let value: String?

    var tokens: [String] { value.map { [flag, $0] } ?? [flag] }
  }

  /// 次の1語を値として取るオプション（短縮形を含む）。
  private static let valueFlags: Set<String> = [
    "--name", "--label", "-l", "--platform", "--cpus", "-c", "--memory", "-m",
    "--publish", "-p", "--network", "--volume", "-v", "--mount",
    "--dns-domain", "--dns-search", "--dns", "--dns-option",
    "--workdir", "-w", "--user", "-u", "--shm-size",
    "--env", "-e", "--env-file", "--cap-add", "--cap-drop", "--ulimit",
    "--entrypoint", "--hostname", "--cidfile", "--stop-signal", "--stop-timeout",
  ]

  static let editableFlags: Set<String> = [
    "--platform", "--rosetta", "--cpus", "-c", "--memory", "-m",
    "--publish", "-p", "--network", "--volume", "-v",
  ]

  let options: [Option]
  let image: String?
  let command: [String]

  init(_ args: [String]) {
    var opts: [Option] = []
    var idx = args.first == "create" ? 1 : 0
    var foundImage: String?
    var cmd: [String] = []
    while idx < args.count {
      let token = args[idx]
      if token == "--" {
        if idx + 1 < args.count {
          foundImage = args[idx + 1]
          cmd = Array(args[(idx + 2)...])
        }
        break
      }
      if !token.hasPrefix("-") {
        foundImage = token
        cmd = Array(args[(idx + 1)...])
        break
      }
      if let eq = token.firstIndex(of: "=") {
        opts.append(Option(flag: String(token[..<eq]), value: String(token[token.index(after: eq)...])))
        idx += 1
      } else if Self.valueFlags.contains(token), idx + 1 < args.count {
        opts.append(Option(flag: token, value: args[idx + 1]))
        idx += 2
      } else {
        opts.append(Option(flag: token, value: nil))
        idx += 1
      }
    }
    options = opts
    image = foundImage
    command = cmd
  }

  func values(for flags: String...) -> [String] {
    let target = Set(flags)
    return options.compactMap { target.contains($0.flag) ? $0.value : nil }
  }

  func lastValue(for flags: String...) -> String? {
    let target = Set(flags)
    return options.last { target.contains($0.flag) && $0.value != nil }?.value
  }

  func has(_ flags: String...) -> Bool {
    let target = Set(flags)
    return options.contains { target.contains($0.flag) }
  }
}

/// プロジェクトに保存する、Apple Container の作成設定。
struct NativeContainerDefinition {
  let service: String
  let name: String
  let image: String
  let create: [String]
  let prepare: [[String]]
  let problem: String?
  var notes: [String] = []

  static let defaultMemory = "1G"
  static let defaultCpus = "4"

  var parsedCreate: ParsedCreateArgs { ParsedCreateArgs(create) }

  var json: [String: Any] {
    var value: [String: Any] = ["service": service, "name": name, "image": image, "create": create, "prepare": prepare, "notes": notes]
    if let problem { value["problem"] = problem }
    return value
  }

  func renamed(_ name: String, service: String? = nil) -> NativeContainerDefinition {
    let parsed = parsedCreate
    let rebuilt: [String] = parsed.image.map { img in
      ["create"] + parsed.options.flatMap { $0.flag == "--name" ? ["--name", name] : $0.tokens } + [img] + parsed.command
    } ?? create
    return NativeContainerDefinition(service: service ?? self.service, name: name, image: image, create: rebuilt, prepare: prepare, problem: problem, notes: notes)
  }

  func withDefaults() throws -> NativeContainerDefinition {
    let parsed = parsedCreate
    let needsMemory = !parsed.has("--memory", "-m")
    let needsCpus = !parsed.has("--cpus", "-c")
    guard problem == nil, needsMemory || needsCpus else { return self }
    var settings = ContainerSettings(self)
    if needsMemory { settings.memory = Self.defaultMemory }
    if needsCpus { settings.cpus = Self.defaultCpus }
    return try settings.applied(to: self)
  }

  /// 使い捨てのコンテナを作り [command] を sh で実行して消す `container run` の引数。
  func runArgs(_ command: String) -> [String]? {
    let parsed = parsedCreate
    guard parsed.image != nil else { return nil }
    var options: [String] = []
    for opt in parsed.options {
      switch opt.flag {
      case "--name", "--label", "-l", "--publish", "-p":
        continue
      case "--network":
        if let value = opt.value {
          options += ["--network", value.components(separatedBy: ",").filter { !$0.hasPrefix("alias=") }.joined(separator: ",")]
        }
      default:
        options += opt.tokens
      }
    }
    if !parsed.has("--interactive", "-i", "-it", "-ti") { options.append("--interactive") }
    if !parsed.has("--tty", "-t", "-it", "-ti") { options.append("--tty") }
    return ["run", "--rm"] + options + [image, "/bin/sh", "-c", command]
  }
}

/// --volume の1件。
struct ContainerMount: Equatable {
  var source = ""
  var target = ""
  var options = ""

  init(source: String = "", target: String = "", options: String = "") {
    self.source = source; self.target = target; self.options = options
  }

  init(_ value: String) {
    let parts = value.components(separatedBy: ":")
    source = parts[0]
    target = parts.count > 1 ? parts[1] : ""
    options = parts.count > 2 ? parts[2...].joined(separator: ":") : ""
  }

  var isEmpty: Bool { [source, target, options].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty } }
  var value: String { [source, target].joined(separator: ":") + (options.isEmpty ? "" : ":" + options) }
  var volume: String? { source.hasPrefix("/") ? nil : source }
}

/// A の設定窓で変えられる作成設定の項目。
struct ContainerSettings: Equatable {
  var image = ""
  var platform = ""
  var rosetta = false
  var cpus = ""
  var memory = ""
  var ports: [String] = []
  var networks: [String] = []
  var mounts: [ContainerMount] = []

  init(
    image: String = "", platform: String = "", rosetta: Bool = false, cpus: String = "", memory: String = "",
    ports: [String] = [], networks: [String] = [], mounts: [ContainerMount] = []
  ) {
    self.image = image; self.platform = platform; self.rosetta = rosetta; self.cpus = cpus; self.memory = memory
    self.ports = ports; self.networks = networks; self.mounts = mounts
  }

  init(_ definition: NativeContainerDefinition) {
    let parsed = definition.parsedCreate
    image = definition.image
    platform = parsed.lastValue(for: "--platform") ?? ""
    rosetta = parsed.has("--rosetta")
    cpus = parsed.lastValue(for: "--cpus", "-c") ?? ""
    memory = parsed.lastValue(for: "--memory", "-m") ?? ""
    ports = parsed.values(for: "--publish", "-p")
    networks = parsed.values(for: "--network")
    mounts = parsed.values(for: "--volume", "-v").map(ContainerMount.init)
  }

  func applied(to definition: NativeContainerDefinition) throws -> NativeContainerDefinition {
    let image = self.image.trimmingCharacters(in: .whitespaces)
    let parsed = definition.parsedCreate
    guard !image.isEmpty, !image.hasPrefix("-"), parsed.image != nil else {
      throw AppError(tr("container.invalid_saved_config", ["file": definition.service]))
    }
    var options = parsed.options.filter { !ParsedCreateArgs.editableFlags.contains($0.flag) }.flatMap(\.tokens)
    func pair(_ flag: String, _ text: String) -> [String] {
      let t = text.trimmingCharacters(in: .whitespaces)
      return t.isEmpty ? [] : [flag, t]
    }
    options += pair("--platform", platform) + (rosetta ? ["--rosetta"] : []) + pair("--cpus", cpus) + pair("--memory", memory)
    options += ports.flatMap { pair("--publish", $0) } + networks.flatMap { pair("--network", $0) }
    var newVolumes: [String] = []
    for rawMount in mounts where !rawMount.isEmpty {
      var mount = ContainerMount(
        source: rawMount.source.trimmingCharacters(in: .whitespaces),
        target: rawMount.target.trimmingCharacters(in: .whitespaces),
        options: rawMount.options.trimmingCharacters(in: .whitespaces)
      )
      if mount.source.hasPrefix("~") { mount.source = expandHome(mount.source, homeDir) }
      let volumeName = mount.source.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
      guard mount.target.hasPrefix("/"), mount.source.hasPrefix("/") || volumeName, ![mount.source, mount.target].contains(where: { $0.contains(":") }) else {
        throw AppError(tr("container.settings.invalid_mount", ["mount": mount.value]))
      }
      options += ["--volume", mount.value]
      if let volume = mount.volume, !definition.prepare.contains(["volume", "create", volume]) { newVolumes.append(volume) }
    }
    let prepare = definition.prepare.map { step -> [String] in
      guard step.first == "build" else { return step }
      var result: [String] = [], index = 0
      while index < step.count {
        if step[index] == "--platform", index + 1 < step.count { index += 2; continue }
        if step[index] == "--tag", index + 1 < step.count, step[index + 1] == definition.image {
          result += ["--tag", image]; index += 2; continue
        }
        result.append(step[index]); index += 1
      }
      return result.prefix(1) + pair("--platform", platform) + result.dropFirst()
    }
    let volumes = Array(Set(newVolumes)).sorted().map { ["volume", "create", $0] }
    return NativeContainerDefinition(
      service: definition.service, name: definition.name, image: image,
      create: ["create"] + options + [image] + parsed.command,
      prepare: prepare + volumes, problem: definition.problem, notes: definition.notes
    )
  }
}

struct NativeContainerProject {
  let root: String
  let definitions: [NativeContainerDefinition]
  var awsProfile: String? = nil

  static func settings(_ root: String) -> String { p.join(root, ".fm-ee2e", "project.json5") }
  static var containersDirectory: String { p.join(homeDir, ".config", "fm-ee2e", "containers") }
  static func definitionFile(_ name: String) -> String { p.join(containersDirectory, "\(name).json5") }
  static func validName(_ name: String) -> Bool { name.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil }

  static func savedDefinition(_ name: String) -> NativeContainerDefinition? {
    guard validName(name), FileManager.default.fileExists(atPath: definitionFile(name)) else { return nil }
    return try? parse(definitionFile(name))
  }

  static func findRoot(_ directory: String) -> String? {
    var directory = p.absolute(directory)
    while true {
      if FileManager.default.fileExists(atPath: settings(directory)) || !ComposeProject.discover(directory, environment: [:]).isEmpty { return directory }
      let parent = p.dirname(directory)
      if parent == directory { return nil }
      directory = parent
    }
  }

  private static func object(_ path: String) throws -> [String: Any] {
    guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)), options: [.json5Allowed]) as? [String: Any] else {
      throw AppError(tr("container.invalid_saved_config", ["file": path]))
    }
    return value
  }

  private static func parse(_ path: String) throws -> NativeContainerDefinition {
    let value = try object(path)
    guard let service = value["service"] as? String, let name = value["name"] as? String,
      let image = value["image"] as? String, let create = value["create"] as? [String], let prepare = value["prepare"] as? [[String]]
    else { throw AppError(tr("container.invalid_saved_config", ["file": path])) }
    let problem = value["problem"] as? String
    guard problem != nil || (create.first == "create" && create.indices.contains(2) && create[1] == "--name" && create[2] == name),
      prepare.allSatisfy({ $0.first == "build" || $0.starts(with: ["network", "create"]) || $0.starts(with: ["volume", "create"]) }),
      validName(service), validName(name)
    else { throw AppError(tr("container.invalid_saved_config", ["file": path])) }
    return NativeContainerDefinition(service: service, name: name, image: image, create: create, prepare: prepare, problem: problem, notes: value["notes"] as? [String] ?? [])
  }

  static func read(_ root: String) throws -> NativeContainerProject {
    let project = try object(settings(root))
    guard let names = project["containers"] as? [String] else { throw AppError(tr("container.invalid_saved_config", ["file": settings(root)])) }
    let definitions = try names.map { name -> NativeContainerDefinition in
      guard validName(name) else { throw AppError(tr("container.invalid_saved_config", ["file": settings(root)])) }
      let definition = try parse(definitionFile(name))
      guard definition.name == name else { throw AppError(tr("container.invalid_saved_config", ["file": definitionFile(name)])) }
      return definition
    }
    guard Set(definitions.map(\.name)).count == definitions.count else { throw AppError(tr("container.duplicate_names")) }
    return NativeContainerProject(root: root, definitions: definitions, awsProfile: project["aws_profile"] as? String)
  }

  static func importDraft(_ source: ComposeProject) throws -> NativeContainerProject {
    let source = try ComposeProject.load(source.files)
    let definitions = try source.services.keys.sorted().map { service -> NativeContainerDefinition in
      guard validName(service) else { throw AppError(tr("container.invalid_saved_config", ["file": service])) }
      let name = source.containerName(service)
      let image = source.services[service]!["image"] as? String ?? "\(source.name)-\(service):latest"
      do {
        let plan = try source.plan(service)
        return try NativeContainerDefinition(service: service, name: name, image: image, create: plan.create, prepare: plan.prepare, problem: nil, notes: plan.warnings).withDefaults()
      } catch {
        return NativeContainerDefinition(service: service, name: name, image: image, create: [], prepare: [], problem: errorMessage(error))
      }
    }
    return NativeContainerProject(root: source.directory, definitions: definitions)
  }

  static func rebuild(_ compose: ComposeProject, root: String) throws -> NativeContainerProject {
    let existing = FileManager.default.fileExists(atPath: settings(root)) ? try? read(root) : nil
    let draft = try importDraft(compose)
    let names = Set(draft.definitions.map(\.name)), services = Set(draft.definitions.map(\.service))
    func fromCompose(_ d: NativeContainerDefinition) -> Bool {
      d.create.isEmpty || d.parsedCreate.values(for: "--label", "-l").contains { $0.hasPrefix("fm-ee2e.compose.project=") }
    }
    let kept = (existing?.definitions ?? []).filter { !fromCompose($0) && !names.contains($0.name) && !services.contains($0.service) }
    let project = NativeContainerProject(root: root, definitions: draft.definitions + kept, awsProfile: existing?.awsProfile)
    try createDirectories(root)
    for definition in project.definitions { try write(definition.json, project.file(definition)) }
    try project.save()
    return project
  }

  func file(_ definition: NativeContainerDefinition) -> String { Self.definitionFile(definition.name) }

  private static func createDirectories(_ root: String) throws {
    for directory in [containersDirectory, p.join(root, ".fm-ee2e")] {
      try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
  }

  func save() throws {
    try Self.createDirectories(root)
    for definition in definitions where !FileManager.default.fileExists(atPath: file(definition)) {
      try Self.write(definition.json, file(definition))
    }
    var project: [String: Any] = ["containers": definitions.map(\.name)]
    if let awsProfile { project["aws_profile"] = awsProfile }
    try Self.write(project, Self.settings(root))
  }

  func replacing(_ definition: NativeContainerDefinition) throws -> NativeContainerProject {
    let project = NativeContainerProject(root: root, definitions: definitions.map { $0.service == definition.service ? definition : $0 }, awsProfile: awsProfile)
    try project.save()
    try Self.write(definition.json, file(definition))
    return project
  }

  func adding(_ definition: NativeContainerDefinition) throws -> NativeContainerProject {
    let project = NativeContainerProject(root: root, definitions: definitions + [definition], awsProfile: awsProfile)
    try project.save()
    try Self.write(definition.json, file(definition))
    return project
  }

  private static func write(_ value: [String: Any], _ file: String) throws {
    try Data(json5Text(value).utf8).write(to: URL(fileURLWithPath: file), options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
  }

  func createSteps(_ definition: NativeContainerDefinition, client: ContainerClient) async throws -> [[String]] {
    if let problem = definition.problem { throw AppError(problem) }
    var steps: [[String]] = [], createdVolumes: [String] = []
    for arguments in definition.prepare {
      if arguments.starts(with: ["network", "create"]) || arguments.starts(with: ["volume", "create"]), let name = arguments.last {
        let result = try await client.checked([arguments[0], "list", "--format", "json"])
        guard let rows = try JSONSerialization.jsonObject(with: result.stdoutData) as? [[String: Any]] else { throw AppError(tr("container.invalid_list")) }
        if rows.contains(where: { ($0["id"] as? String ?? $0["name"] as? String ?? ($0["configuration"] as? [String: Any])?["name"] as? String) == name }) { continue }
        if arguments[0] == "volume" { createdVolumes.append(name) }
      }
      steps.append(arguments)
    }
    for (volume, target) in Self.volumeMounts(definition.create) where createdVolumes.contains(volume) {
      steps.append(Self.initializeVolumeArgs(definition, volume: volume, target: target))
    }
    return steps + [definition.create]
  }

  static func volumeMounts(_ create: [String]) -> [(volume: String, target: String)] {
    ParsedCreateArgs(create).values(for: "--volume", "-v").compactMap { value in
      let mount = ContainerMount(value)
      return (mount.volume != nil && mount.target.hasPrefix("/")) ? (mount.source, mount.target) : nil
    }
  }

  static func initializeVolumeArgs(_ definition: NativeContainerDefinition, volume: String, target: String) -> [String] {
    let mount = "/fm-ee2e-volume"
    let script = """
      set -e
      rmdir \(mount)/lost+found 2>/dev/null || true
      if [ -d "$1" ]; then
        cp -a "$1"/. \(mount)/
        chown "$(stat -c %u:%g "$1")" \(mount)
        chmod "$(stat -c %a "$1")" \(mount)
      fi
      """
    let parsed = definition.parsedCreate
    let platform = (parsed.lastValue(for: "--platform").map { ["--platform", $0] } ?? []) + (parsed.has("--rosetta") ? ["--rosetta"] : [])
    return ["run", "--rm", "--user", "0:0"] + platform + ["--volume", "\(volume):\(mount)", "--entrypoint", "/bin/sh", definition.image, "-c", script, "sh", target]
  }
}
