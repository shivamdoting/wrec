// RECS insano mode: flat 1px-ruled recordings list with real decoded video
// frame thumbnails, duration overlays, resolution + audio badges, drag-and-drop
// straight out of the menu bar into Slack/X/Linear/Finder, 1-click copy/reveal/
// inline-trash, and right-click context menu. Zero nested cards.

import AppKit
import SwiftUI

struct RecsView: View {
    let model: RecorderModel
    let dismiss: @MainActor () -> Void

    var body: some View {
        if model.recentRecs.isEmpty {
            Text("NO RECS")
                .font(Theme.pixel(10.5))
                .foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 28)
        } else {
            ForEach(Array(model.recentRecs.enumerated()), id: \.element.id) { index, rec in
                RecRow(
                    rec: rec,
                    divider: index < model.recentRecs.count - 1,
                    onOpen: {
                        guard !model.isActiveOutput(rec.url) else {
                            model.show(toast: "recording in progress", isError: true)
                            return
                        }
                        dismiss()
                        Platform.open(rec.url)
                    },
                    onCopyFile: { model.copyRec(rec) },
                    onCopyPath: {
                        Platform.copyToClipboard(rec.url.path)
                        model.show(toast: "copied path")
                    },
                    onReveal: {
                        dismiss()
                        Platform.reveal(rec.url)
                    },
                    onTrash: { model.trashRec(rec) }
                )
            }
        }
    }
}

private struct RecRow: View {
    let rec: RecItem
    let divider: Bool
    let onOpen: () -> Void
    let onCopyFile: () -> Void
    let onCopyPath: () -> Void
    let onReveal: () -> Void
    let onTrash: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    thumbnailBox

                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: shortName)
                            .font(Theme.mono(10.5, .semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 4) {
                            if let res = rec.resolutionLabel {
                                Text(res)
                                    .font(Theme.pixel(8.5))
                                    .foregroundStyle(Theme.ink)
                            }
                            Text(metaLine)
                                .font(Theme.pixel(8.5))
                                .foregroundStyle(Theme.faint)
                                .lineLimit(1)
                            if rec.hasAudio {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.system(size: 7.5, weight: .bold))
                                    .foregroundStyle(Theme.dim)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(FlatRowStyle())
            .help("Click to open · Drag to drop \(rec.name)")
            .onDrag {
                NSItemProvider(contentsOf: rec.url) ?? NSItemProvider()
            }

            HStack(spacing: 3) {
                MacBoxButton(symbol: "doc.on.doc", size: 18, helpText: "Copy file", action: onCopyFile)
                MacBoxButton(symbol: "folder", size: 18, helpText: "Finder", action: onReveal)
                MacDeleteButton(action: onTrash)
            }
        }
        .padding(.horizontal, Theme.padX)
        .overlay(alignment: .bottom) { if divider { MacRule() } }
        .contextMenu {
            Button("Open", action: onOpen)
            Button("Copy File", action: onCopyFile)
            Button("Copy Path", action: onCopyPath)
            Button("Reveal in Finder", action: onReveal)
            Divider()
            Button("Move to Trash", role: .destructive, action: onTrash)
        }
    }

    private var thumbnailBox: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image = rec.thumbnail {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ZStack {
                        Theme.well
                        Image(systemName: "film")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Theme.faint)
                    }
                }
            }
            .frame(width: 56, height: 34)
            .clipped()

            if let secs = rec.durationSecs {
                Text(WrecFormat.duration(secs))
                    .font(Theme.pixel(8))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.82))
            }
        }
        .frame(width: 56, height: 34)
        .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
    }

    private var shortName: String {
        let base = rec.name
        if base.hasPrefix("wrec-"), base.count > 12 {
            return String(base.dropFirst(5))
        }
        return base
    }

    private var metaLine: String {
        "\(WrecFormat.bytes(rec.sizeBytes)) · \(WrecFormat.ago(rec.modifiedAt))"
    }
}
