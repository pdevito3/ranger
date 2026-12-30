import Foundation
import Testing
@testable import Ranger

struct ComposeTests {
    private let host = Host(id: UUID(), name: "NAS", url: URL(string: "ssh://ada@nas.example")!, sshControlsEnabled: true)

    private func container(_ service: String, state: String = "running", files: String? = "/srv/media/compose.yml", environment: String? = nil,
                           number: Int = 1, isOneOff: Bool = false) -> ManagedContainer {
        ManagedContainer(id: "id-\(service)-\(number)" + (isOneOff ? "-run" : ""), name: service, image: "example/app:1", state: state, project: "media", service: service,
                         composeFile: files, composeDirectory: "/srv/media", composeEnvironmentFile: environment, isOneOff: isOneOff)
    }

    private func check(_ containers: [ManagedContainer], _ report: String...) throws -> ComposeCheck {
        try ComposeCheck((["Welcome", "compose=ok", "home=ok", "update=none"] + report).joined(separator: "\n"),
                         of: ComposeProject(name: "media", containers: containers))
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

    @Test func anUpdateNeedsContainersThatNameTheSameFiles() {
        func source(_ containers: ManagedContainer...) -> ComposeSource? { ComposeProject(name: "media", containers: containers).source }
        let both = "/srv/media/compose.yml,/srv/media/override.yml"
        #expect(source(container("db", files: both), container("web", files: both))?.files == ["/srv/media/compose.yml", "/srv/media/override.yml"])
        for other in [container("web", files: both), container("web", files: nil), container("web", environment: "/srv/prod.env")] {
            #expect(source(container("db"), other) == nil)
        }
        #expect(source(container("db"), container("web", files: both, isOneOff: true)) != nil)
    }

    @Test func containersThatNameDifferentFilesReplaceTheUpdate() throws {
        let mixed = try check([container("db"), container("web", files: "/srv/other.yml")], "file=ok /srv/media/compose.yml", "file=ok /srv/other.yml")
        #expect(mixed.updateProblem?.hasPrefix("The containers of this project name different compose files or env files") == true)
        #expect(mixed.fileViewProblem == nil)
        let portainer = try check([container("web", files: "/data/compose/7/compose.yml"), container("db", files: "/data/compose/7/v2/compose.yml")],
                                  "file=missing /data/compose/7/compose.yml", "file=missing /data/compose/7/v2/compose.yml")
        #expect(portainer.updateProblem?.hasPrefix("Portainer probably manages this project.") == true)
    }

    @Test func theConfirmationNamesTheCommandsAndTheFolder() throws {
        let request = try #require(ComposeUpdateRequest(ComposeProject(name: "media", containers: [container("web", files: "/srv/media/compose.yml,/srv/media/prod/extra.yml", environment: "/srv/env/prod.env")]), on: host))
        #expect(request.consequences == """
        Ranger runs docker compose pull and then docker compose up -d with compose.yml, prod/extra.yml, /srv/env/prod.env in /srv/media on NAS. \
        Docker replaces each container that has a new image or changed settings, and starts the stopped ones. \
        Values from a shell, or from another env file outside this folder, are not used.
        """)
    }

    @Test func aFileThatTheAccountCannotReadReplacesTheUpdateAndTheFile() throws {
        let portainer = try check([container("web", files: "/data/compose/3/docker-compose.yml")], "file=missing /data/compose/3/docker-compose.yml")
        #expect(portainer.updateProblem?.hasPrefix("Portainer probably manages this project.") == true)
        #expect(portainer.fileViewProblem == portainer.updateProblem)
        #expect(portainer.obstacles(allowsActions: true)?.hasPrefix("Update and the compose file are unavailable. Portainer probably") == true)
        #expect(portainer.obstacles(allowsActions: false)?.hasPrefix("The compose file is unavailable. Portainer probably") == true)
        #expect(portainer.updateProblem?.hasSuffix("Update the stack in Portainer.") == true)
        let secret = try check([container("web", environment: "/srv/secret.env")], "file=ok /srv/media/compose.yml", "file=denied /srv/secret.env")
        #expect(secret.updateProblem == "This SSH account has no permission to read /srv/secret.env.")
        #expect(secret.fileViewProblem == nil)
        #expect(try check([container("web", files: nil)]).updateProblem == "Docker has no record of the compose file of this project.")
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
        Ranger does not run the pre_stop commands of the compose file. Ranger cannot start the project again. For that, run docker compose up on the server.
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
            == "Docker did not remove everything of the project. Docker reported: failed to remove network media_default: has active endpoints")
        let guest = "down=0 left=0\nNetwork media_default Resource is still in use"
        #expect(request.failure(in: guest)
            == "Docker did not remove everything of the project. Docker reported: Network media_default Resource is still in use")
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
