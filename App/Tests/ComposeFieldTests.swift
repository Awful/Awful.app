//  ComposeFieldTests.swift
//
//  Copyright 2026 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

@testable import Awful
import UIKit
import XCTest

final class ComposeFieldTests: XCTestCase {

    private var field: ComposeField!
    private var window: UIWindow!
    private var editingChangedCount = 0

    override func setUp() {
        super.setUp()
        field = ComposeField(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        field.convertsSmartPunctuation = true
        field.textField.addTarget(self, action: #selector(textFieldEditingChanged), for: .editingChanged)
        editingChangedCount = 0
    }

    override func tearDown() {
        window?.isHidden = true
        window = nil
        field = nil
        super.tearDown()
    }

    @objc private func textFieldEditingChanged() {
        editingChangedCount += 1
    }

    private func beginEditing() {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.addSubview(field)
        window.makeKeyAndVisible()
        XCTAssertTrue(field.textField.becomeFirstResponder())
    }

    private var cursorOffset: Int? {
        field.textField.selectedTextRange.map {
            field.textField.offset(from: field.textField.beginningOfDocument, to: $0.start)
        }
    }

    func testSettingTextConvertsSmartPunctuation() {
        field.textField.text = "\u{2018}Hi\u{2019} \u{2014} there\u{2026}"

        XCTAssertEqual(field.textField.text, "'Hi' -- there...")
    }

    func testEnablingConvertsExistingText() {
        let field = ComposeField(frame: .zero)
        field.textField.text = "it\u{2019}s"

        field.convertsSmartPunctuation = true

        XCTAssertEqual(field.textField.text, "it's")
    }

    func testDisabledLeavesSmartPunctuationAlone() {
        let field = ComposeField(frame: .zero)

        field.textField.text = "it\u{2019}s"

        XCTAssertEqual(field.textField.text, "it\u{2019}s")
        XCTAssertNil(field.textField.delegate)
    }

    func testEnablingTurnsOffKeyboardSmartPunctuation() {
        XCTAssertEqual(field.textField.smartQuotesType, .no)
        XCTAssertEqual(field.textField.smartDashesType, .no)
    }

    /// Makes the delegate call the keyboard makes for typed text (`insertText(_:)` doesn't consult the delegate).
    @discardableResult
    private func type(_ string: String, at offset: Int) -> Bool {
        let textField = field.textField
        let position = textField.position(from: textField.beginningOfDocument, offset: offset)!
        textField.selectedTextRange = textField.textRange(from: position, to: position)
        let shouldChange = textField.delegate!.textField!(
            textField,
            shouldChangeCharactersIn: NSRange(location: offset, length: 0),
            replacementString: string
        )
        if shouldChange {
            textField.insertText(string)
        }
        return shouldChange
    }

    func testTypedSmartPunctuationIsConvertedWithCursorAfterIt() {
        beginEditing()
        field.textField.text = "ab"

        XCTAssertFalse(type("\u{2014}", at: 1))

        XCTAssertEqual(field.textField.text, "a--b")
        XCTAssertEqual(cursorOffset, 3)
        XCTAssertEqual(editingChangedCount, 1)
    }

    func testTypedPlainTextIsLeftToTheTextField() {
        beginEditing()
        field.textField.text = "ab"

        XCTAssertTrue(type("'", at: 1))

        XCTAssertEqual(field.textField.text, "a'b")
        XCTAssertEqual(cursorOffset, 2)
    }
}
