import SwiftUI
import AppKit

/// The toolbar search field: AppKit's own NSSearchField, so it looks, focuses,
/// clears and handles Escape exactly like every other Mac app's — a drawn
/// imitation got the height, focus ring and caret wrong inside a toolbar.
///
/// - ⌘F: bump `focusRequest`.
/// - Down arrow: leaves the field for the list (`onMoveDown`).
/// - Escape: clears the text; a second Escape steps out of the field.
struct NativeSearchField: NSViewRepresentable {
    @Binding var text: String
    /// Changing this number asks for keyboard focus.
    var focusRequest: Int
    var prompt: String
    var onFocusChange: (Bool) -> Void = { _ in }
    var onMoveDown: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusReportingSearchField {
        let field = FocusReportingSearchField()
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.focusChanged = { context.coordinator.parent.onFocusChange($0) }
        field.controlSize = .regular
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        context.coordinator.lastFocusRequest = focusRequest
        return field
    }

    func updateNSView(_ field: FocusReportingSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.isEnabled = context.environment.isEnabled
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: NativeSearchField
        var lastFocusRequest = 0

        init(_ parent: NativeSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)):
                control.window?.makeFirstResponder(nil)
                parent.onMoveDown()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                // First Escape clears (the field does that itself); with
                // nothing left to clear, Escape steps out of the field.
                if (control as? NSSearchField)?.stringValue.isEmpty ?? true {
                    control.window?.makeFirstResponder(nil)
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
}

/// An NSSearchField that says when it gains or loses keyboard focus — the
/// menu bar needs to know (⌘⌫ deletes text there, not files).
final class FocusReportingSearchField: NSSearchField {
    var focusChanged: (Bool) -> Void = { _ in }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged(true) }
        return became
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        focusChanged(false)
    }
}
