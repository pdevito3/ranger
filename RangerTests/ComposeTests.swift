import Foundation
import Testing
@testable import Ranger

struct ComposeTests {
    private let host = Host(id: UUID(), name: "NAS", url: URL(string: "ssh://ada@nas.example")!, sshControlsEnabled: true)
    private static let hash = String(repeating: "a", count: 64), otherHash = String(repeating: "b", count: 64)

    private func container(_ service: String, state: String = "running", files: String? = "/srv/media/compose.yml", environment: String? = nil,
                           number: Int = 1, isOneOff: Bool = false) -> ManagedContainer {
        ManagedContainer(id: "id-\(service)-\(number)" + (isOneOff ? "-run" : ""), name: service, image: "example/app:1", state: state, project: "media", service: service,
                         composeFile: files, composeDirectory: "/srv/media", composeEnvironmentFile: environment, isOneOff: isOneOff)
    }

    private func row(_ container: ManagedContainer, hash: String = hash, mounts: String = "", networks: String = "") throws -> String {
        let labels = ["service": container.service, "project.working_dir": container.composeDirectory, "project.config_files": container.composeFile,
                      "project.environment_file": container.composeEnvironmentFile, "config-hash": hash, "container-number": container.id.split(separator: "-").last.map(String.init)]
        let json = try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: labels.compactMap { name, value in value.map { ("com.docker.compose." + name, $0) } }))
        return #"container={"id":"\#(container.id)","state":"\#(container.state)","labels":\#(String(decoding: json, as: UTF8.self)),"mounts":[\#(mounts)],"networks":[\#(networks)]}"#
    }

    /// The report about a valid compose file with these services.
    private func valid(_ services: KeyValuePairs<String, String>, _ resources: String = "") -> String {
        services.map { "hash=\($0.key) \(Self.hash)" }.joined(separator: "\n") + "\nconfig=exit=0\n"
            + #"model={"services": {\#(services.map { #""\#($0.key)": {\#($0.value)},"# }.joined())}, \#(resources)}"#
    }

    private func check(_ containers: [ManagedContainer], onServer current: [ManagedContainer]? = nil, hash: String = hash, hasVariables: Bool = true, _ report: String) throws -> ComposeCheck {
        let rows = try (current ?? containers).map { try row($0, hash: hash) }
        return try ComposeCheck((["Welcome", "compose=ok", "home=ok", "update=none"] + (hasVariables ? ["variables=ok"] : []) + rows + [report]).joined(separator: "\n"),
                                of: ComposeProject(name: "media", containers: containers), at: .now)
    }

    private func reason(_ check: ComposeCheck) -> String? {
        if case .unavailable(let reason) = check.availability { reason } else { nil }
    }

    private func plan(_ check: ComposeCheck) -> ComposePlan? {
        if case .available(let plan) = check.availability { plan } else { nil }
    }

    @Test func theSourceKeepsEveryFileInOrder() throws {
        let source = try #require(ComposeSource(container("web", files: "/srv/it's, new/a.yml,/srv/b.yml", environment: "/srv/one.env,/srv/two.env")))
        #expect(source.files == ["/srv/it's, new/a.yml", "/srv/b.yml"])
        #expect(source.arguments == #"--project-directory '/srv/media' --env-file '/srv/one.env' --env-file '/srv/two.env' --file '/srv/it'\''s, new/a.yml' --file '/srv/b.yml'"#)
        #expect(ComposeSource(container("web", files: "docker-compose.yml,extra.yml"))?.files == ["/srv/media/docker-compose.yml", "/srv/media/extra.yml"])
        #expect(ComposeSource(container("web", files: nil)) == nil)
    }

    @Test func aNameThatComposeDoesNotAllowNeverReachesTheServer() {
        for name in ["", "a b", "$(id)", "x'; id #", "../x", "-x", "a\nb"] {
            #expect(throws: RangerError.self) { try ComposeUpdate.followScript(of: name) }
        }
    }

    @Test func containersThatNameDifferentFilesStopAnUpdate() throws {
        let report = valid(["db": "", "web": ""])
        let both = "/srv/media/compose.yml,/srv/media/override.yml"
        #expect(plan(try check([container("db", files: both), container("web", files: both)], report))?.source.files.count == 2)
        for other in [both, "/srv/media/other.yml", nil] {
            #expect(reason(try check([container("db"), container("web", files: other)], report))?.hasPrefix("The containers of this project name different compose files") == true)
        }
        #expect(reason(try check([container("db"), container("web", environment: "/srv/prod.env")], report))?.hasPrefix("The containers of this project name different") == true)
    }

    @Test func anOldListStopsAnUpdate() throws {
        let report = valid(["web": ""]), web = container("web")
        #expect(reason(try check([web], onServer: [container("web", files: "/srv/media/new.yml")], report))?.hasPrefix("Docker names other compose files") == true)
        #expect(reason(try check([web], onServer: [], report)) == "Docker did not return the containers of this project. Refresh the page.")
        #expect(reason(try check([web], hasVariables: false, report)) == "Docker did not return the containers of this project. Refresh the page.")
        #expect(plan(try check([web], onServer: [container("web", number: 2)], report))?.containerIDs == ["id-web-2"])
    }

    @Test func aStartedServiceThatThePlainFileDoesNotStartStopsAnUpdate() throws {
        let report = valid(["web": ""]), web = container("web")
        #expect(reason(try check([web, container("job")], report)) == """
        job runs, but the compose file does not start it without a profile. Set COMPOSE_PROFILES in the env file of the project. \
        Or remove a container that the project no longer needs.
        """)
        #expect(plan(try check([web, container("job", state: "exited")], report))?.enabledServices == ["web"])
        #expect(reason(try check([container("job", state: "exited")], valid([:])))?.hasPrefix("Each service in the compose file needs a profile.") == true)
    }

    @Test func anUpdateThatTakesSomethingFromAContainerIsRefused() throws {
        func names(mounts: [(String, String)] = [], networks: String = "", variables: [String] = [], web: String, resources: String = "") throws -> String? {
            let web = web, container = container("web")
            let mounts = mounts.map { $0.0.hasPrefix("/") ? #"{"Type":"bind","Source":"\#($0.0)","Destination":"\#($0.1)"}"# : #"{"Type":"volume","Name":"\#($0.0)","Destination":"\#($0.1)"}"# }
            let lines = ["compose=ok", "home=ok", "update=none", "variables=ok", try row(container, mounts: mounts.joined(separator: ","), networks: networks)]
                + variables.map { "variable=\(container.id) \($0)" } + [valid(["web": web, "db": #""volumes": [{"type":"bind","source":"/srv/media","target":"/data"}]"#], resources)]
            let answer = reason(try ComposeCheck(lines.joined(separator: "\n"), of: ComposeProject(name: "media", containers: [container])))
            return answer?.firstMatch(of: #/The present containers use (.+), but the compose file/#).map { String($0.1) } ?? answer
        }
        let data = #""volumes": [{"type":"volume","source":"data","target":"/data"}]"#
        #expect(try names(mounts: [("media-prod", "/data")], web: data, resources: #""volumes": {"data": {"name": "media-dev"}}"#) == "media-prod")
        #expect(try names(mounts: [("media-prod", "/data"), (String(repeating: "a1", count: 32), "/cache")], web: data, resources: #""volumes": {"data": {"name": "media-prod"}}"#) == nil)
        #expect(try names(mounts: [("/srv/media", "/data")], web: #""volumes": [{"type":"bind","source":"/srv/empty","target":"/data"}]"#) == "/srv/media")
        #expect(try names(mounts: [("/srv/media", "/data")], web: #""volumes_from": ["db:ro"]"#) == nil)
        #expect(try names(mounts: [("/srv/a$b", "/data")], web: #""volumes": [{"type":"bind","source":"/srv/x/..//./a$$b/","target":"/data/"}]"#) == nil)
        #expect(try names(mounts: [("/srv/key", "/run/secrets/key")], web: #""secrets": [{"source":"key"}]"#, resources: #""secrets": {"key": {"file": "/srv/key"}}"#) == nil)
        #expect(try names(networks: #""net-prod","#, web: #""networks": {"default": null}"#, resources: #""networks": {"default": {"name": "net-dev"}}"#) == "net-prod")
        #expect(try names(networks: #""host","#, web: #""network_mode": "host""#) == nil)
        #expect(try names(networks: #""bridge","#, web: #""network_mode": "default""#) == nil)
        let environment = #""environment": {"GIVEN": "", "NONE": null}"#
        #expect(try names(variables: ["image PATH", "own GIVEN", "own HTTP_PROXY"], web: environment) == nil)
        #expect(try names(variables: ["image NONE", "own ALSO"], web: environment) == "ALSO and NONE")
    }

    @Test func mixedFilesOfAPortainerStackNameOnlyPortainer() throws {
        let old = container("web", files: "/data/compose/7/docker-compose.yml"), new = container("db", files: "/data/compose/7/v2/docker-compose.yml")
        let reason = try #require(reason(try check([old, new], "file=missing /data/compose/7/docker-compose.yml\nfile=missing /data/compose/7/v2/docker-compose.yml")))
        #expect(reason.hasPrefix("Portainer probably manages this project."))
        #expect(!reason.contains("force-recreate"))
    }

    @Test func anUpdateKeepsANumberThatDiffersFromTheFile() throws {
        func scales(_ count: Int, _ number: String) throws -> [String: Int]? {
            plan(try check((1...count).map { container("web", number: $0) }, valid(["web": number])))?.scales
        }
        #expect(try scales(1, "") == [:])
        #expect(try scales(1, #""scale": 3"#) == ["web": 1])
        #expect(try scales(3, #""deploy": {"replicas": 3}"#) == [:])
        #expect(try scales(2, #""scale": 0"#) == ["web": 2])
    }

    @Test func aVariableWithoutAValueStopsAnUpdate() throws {
        let report = "config=The \"TAG\" variable is not set. Defaulting to a blank string.\n" + valid(["web": ""])
        #expect(reason(try check([container("web")], report))
            == "The compose file uses TAG, but this SSH account has no value for it. Set each variable in the env file of the project, also if the value is empty.")
    }

    @Test func theConfirmationNamesWhatAnUpdateChanges() throws {
        let containers = [container("web"), container("web", state: "exited", number: 2), container("client")]
        let report = valid(["web": "", "client": #""build": {}"#, "extra": #""pull_policy": "always""#]).replacing("hash=web " + Self.hash, with: "hash=web " + Self.otherHash)
        let found = try check(containers, hash: Self.otherHash, report)
        let update = try #require(plan(found))
        #expect(update.scales == ["web": 2])
        #expect(found.warning == "Docker can keep the present image of client, because the compose file has a build or a pull policy for it.")
        let request = ComposeUpdateRequest(project: ComposeProject(name: "media", containers: containers), plan: update, host: host)
        #expect(request.consequences == """
        This gets new images and starts the project on NAS with them. Docker replaces each container that has a new image or new settings. \
        Ranger cannot confirm that client keeps its settings. Docker also creates extra, which has no container now. \
        Docker can keep the present image of client, because the compose file has a build or a pull policy for it. Stopped containers of the project start too.
        """)
    }

    @Test func aSecretFromAVariableStopsAnUpdate() throws {
        let report = valid(["web": ""], #""secrets": {"key": {"name": "media_key", "environment": "TOKEN"}}"#)
        #expect(reason(try check([container("web")], report))?.hasPrefix("The compose file takes a secret or config from TOKEN.") == true)
    }

    @Test func theReasonIsTheFirstLineOfTheFault() throws {
        let report = "config=time=\"now\" level=warning msg=\"old\"\nconfig=invalid interpolation format for services.web.environment.PASSWORD.\nconfig=hunter2${b\nconfig=exit=1"
        #expect(reason(try check([container("web")], report))
            == "Docker Compose cannot use the files of this project. It reported: invalid interpolation format for services.web.environment.PASSWORD.")
    }

    @Test func aComposeWithoutHashesStopsAnUpdate() throws {
        for report in ["config=exit=0\nmodel=", "config=exit=0\nmodel={\"services\": {\"web\": {}}}", "config=exit=0\nhash=web \(Self.hash)\nmodel="] {
            #expect(reason(try check([container("web")], report))?.hasPrefix("This version of Docker Compose does not report the settings") == true)
        }
    }

    @Test func aFileThatTheAccountCannotReadReplacesTheUpdateAndTheFile() throws {
        let portainer = try check([container("web", files: "/data/compose/3/docker-compose.yml")], "file=missing /data/compose/3/docker-compose.yml")
        #expect(reason(portainer)?.hasPrefix("Portainer probably manages this project.") == true)
        #expect(portainer.fileViewProblem == reason(portainer))
        #expect(portainer.obstacles(allowsActions: true)?.hasPrefix("Update and the compose file are unavailable. Portainer probably") == true)
        #expect(portainer.obstacles(allowsActions: false)?.hasPrefix("The compose file is unavailable. Portainer probably") == true)
        #expect(reason(portainer)?.hasSuffix("Update the stack in Portainer.") == true)
        let secret = try check([container("web", environment: "/srv/secret.env")], "file=ok /srv/media/compose.yml\nfile=denied /srv/secret.env")
        #expect(reason(secret) == "This SSH account has no permission to read /srv/secret.env.")
        #expect(secret.fileViewProblem == nil)
        #expect(reason(try check([container("web", files: nil)], "")) == "Docker has no record of the compose file of this project.")
    }

    @Test func aServerWithoutComposeOffersNeitherUpdateNorDown() throws {
        let project = ComposeProject(name: "media", containers: [container("web")])
        let found = try ComposeCheck("home=ok\nupdate=none\nfile=ok /srv/media/compose.yml", of: project)
        #expect(!found.hasCompose)
        #expect(found.obstacles(allowsActions: true)
            == "Update and Down are unavailable. This server has no Docker Compose plugin, or this SSH account cannot use it.")
        #expect(found.obstacles(allowsActions: false) == nil)
    }

    @Test func aGreetingOfTheShellDoesNotChangeTheText() throws {
        let text = "services:\n  web: {}\n\u{2713}\n"
        let files = try ComposeFile.files(in: "Welcome\nfile=ok /srv/a b.yml\ntext=\(Data(text.utf8).base64EncodedString())\nfile=denied /srv/c.yml\n")
        #expect(files == [ComposeFile(path: "/srv/a b.yml", content: .text(text)),
                          ComposeFile(path: "/srv/c.yml", content: .unreadable("This SSH account has no permission to read /srv/c.yml."))])
        #expect(throws: RangerError.self) { try ComposeFile.files(in: "Welcome\n") }
    }

    @Test func aLongFileKeepsEachLineInSmallBlocks() {
        let text = (1...1_250).map { $0 % 7 == 0 ? "" : "line \($0)" }.joined(separator: "\n")
        let blocks = ComposeFile.blocks(of: text + "\n")
        #expect(blocks.joined(separator: "\n") == text)
        #expect(blocks.count == 13)
        #expect(ComposeFile.blocks(of: text.replacing("\n", with: "\r\n")) == blocks)
        #expect(ComposeFile.blocks(of: "services: {}\n") == ["services: {}"])
    }

    @Test func readsTheStateOfAnUpdate() {
        let now = Date(timeIntervalSince1970: 1_000)
        func update(_ output: String) -> ComposeUpdate? { ComposeUpdate(output, at: now) }
        #expect(update("Welcome\nupdate=running step=pull number=4 age=60") == ComposeUpdate(number: 4, state: .running(.pull), date: Date(timeIntervalSince1970: 940)))
        #expect(update("update=none") == nil)
        #expect(update("update=changed step=up number=4 age=60")?.failure?.hasPrefix("The containers of this project changed while Docker got the new images") == true)
        #expect(update("update=lost step=up number=4 age=60")?.failure?.contains("Some containers can be new.") == true)
        let failed = update("""
        update=failed step=pull number=5 age=0
        reason= web Pulling
        reason=Error response from daemon: manifest for example/app:1 not found: manifest unknown
        """)
        #expect(failed?.state == .failed(.pull, reason: "manifest for example/app:1 not found: manifest unknown"))
        #expect(failed?.failure == "Docker could not get the new images. No container changed.")
    }

    @Test func downCountsWhatDockerRemoves() {
        let kept = container("web", isOneOff: true)
        func consequences(_ containers: [ManagedContainer]) -> String {
            ComposeDownRequest(project: ComposeProject(name: "media", containers: containers), host: host).consequences
        }
        #expect(consequences([container("web"), container("db", state: "exited")]) == """
        This removes 2 containers and the networks of the project from NAS. Volumes stay, but a new start does not use a volume without a name again. Data that is not in a volume will be lost. \
        Ranger cannot start the project again. For that, run docker compose up on the server.
        """)
        #expect(consequences([container("web"), kept]).contains("This removes 1 container and")
            && consequences([container("web"), kept]).contains("1 container of docker compose run stays, and so does a network that one of them uses."))
    }

    @Test func downSaysHowToStartTheProjectAgain() {
        func consequences(_ file: String) -> String {
            ComposeDownRequest(project: ComposeProject(name: "media", containers: [container("web", files: file)]), host: host).consequences
        }
        #expect(consequences("/data/compose/12/deploy/compose.yml").hasSuffix("Ranger cannot start the project again. For that, redeploy the stack in Portainer."))
        #expect(consequences("/data/compose/media/compose.yml").hasSuffix("For that, run docker compose up on the server."))
    }

    @Test func aContainerOfDockerRunIsNotAComposeContainer() {
        let run = ManagedContainer(id: "id", name: "web", image: "media-web", state: "running", project: "media", service: "web")
        #expect(ComposeProject(name: "media", containers: [run]).composeContainers.isEmpty)
    }

    @Test func downReportsWhatIsLeft() {
        let request = ComposeDownRequest(project: ComposeProject(name: "media", containers: [container("web"), container("db")]), host: host)
        #expect(request.failure(in: "Welcome\ndown=0 left=0\n Container media-web-1 Removed") == nil)
        #expect(request.failure(in: "down=1 left=1\n Container media-web-1 Removed\nError response from daemon: no such device")
            == "1 of 2 containers removed. Docker reported: no such device")
        #expect(request.failure(in: "down=1 left=0\nfailed to remove network media_default: has active endpoints")
            == "Docker removed the containers, but not everything else of the project. Docker reported: failed to remove network media_default: has active endpoints")
        let guest = "down=0 left=0\nNetwork media_default Resource is still in use"
        #expect(request.failure(in: guest)
            == "Docker removed the containers, but not everything else of the project. Docker reported: Network media_default Resource is still in use")
        let withRun = ComposeProject(name: "media", containers: [container("web"), container("web", isOneOff: true)])
        #expect(ComposeDownRequest(project: withRun, host: host).failure(in: guest) == nil)
        #expect(request.failure(in: "down=changed")?.hasPrefix("The containers of this project changed") == true)
        #expect(request.failure(in: "") == "Docker did not answer.")
    }

    @Test func aProjectRunsOneCommandAtATime() {
        var running = RunningCommands()
        let project = ComposeProject(name: "media", containers: [container("web")])
        let down = ComposeDownRequest(project: project, host: host)
        let restart = ContainerRequest(action: .restart, name: "web", containers: project.containers, isWholeProject: false, host: host)
        let cleanup = CleanupRequest([.buildCache], host: host)
        running.track(updateOf: down.target)
        func stop(isWholeProject: Bool) -> ContainerRequest {
            ContainerRequest(action: .stop, name: "web", containers: project.containers, isWholeProject: isWholeProject, host: host)
        }
        let refused = [running.start(down), running.start(restart), running.start(cleanup), running.start(stop(isWholeProject: true))]
        #expect(refused == [false, false, false, false])
        let stopped = [running.start(stop(isWholeProject: false)), running.start(stop(isWholeProject: false))]
        #expect(stopped == [true, false])
        running.finish(stop(isWholeProject: false))
        #expect(running.composeCommand(on: project.containers, of: host.id) == .update)
        #expect(running.composeCommand(on: project.containers, of: UUID()) == nil)
        running.finish(down.target)
        let started = [running.start(down), running.start(down), running.start(restart), running.start(stop(isWholeProject: false))]
        #expect(started == [true, false, false, false])
    }
}
