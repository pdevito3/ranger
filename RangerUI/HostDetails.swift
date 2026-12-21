import Charts
import SwiftUI

struct HostDetails: View {
    @EnvironmentObject private var fleet: FleetStore
    @Environment(\.dismiss) private var dismiss
    let hostID: UUID
    @State private var editing = false
    @State private var browsingFiles = false
    @State private var showingTerminal = false
    @State private var deleting = false
    @State private var hours = 24

    var body: some View {
        Group {
            if let host = fleet.hosts.first(where: { $0.id == hostID }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Label(host.url.host ?? host.url.absoluteString, systemImage: "network")
                            .font(.subheadline.monospaced()).foregroundStyle(.secondary)
                        if host.isSSH {
                            Text("This device records SSH readings while Ranger is open and when iOS allows a background refresh. History has gaps while the device is offline or sampling is paused.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let warning = fleet.historyWarnings[host.id] {
                            Label(warning, systemImage: "externaldrive.badge.exclamationmark")
                                .font(.callout).foregroundStyle(.orange).panel()
                        }
                        if let failure = fleet.errors[host.id] {
                            Label(failure, systemImage: "wifi.exclamationmark")
                                .font(.callout).foregroundStyle(.orange).panel()
                        }
                        if let snapshot = fleet.snapshots[host.id] {
                            if snapshot.sample.isStale {
                                Label("Readings are stale. Refresh to check the server.", systemImage: "clock.badge.exclamationmark")
                                    .font(.callout).foregroundStyle(.orange).panel()
                            }
                            if !snapshot.alerts.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Label("Alerts", systemImage: "bell.badge.fill")
                                        .font(.headline).foregroundStyle(.orange)
                                    ForEach(Array(snapshot.alerts.enumerated()), id: \.offset) { _, alert in
                                        Text(alert).font(.callout)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).panel()
                            }
                            TemperaturePanel(snapshot: snapshot, maximumGap: host.isSSH ? 120 : snapshot.sample.freshnessWindow, hours: $hours)
                            VStack(alignment: .leading, spacing: 16) {
                                Text("System metrics").font(.headline)
                                meter("Memory", snapshot.sample.memoryPercent)
                                meter("Disk", snapshot.sample.diskPercent)
                                LabeledContent("Load average", value: snapshot.sample.load?.formatted(.number.precision(.fractionLength(2))) ?? "Unavailable")
                                    .font(.subheadline)
                            }.panel()
                            ContainerPanel(host: host, snapshot: snapshot, reachable: fleet.errors[host.id] == nil && !snapshot.sample.isStale)
                        } else {
                            ContentUnavailableView("Awaiting readings", systemImage: "waveform.path.ecg", description: Text("Refresh to retrieve the latest sample from this server."))
                                .panel()
                        }
                        if host.isSSH {
                            Button { browsingFiles = true } label: {
                                Label("Browse files", systemImage: "folder")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered).controlSize(.large)
                        }
                        Button { showingTerminal = true } label: {
                            Label("Open terminal", systemImage: "apple.terminal")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered).controlSize(.large)
                    }.padding(.horizontal, 20).padding(.vertical, 12)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle(host.name)
                .refreshable { await fleet.refresh(host) }
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { Task { await fleet.refresh(host) } } label: {
                            if fleet.refreshing.contains(host.id) { ProgressView() }
                            else { Image(systemName: "arrow.clockwise") }
                        }
                        .disabled(fleet.refreshing.contains(host.id))
                        .accessibilityLabel("Refresh server")
                        Menu {
                            Button("Edit server", systemImage: "pencil") { editing = true }
                            Button("Remove server", systemImage: "trash", role: .destructive) { deleting = true }
                        } label: {
                            Label("Server options", systemImage: "ellipsis.circle")
                        }
                    }
                }
                .sheet(isPresented: $editing) { HostEditor(host: host) }
                .sheet(isPresented: $browsingFiles) { SFTPBrowser(host: host) }
                .sheet(isPresented: $showingTerminal) {
                    if host.isSSH { SSHShellPanel(host: host) }
                    else { TerminalPanel(host: host) }
                }
                .confirmationDialog("Remove \(host.name) from this device?", isPresented: $deleting, titleVisibility: .visible) {
                    Button("Remove server", role: .destructive) {
                        fleet.remove(host)
                        dismiss()
                    }
                }
            }
        }
    }

    private func meter(_ title: String, _ value: Double?) -> some View {
        VStack(spacing: 7) {
            LabeledContent(title, value: value.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "Unavailable")
                .font(.subheadline)
            if let value { ProgressView(value: min(max(value, 0), 100), total: 100).tint(.rangerGreen) }
        }
    }
}

private struct TemperaturePanel: View {
    let snapshot: Snapshot
    let maximumGap: TimeInterval
    @Binding var hours: Int

    var body: some View {
        let start = snapshot.sample.timestamp - Double(hours * 3600)
        let series = temperatureSeries(since: start)
        VStack(alignment: .leading, spacing: 14) {
            Label("Temperature", systemImage: "thermometer.medium")
                .font(.headline).foregroundStyle(Color.rangerGreen)
            Text(snapshot.sample.temperature.map(temperatureString) ?? "Unavailable")
                .font(.system(.largeTitle, design: .rounded, weight: .semibold))
            Text("Sampled \(Date(timeIntervalSince1970: snapshot.sample.timestamp), style: .relative) ago")
                .font(.caption).foregroundStyle(.secondary)
            Picker("History range", selection: $hours) {
                ForEach([1, 6, 24], id: \.self) { Text("\($0)h").tag($0) }
            }.pickerStyle(.segmented)
            if series.isEmpty {
                Text("No temperature samples in this interval.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.vertical)
            } else {
                Chart {
                    ForEach(series.indices, id: \.self) { index in
                        let segment = series[index]
                        ForEach(segment, id: \.timestamp) { reading in
                            if let temperature = reading.temperature, let first = segment.first {
                                let time = Date(timeIntervalSince1970: reading.timestamp)
                                if segment.count == 1 {
                                    PointMark(x: .value("Time", time), y: .value("Celsius", temperature))
                                } else {
                                    LineMark(x: .value("Time", time), y: .value("Celsius", temperature),
                                             series: .value("Segment", first.timestamp))
                                }
                            }
                        }
                    }
                }
                .foregroundStyle(Color.rangerGreen)
                .chartXScale(domain: Date(timeIntervalSince1970: start)...Date(timeIntervalSince1970: snapshot.sample.timestamp))
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute())
                }}
                .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) }
                .frame(height: 136)
                .accessibilityLabel("Temperature history in Celsius")
            }
        }.frame(maxWidth: .infinity, alignment: .leading).panel()
    }
    private func temperatureSeries(since start: Double) -> [[Reading]] {
        var series: [[Reading]] = []
        var segment: [Reading] = []
        for reading in snapshot.history.sorted(by: { $0.timestamp < $1.timestamp }) where reading.timestamp >= start {
            let gap = segment.last.map { reading.timestamp - $0.timestamp > maximumGap } ?? false
            if (gap || reading.temperature == nil) && !segment.isEmpty {
                series.append(segment)
                segment = []
            }
            if reading.temperature != nil { segment.append(reading) }
        }
        if !segment.isEmpty { series.append(segment) }
        return series
    }

}

private struct ContainerPanel: View {
    @EnvironmentObject var fleet: FleetStore
    let host: Host
    let snapshot: Snapshot
    let reachable: Bool
    @State private var pending: ContainerRequest?
    @State private var executing = false
    @State private var failure: String?

    private struct ContainerRequest: Identifiable {
        let action: String
        let container: ManagedContainer
        var id: String { action + container.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Containers", systemImage: "shippingbox").font(.headline)
            if let error = snapshot.containersError {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            } else if snapshot.containers.isEmpty {
                Text("No containers reported.").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(snapshot.containers, id: \.id) { container in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(container.name).font(.subheadline.bold())
                        Text(container.image).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Text(container.status ?? container.state.capitalized)
                            .font(.caption)
                            .foregroundStyle(container.alert == nil ? Color.secondary : .orange)
                    }
                    Spacer()
                    if snapshot.controlsEnabled == true {
                        Menu {
                            if container.state.lowercased() == "running" {
                                actionButton("restart", container)
                                actionButton("stop", container)
                            } else {
                                actionButton("start", container)
                            }
                        } label: { Label("Actions for \(container.name)", systemImage: "ellipsis.circle").labelStyle(.iconOnly).padding(6) }
                        .disabled(executing || !reachable || snapshot.containersError != nil)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).panel()
        .alert(item: $pending) { request in
            Alert(title: Text("\(request.action.capitalized) \(request.container.name)?"),
                  message: Text("This changes the container on \(host.name)."),
                  primaryButton: .default(Text(request.action.capitalized)) {
                      executing = true
                      Task {
                          defer { executing = false }
                          do { try await fleet.command(request.action, container: request.container, host: host) }
                          catch { failure = error.localizedDescription }
                      }
                  }, secondaryButton: .cancel())
        }
        .alert("Container action failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func actionButton(_ action: String, _ container: ManagedContainer) -> some View {
        Button(action.capitalized) { pending = ContainerRequest(action: action, container: container) }
    }
}
