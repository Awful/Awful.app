//  ComposeField.swift
//
//  Copyright 2016 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

import AwfulExtensions
import AwfulTheming
import UIKit

final class ComposeField: UIView {
    let label = UILabel()
    private let composeTextField = ComposeTextField()
    var textField: UITextField { composeTextField }
    
    override init(frame: CGRect) {
        super.init(frame: frame)
        
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = UIFont.preferredFontForTextStyle(.body, sizeAdjustment: -0.5, weight: .medium)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(label)
        
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.font = UIFont.preferredFontForTextStyle(.body, sizeAdjustment: -0.5, weight: .regular)
        addSubview(textField)
        
        label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4).isActive = true
        textField.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8).isActive = true
        textField.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        
        topAnchor.constraint(equalTo: label.topAnchor).isActive = true
        label.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        topAnchor.constraint(equalTo: textField.topAnchor).isActive = true
        textField.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /**
     Whether typographic ("smart") punctuation, like curly quotes, is replaced with plain equivalents as it enters the field, whether typed, pasted, or set via `textField.text`.

     The Forums reject smart punctuation in thread titles. This works through the text field's delegate, so don't replace the delegate while this is on.
     */
    var convertsSmartPunctuation = false {
        didSet {
            textField.smartQuotesType = convertsSmartPunctuation ? .no : .default
            textField.smartDashesType = convertsSmartPunctuation ? .no : .default
            textField.delegate = convertsSmartPunctuation ? self : nil
            composeTextField.convertsSmartPunctuation = convertsSmartPunctuation
        }
    }
}

extension ComposeField: UITextFieldDelegate {
    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        let replacement = string.replacingSmartPunctuation()
        guard replacement != string,
              textField.markedTextRange == nil,
              let start = textField.position(from: textField.beginningOfDocument, offset: range.location),
              let end = textField.position(from: start, offset: range.length),
              let textRange = textField.textRange(from: start, to: end)
        else { return true }

        // Making the edit ourselves leaves the cursor after the inserted text, as the original edit would have.
        textField.replace(textRange, withText: replacement)
        return false
    }
}

/// Covers the ways into a text field that `ComposeField`'s delegate can't convert well.
private final class ComposeTextField: UITextField {
    var convertsSmartPunctuation = false {
        didSet {
            if convertsSmartPunctuation {
                text = super.text
            }
        }
    }

    override var text: String? {
        get { super.text }
        set { super.text = convertsSmartPunctuation ? newValue?.replacingSmartPunctuation() : newValue }
    }

    override func paste(_ sender: Any?) {
        // A paste the delegate turns down puts the cursor back where the paste began, so convert it here instead.
        guard convertsSmartPunctuation,
              let string = UIPasteboard.general.string
        else { return super.paste(sender) }
        let converted = string.replacingSmartPunctuation()
        guard converted != string else { return super.paste(sender) }
        insertText(converted)
    }
}
