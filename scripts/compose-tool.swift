import Foundation

@main
enum ComposeTool {
    static func main() throws {
        let arguments = CommandLine.arguments, rows = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        var samples = LiveSamples()
        _ = try samples.consume("timestamp=1")
        guard let containers = try samples.consume("timestamp=2\n\(rows)\ndocker=ok")?.containers,
              let project = ContainerInventory(containers).projects.first(where: { $0.name == arguments[2] }) else {
            throw RangerError("Docker does not list this project.")
        }
        let output = arguments.count > 3 ? arguments[3] : ""
        let host = Host(id: UUID(), name: "NAS", url: URL(string: "ssh://ada@nas.example")!)
        let down = ComposeDownRequest(project: project, host: host)
        func check() throws -> ComposeCheck { try ComposeCheck(output, of: project) }
        switch arguments[1] {
        case "check": print(try ComposeCheck.script(for: project))
        case "update":
            guard case .available(let plan) = try check().availability else { throw RangerError("Ranger does not offer an update.") }
            print(try ComposeUpdate.startScript(plan, of: project))
        case "follow": print(try ComposeUpdate.followScript(of: project.name))
        case "down": print(try down.script())
        case "stop": print(try ContainerAction.stop.script(ids: containers.filter { $0.service == output }.map(\.id)))
        case "files": print(ComposeFile.script(for: project))
        case "read-check":
            switch try check().availability {
            case .available(let plan):
                print("available")
                for (title, names) in [("files", plan.source.files), ("unconfirmed", plan.unconfirmedServices),
                                       ("new", plan.newServices), ("can skip", plan.keptImageServices)] {
                    print((["\(title):"] + names).joined(separator: "\n"))
                }
            case .unavailable(let reason): print("unavailable", reason)
            }
            print("file problem:", try check().fileViewProblem ?? "none")
        case "read-update":
            guard let update = ComposeUpdate(output, at: .now) else { return print("none") }
            switch update.state {
            case .running(let step): print(update.number, "running", step)
            case .succeeded: print(update.number, "succeeded")
            case .failed(let step, let reason): print(update.number, "failed", step, reason ?? "without a reason")
            case .lost(let step): print(update.number, "lost", step)
            case .changed: print(update.number, "changed")
            }
        case "read-down": print(down.failure(in: output) ?? "removed")
        case "read-files":
            for file in try ComposeFile.files(in: output) {
                switch file.content {
                case .text(let text): print(file.path, text, separator: "\n")
                case .unreadable(let reason): print(reason)
                }
            }
        default: throw RangerError("Unknown command.")
        }
    }
}
