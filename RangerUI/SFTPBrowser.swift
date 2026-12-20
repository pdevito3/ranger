import SwiftUI
import UniformTypeIdentifiers

struct SFTPBrowser: View {
    @Environment(\.dismiss) private var dismiss
    let host: Host

    @State private var folders: [String] = []
    @State private var entries: [SFTPEntry]?
    @State private var refreshID = UUID()
    @State private var listingError: String?
    @State private var transferStatus: String?
    @State private var transferError: String?
    @State private var importing = false
    @State private var download: Download?
    @State private var temporaryDirectory: URL?

    private struct Download: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var path: String { (["."] + folders).joined(separator: "/") }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if !folders.isEmpty {
                        Button("Parent folder", systemImage: "arrow.turn.up.left") {
                            folders.removeLast()
                            reload()
                        }
                    }
                    if let listingError {
                        Label(listingError, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                    } else if let entries {
                        if entries.isEmpty {
                            Text("This folder is empty.").foregroundStyle(.secondary)
                        }
                        ForEach(entries.indices, id: \.self) { index in
                            row(entries[index])
                        }
                    } else {
                        ProgressView("Loading files")
                    }
                } header: {
                    Text(path).textCase(nil)
                        .font(.subheadline.monospaced()).accessibilityLabel("Current folder " + path)
                }
            }
            .disabled(transferStatus != nil)
            .safeAreaInset(edge: .bottom) {
                if let transferStatus {
                    HStack {
                        ProgressView()
                        Text(transferStatus).lineLimit(1)
                    }
                    .padding().frame(maxWidth: .infinity).background(.regularMaterial)
                }
            }
            .navigationTitle(host.name + " files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(transferStatus != nil)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Upload file", systemImage: "square.and.arrow.up") { importing = true }
                        .disabled(entries == nil || transferStatus != nil)
                    Button("Refresh folder", systemImage: "arrow.clockwise", action: reload)
                        .disabled(transferStatus != nil)
                }
            }
            .task(id: refreshID) { await list() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                switch result {
                case .success(let file):
                    Task { await upload(file) }
                case .failure(let error): transferError = error.localizedDescription
                }
            }
            .sheet(item: $download, onDismiss: removeTemporaryDirectory) { file in
                ActivitySheet(url: file.url)
            }
            .alert("File transfer failed", isPresented: Binding(get: { transferError != nil }, set: { if !$0 { transferError = nil } })) {
                Button("OK") { transferError = nil }
            } message: { Text(transferError ?? "") }
        }
        .interactiveDismissDisabled(transferStatus != nil)
    }

    private func row(_ entry: SFTPEntry) -> some View {
        Button {
            if entry.isDirectory {
                folders.append(entry.name)
                reload()
            } else {
                Task { await fetch(entry.name) }
            }
        } label: {
            HStack {
                Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc")
                    .lineLimit(2)
                Spacer()
                if entry.isDirectory {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                } else if let size = entry.size {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel(entry.name)
        .accessibilityHint(entry.isDirectory ? "Open folder" : entry.isRegularFile ? "Download and share file" : "")
        .disabled(!safeName(entry.name) || !(entry.isDirectory || entry.isRegularFile))
    }

    private func safeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
        !name.contains("\\") && !name.contains(":") && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private func reload() {
        entries = nil
        listingError = nil
        refreshID = UUID()
    }

    private func list() async {
        do {
            let files = try await SFTPFiles.list(host: host, path: path)
            guard !Task.isCancelled else { return }
            entries = files.filter { $0.name != "." && $0.name != ".." }.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        } catch {
            if !Task.isCancelled { listingError = error.localizedDescription }
        }
    }

    private func fetch(_ name: String) async {
        guard transferStatus == nil, safeName(name) else { return }
        transferStatus = "Downloading " + name
        defer { transferStatus = nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            temporaryDirectory = directory
            let file = directory.appendingPathComponent(name)
            try await SFTPFiles.download(host: host, path: path + "/" + name, to: file)
            download = Download(url: file)
        } catch {
            removeTemporaryDirectory()
            transferError = error.localizedDescription
        }
    }

    private func removeTemporaryDirectory() {
        if let temporaryDirectory { try? FileManager.default.removeItem(at: temporaryDirectory) }
        temporaryDirectory = nil
    }

    private func upload(_ file: URL) async {
        guard transferStatus == nil else { return }
        let name = file.lastPathComponent
        guard safeName(name) else {
            transferError = "Choose a file with a different name."
            return
        }
        transferStatus = "Uploading " + name
        defer { transferStatus = nil }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        do {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw RangerError("Choose a regular file to upload.")
            }
            try await SFTPFiles.upload(host: host, from: file, to: path + "/" + name)
            reload()
        } catch { transferError = error.localizedDescription }
    }
}
