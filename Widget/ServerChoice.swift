import AppIntents

struct ServerEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Server"
    static let defaultQuery = ServerQuery()

    let id: UUID
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct ServerQuery: EntityQuery {
    /// Returns an entity for every id. A missing entity clears the choice, and the widget would then show another server.
    func entities(for identifiers: [UUID]) async throws -> [ServerEntity] {
        let servers = (try? published()) ?? []
        return identifiers.map { id in
            servers.first { $0.id == id } ?? ServerEntity(id: id, name: "Unavailable server")
        }
    }

    func suggestedEntities() async throws -> [ServerEntity] { try published() }

    private func published() throws -> [ServerEntity] {
        try WidgetCache.read().compactMap { host in host.id.map { ServerEntity(id: $0, name: host.name) } }
    }
}

struct ChooseServer: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Choose server"

    @Parameter(title: "Server") var server: ServerEntity?
}
