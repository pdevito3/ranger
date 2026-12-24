import Foundation
import Testing
@testable import Ranger

struct DockerCleanupTests {
    private let host = Host(id: UUID(), name: "NAS", url: URL(string: "ssh://ada@nas.example")!, sshControlsEnabled: true)

    private func prunes(_ selection: Set<CleanupPart>) -> [String] {
        CleanupRequest(selection, host: host).script.split(separator: "\n").map(String.init).filter { $0.hasPrefix("prune '") }
    }

    private func consequences(_ selection: Set<CleanupPart>) -> String { CleanupRequest(selection, host: host).consequences }

    private func result(_ selection: Set<CleanupPart>, _ output: String) -> CleanupResult {
        CleanupResult(output, of: CleanupRequest(selection, host: host))
    }

    @Test func runsOnlyTheSelectedPrunesInOrder() {
        #expect(prunes(CleanupPart.selectedAtFirst) == ["prune 'dangling images' image prune", "prune 'build cache' builder prune"])
        #expect(prunes(Set(CleanupPart.allCases)).map { $0.split(separator: "'")[1] } == [
            "stopped containers", "dangling images", "all unused images", "unused networks", "unused volumes", "build cache"
        ])
        #expect(prunes([.unusedImages]) == ["prune 'all unused images' image prune --all"])
        #expect(prunes([]).isEmpty)
    }

    @Test func theConfirmationNamesTheServerAndWhatItRemoves() {
        #expect(consequences(CleanupPart.selectedAtFirst) == "This removes dangling images and build cache from NAS.")
        #expect(consequences([.unusedVolumes]) == "This removes unused volumes from NAS. The data in the volumes will be lost.")
        #expect(consequences([.stoppedContainers]) == """
        This removes stopped containers from NAS. The data in the stopped containers will be lost.
        """)
        #expect(consequences([.unusedImages]) == """
        This removes all unused images from NAS. To use an image again, you must download or build it again.
        """)
        #expect(consequences([.unusedNetworks]) == """
        This removes unused networks from NAS. A stopped container cannot start again if its network is removed.
        """)
    }

    @Test func theConfirmationNamesWhatOnlyStoppedContainersUse() {
        #expect(consequences(Set(CleanupPart.allCases)) == """
        This removes stopped containers, dangling images, all unused images, unused networks, unused volumes, and build cache from NAS. \
        The data in the stopped containers and volumes will be lost. To use an image again, you must download or build it again. \
        Docker removes the stopped containers first, so it also removes the images, networks, and volumes that only they used.
        """)
        #expect(consequences([.stoppedContainers, .danglingImages]).hasSuffix("so it also removes the dangling images that only they used."))
        #expect(consequences([.stoppedContainers, .unusedNetworks]).hasSuffix("so it also removes the networks that only they used."))
    }

    @Test func addsTheSpaceThatEachPartFreed() {
        let result = result([.danglingImages, .unusedNetworks, .buildCache], """
        status=0 part=dangling images
        deleted: sha256:aaaa

        Total reclaimed space: 612.5MB
        status=0 part=unused networks
        Deleted Networks:
        old_frontend
        status=0 part=build cache
        Total:\t1.5GB
        """)
        #expect(result.freedBytes == 2_112_500_000)
        #expect(result.title == "Docker freed 2.1 GB")
        #expect(result.failures.isEmpty)
    }

    @Test func aFailedPartIsNamedWithTheReasonOfDocker() {
        let result = result([.danglingImages, .unusedVolumes], """
        status=0 part=dangling images
        Total reclaimed space: 1GB
        status=1 part=unused volumes
        Error response from daemon: a prune operation is already running
        """)
        #expect(result.title == "Docker freed 1 GB")
        #expect(result.failures == ["Docker did not finish removing unused volumes. Docker reported: a prune operation is already running"])
    }

    @Test func oneReasonForSeveralPartsIsShownOnce() {
        let result = result([.danglingImages, .buildCache], """
        status=1 part=dangling images
        Cannot connect to the Docker daemon.
        status=1 part=build cache
        ERROR: Cannot connect to the Docker daemon.
        """)
        #expect(result.title == "Cleanup failed")
        #expect(result.freedBytes == nil)
        #expect(result.failures == ["Docker did not finish removing dangling images and build cache. Docker reported: Cannot connect to the Docker daemon."])
    }

    @Test func aPartWithoutAReportIsAFailure() {
        #expect(result([.unusedNetworks], "").failures == ["Docker did not finish removing unused networks. Docker reported: no reason"])
        #expect(result([.unusedNetworks], "status=0 part=unused networks").title == "Cleanup finished")
        #expect(result([.buildCache], "status=0 part=build cache\nTotal:\t0B").title == "The selected parts held no space to free")
    }
}

struct RunningCommandsTests {
    private let nas = Host(id: UUID(), name: "NAS", url: URL(string: "ssh://ada@nas.example")!)
    private let web = Host(id: UUID(), name: "Web", url: URL(string: "ssh://ada@web.example")!)

    private func restart(_ name: String, on host: Host) -> ContainerRequest {
        ContainerRequest(action: .restart, name: name, containers: [ManagedContainer(id: name, name: name, image: "app:1", state: "running")],
                         isWholeProject: false, host: host)
    }

    @Test func aCleanupWaitsForTheContainerActionsOfItsServer() {
        var running = RunningCommands()
        let action = restart("api", on: nas), cleanup = CleanupRequest([.stoppedContainers], host: nas)
        let started = [running.start(action), running.start(cleanup), running.start(CleanupRequest([.stoppedContainers], host: web))]
        #expect(started == [true, false, true])
        running.finish(action)
        let startsLater = running.start(cleanup)
        #expect(startsLater)
    }

    @Test func containerActionsWaitForTheCleanupOfTheirServer() {
        var running = RunningCommands()
        let action = restart("api", on: nas), cleanup = CleanupRequest([.stoppedContainers], host: nas)
        let started = [running.start(cleanup), running.start(CleanupRequest([.buildCache], host: nas)), running.start(action),
                       running.start(restart("api", on: web))]
        #expect(started == [true, false, false, true])
        running.finish(cleanup)
        let startsLater = running.start(action)
        #expect(startsLater)
    }

    @Test func aContainerHasOneActionAtATime() {
        var running = RunningCommands()
        let started = [running.start(restart("api", on: nas)), running.start(restart("api", on: nas)), running.start(restart("db", on: nas))]
        #expect(started == [true, false, true])
    }
}
