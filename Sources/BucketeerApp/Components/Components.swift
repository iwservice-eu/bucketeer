import AppKit
import BucketeerCore
import SwiftUI

// MARK: - Combo box

/// A group of suggestions in a combo box (e.g. “Seen on this server”, “Standard S3 storage classes”).
struct ComboSuggestionGroup: Hashable {
    var title: String
    /// (value, label shown next to it)
    var items: [ComboSuggestion]
}

struct ComboSuggestion: Hashable {
    var value: String
    var label: String?
}

/// `NSComboBox` wrapper: free text plus grouped suggestions (SwiftUI has no combo box).
struct ComboBox: NSViewRepresentable {
    @Binding var text: String
    var groups: [ComboSuggestionGroup]
    var placeholder: String = ""
    var monospaced = false

    func makeNSView(context: Context) -> NSComboBox {
        let combo = NSComboBox()
        combo.usesDataSource = true
        combo.completes = true
        combo.isButtonBordered = true
        combo.numberOfVisibleItems = 12
        combo.dataSource = context.coordinator
        combo.delegate = context.coordinator
        combo.lineBreakMode = .byTruncatingMiddle
        if monospaced { combo.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) }
        applyPlaceholder(to: combo)
        combo.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return combo
    }

    func updateNSView(_ combo: NSComboBox, context: Context) {
        context.coordinator.parent = self
        context.coordinator.rebuild()
        if combo.stringValue != text { combo.stringValue = text }
        applyPlaceholder(to: combo)
        combo.reloadData()
    }

    /// The placeholder is always in the system font; monospace is only for typed values (review N3-13).
    private func applyPlaceholder(to combo: NSComboBox) {
        if monospaced {
            guard combo.placeholderAttributedString?.string != placeholder else { return }
            combo.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                .foregroundColor: NSColor.placeholderTextColor,
            ])
        } else {
            combo.placeholderString = placeholder
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, NSComboBoxDataSource, NSComboBoxDelegate {
        var parent: ComboBox
        /// Flattened rows: group headers are non-selectable display strings.
        private var rows: [(value: String?, display: String)] = []

        init(parent: ComboBox) {
            self.parent = parent
            super.init()
            rebuild()
        }

        func rebuild() {
            rows = []
            let showHeaders = parent.groups.filter { !$0.items.isEmpty }.count > 1
            for group in parent.groups where !group.items.isEmpty {
                if showHeaders { rows.append((nil, group.title.uppercased())) }
                for item in group.items {
                    let display = item.label.map { "\(item.value)  —  \($0)" } ?? item.value
                    rows.append((item.value, display))
                }
            }
        }

        func numberOfItems(in comboBox: NSComboBox) -> Int { rows.count }

        func comboBox(_ comboBox: NSComboBox, objectValueForItemAt index: Int) -> Any? {
            guard rows.indices.contains(index) else { return nil }
            return rows[index].display
        }

        func comboBox(_ comboBox: NSComboBox, completedString string: String) -> String? {
            rows.compactMap(\.value).first { $0.lowercased().hasPrefix(string.lowercased()) }
        }

        func comboBox(_ comboBox: NSComboBox, indexOfItemWithStringValue string: String) -> Int {
            rows.firstIndex { $0.value == string } ?? NSNotFound
        }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let combo = notification.object as? NSComboBox else { return }
            let index = combo.indexOfSelectedItem
            guard rows.indices.contains(index) else { return }
            if let value = rows[index].value {
                parent.text = value
                DispatchQueue.main.async { combo.stringValue = value }
            } else {
                combo.deselectItem(at: index)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let combo = notification.object as? NSComboBox else { return }
            parent.text = combo.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let combo = notification.object as? NSComboBox else { return }
            // A picked “VALUE — label” row: keep only the value.
            if let row = rows.first(where: { $0.display == combo.stringValue }), let value = row.value {
                combo.stringValue = value
            }
            parent.text = combo.stringValue
        }
    }
}

/// Suggestions for storage-class combo boxes (spec 8.3): classes seen on this server, then standard S3.
enum StorageClassSuggestions {
    static func groups(seen: Set<String>, includeStandard: Bool = true, transitionsOnly: Bool = false) -> [ComboSuggestionGroup] {
        let standard = transitionsOnly ? S3StorageClass.transitionClasses
            : ["STANDARD", "STANDARD_IA", "ONEZONE_IA", "INTELLIGENT_TIERING", "GLACIER_IR", "GLACIER", "DEEP_ARCHIVE", "REDUCED_REDUNDANCY"]
        let seenOnly = seen.subtracting(standard).subtracting(transitionsOnly ? ["STANDARD"] : []).sorted()
        var groups: [ComboSuggestionGroup] = []
        if !seenOnly.isEmpty {
            groups.append(ComboSuggestionGroup(title: String(localized: "Seen on this server"),
                                               items: seenOnly.map { ComboSuggestion(value: $0) }))
        }
        if includeStandard {
            groups.append(ComboSuggestionGroup(title: String(localized: "Standard S3 storage classes"),
                                               items: standard.map { ComboSuggestion(value: $0, label: S3StorageClass.displayName($0)) }))
        }
        return groups
    }
}

// MARK: - Notes and warnings

/// Inline note under a field: neutral (grey) or warning (orange, with a triangle). Never colour alone.
struct NoteBox<Content: View>: View {
    enum Style { case neutral, warning, error }
    var style: Style
    var systemImage: String?
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage ?? defaultSymbol)
                .foregroundStyle(tint)
                .imageScale(.medium)
            VStack(alignment: .leading, spacing: 4) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(border, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private var defaultSymbol: String {
        switch style {
        case .neutral: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch style {
        case .neutral: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    private var background: Color {
        switch style {
        case .neutral: Color.secondary.opacity(0.08)
        case .warning: Color.orange.opacity(0.12)
        case .error: Color.red.opacity(0.1)
        }
    }

    private var border: Color {
        switch style {
        case .neutral: Color.secondary.opacity(0.2)
        case .warning: Color.orange.opacity(0.45)
        case .error: Color.red.opacity(0.4)
        }
    }
}

// MARK: - Error details

/// Raw server details, selectable, with Copy Details (spec 13.2).
struct ErrorDetailsView: View {
    var details: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                Text(details)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 60, maxHeight: 180)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
            Button("Copy Details") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(details, forType: .string)
            }
        }
    }
}

/// Sheet showing an error with its details.
struct ErrorSheet: View {
    var error: AppError
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(error.title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .symbolRenderingMode(.multicolor)
            Text(error.message).fixedSize(horizontal: false, vertical: true)
            if !error.details.isEmpty { ErrorDetailsView(details: error.details) }
            HStack {
                Spacer()
                Button("OK") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Small capsule badge (“Archived”, “Deleted”, “Current”, “Custom”).
struct Badge: View {
    var text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(tint)
            .background(tint.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 0.5))
    }
}

// MARK: - Window access

/// Gives a view access to its hosting `NSWindow`.
struct WindowAccessor: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowObservingView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class WindowObservingView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

/// True when the key window is editing text (so ⌘⌫, ⌘↑, ⌘↓ keep their text meaning).
@MainActor
func isEditingText() -> Bool {
    NSApp.keyWindow?.firstResponder is NSTextView
}

extension View {
    /// Glass capsule on macOS 26, material capsule on macOS 15 (spec 17.3); opaque with a hairline border
    /// when Reduce Transparency is on (spec 14.4, review P2-16).
    func floatingPill(interactive: Bool = false) -> some View {
        modifier(FloatingPillModifier(interactive: interactive))
    }
}

private struct FloatingPillModifier: ViewModifier {
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
        } else {
            content.glassOrMaterialPill(interactive: interactive)
        }
    }
}

extension View {
    @ViewBuilder
    fileprivate func glassOrMaterialPill(interactive: Bool) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
        } else {
            self.background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
        }
    }
}

// MARK: - Alerts with a safe default

/// Runs `alert` as a sheet with `cancelButton` answering both Return and Esc. `NSAlert` gives a button
/// titled Cancel the Esc key only; when Cancel must also be the default (Return), Esc is routed here.
@MainActor
enum SafeDefaultAlert {
    static func beginSheet(_ alert: NSAlert, cancelButton: NSButton, for window: NSWindow,
                           completion: @escaping (NSApplication.ModalResponse) -> Void) {
        cancelButton.keyEquivalent = "\r"
        alert.window.defaultButtonCell = cancelButton.cell as? NSButtonCell
        let alertWindow = alert.window
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak cancelButton] event in
            guard event.window === alertWindow, event.keyCode == 53, let cancelButton else { return event }
            cancelButton.performClick(nil)
            return nil
        }
        alert.beginSheetModal(for: window) { response in
            if let monitor { NSEvent.removeMonitor(monitor) }
            completion(response)
        }
    }
}

// MARK: - Always-visible scroller

/// Place in the content of a SwiftUI `ScrollView`: makes its vertical scroller permanently visible (legacy style),
/// so a form that continues below the fold shows it even when the system hides overlay scrollers
/// (`.scrollIndicators(.visible)` alone still fades them on macOS; review N1-1).
struct PersistentScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ScrollerView() }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? ScrollerView)?.apply() }

    final class ScrollerView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard let scrollView = enclosingScrollView else { return }
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = false
            if scrollView.scrollerStyle != .legacy {
                scrollView.scrollerStyle = .legacy
                scrollView.tile()
            }
        }
    }
}
