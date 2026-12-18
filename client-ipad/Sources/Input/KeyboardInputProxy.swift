import SwiftUI
import UIKit

struct KeyboardInputProxy: UIViewRepresentable {
    @Binding var isPresented: Bool
    let onInsertText: (String) -> Void
    let onDeleteBackward: () -> Void
    let onSpecialKey: (UInt16) -> Void

    @MainActor
    final class Coordinator {
        var parent: KeyboardInputProxy

        init(parent: KeyboardInputProxy) {
            self.parent = parent
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> HiddenKeyInputView {
        let view = HiddenKeyInputView()
        let coordinator = context.coordinator
        view.onInsertText = onInsertText
        view.onDeleteBackward = onDeleteBackward
        view.onSpecialKey = onSpecialKey
        view.onDidResignFirstResponder = { [weak coordinator] in
            Task { @MainActor in
                if coordinator?.parent.isPresented == true {
                    coordinator?.parent.isPresented = false
                }
            }
        }
        return view
    }

    func updateUIView(_ uiView: HiddenKeyInputView, context: Context) {
        context.coordinator.parent = self
        uiView.onInsertText = onInsertText
        uiView.onDeleteBackward = onDeleteBackward
        uiView.onSpecialKey = onSpecialKey

        if isPresented && !uiView.isFirstResponder {
            Task { @MainActor in
                _ = uiView.becomeFirstResponder()
            }
        } else if !isPresented && uiView.isFirstResponder {
            Task { @MainActor in
                _ = uiView.resignFirstResponder()
            }
        }
    }
}

@MainActor
final class HiddenKeyInputView: UIView, UIKeyInput {
    var onInsertText: ((String) -> Void)?
    var onDeleteBackward: (() -> Void)?
    var onSpecialKey: ((UInt16) -> Void)?
    var onDidResignFirstResponder: (() -> Void)?

    // Keep Backspace enabled even when typing into an already-focused Windows text box.
    var hasText: Bool { true }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark

    private lazy var accessoryToolbar: UIToolbar = {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 44))
        bar.barStyle = .black
        bar.isTranslucent = true

        let escButton = UIBarButtonItem(
            title: "Esc",
            style: .plain,
            target: self,
            action: #selector(handleEsc)
        )
        let tabButton = UIBarButtonItem(
            title: "Tab",
            style: .plain,
            target: self,
            action: #selector(handleTab)
        )
        let spacer = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)
        let closeButton = UIBarButtonItem(
            title: "Close Keyboard",
            style: .done,
            target: self,
            action: #selector(handleClose)
        )
        closeButton.tintColor = .systemRed
        bar.items = [escButton, tabButton, spacer, closeButton]
        bar.sizeToFit()
        return bar
    }()

    override var canBecomeFirstResponder: Bool { true }

    override var inputAccessoryView: UIView? { accessoryToolbar }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onDidResignFirstResponder?()
        }
        return resigned
    }

    func insertText(_ text: String) {
        onInsertText?(text)
    }

    func deleteBackward() {
        onDeleteBackward?()
    }

    @objc private func handleEsc() {
        onSpecialKey?(0x1B) // VK_ESCAPE
    }

    @objc private func handleTab() {
        onSpecialKey?(0x09) // VK_TAB
    }

    @objc private func handleClose() {
        _ = resignFirstResponder()
    }
}
