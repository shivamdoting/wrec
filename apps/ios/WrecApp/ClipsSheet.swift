// Unified Clips sheet — native iOS inset-grouped List with SF Pro typography.

import SwiftUI

struct ClipsSheet: View {
    @Bindable var model: WrecAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if model.isLoadingClips && model.clips.isEmpty {
                    ProgressView("Loading clips…")
                } else if model.clips.isEmpty {
                    ContentUnavailableView(
                        "No Clips Yet",
                        systemImage: "film.stack",
                        description: Text("Record on this iPhone or pull clips from your paired Mac.")
                    )
                } else {
                    List {
                        ForEach(model.clips) { clip in
                            clipRow(clip)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Clips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await model.refreshAllClips() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func clipRow(_ clip: ClipItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(clip.filename)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text(clip.nodeName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                if let dur = clip.durationText {
                    Text(dur)
                }
                Text(clip.sizeText)
                Text(clip.codec.uppercased())

                Spacer()

                if clip.origin == .local {
                    Button("Share") {
                        if let url = clip.localURL {
                            dismiss()
                            model.shareFileURL = url
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Photos") {
                        Task { await model.saveClipToPhotos(clip) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if model.activeNode != nil {
                        Button("Push") {
                            Task { await model.pushClipToMac(clip) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    Button {
                        Task {
                            dismiss()
                            await model.pullClip(clip)
                        }
                    } label: {
                        Label("Pull", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing) {
            if clip.origin == .local {
                Button(role: .destructive) {
                    model.deleteLocalClip(clip)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }
}
