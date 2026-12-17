import Foundation
import AppKit
import CoreGraphics

final class KeyInterceptor {
    static let shared = KeyInterceptor()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventTapThread: Thread?
    private var commandDown = false
    private let debug = ProcessInfo.processInfo.environment["TPG_DEBUG"] != nil

    private let stateLock = NSLock()
    private var _isPanelActive: Bool = false
    var isPanelActive: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isPanelActive }
        set { stateLock.lock(); defer { stateLock.unlock() }; _isPanelActive = newValue }
    }

    func notifyPanelShown() {
        isPanelActive = true
    }

    func notifyPanelDismissed() {
        isPanelActive = false
    }

    func start() {
        let thread = Thread { [weak self] in
            guard let self = self else { return }

            let mask = CGEventMask(
                (CGEventMask(1) << CGEventType.keyDown.rawValue) |
                (CGEventMask(1) << CGEventType.keyUp.rawValue) |
                (CGEventMask(1) << CGEventType.flagsChanged.rawValue) |
                (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
            )

            // Try HID event tap first to intercept Cmd+Tab before macOS Dock, with fallback to Session tap
            let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: keyCallback, userInfo: nil)
                ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: keyCallback, userInfo: nil)

            guard let validTap = tap else {
                NSLog("TrackpadGestures: failed to create key/event interceptor — check Input Monitoring permission")
                return
            }

            self.eventTap = validTap
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, validTap, 0)
            self.runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: validTap, enable: true)
            CFRunLoopRun()
        }
        thread.qualityOfService = .userInteractive
        thread.name = "KeyInterceptorEventTapThread"
        self.eventTapThread = thread
        thread.start()
    }

    fileprivate func handleCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if debug { NSLog("TPG key: event tap was disabled by the system (%@), re-enabling", type == .tapDisabledByTimeout ? "timeout" : "user input") }
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        if type == .scrollWheel {
            if GestureEngine.shared.shouldSuppressScroll {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let cmd = flags.contains(.maskCommand)

        switch type {
        case .flagsChanged:
            if commandDown && !cmd && isPanelActive {
                isPanelActive = false
                DispatchQueue.main.async {
                    SwitcherPanel.shared.commit()
                }
            }
            if cmd && !commandDown { WindowEngine.shared.requestRefresh(minInterval: 1.0) }  // warm the cache before Tab
            commandDown = cmd

        case .keyDown:
            // Intercept Cmd+Tab (KeyCode 48)
            if cmd && code == 48 {
                if debug { NSLog("TPG key: Cmd+Tab seen by the event tap") }
                isPanelActive = true
                let dir = flags.contains(.maskShift) ? -1 : 1
                DispatchQueue.main.async {
                    SwitcherPanel.shared.step(direction: dir)
                }
                return nil
            }

            if isPanelActive {
                switch code {
                case 13 where cmd: // Cmd + W: Close selected window
                    DispatchQueue.main.async { SwitcherPanel.shared.closeSelectedWindow() }
                case 12 where cmd: // Cmd + Q: Quit selected app
                    DispatchQueue.main.async { SwitcherPanel.shared.quitSelectedApp() }
                case 123: // Left Arrow
                    DispatchQueue.main.async { SwitcherPanel.shared.stepGrid(rowDelta: 0, colDelta: -1) }
                case 124: // Right Arrow
                    DispatchQueue.main.async { SwitcherPanel.shared.stepGrid(rowDelta: 0, colDelta: 1) }
                case 126: // Up Arrow
                    DispatchQueue.main.async { SwitcherPanel.shared.stepGrid(rowDelta: -1, colDelta: 0) }
                case 125: // Down Arrow
                    DispatchQueue.main.async { SwitcherPanel.shared.stepGrid(rowDelta: 1, colDelta: 0) }
                case 53: // Escape
                    isPanelActive = false
                    DispatchQueue.main.async { SwitcherPanel.shared.dismiss() }
                case 36, 49: // Return or Space
                    isPanelActive = false
                    DispatchQueue.main.async { SwitcherPanel.shared.commit() }
                default:
                    return Unmanaged.passUnretained(event)
                }
                return nil
            }

        case .keyUp where (code == 0x37 || code == 0x36): // Left or Right Command
            commandDown = false
            if isPanelActive {
                isPanelActive = false
                DispatchQueue.main.async {
                    SwitcherPanel.shared.commit()
                }
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }
}

private func keyCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    // This thread never returns from CFRunLoopRun, so drain temporaries per event.
    autoreleasepool { KeyInterceptor.shared.handleCallback(type: type, event: event) }
}
