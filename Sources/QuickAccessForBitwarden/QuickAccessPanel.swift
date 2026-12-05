import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A borderless floating panel that can be resized by its edges, down to a minimum size.
///
/// Showing it activates the app: window managers and assistive apps act on the focused window of
/// the frontmost app, and only then can they move, resize and describe the panel like any other
/// window. It is still a non-activating panel, because macOS can decline the activation: after
/// the desktop app's Touch ID prompt, the system returns activation to the app that was in front
/// before the panel opened, and only a non-activating panel takes the keyboard while its app is
/// inactive.
private final class FloatingPanel: NSPanel {
    init(contentSize: CGSize, minimumSize: CGSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
        minSize = minimumSize
        // A borderless window shows no title; this is the name other apps list it under.
        title = "Quick Access for Bitwarden"
    }

    // Borderless windows refuse the keyboard focus unless told otherwise.
    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        true
    }

    // A non-activating panel reports the subrole of a system dialog, which Rectangle does not
    // resize and yabai does not manage. The subrole of an ordinary panel avoids both.
    override func accessibilitySubrole() -> NSAccessibility.Subrole? {
        .dialog
    }
}

/// Where the panel opens on a screen.
enum PanelPlacement {
    /// - Parameters:
    ///   - panelSize: The size the user gave the panel.
    ///   - visibleFrame: The part of the screen outside the menu bar and the Dock.
    /// - Returns: The panel's frame: horizontally centered with its top edge in the upper third,
    ///   where Spotlight-style panels sit, and shrunk to fit a screen that is smaller than it.
    static func frame(forPanelOfSize panelSize: CGSize, in visibleFrame: CGRect) -> CGRect {
        let fittedSize = CGSize(
            width: min(panelSize.width, visibleFrame.width),
            height: min(panelSize.height, visibleFrame.height)
        )
        let topEdgeY = visibleFrame.minY + visibleFrame.height * 0.72
        // A panel too tall to hang from the upper third rests on the bottom of the screen instead.
        let originY = max(visibleFrame.minY, topEdgeY - fittedSize.height)
        return CGRect(
            x: visibleFrame.midX - fittedSize.width / 2,
            y: originY,
            width: fittedSize.width,
            height: fittedSize.height
        )
    }
}

/// Shows and hides the quick access panel and turns key presses into commands of the model.
@MainActor
final class QuickAccessPanelController: NSObject, NSWindowDelegate {
    private let model: QuickAccessModel
    /// The defaults key of the size the user gave the panel. Its position is not kept: every
    /// showing places the panel anew.
    private static let panelSizeDefaultsKey = "panelSize"

    private let panel = FloatingPanel(
        contentSize: QuickAccessView.defaultPanelSize,
        minimumSize: QuickAccessView.minimumPanelSize
    )
    private var keyDownMonitor: Any?
    /// The size the user gave the panel, by its edges or through a window manager. The panel is
    /// smaller while it is on a display that this size does not fit.
    private var chosenPanelSize: CGSize
    /// Set while the panel is being placed, so that shrinking it to fit a display is not taken for
    /// a size the user chose.
    private var isPlacingPanel = false

    init(model: QuickAccessModel) {
        self.model = model
        chosenPanelSize = Self.loadChosenPanelSize() ?? QuickAccessView.defaultPanelSize
        super.init()

        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = QuickAccessView.cornerRadius
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true

        let hostingView = NSHostingView(rootView: QuickAccessView(model: model))
        // The panel's size is the user's to choose; the content adapts to it, not the reverse.
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: background.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])

        panel.contentView = background
        panel.delegate = self
        model.dismissPanel = { [weak self] in
            self?.hide()
        }
        model.returnKeyboardFocusToPanel = { [weak self] in
            guard let self, self.panel.isVisible else {
                return
            }
            NSApp.activate()
            self.panel.makeKeyAndOrderFront(nil)
        }
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] keyDownEvent in
            guard let self, keyDownEvent.window === self.panel else {
                return keyDownEvent
            }
            // Returning nil consumes the event, so that the search field does not handle it too.
            return self.handle(keyDownEvent) ? nil : keyDownEvent
        }
    }

    func toggle() {
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        // Read before the panel opens: this is the app the user summoned the panel from.
        model.prepareForShowing(frontmostAppName: NSWorkspace.shared.frontmostApplication?.localizedName)
        // A panel that is already open stays where it is, also when the user has moved it, unless
        // its display was disconnected: a borderless window is not moved back into view by the
        // system.
        if !panel.isVisible || !isPanelOnAConnectedScreen {
            placeOnScreenWithPointer()
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)

        if !model.session.isUnlocked {
            Task {
                await model.unlock()
            }
        }
    }

    func hide() {
        panel.orderOut(nil)
        // Hiding the app hands the keyboard back to the app the panel was opened from.
        NSApp.hide(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        // Clicking elsewhere closes the panel. While unlocking, the Touch ID prompt is what took
        // the focus, and the panel has to stay to show the result.
        if case .unlocking = model.session.state {
            return
        }
        hide()
    }

    func windowDidResize(_ notification: Notification) {
        guard !isPlacingPanel else {
            return
        }
        chosenPanelSize = panel.frame.size
        UserDefaults.standard.set(
            ["width": Double(chosenPanelSize.width), "height": Double(chosenPanelSize.height)],
            forKey: Self.panelSizeDefaultsKey
        )
    }

    /// - Returns: The stored size, or nil when there is none or it is not one the panel can have.
    private static func loadChosenPanelSize() -> CGSize? {
        let storedSize = UserDefaults.standard.dictionary(forKey: panelSizeDefaultsKey) as? [String: Double]
        guard let width = storedSize?["width"], let height = storedSize?["height"],
            width >= QuickAccessView.minimumPanelSize.width, height >= QuickAccessView.minimumPanelSize.height
        else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    private var isPanelOnAConnectedScreen: Bool {
        let panelCenter = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        return NSScreen.screens.contains { $0.frame.contains(panelCenter) }
    }

    /// The display with the pointer is taken as the one the user works on.
    private func placeOnScreenWithPointer() {
        let pointerLocation = NSEvent.mouseLocation
        let screenWithPointer = NSScreen.screens.first { NSMouseInRect(pointerLocation, $0.frame, false) }
        guard let visibleFrame = (screenWithPointer ?? NSScreen.main)?.visibleFrame else {
            return
        }
        isPlacingPanel = true
        defer {
            isPlacingPanel = false
        }
        panel.setFrame(PanelPlacement.frame(forPanelOfSize: chosenPanelSize, in: visibleFrame), display: false)
    }

    /// Inside the query the right arrow moves the caret, as the left arrow does; only at its
    /// end is it free to open the actions of the selected item.
    private var isCaretAtEndOfQuery: Bool {
        guard let queryEditor = panel.firstResponder as? NSTextView else {
            return true
        }
        let selection = queryEditor.selectedRange()
        return selection.length == 0 && selection.location == (queryEditor.string as NSString).length
    }

    /// - Returns: Whether the key press was a command of the panel.
    private func handle(_ keyDownEvent: NSEvent) -> Bool {
        let modifiers = keyDownEvent.modifierFlags.intersection([.command, .option, .shift, .control])
        let isLetterC = keyDownEvent.charactersIgnoringModifiers?.lowercased() == "c"

        switch (Int(keyDownEvent.keyCode), modifiers) {
        case (kVK_DownArrow, []):
            model.moveSelection(by: 1)
        case (kVK_UpArrow, []):
            model.moveSelection(by: -1)
        case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []):
            model.activateSelection()
        case (kVK_Return, [.option]):
            model.openWebsite()
        case (kVK_RightArrow, []) where isCaretAtEndOfQuery:
            model.showActionsOfSelectedItem()
        case (kVK_LeftArrow, []) where model.mode != .items:
            model.showItems()
        case (kVK_Escape, []):
            model.stepBack()
        case (_, [.command]) where isLetterC:
            model.copyPrimaryField()
        case (_, [.command, .shift]) where isLetterC:
            model.copyPassword()
        case (_, [.command, .option]) where isLetterC:
            model.copyOneTimeCode()
        default:
            // Typing belongs to the search field, which is hidden but still focused while the
            // actions of an item are shown; there, every other key press is swallowed.
            return model.mode != .items
        }
        return true
    }
}
