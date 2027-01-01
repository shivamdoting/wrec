// Classic Color Macintosh (System 1 / System 7) primitives: 0px corners,
// 6-color Apple rainbow accent stripe, solid 1px rules, hard 2px offset
// shadows, System 7 Blue active segments, and color-coded square checkboxes.

import SwiftUI

/// Solid 1px horizontal divider.
struct MacRule: View {
    var strong: Bool = false

    var body: some View {
        (strong ? Theme.rule : Theme.hairline)
            .frame(height: 1)
    }
}

/// Iconic 3px 6-color Macintosh rainbow bar.
struct MacRainbowBar: View {
    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(Theme.rainbow.enumerated()), id: \.offset) { _, color in
                color.frame(maxWidth: .infinity)
            }
        }
        .frame(height: 3)
    }
}

/// Classic 1984/1987 Macintosh pinstripe title bar topped with the 6-color strip.
struct MacTitleBar<Leading: View, Trailing: View>: View {
    let title: String
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            MacRainbowBar()
            ZStack {
                VStack(spacing: 2) {
                    ForEach(0..<5, id: \.self) { _ in
                        Theme.stripe.frame(height: 1)
                    }
                }
                .padding(.horizontal, 6)

                HStack(spacing: 0) {
                    leading
                        .padding(.horizontal, 4)
                        .background(Theme.bg)
                    Spacer(minLength: 4)
                    trailing
                        .padding(.horizontal, 4)
                        .background(Theme.bg)
                }
                .padding(.horizontal, 4)

                Text(title)
                    .font(Theme.pixel(11.5))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 8)
                    .background(Theme.bg)
            }
            .frame(height: 27)
            .background(Theme.bg)
        }
    }
}

/// Tiny 1px-bordered classic square icon button.
struct MacBoxButton: View {
    let symbol: String
    var active: Bool = false
    var activeColor: Color = Theme.blue
    var size: CGFloat = 18
    var helpText: String = ""
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(active ? Color.white : Theme.ink)
                .frame(width: size, height: size)
                .background(active ? activeColor : (hovering ? Theme.well : Theme.face))
                .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(helpText)
    }
}

/// Classic Mac push button: sharp 0px rect, 1px ink border, hard 2px offset
/// shadow that collapses 1px on press.
struct MacButton: View {
    let title: String
    var accent: Color? = nil
    var disabled: Bool = false
    var compact: Bool = false
    var fillWidth: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.pixel(compact ? 10 : 11.5))
                .foregroundStyle(accent != nil ? Color.white : Theme.ink)
                .lineLimit(1)
                .padding(.horizontal, compact ? 7 : 10)
                .frame(maxWidth: fillWidth ? .infinity : nil)
                .frame(height: compact ? 20 : 28)
                .background(accent ?? Theme.face)
                .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
        }
        .buttonStyle(MacPushStyle(shadowOffset: compact ? 1 : 2))
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

struct MacPushStyle: ButtonStyle {
    var shadowOffset: CGFloat = 2

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed
        configuration.label
            .background(alignment: .topLeading) {
                if !down {
                    Theme.shadow
                        .offset(x: shadowOffset, y: shadowOffset)
                }
            }
            .offset(x: down ? 1 : 0, y: down ? 1 : 0)
    }
}

/// Classic Mac flat row: 30pt height, terse label on left, control on right.
struct MacRow<Trailing: View>: View {
    let label: String
    var divider: Bool = true
    @ViewBuilder var trailing: Trailing

    init(_ label: String, divider: Bool = true, @ViewBuilder trailing: () -> Trailing) {
        self.label = label
        self.divider = divider
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(Theme.pixel(10))
                .foregroundStyle(Theme.dim)
                .frame(width: 42, alignment: .leading)
                .lineLimit(1)

            Spacer(minLength: 4)

            trailing
        }
        .padding(.horizontal, Theme.padX)
        .frame(height: Theme.rowHeight)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if divider { MacRule() }
        }
    }
}

/// Joined 1px-bordered flat segmented strip: selected item fills with System 7 Blue.
struct MacSegment<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    var fills: Bool = false
    var activeColor: Color = Theme.blue
    let label: (Value) -> String

    init(
        _ values: [Value],
        selection: Binding<Value>,
        fills: Bool = false,
        activeColor: Color = Theme.blue,
        label: @escaping (Value) -> String
    ) {
        self.values = values
        _selection = selection
        self.fills = fills
        self.activeColor = activeColor
        self.label = label
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(values.enumerated()), id: \.element) { index, value in
                let active = selection == value
                Button {
                    selection = value
                } label: {
                    Text(label(value))
                        .font(Theme.pixel(9.5))
                        .foregroundStyle(active ? Color.white : Theme.ink)
                        .lineLimit(1)
                        .padding(.horizontal, fills ? 4 : 6)
                        .frame(maxWidth: fills ? .infinity : nil)
                        .frame(height: 20)
                        .background(active ? activeColor : Theme.face)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .leading) {
                    if index > 0 {
                        Theme.rule.frame(width: 1)
                    }
                }
            }
        }
        .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
    }
}

/// Classic square checkbox with functional System 7 fill color when checked.
struct MacCheck: View {
    let label: String
    var color: Color = Theme.blue
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 5) {
                ZStack {
                    Rectangle()
                        .fill(isOn ? color : Theme.face)
                        .frame(width: 12, height: 12)
                        .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
                    if isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8, weight: .black))
                            .foregroundStyle(Color.white)
                    }
                }
                Text(label)
                    .font(Theme.pixel(10))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Flat row hover highlight (no rounded corners).
struct FlatRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowHover(configuration: configuration)
    }

    private struct RowHover: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovered = false

        var body: some View {
            configuration.label
                .background(
                    configuration.isPressed ? Theme.well : (hovered ? Theme.hover : Color.clear)
                )
                .onHover { hovered = $0 }
        }
    }
}

/// Two-step inline delete confirmation (no modal dialogs).
struct MacDeleteButton: View {
    let action: () -> Void
    @State private var armed = false

    var body: some View {
        if armed {
            HStack(spacing: 2) {
                Button {
                    armed = false
                    action()
                } label: {
                    Text("DEL")
                        .font(Theme.pixel(8.5))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .background(Theme.rec)
                        .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
                }
                .buttonStyle(.plain)

                MacBoxButton(symbol: "xmark", size: 18, helpText: "Cancel") {
                    armed = false
                }
            }
            .task(id: armed) {
                try? await Task.sleep(for: .seconds(3.5))
                armed = false
            }
        } else {
            MacBoxButton(symbol: "trash", size: 18, helpText: "Trash") {
                armed = true
            }
        }
    }
}

/// Reports a popover page's intrinsic height so `NSPopover` fits it cleanly.
struct PageHeight {
    var report: @MainActor (CGFloat) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var pageHeight = PageHeight()
}

/// Flat scrollable page (zero outer padding bloat — rules go edge to edge).
struct PopoverScroll<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.pageHeight) private var pageHeight

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height.rounded(.up) }) {
                pageHeight.report($0)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// Classic 1px-framed toast banner at bottom of the popover.
struct WrecNoticeOverlay: View {
    let toasts: [WrecToast]
    let onDismiss: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(toasts) { toast in
                ClassicToast(toast: toast) {
                    onDismiss(toast.id)
                }
            }
        }
    }
}

private struct ClassicToast: View {
    let toast: WrecToast
    let dismiss: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Rectangle()
                .fill(toast.isError ? Theme.rec : Theme.ok)
                .frame(width: 6, height: 6)
            Text(toast.text.uppercased())
                .font(Theme.pixel(9.5))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Theme.dim)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Theme.face)
        .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
        .background(alignment: .topLeading) {
            Theme.shadow.offset(x: 2, y: 2)
        }
        .onHover { hovering = $0 }
        .task(id: hovering) {
            guard !hovering else { return }
            try? await Task.sleep(for: .seconds(toast.isError ? 4.5 : 2.8))
            if !Task.isCancelled { dismiss() }
        }
    }
}
