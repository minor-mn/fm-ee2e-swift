import Testing

@testable import FmEe2eCore

struct ContainerRunArgsTests {
  @Test("保存した create から、使い捨てのコンテナの container run を組む")
  func runArgs() {
    let definition = NativeContainerDefinition(
      service: "app", name: "app", image: "career-app:latest",
      create: [
        "create", "--name", "app", "--label", "fm-ee2e.compose.project=career", "--memory", "4G",
        "--platform", "linux/amd64", "--rosetta", "--tty", "--interactive", "--env", "SSL=true",
        "--publish", "3000:3000", "--volume", "/work/career:/app", "--volume", "career-app-gems:/usr/local/bundle",
        "--network", "career-default,alias=app.career.container,alias=careerindex.local.jp",
        "career-app:latest", "/bin/bash", "-lc", "exec rails s",
      ],
      prepare: [], problem: nil)
    #expect(
      definition.runArgs("bundle install") == [
        "run", "--rm", "--memory", "4G", "--platform", "linux/amd64", "--rosetta", "--tty", "--interactive", "--env", "SSL=true",
        "--volume", "/work/career:/app", "--volume", "career-app-gems:/usr/local/bundle", "--network", "career-default",
        "career-app:latest", "/bin/sh", "-c", "bundle install",
      ])
  }

  @Test("-it がなければ足す")
  func addsInteractive() {
    let definition = NativeContainerDefinition(
      service: "web", name: "web", image: "busybox", create: ["create", "--name", "web", "busybox"], prepare: [], problem: nil)
    #expect(definition.runArgs("ls") == ["run", "--rm", "--interactive", "--tty", "busybox", "/bin/sh", "-c", "ls"])
  }

  @Test("コンテナ名とイメージ名が同じ（redis など）でも --name の値をイメージ位置と誤認しない")
  func sameNameAndImage() throws {
    let raw = NativeContainerDefinition(
      service: "redis", name: "redis", image: "redis",
      create: ["create", "--name", "redis", "--dns-domain", "container", "-p", "6379:6379", "redis", "redis-server", "--appendonly", "yes"],
      prepare: [], problem: nil
    )
    let defaulted = try raw.withDefaults()
    #expect(defaulted.create == [
      "create", "--name", "redis", "--dns-domain", "container",
      "--cpus", "4", "--memory", "1G", "--publish", "6379:6379",
      "redis", "redis-server", "--appendonly", "yes",
    ])
    let details = ContainerDetails(image: defaulted.image, create: defaulted.create)
    #expect(details.cpus == "4")
    #expect(details.memory == "1G")
    #expect(details.ports == ["6379:6379"])
    #expect(details.dnsDomain == "container")
    #expect(defaulted.runArgs("redis-cli ping") == [
      "run", "--rm", "--dns-domain", "container", "--cpus", "4", "--memory", "1G",
      "--interactive", "--tty", "redis", "/bin/sh", "-c", "redis-cli ping",
    ])
  }
}
