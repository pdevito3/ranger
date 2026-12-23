import Testing
@testable import Ranger

struct ContainerCommandTests {
    private func container(_ name: String, state: String = "running") -> ManagedContainer {
        ManagedContainer(id: "id-" + name, name: name, image: "example/app:1", state: state)
    }

    @Test func eachActionGoesOnlyToContainersThatAcceptIt() {
        let project = [container("web"), container("db", state: "exited"), container("job", state: "created"), container("gone", state: "dead")]
        #expect(project.accepting(.start).map(\.name) == ["db", "job"])
        #expect(project.accepting(.stop).map(\.name) == ["web"])
        #expect(project.accepting(.restart).map(\.name) == ["web"])
    }

    @Test func aPartialFailureNamesTheContainersThatDidNotChange() {
        let project = ["web", "db", "cache"].map { container($0) }
        let output = """
        Error response from daemon: driver failed: Bind for 0.0.0.0:8080 failed: port is already allocated
        id-db
        id-cache
        failed to start containers: id-web
        """
        #expect(ContainerAction.start.failure(in: output, for: project)
            == "2 of 3 containers started. Docker did not start web. Docker reported: driver failed: Bind for 0.0.0.0:8080 failed: port is already allocated")
        #expect(ContainerAction.start.failure(in: "id-cache\nid-web\nid-db\n", for: project) == nil)
    }

    @Test func aFailureWithoutAMessageIsStillReported() {
        #expect(ContainerAction.stop.failure(in: "", for: [container("web")]) == "Docker did not stop web.")
        #expect(ContainerAction.restart.failure(in: "", for: (1...6).map { container("c\($0)") })
            == "0 of 6 containers restarted. Docker did not restart c1, c2, c3, c4 and 2 more.")
    }
}
