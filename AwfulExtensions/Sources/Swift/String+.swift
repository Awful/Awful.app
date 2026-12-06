//  String+.swift
//
//  Copyright 2015 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

import Foundation

// MARK: Collapsing whitespace

public extension String {
    /// Replaces all consecutive runs of whitespace (regex `\s`) with a single space.
    mutating func collapseWhitespace() {
        self = collapseWhitespaceRegex.stringByReplacingMatches(
            in: self,
            range: NSRange(startIndex..., in: self),
            withTemplate: " "
        )
    }

    /// Returns a copy of the string with all consecutive runs of whitespace (regex `\s`) replaced by a single space.
    func collapsingWhitespace() -> String {
        var collapsed = self
        collapsed.collapseWhitespace()
        return collapsed
    }
}

private let collapseWhitespaceRegex = try! NSRegularExpression(pattern: "\\s+")

// MARK: Smart punctuation

public extension String {
    /**
     Returns a copy of the string with typographic ("smart") punctuation replaced by plain ASCII equivalents.

     Curly quotes and primes become straight quotes, an en dash becomes `-`, an em dash becomes `--` (undoing what iOS does to a typed `--`), and an ellipsis becomes `...`. Other characters are left alone.
     */
    func replacingSmartPunctuation() -> String {
        var result = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            if let replacement = smartPunctuationReplacements[scalar] {
                result.append(contentsOf: replacement.unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }
}

private let smartPunctuationReplacements: [Unicode.Scalar: String] = [
    "\u{2018}": "'", // ‘ left single quotation mark
    "\u{2019}": "'", // ’ right single quotation mark
    "\u{201A}": "'", // ‚ single low-9 quotation mark
    "\u{201B}": "'", // ‛ single high-reversed-9 quotation mark
    "\u{2032}": "'", // ′ prime
    "\u{201C}": "\"", // “ left double quotation mark
    "\u{201D}": "\"", // ” right double quotation mark
    "\u{201E}": "\"", // „ double low-9 quotation mark
    "\u{201F}": "\"", // ‟ double high-reversed-9 quotation mark
    "\u{2033}": "\"", // ″ double prime
    "\u{2013}": "-", // – en dash
    "\u{2014}": "--", // — em dash
    "\u{2026}": "...", // … horizontal ellipsis
]
