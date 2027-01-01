// Primary recording screen: one crimson REC bar + flat 1px-ruled control
// rows. Zero nested cards, zero section headers, minimal text.

import SwiftUI

struct RecordView: View {
    @Bindable var model: RecorderModel
    let openTargets: () -> Void

    private var locked: Bool {
        model.phase.isActiveSession || model.phase.isBusy
    }

    var body: some View {
        if !model.screenPermission.isGranted {
            permissionStrip
            MacRule(strong: true)
        }

        transportStrip
        MacRule(strong: true)

        controls
            .allowsHitTesting(!locked)
            .opacity(locked ? 0.42 : 1)
    }

    // MARK: - Permission strip

    private var permissionStrip: some View {
        HStack(spacing: 8) {
            Text("SCREEN ACCESS")
                .font(Theme.pixel(10))
                .foregroundStyle(Theme.warn)
            Spacer(minLength: 4)
            MacButton(title: "GRANT", compact: true) {
                Task { await model.refreshScreenPermission(requestIfNeeded: true) }
            }
        }
        .padding(.horizontal, Theme.padX)
        .padding(.vertical, 8)
        .background(Theme.well)
    }

    // MARK: - Transport strip

    private var transportStrip: some View {
        Group {
            if model.phase.isActiveSession {
                activeTransport
            } else {
                Button(action: model.toggleRecording) {
                    HStack(spacing: 8) {
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 8, height: 8)
                        Text("REC")
                            .font(Theme.pixel(13))
                            .foregroundStyle(Color.white)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(Theme.rec)
                    .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
                }
                .buttonStyle(MacPushStyle(shadowOffset: 2))
                .disabled(!model.canRecord)
                .opacity(model.canRecord ? 1 : 0.4)
            }
        }
        .padding(.horizontal, Theme.padX)
        .padding(.vertical, 10)
    }

    private var activeTransport: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Rectangle()
                    .fill(model.phase == .paused ? Theme.warn : Theme.rec)
                    .frame(width: 8, height: 8)
                Text(model.elapsedText)
                    .font(Theme.pixel(18))
                    .foregroundStyle(Theme.ink)
                    .contentTransition(.numericText())
            }

            Spacer(minLength: 6)

            MacButton(
                title: model.phase == .paused ? "PLAY" : "PAUSE",
                accent: model.phase == .paused ? Theme.warn : nil,
                disabled: model.phase == .pausing || model.phase == .resuming
                    || model.phase == .starting || model.phase == .stopping,
                compact: false
            ) {
                model.togglePause()
            }

            MacButton(
                title: model.phase == .stopping ? "..." : "STOP",
                accent: Theme.rec,
                disabled: model.phase == .starting || model.phase == .stopping,
                compact: false
            ) {
                model.toggleRecording()
            }
        }
        .frame(height: 34)
    }

    // MARK: - Flat 1px-ruled controls

    private var controls: some View {
        let allowedResolutions = Resolution.allCases.filter(model.settings.resolutionAllowed)
        let allowedFps = FrameRate.allCases.filter(model.settings.fpsAllowed)

        return VStack(spacing: 0) {
            MacRow("SRC") {
                MacSegment(
                    CaptureSourceKind.allCases,
                    selection: Binding(
                        get: { model.settings.source },
                        set: { kind in
                            model.update { $0.source = kind }
                            Task { await model.refreshTargetsIfStale() }
                        }
                    ),
                    label: { $0 == .display ? "DISP" : "WIN" }
                )
            }

            Button(action: openTargets) {
                MacRow("TGT") {
                    HStack(spacing: 5) {
                        Text(model.selectedTarget?.name ?? "NONE")
                            .font(Theme.mono(11, .medium))
                            .foregroundStyle(model.selectedTarget == nil ? Theme.faint : Theme.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 210, alignment: .trailing)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Theme.dim)
                    }
                }
            }
            .buttonStyle(FlatRowStyle())

            MacRow("QUAL") {
                MacSegment(
                    Quality.allCases,
                    selection: Binding(
                        get: { model.settings.quality },
                        set: { value in model.update { $0.quality = value } }
                    ),
                    label: {
                        switch $0 {
                        case .efficient: "LOW"
                        case .balanced: "BAL"
                        case .high: "HI"
                        }
                    }
                )
            }

            MacRow("SIZE") {
                MacSegment(
                    allowedResolutions,
                    selection: Binding(
                        get: { model.settings.resolution },
                        set: { value in model.update { $0.resolution = value } }
                    ),
                    label: {
                        switch $0 {
                        case .native: "ORIG"
                        case .r720p: "720"
                        case .r1080p: "1080"
                        case .r2k: "2K"
                        case .r4k: "4K"
                        }
                    }
                )
            }

            MacRow("FMT") {
                HStack(spacing: 6) {
                    MacSegment(
                        Codec.allCases,
                        selection: Binding(
                            get: { model.settings.codec },
                            set: { value in model.update { $0.codec = value } }
                        ),
                        label: { $0 == .hevc ? "HEVC" : "H264" }
                    )

                    MacSegment(
                        allowedFps,
                        selection: Binding(
                            get: { model.settings.fps },
                            set: { value in model.update { $0.fps = value } }
                        ),
                        label: { $0.rawValue }
                    )
                }
            }

            MacRow("AUD", divider: false) {
                HStack(spacing: 14) {
                    MacCheck(
                        label: "SYS",
                        color: Theme.ok,
                        isOn: Binding(
                            get: { model.settings.includeSystemAudio },
                            set: { value in model.update { $0.includeSystemAudio = value } }
                        )
                    )

                    MacCheck(
                        label: "MIC",
                        color: Theme.purple,
                        isOn: Binding(
                            get: {
                                model.settings.includeMicrophone && model.micPermission.isGranted
                            },
                            set: { value in
                                guard value else {
                                    model.update { $0.includeMicrophone = false }
                                    return
                                }
                                Task {
                                    await model.requestMicPermission()
                                    if model.micPermission.isGranted {
                                        model.update { $0.includeMicrophone = true }
                                    }
                                }
                            }
                        )
                    )
                }
            }
        }
    }
}

/// Inline flat target picker (displays / windows).
struct TargetPickerView: View {
    @Bindable var model: RecorderModel
    let onDone: () -> Void

    var body: some View {
        MacRow("SRC", divider: false) {
            MacSegment(
                CaptureSourceKind.allCases,
                selection: Binding(
                    get: { model.settings.source },
                    set: { kind in
                        model.update { $0.source = kind }
                        Task { await model.refreshTargetsIfStale() }
                    }
                ),
                label: { $0 == .display ? "DISP" : "WIN" }
            )
        }
        MacRule(strong: true)

        if model.visibleTargets.isEmpty {
            Text("NONE")
                .font(Theme.pixel(10))
                .foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 20)
        } else {
            ForEach(Array(model.visibleTargets.enumerated()), id: \.element.id) { index, target in
                let selected = target.key == model.selectedTarget?.key
                Button {
                    model.select(targetKey: target.key)
                    onDone()
                } label: {
                    HStack(spacing: 8) {
                        Text(selected ? "▸" : " ")
                            .font(Theme.pixel(10))
                            .foregroundStyle(Theme.blue)
                            .frame(width: 10)
                        Text(target.name)
                            .font(Theme.mono(11, selected ? .semibold : .regular))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, Theme.padX)
                    .frame(height: Theme.rowHeight)
                    .background(selected ? Theme.well : Color.clear)
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottom) {
                        if index < model.visibleTargets.count - 1 { MacRule() }
                    }
                }
                .buttonStyle(FlatRowStyle())
            }
        }
    }
}
