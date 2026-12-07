import AppKit
import SwiftUI

/// A key that acts on a whole screen or window: S for "Same video", Space for play and pause.
struct KeyCommand {
    enum Key: Equatable {
        case character(String)
        case left
        case right
        case up
        case down
        case space

        /// The key of a key-down event, or nil for a key that no screen uses.
        init?(keyCode: UInt16, characters: String?) {
            switch keyCode {
            case 123: self = .left
            case 124: self = .right
            case 125: self = .down
            case 126: self = .up
            case 49: self = .space
            default:
                guard let characters, characters.count == 1, let scalar = characters.unicodeScalars.first,
                      CharacterSet.alphanumerics.contains(scalar) else { return nil }
                self = .character(characters.lowercased())
            }
        }

        /// For `--press`: the name used on the command line.
        init?(name: String) {
            switch name.lowercased() {
            case "left": self = .left
            case "right": self = .right
            case "up": self = .up
            case "down": self = .down
            case "space": self = .space
            case let other where other.count == 1: self = .character(other)
            default: return nil
            }
        }

        var keyCode: UInt16 {
            switch self {
            case .left: return 123
            case .right: return 124
            case .down: return 125
            case .up: return 126
            case .space: return 49
            case .character(let text):
                // Only the letters the app uses need a real code; the rest are matched by character.
                switch text {
                case "s": return 1
                case "d": return 2
                default: return 0
                }
            }
        }

        var characters: String {
            switch self {
            case .left: return "\u{F702}"
            case .right: return "\u{F703}"
            case .up: return "\u{F700}"
            case .down: return "\u{F701}"
            case .space: return " "
            case .character(let text): return text
            }
        }
    }

    var key: Key
    var action: () -> Void

    init(_ key: Key, action: @escaping () -> Void) {
        self.key = key
        self.action = action
    }
}

extension View {
    /// Keys that act on this screen whichever control has the keyboard focus.
    ///
    /// A button's own keyboard shortcut only fires when nothing else takes the key first, and the
    /// sidebar list takes letters (to select by typing) and arrows. These commands are read from the
    /// window's key-down events before any control sees them. They stand back while a text field is
    /// being edited, while a sheet is open, and for keys pressed with Command, Control or Option.
    func keyCommands(_ commands: [KeyCommand]) -> some View {
        background(KeyCommandCatcher(commands: commands).frame(width: 0, height: 0))
    }
}

private struct KeyCommandCatcher: NSViewRepresentable {
    var commands: [KeyCommand]

    func makeNSView(context: Context) -> KeyCatcherView {
        let view = KeyCatcherView()
        view.commands = commands
        return view
    }

    func updateNSView(_ view: KeyCatcherView, context: Context) {
        view.commands = commands
    }

    static func dismantleNSView(_ view: KeyCatcherView, coordinator: ()) {
        view.stop()
    }
}

final class KeyCatcherView: NSView {
    var commands: [KeyCommand] = []
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() } else { start() }
    }

    private func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// True when the event was one of this screen's keys and has been acted on.
    private func handle(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil else { return false }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        // Typing in a text field is typing.
        if let text = window.firstResponder as? NSText, text.isEditable { return false }
        guard let key = KeyCommand.Key(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers),
              let command = commands.first(where: { $0.key == key }) else { return false }
        command.action()
        return true
    }
}

/// For smoke tests (`--press`): key presses as the window would get them from the keyboard.
@MainActor
enum KeyPresser {
    static func press(_ names: [String], in window: NSWindow) async {
        for name in names {
            guard let key = KeyCommand.Key(name: name) else { continue }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: key.characters,
                                                charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.keyCode) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
            try? await Task.sleep(for: .milliseconds(900))
        }
    }
}
