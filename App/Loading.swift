import SwiftUI

enum Loading<Value> {
    case loading(last: Value?, request: UUID = UUID())
    case loaded(Value)
    case failed(String, last: Value?)

    var value: Value? {
        switch self {
        case .loading(let last, _), .failed(_, let last): last
        case .loaded(let value): value
        }
    }

    var isLoading: Bool {
        if case .loading = self { true } else { false }
    }

    func isWaiting(for request: UUID) -> Bool {
        if case .loading(_, request) = self { true } else { false }
    }

    var failure: String? {
        if case .failed(let message, _) = self { message } else { nil }
    }
}

extension Binding {
    @MainActor
    func load<Content>(_ read: () async throws -> Content) async where Value == Loading<Content> {
        let request = UUID()
        wrappedValue = .loading(last: wrappedValue.value, request: request)
        do {
            let value = try await read()
            if !Task.isCancelled, wrappedValue.isWaiting(for: request) { wrappedValue = .loaded(value) }
        } catch {
            if !Task.isCancelled, wrappedValue.isWaiting(for: request) { wrappedValue = .failed(error.localizedDescription, last: wrappedValue.value) }
        }
    }
}
