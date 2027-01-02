// Main iOS control surface — unified 100% native Apple iOS design system:
// SF Pro typography, grouped Form, native menu Pickers, segmented controls,
// switches, Liquid Glass toolbar & sheets, and wrec red (#C62828) reserved
// strictly for Record / Stop / Live indicators.

import SwiftUI

struct ContentView: View {
    @Bindable var model: WrecAppModel

    var body: some View {
        NavigationStack {
            Form {
                modeAndStatusSection
                captureSection
                optionsSection
            }
            .formStyle(.grouped)
            .listSectionSpacing(12)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                wrecBrandToolbarItem
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        model.showClipsSheet = true
                        Task { await model.refreshAllClips() }
                    } label: {
                        Image(systemName: "film.stack")
                    }
                    .accessibilityLabel("Clips")

                    Button {
                        model.showNodesSheet = true
                    } label: {
                        Image(systemName: model.activeNode != nil ? "laptopcomputer.and.iphone" : "laptopcomputer")
                    }
                    .accessibilityLabel("Mac Nodes")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomTransportBar
            }
            .sheet(isPresented: $model.showClipsSheet) {
                ClipsSheet(model: model)
            }
            .sheet(isPresented: $model.showNodesSheet) {
                NodesSheet(model: model)
            }
            .sheet(item: shareBinding) { item in
                ShareSheet(url: item.url)
            }
            .task {
                model.refreshLocalSnapshot()
                if model.mode == .mac {
                    await model.refreshMacState()
                }
            }
        }
    }

    // MARK: - Top Brand

    @ToolbarContentBuilder
    private var wrecBrandToolbarItem: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) {
                brandLabel
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) {
                brandLabel
            }
        }
    }

    private var brandLabel: some View {
        HStack(spacing: 8) {
            Text("Wrec")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize()
            if model.isCurrentModeLive {
                HStack(spacing: 4) {
                    Circle()
                        .fill(model.isCurrentModePaused ? WrecTheme.amber : WrecTheme.red)
                        .frame(width: 7, height: 7)
                    Text(model.isCurrentModePaused ? "Paused" : "Live")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(model.isCurrentModePaused ? WrecTheme.amber : WrecTheme.red)
                        .fixedSize()
                }
            }
        }
        .padding(.leading, 4)
    }

    // MARK: - Mode & Live Telemetry Section

    private var modeAndStatusSection: some View {
        Section {
            Picker("Mode", selection: $model.mode) {
                Text("This iPhone").tag(WrecMode.thisPhone)
                Text("Mac").tag(WrecMode.mac)
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

            if model.mode == .thisPhone {
                localStatusRow
            } else {
                macStatusRow
            }
        }
    }

    private var localStatusRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                if model.isLocalLive {
                    Text(Formatters.metricsLine(
                        bytes: model.localSnapshot.outputBytes,
                        mbps: model.localSnapshot.bitrateMbps,
                        dropped: model.localSnapshot.droppedFrames
                    ))
                    .font(.footnote.monospacedDigit())
                } else {
                    Text("Idle · 0.0 MB RSS")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.isLocalLive {
                    let rss = model.localSnapshot.rssMb
                    Text(String(format: "%.1f / 50 MB", rss))
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(rss > 35 ? WrecTheme.red : WrecTheme.green)
                } else {
                    Text(model.settings.presetSummary)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            ProgressView(
                value: model.isLocalLive ? min(1.0, model.localSnapshot.rssMb / 50.0) : 0.0
            )
            .tint(model.localSnapshot.rssMb > 35 ? WrecTheme.red : WrecTheme.green)
        }
        .padding(.vertical, 2)
    }

    private var macStatusRow: some View {
        HStack {
            if model.isMacLive, let metrics = model.macMetrics {
                Text(Formatters.metricsLine(
                    bytes: metrics.outputBytes,
                    mbps: metrics.estimatedBitrateMbps,
                    dropped: metrics.droppedFrames ?? 0
                ))
                .font(.footnote.monospacedDigit())
            } else if model.isConnectingMac {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if let node = model.activeNode {
                Text(node.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            } else {
                Button("Pair a Mac…") {
                    model.showNodesSheet = true
                }
                .font(.subheadline)
            }

            Spacer()

            if let reach = model.macReachability {
                Text("\(reach.label) · \(reach.rttMs) ms")
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(WrecTheme.green)
            } else if model.activeNode != nil && !model.isConnectingMac {
                Button("Retry") {
                    Task { await model.refreshMacState() }
                }
                .font(.subheadline)
            }
        }
    }

    // MARK: - Capture Settings Section

    private var captureSection: some View {
        let locked = model.isCurrentModeLive
        let resolutionChoices = model.mode == .thisPhone ? Resolution.iosCases : Resolution.allCases

        return Section(model.mode == .thisPhone ? "Capture" : "Mac Capture") {
            if model.mode == .mac {
                Picker("Source", selection: $model.settings.source) {
                    ForEach(CaptureSourceKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

                if model.visibleMacTargets.isEmpty {
                    HStack {
                        Text("Target")
                        Spacer()
                        Text(model.activeNode == nil ? "Pair a Mac" : "No targets")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Picker("Target", selection: macTargetBinding) {
                        ForEach(model.visibleMacTargets) { target in
                            Text(target.name).tag(target.key)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }

            Picker("Format", selection: $model.settings.codec) {
                ForEach(Codec.allCases, id: \.self) { codec in
                    Text(codec.label).tag(codec)
                }
            }
            .pickerStyle(.menu)

            Picker("Preset", selection: qualityBinding) {
                ForEach(Quality.allCases, id: \.self) { quality in
                    Text(quality.label).tag(quality)
                }
            }
            .pickerStyle(.menu)

            Picker("Size", selection: resolutionBinding) {
                ForEach(resolutionChoices, id: \.self) { res in
                    Text(res.label).tag(res)
                }
            }
            .pickerStyle(.menu)

            Picker("FPS", selection: fpsBinding) {
                ForEach(FrameRate.allCases, id: \.self) { fps in
                    Text(fps.label).tag(fps)
                }
            }
            .pickerStyle(.menu)
        }
        .disabled(locked)
    }

    // MARK: - Audio & Options Section

    private var optionsSection: some View {
        let locked = model.isCurrentModeLive
        return Section("Audio & Options") {
            Toggle(
                model.mode == .thisPhone ? "App Audio" : "System Audio",
                isOn: $model.settings.includeSystemAudio
            )
            Toggle("Microphone", isOn: $model.settings.includeMicrophone)

            if model.mode == .mac {
                Toggle("Show Cursor", isOn: $model.settings.includeCursor)
                Toggle("Hide Wrec", isOn: $model.settings.hideWrec)
            }
        }
        .disabled(locked)
    }

    // MARK: - Smart Settings Bindings

    private var qualityBinding: Binding<Quality> {
        Binding(
            get: { model.settings.quality },
            set: { next in
                model.settings.quality = next
                model.settings.applyPresetLimits()
            }
        )
    }

    private var resolutionBinding: Binding<Resolution> {
        Binding(
            get: {
                let effective = model.settings.effectiveResolution()
                if model.mode == .thisPhone && !Resolution.iosCases.contains(effective) {
                    return .r1080p
                }
                return effective
            },
            set: { next in
                model.settings.setResolution(next)
            }
        )
    }

    private var fpsBinding: Binding<FrameRate> {
        Binding(
            get: { model.settings.effectiveFps() },
            set: { next in
                model.settings.setFps(next)
            }
        )
    }

    private var macTargetBinding: Binding<String> {
        Binding(
            get: { model.selectedMacTarget?.key ?? "" },
            set: { model.selectedMacTargetKey = $0 }
        )
    }

    // MARK: - Floating Native Bottom Transport Bar

    private var bottomTransportBar: some View {
        VStack(spacing: 8) {
            if let toast = model.toast {
                Text(toast)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
            }

            HStack(spacing: 10) {
                if model.isCurrentModeLive {
                    Button {
                        if model.mode == .thisPhone {
                            model.toggleLocalPause()
                        } else {
                            Task { await model.toggleMacPause() }
                        }
                    } label: {
                        Image(systemName: model.isCurrentModePaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 56, height: 50)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.roundedRectangle(radius: 14))
                    .tint(.primary)

                    Button {
                        if model.mode == .thisPhone {
                            model.stopLocalBroadcast()
                        } else {
                            Task { await model.stopMacRecording() }
                        }
                    } label: {
                        Label("Stop Recording", systemImage: "stop.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .foregroundStyle(.white)
                            .background(WrecTheme.red, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else if model.mode == .thisPhone {
                    ZStack {
                        Label("Record", systemImage: "record.circle.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .foregroundStyle(.white)
                            .background(WrecTheme.red, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        BroadcastTriggerOverlay(
                            preferredExtension: WrecTheme.broadcastExtensionBundleID,
                            includeMicrophone: model.settings.includeMicrophone
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                    }
                } else {
                    Button {
                        Task { await model.startMacRecording() }
                    } label: {
                        Label(
                            model.activeNode == nil ? "Pair Mac" : "Record Mac",
                            systemImage: model.activeNode == nil ? "laptopcomputer.and.iphone" : "record.circle.fill"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .foregroundStyle(.white)
                        .background(WrecTheme.red, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 10)
        }
        .background(Color(.systemGroupedBackground).opacity(0.94))
    }

    private struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var shareBinding: Binding<ShareItem?> {
        Binding(
            get: { model.shareFileURL.map { ShareItem(url: $0) } },
            set: { if $0 == nil { model.shareFileURL = nil } }
        )
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
