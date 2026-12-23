import SwiftUI
import UniformTypeIdentifiers

/// A plain-text editor preserves IME composition and the standard macOS editing shortcuts.
struct MessageEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var focus: Int
    var maximumHeight: CGFloat
    var editable: Bool
    var submit: () -> Void
    var attach: ([URL]) -> Void
    var pasteImage: (Data) -> Void

    final class Editor: NSTextView {
        var submit: (() -> Void)?
        var attach: (([URL]) -> Void)?
        var pasteImage: ((Data) -> Void)?
        var wantsFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            wantsFocus = true
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(becomeActive),
                                                       name: NSWindow.didBecomeKeyNotification, object: window)
                becomeActive()
            }
        }

        @objc func becomeActive() {
            guard wantsFocus, window?.isKeyWindow == true, isEditable else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsFocus, self.window?.isKeyWindow == true, self.isEditable else { return }
                self.wantsFocus = false
                self.window?.makeFirstResponder(self)
            }
        }

        var pasteboard: NSPasteboard = .general
        private static let imageTypes: [NSPasteboard.PasteboardType] = {
            let identifiers = CGImageSourceCopyTypeIdentifiers() as? [String] ?? []
            return [.png] + identifiers.compactMap { identifier in
                guard let type = UTType(identifier), type.conforms(to: .image),
                      type != .png, type != .tiff else { return nil }
                return NSPasteboard.PasteboardType(identifier)
            } + [.tiff]
        }()

        // Plain NSTextView disables Paste for image-only clipboards before dispatching ⌘V.
        override func validateMenuItem(_ item: NSMenuItem) -> Bool {
            if item.action == #selector(paste(_:)), isEditable,
               pasteboard.availableType(from: Self.imageTypes + [.fileURL]) != nil { return true }
            return super.validateMenuItem(item)
        }

        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .control,
               (event.charactersIgnoringModifiers == "v" || event.keyCode == 9), isEditable, !hasMarkedText() {
                if !event.isARepeat { paste(self) }
                return
            }
            if (event.keyCode == 36 || event.keyCode == 76) && !hasMarkedText() {
                if event.modifierFlags.intersection([.option, .shift]).isEmpty {
                    if !event.isARepeat { submit?() }
                } else { insertNewlineIgnoringFieldEditor(self) }
            } else { super.keyDown(with: event) }
        }

        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            if let files = pasteboard.readObjects(forClasses: [NSURL.self],
                     options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
                attach?(files)
            } else if let type = pasteboard.availableType(from: Self.imageTypes), let image = pasteboard.data(forType: type) {
                pasteImage?(image)
            } else { pasteAsPlainText(sender) }
        }

        override func setFrameSize(_ newSize: NSSize) {
            var size = newSize
            if let width = enclosingScrollView?.contentSize.width, width > 0 { size.width = width }
            let changed = size.width != frame.width
            super.setFrameSize(size)
            if changed { (delegate as? Coordinator)?.measure(self) }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: MessageEditor
        var token: Int?
        init(_ owner: MessageEditor) { self.owner = owner }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? Editor else { return }
            owner.text = editor.string
            measure(editor)
        }

        func measure(_ editor: Editor) {
            guard editor.bounds.width > 0 else { return }
            DispatchQueue.main.async { [weak self, weak editor] in
                guard let self, let editor, let layout = editor.layoutManager, let container = editor.textContainer else { return }
                layout.ensureLayout(for: container)
                let bottom = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
                let height = min(self.owner.maximumHeight, max(23, ceil(bottom) + editor.textContainerInset.height * 2))
                if self.owner.height != height { self.owner.height = height }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let frame = NSRect(x: 0, y: 0, width: 280, height: 23)
        let view = NSScrollView(frame: frame)
        view.borderType = .noBorder
        view.drawsBackground = false
        view.hasVerticalScroller = true
        view.autohidesScrollers = true
        view.scrollerStyle = .overlay
        let editor = Editor(frame: frame)
        editor.minSize = .init(width: 0, height: 23)
        editor.maxSize = .init(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = .width
        editor.textContainer?.containerSize = .init(width: frame.width, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = .init(width: 0, height: 2)
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.font = .systemFont(ofSize: 15)
        editor.textColor = .labelColor
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.delegate = context.coordinator
        editor.setAccessibilityLabel("Сообщение")
        editor.setAccessibilityIdentifier("Composer")
        view.documentView = editor
        return view
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        context.coordinator.owner = self
        editor.submit = submit
        editor.attach = attach
        editor.pasteImage = pasteImage
        editor.isEditable = editable
        if editor.string != text && !editor.hasMarkedText() {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            editor.scrollRangeToVisible(editor.selectedRange())
            if text.isEmpty { editor.undoManager?.removeAllActions(withTarget: editor) }
            context.coordinator.measure(editor)
        }
        if context.coordinator.token != focus {
            context.coordinator.token = focus
            editor.wantsFocus = true
        }
        if editor.wantsFocus { editor.becomeActive() }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let editor = scroll.documentView as? Editor else { return }
        editor.delegate = nil
        editor.submit = nil
        editor.attach = nil
        editor.pasteImage = nil
    }
}
