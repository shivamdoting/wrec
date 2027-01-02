// Nodes & Pairing sheet — native iOS grouped Form with SF Pro typography.

import SwiftUI

struct NodesSheet: View {
    @Bindable var model: WrecAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var bonjour = BonjourMacBrowser()
    @State private var showScanner = false
    @State private var manualHost = ""
    @State private var manualPort = "7420"
    @State private var manualCode = ""
    @State private var manualURI = ""
    @State private var isPairing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Paired Macs") {
                    if model.pairedNodes.isEmpty {
                        Text("No Macs paired yet. Open Wrec Settings → iPhone on your Mac or run `wrec remote pair`.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.pairedNodes) { node in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(node.name)
                                        .font(.body.weight(.medium))
                                    Text(endpointSummary(node))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.activeNode?.id == node.id {
                                    Text("Active")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(WrecTheme.green)
                                } else {
                                    Button("Use") {
                                        model.activeNodeId = node.id
                                        model.mode = .mac
                                        Task { await model.refreshMacState() }
                                        dismiss()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .swipeActions {
                                Button("Remove", role: .destructive) {
                                    model.removeNode(node)
                                }
                            }
                        }
                    }
                }

                if !bonjour.discovered.isEmpty {
                    Section("Nearby on Wi-Fi") {
                        ForEach(bonjour.discovered) { mac in
                            Button {
                                manualHost = mac.host
                                manualPort = "\(mac.port)"
                            } label: {
                                HStack {
                                    Text(mac.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("LAN")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(WrecTheme.green)
                                }
                            }
                        }
                    }
                }

                Section("Pair with QR or URI") {
                    Button {
                        showScanner = true
                    } label: {
                        Label("Scan Mac QR Code", systemImage: "qrcode.viewfinder")
                    }

                    TextField("Paste wrec://pair?... URI", text: $manualURI)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if !manualURI.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button(isPairing ? "Pairing…" : "Pair with URI") {
                            isPairing = true
                            Task {
                                await model.pairWithURI(manualURI)
                                isPairing = false
                            }
                        }
                        .disabled(isPairing)
                    }
                }

                Section("Manual Host & Code") {
                    TextField("Mac LAN or Tailscale IP", text: $manualHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Port (7420)", text: $manualPort)
                        .keyboardType(.numberPad)
                    TextField("6-digit pairing code", text: $manualCode)
                        .keyboardType(.numberPad)

                    Button(isPairing ? "Pairing…" : "Pair by Code") {
                        let host = manualHost.trimmingCharacters(in: .whitespaces)
                        let code = manualCode.trimmingCharacters(in: .whitespaces)
                        let port = Int(manualPort) ?? 7420
                        let isTS = host.hasPrefix("100.")
                        let payload = PairingPayload(
                            code: code,
                            port: port,
                            hostName: host,
                            lanIP: isTS ? nil : host,
                            tailscaleIP: isTS ? host : nil
                        )
                        isPairing = true
                        Task {
                            await model.pair(payload: payload)
                            isPairing = false
                        }
                    }
                    .disabled(isPairing || manualHost.isEmpty || manualCode.isEmpty)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Mac Nodes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear { bonjour.start() }
            .onDisappear { bonjour.stop() }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { code in
                    showScanner = false
                    Task { await model.pairWithURI(code) }
                }
            }
        }
    }

    private func endpointSummary(_ node: PairedMacNode) -> String {
        var parts: [String] = []
        if let lan = node.lanHost { parts.append("LAN \(lan)") }
        if let ts = node.tailscaleHost { parts.append("TS \(ts)") }
        return parts.joined(separator: " · ")
    }
}
