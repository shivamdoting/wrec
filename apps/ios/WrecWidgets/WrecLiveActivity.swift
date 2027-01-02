// Dynamic Island + Lock Screen Live Activity with zero-CPU native timer
// (`Text(timerInterval:)`) and interactive Pause / Stop App Intents.

import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct PauseWrecIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause or Resume Wrec"
    @Parameter(title: "Remote Mac") var isRemoteMac: Bool

    init() { self.isRemoteMac = false }
    init(isRemoteMac: Bool) { self.isRemoteMac = isRemoteMac }

    func perform() async throws -> some IntentResult {
        if isRemoteMac {
            await RemoteIntentBridge.togglePauseActiveMac()
        } else {
            WrecDarwinNotify.post(WrecDarwinNotify.requestTogglePause)
        }
        return .result()
    }
}

struct StopWrecIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Wrec Recording"
    @Parameter(title: "Remote Mac") var isRemoteMac: Bool

    init() { self.isRemoteMac = false }
    init(isRemoteMac: Bool) { self.isRemoteMac = isRemoteMac }

    func perform() async throws -> some IntentResult {
        if isRemoteMac {
            await RemoteIntentBridge.stopActiveMac()
        } else {
            WrecDarwinNotify.post(WrecDarwinNotify.requestStop)
        }
        return .result()
    }
}

/// Lightweight network burst helper invoked by Lock Screen App Intents while
/// the main app is suspended — zero cloud / zero APNs required.
enum RemoteIntentBridge {
    static func stopActiveMac() async {
        await sendToFirstPairedMac(action: "stop")
    }

    static func togglePauseActiveMac() async {
        await sendToFirstPairedMac(action: "pause")
    }

    private static func sendToFirstPairedMac(action: String) async {
        guard let data = LiveStateStore.shared.sharedDefaults.data(forKey: "wrec.paired.nodes"),
              let nodes = try? JSONDecoder().decode([PairedMacNode].self, from: data),
              let node = nodes.first
        else { return }
        let session = URLSession(configuration: .ephemeral)
        for (_, host) in node.endpoints {
            guard let listURL = URL(string: "http://\(host):\(node.port)/rpc") else { continue }
            var req = URLRequest(url: listURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 3
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(node.token)", forHTTPHeaderField: "Authorization")
            req.httpBody = Data(#"{"id":1,"method":"jobs.list","params":{}}"#.utf8)
            guard let (respData, _) = try? await session.data(for: req),
                  let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  let activeId = result["active_job_id"] as? UInt64
            else { continue }

            var method = "job.stop"
            if action == "pause",
               let jobs = result["jobs"] as? [[String: Any]],
               let active = jobs.first(where: { ($0["id"] as? UInt64) == activeId }),
               (active["status"] as? String) == "paused"
            {
                method = "job.resume"
            } else if action == "pause" {
                method = "job.pause"
            }

            var actReq = URLRequest(url: listURL)
            actReq.httpMethod = "POST"
            actReq.timeoutInterval = 3
            actReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            actReq.setValue("Bearer \(node.token)", forHTTPHeaderField: "Authorization")
            actReq.httpBody = Data(#"{"id":2,"method":"\#(method)","params":{"job_id":\#(activeId)}}"#.utf8)
            _ = try? await session.data(for: actReq)
            return
        }
    }
}

@main
struct WrecWidgetsBundle: WidgetBundle {
    var body: some Widget {
        WrecLiveActivityWidget()
    }
}

struct WrecLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WrecActivityAttributes.self) { context in
            // Lock Screen / Banner presentation
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(context.state.isPaused ? WrecTheme.amber : WrecTheme.red)
                            .frame(width: 8, height: 8)
                        Text("Wrec · \(context.attributes.mode)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Text(context.attributes.presetLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                }

                HStack(alignment: .firstTextBaseline) {
                    if context.state.isPaused {
                        Text("Paused")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(WrecTheme.amber)
                    } else {
                        Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Text(metricsSummary(context.state))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }

                HStack(spacing: 8) {
                    Button(intent: PauseWrecIntent(isRemoteMac: context.attributes.isRemoteMac)) {
                        Text(context.state.isPaused ? "Resume" : "Pause")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Button(intent: StopWrecIntent(isRemoteMac: context.attributes.isRemoteMac)) {
                        Text("Stop")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(WrecTheme.red, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .activityBackgroundTint(Color(white: 0.08))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(context.state.isPaused ? WrecTheme.amber : WrecTheme.red)
                            .frame(width: 7, height: 7)
                        Text(context.attributes.mode)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 8) {
                        Text(metricsSummary(context.state))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(intent: PauseWrecIntent(isRemoteMac: context.attributes.isRemoteMac)) {
                            Text(context.state.isPaused ? "Resume" : "Pause")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        Button(intent: StopWrecIntent(isRemoteMac: context.attributes.isRemoteMac)) {
                            Text("Stop")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(WrecTheme.red, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } compactLeading: {
                Circle()
                    .fill(context.state.isPaused ? WrecTheme.amber : WrecTheme.red)
                    .frame(width: 8, height: 8)
                    .padding(.leading, 4)
            } compactTrailing: {
                Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .frame(maxWidth: 52)
            } minimal: {
                Circle()
                    .fill(context.state.isPaused ? WrecTheme.amber : WrecTheme.red)
                    .frame(width: 8, height: 8)
            }
        }
    }

    private func metricsSummary(_ state: WrecActivityAttributes.ContentState) -> String {
        let mb = Double(state.outputBytes) / 1_048_576.0
        if let rss = state.rssMb, rss > 0 {
            return String(format: "%.1f MB · %.1fM RSS", mb, rss)
        }
        return String(format: "%.1f MB · %.1f Mbps", mb, state.bitrateMbps)
    }
}
