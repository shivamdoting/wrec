// Flat 1px-ruled recent clips list: click to play, copy file to clipboard,
// reveal in Finder, or inline trash. Zero nested cards.

import SwiftUI

struct ClipsView: View {
    let model: RecorderModel
    let dismiss: @MainActor () -> Void

    var body: some View {
        if model.recentClips.isEmpty {
            Text("NO CLIPS")
                .font(Theme.pixel(10.5))
                .foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 28)
        } else {
            ForEach(Array(model.recentClips.enumerated()), id: \.element.id) { index, clip in
                ClipRow(
                    clip: clip,
                    divider: index < model.recentClips.count - 1,
                    onOpen: {
                        guard !model.isActiveOutput(clip.url) else {
                            model.show(toast: "recording in progress", isError: true)
                            return
                        }
                        dismiss()
                        Platform.open(clip.url)
                    },
                    onCopy: { model.copyClip(clip) },
                    onReveal: {
                        dismiss()
                        Platform.reveal(clip.url)
                    },
                    onTrash: { model.trashClip(clip) }
                )
            }
        }
    }
}

private struct ClipRow: View {
    let clip: ClipItem
    let divider: Bool
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onReveal: () -> Void
    let onTrash: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: clip.name)
                        .font(Theme.mono(11, .medium))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(WrecFormat.bytes(clip.sizeBytes)) · \(WrecFormat.ago(clip.modifiedAt))")
                        .font(Theme.pixel(9))
                        .foregroundStyle(Theme.faint)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(FlatRowStyle())
            .help(clip.name)

            HStack(spacing: 3) {
                MacBoxButton(symbol: "doc.on.doc", size: 18, helpText: "Copy file", action: onCopy)
                MacBoxButton(symbol: "folder", size: 18, helpText: "Finder", action: onReveal)
                MacDeleteButton(action: onTrash)
            }
        }
        .padding(.horizontal, Theme.padX)
        .overlay(alignment: .bottom) { if divider { MacRule() } }
    }
}
