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
}
