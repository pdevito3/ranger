import Foundation
import SwiftUI
import Testing
@testable import Ranger

struct DockerResourceTests {
    private static let app = "sha256:" + String(repeating: "a", count: 64)
    private static let job = "sha256:" + String(repeating: "b", count: 64)
    private static let anonymous = String(repeating: "c", count: 64)
    private static let network = String(repeating: "d", count: 64)

    private static func imageRow(_ id: String, _ repository: String, _ tag: String, size: String = "13.4MB", age: String = "6 weeks ago") -> String {
        #"{"Containers":"N/A","CreatedSince":"\#(age)","ID":"\#(id)","Repository":"\#(repository)","Size":"\#(size)","Tag":"\#(tag)"}"#
    }

    @Test func anImageWithTwoTagsIsOneImage() throws {
        let images = try DockerImage.list(from: [
            Self.imageRow(Self.app, "example/web", "2"), Self.imageRow(Self.job, "example/job", "1", size: "1.5GB"),
            Self.imageRow(Self.app, "example/web", "latest"), "uses=" + Self.app, "uses=" + Self.app, "docker=ok"
        ].joined(separator: "\n"))
        #expect(images.map(\.references.count) == [1, 2])
        #expect(images.map(\.containerCount) == [0, 2])
        #expect(images.totalBytes == 1_513_400_000)
        #expect(images.last?.shortID == "aaaaaaaaaaaa")
        #expect([UsageFilter.all, .inUse, .unused].map(images.count) == [2, 1, 1])
    }

    @Test func anUntaggedImageListedTwiceIsShownOnceAndLast() throws {
        let untagged = Self.imageRow(Self.job, "<none>", "<none>")
        let images = try DockerImage.list(from: [untagged, Self.imageRow(Self.app, "zeta", "1"), untagged, "docker=ok"].joined(separator: "\n"))
        #expect(images.map(\.references) == [[.init(repository: "zeta", tag: "1")], [.init(repository: "<none>", tag: "<none>")]])
    }

    @Test func unknownImageValuesStayUnknown() throws {
        let images = try DockerImage.list(from: Self.imageRow(Self.app, "web", "1", size: "N/A", age: "N/A") + "\ndocker=ok")
        #expect(images.first?.bytes == nil && images.first?.age == nil && images.totalBytes == nil)
    }

    @Test func volumesCountNamedAndAnonymousUse() throws {
        let volumes = try DockerVolume.list(from: """
        {"Name":"media_library","Driver":"local"}
        {"Name":"\(Self.anonymous)","Driver":"local"}
        {"Name":"media","Driver":"nfs"}
        uses=media_library \(Self.anonymous)\u{20}
        uses=media_library media_library\u{20}
        uses=
        docker=ok
        """)
        #expect(volumes.map(\.name) == [Self.anonymous, "media", "media_library"])
        #expect(volumes.map(\.containerCount) == [1, 0, 2])
        #expect(volumes.matching(.unused, query: "NFS").map(\.name) == ["media"])
        #expect(volumes.matching(.inUse, query: "nfs").isEmpty)
    }

    @Test func networksCountContainersByIDOrName() throws {
        let networks = try DockerNetwork.list(from: """
        {"ID":"\(Self.network)","Name":"media_default","Driver":"bridge","Subnets":[{"Subnet":"172.20.0.0/16","Gateway":"172.20.0.1"},{"Subnet":"fd00::/64"}]}
        {"ID":"e1","Name":"bridge","Driver":"bridge","Subnets":[{"Subnet":"172.17.0.0/16"}]}
        {"ID":"e2","Name":"none","Driver":"null","Subnets":null}
        {"ID":"e3","Name":"old","Driver":"bridge","Subnets":[]}
        uses=\(Self.network) media_default\u{20}
        uses= media_default\u{20}
        uses=before-restart bridge \(Self.network) media_default\u{20}
        docker=ok
        """)
        #expect(networks.map(\.name) == ["bridge", "media_default", "none", "old"])
        #expect(networks.map(\.containerCount) == [1, 3, 0, 0])
        #expect(networks.map(\.isBuiltIn) == [true, false, true, false])
        #expect(networks.endpointCount == 4)
        #expect(networks.emptyCount == 1)
        #expect(networks.matching(query: "fd00").map(\.name) == ["media_default"])
    }

    @Test func unavailableDockerIsAnErrorAndNotAnEmptyList() throws {
        #expect(throws: RangerError.self) { try DockerVolume.list(from: "docker=unavailable") }
        #expect(throws: RangerError.self) { try DockerNetwork.list(from: "{\"ID\":1}\ndocker=ok") }
        #expect(try DockerVolume.list(from: "\ndocker=ok").isEmpty)
    }
}

@MainActor
struct LoadingTests {
    @Test func aRefreshKeepsTheOldValueUntilItEnds() async {
        var state = Loading<Int>.loading(last: nil)
        let binding = Binding { state } set: { state = $0 }
        await binding.load { 1 }
        #expect(state.value == 1 && !state.isLoading)
        await binding.load {
            #expect(state.value == 1 && state.isLoading)
            throw RangerError("Offline")
        }
        #expect(state.value == 1 && state.failure == "Offline")
    }

    @Test func aLateAnswerDoesNotReplaceANewerOne() async {
        var state = Loading<Int>.loading(last: nil)
        let binding = Binding { state } set: { state = $0 }
        await binding.load {
            await binding.load { 2 }
            return 1
        }
        #expect(state.value == 2)
        await binding.load {
            await binding.load { 3 }
            throw RangerError("Offline")
        }
        #expect(state.value == 3 && state.failure == nil)
    }

    @Test func aCancelledAnswerIsIgnored() async {
        var state = Loading<Int>.loaded(1)
        let binding = Binding { state } set: { state = $0 }
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await binding.load { 2 }
        }.value
        #expect(state.value == 1)
    }
}
