import XCTest
import AppKit
@testable import Pathfinder

@MainActor
final class AddressFocusTests: XCTestCase {
    func testWebViewMayTakeFocusWhenAddressIsNotBeingEdited() {
        XCTAssertTrue(AddressFocus.webViewMayTakeFocus(addressEditing: false, event: nil))
        XCTAssertTrue(AddressFocus.webViewMayTakeFocus(addressEditing: false, event: .applicationDefined))
    }

    func testWebViewCannotStealFocusFromAddressBarOnItsOwn() {
        XCTAssertFalse(AddressFocus.webViewMayTakeFocus(addressEditing: true, event: nil))
        XCTAssertFalse(AddressFocus.webViewMayTakeFocus(addressEditing: true, event: .applicationDefined))
        XCTAssertFalse(AddressFocus.webViewMayTakeFocus(addressEditing: true, event: .mouseMoved))
    }

    func testWebViewTakesFocusWhenThePersonClicksOrTypesTab() {
        XCTAssertTrue(AddressFocus.webViewMayTakeFocus(addressEditing: true, event: .leftMouseDown))
        XCTAssertTrue(AddressFocus.webViewMayTakeFocus(addressEditing: true, event: .rightMouseDown))
        XCTAssertTrue(AddressFocus.webViewMayTakeFocus(addressEditing: true, event: .keyDown))
    }

    func testFirstClickSelectsAllButLaterClicksDoNot() {
        XCTAssertTrue(AddressFocus.selectsAllOnClick(alreadyEditing: false))
        XCTAssertFalse(AddressFocus.selectsAllOnClick(alreadyEditing: true))
    }

    func testInitialFocusOnlyForAnEmptyTabNotAlreadyFocused() {
        XCTAssertTrue(AddressFocus.shouldGiveInitialFocus(hasPage: false, alreadyFocused: false))
        XCTAssertFalse(AddressFocus.shouldGiveInitialFocus(hasPage: true, alreadyFocused: false))
        XCTAssertFalse(AddressFocus.shouldGiveInitialFocus(hasPage: false, alreadyFocused: true))
    }

    func testInitialDelayIsWithinTheAgreedRange() {
        XCTAssertGreaterThanOrEqual(AddressFocus.initialDelay, .milliseconds(150))
        XCTAssertLessThanOrEqual(AddressFocus.initialDelay, .milliseconds(250))
    }

    /// The field selects the whole address when it gets focus, and reports the focus change.
    func testFieldSelectsAllWhenFocused() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let field = AddressTextField(frame: NSRect(x: 10, y: 10, width: 300, height: 24))
        field.isEditable = true
        field.stringValue = "https://example.com/page"
        window.contentView?.addSubview(field)
        var changes: [Bool] = []
        field.onFocusChange = { changes.append($0) }

        XCTAssertTrue(window.makeFirstResponder(field))
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(field.isFocused)
        XCTAssertEqual(changes, [true])
        XCTAssertEqual(field.currentEditor()?.selectedRange, NSRange(location: 0, length: field.stringValue.count))
    }

    func testPageWebViewRefusesFocusWhileAddressIsEditedWithoutAnEvent() {
        let view = PageWebView(frame: .zero, configuration: .init())
        view.isAddressEditing = { true }
        XCTAssertFalse(view.becomeFirstResponder())
        view.isAddressEditing = { false }
        XCTAssertTrue(view.becomeFirstResponder())
    }

    private func click(_ type: NSEvent.EventType, in window: NSWindow, at point: NSPoint, count: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
    }

    /// AppKit makes the field first responder and then delivers the mouse-down in the same run loop turn. That click
    /// must leave the whole address selected, also after the turn, and must not be handed to NSTextField's own
    /// tracking (which put the insertion point back at the pointer and dropped the selection).
    func testClickThatGivesFocusKeepsTheWholeAddressSelected() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let field = AddressTextField(frame: NSRect(x: 10, y: 10, width: 300, height: 24))
        field.isEditable = true
        field.stringValue = "https://example.com/page"
        window.contentView?.addSubview(field)
        let point = field.convert(NSPoint(x: 150, y: 12), to: nil)
        let full = NSRange(location: 0, length: field.stringValue.count)

        XCTAssertTrue(window.makeFirstResponder(field))   // what the window does first
        field.mouseDown(with: click(.leftMouseDown, in: window, at: point))
        XCTAssertEqual(field.currentEditor()?.selectedRange, full)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(field.isFocused)
        XCTAssertEqual(field.currentEditor()?.selectedRange, full)
    }
}
