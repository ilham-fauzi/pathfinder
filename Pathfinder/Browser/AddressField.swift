import SwiftUI
import AppKit

/// The rules that keep the address bar's focus, kept apart from the views so they can be tested.
enum AddressFocus {
    /// The first focus waits a moment so the page view and the window have settled; asked too early, the web view
    /// takes the focus back right after the first key.
    static let initialDelay: Duration = .milliseconds(200)

    /// A web view may become first responder only when the person did it (click or key). While the address bar is
    /// being edited, anything else (a page finishing its first load, the view being attached) is refused.
    static func webViewMayTakeFocus(addressEditing: Bool, event: NSEvent.EventType?) -> Bool {
        guard addressEditing else { return true }
        switch event {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown: return true
        default: return false
        }
    }

    /// Like Safari and Chrome: the click that gives the bar focus selects the whole address; clicks while it
    /// already has focus place the cursor as usual.
    static func selectsAllOnClick(alreadyEditing: Bool) -> Bool { !alreadyEditing }

    /// Whether the first-open focus should still be given after the delay (the tab may have loaded a page since).
    static func shouldGiveInitialFocus(hasPage: Bool, alreadyFocused: Bool) -> Bool { !hasPage && !alreadyFocused }
}

/// The address bar's text field. Focus is requested through `focused`; the field reports back when it gains or
/// loses it. Gaining focus (by click or by request) selects all of the address.
struct AddressField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var placeholder: String
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AddressTextField {
        let field = AddressTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.onFocusChange = { [weak coordinator = context.coordinator] gained in coordinator?.focusChanged(gained) }
        return field
    }

    func updateNSView(_ field: AddressTextField, context: Context) {
        context.coordinator.parent = self
        // Never rewrite the text while it is being edited and already matches: that would drop the selection.
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        let isFocused = field.isFocused
        if focused != isFocused {
            // Never change the responder chain in the middle of a view update.
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                if focused, !field.isFocused { window.makeFirstResponder(field) }
                else if !focused, field.isFocused { window.makeFirstResponder(nil) }
            }
        }
    }

    /// Lets the field take the width SwiftUI gives it rather than the width of its text.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AddressTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 200, height: nsView.intrinsicContentSize.height)
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AddressField
        init(_ parent: AddressField) { self.parent = parent }

        func focusChanged(_ gained: Bool) {
            Task { @MainActor [self] in
                if parent.focused != gained { parent.focused = gained }
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.onSubmit()
            return true
        }
    }
}

final class AddressTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?

    /// True while this field (through its field editor) is the window's first responder.
    var isFocused: Bool {
        guard let window, let editor = currentEditor() else { return false }
        return window.firstResponder === editor
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusChange?(true)
            // Focus given by code or by Tab: select the address, once the field editor is in place.
            DispatchQueue.main.async { [weak self] in self?.currentEditor()?.selectAll(nil) }
        }
        return ok
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange?(false)
    }

    private var mouseUpMonitor: Any?

    /// The click that gives the field focus selects the whole address, and the selection has to survive the rest
    /// of that click: letting NSTextField run its own mouse tracking puts the insertion point where the pointer
    /// landed when the button comes up, which drops the selection. So that first click is handled here and not
    /// passed on; clicks while the field already has focus are normal (cursor, drag to select).
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, AddressFocus.selectsAllOnClick(alreadyEditing: isFocused),
              window?.makeFirstResponder(self) == true else {
            super.mouseDown(with: event)
            return
        }
        currentEditor()?.selectAll(nil)
        // Safety net: select again once this click's mouse-up has been handled.
        if let old = mouseUpMonitor { NSEvent.removeMonitor(old) }
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            DispatchQueue.main.async { self?.currentEditor()?.selectAll(nil) }
            if let monitor = self?.mouseUpMonitor { NSEvent.removeMonitor(monitor) }
            self?.mouseUpMonitor = nil
            return event
        }
    }

}
