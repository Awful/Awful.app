//  String+Tests.swift
//
//  Copyright 2026 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

@testable import AwfulExtensions
import XCTest

final class String_Tests: XCTestCase {
    func testReplacingSmartQuotes() {
        XCTAssertEqual("\u{2018}hi\u{2019}".replacingSmartPunctuation(), "'hi'")
        XCTAssertEqual("\u{201A}\u{201B}\u{2032}".replacingSmartPunctuation(), "'''")
        XCTAssertEqual("\u{201C}hi\u{201D}".replacingSmartPunctuation(), "\"hi\"")
        XCTAssertEqual("\u{201E}\u{201F}\u{2033}".replacingSmartPunctuation(), "\"\"\"")
    }

    func testReplacingDashesAndEllipsis() {
        XCTAssertEqual("1\u{2013}2".replacingSmartPunctuation(), "1-2")
        XCTAssertEqual("wait\u{2014}what".replacingSmartPunctuation(), "wait--what")
        XCTAssertEqual("hmm\u{2026}".replacingSmartPunctuation(), "hmm...")
    }

    func testReplacingMixedText() {
        XCTAssertEqual(
            "\u{2018}Hi\u{2019} \u{201C}there\u{201D} \u{2014} wait\u{2026}".replacingSmartPunctuation(),
            "'Hi' \"there\" -- wait..."
        )
    }

    func testReplacingLeavesOtherTextAlone() {
        XCTAssertEqual("".replacingSmartPunctuation(), "")
        XCTAssertEqual("It's \"fine\" -- ok...".replacingSmartPunctuation(), "It's \"fine\" -- ok...")
        XCTAssertEqual("Café 🙂 naïve ™".replacingSmartPunctuation(), "Café 🙂 naïve ™")
        XCTAssertEqual("Café\u{2019}s 🙂".replacingSmartPunctuation(), "Café's 🙂")
    }
}
