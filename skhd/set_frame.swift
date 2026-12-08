// Move and resize one window through Accessibility. Built and run by wm.sh's
// wm_set_frame: a compiled call takes milliseconds where AppleScript through
// System Events took ~200 ms.
//
// usage: set_frame <pid> <window-number> <x> <y> <width> <height> [command...]
//
// The window number is the window server's id (OmniWM's `window-id` field);
// coordinates have their origin at the top left of the main display.
//
// With a command (one that makes OmniWM move the window, like showing it or
// making it float), this runs the command first and places the window once
// OmniWM is done moving it: OmniWM moves windows after its commands return and
// sends no event when it's done, so this watches the window itself and goes
// once it has held still for a moment.

import ApplicationServices
import Foundation

// Private but long-stable: the window server id behind an Accessibility window.
// Accessibility has no public way to look a window up by it.
@_silgen_name("_AXUIElementGetWindow")
func axWindowNumber(_ element: AXUIElement, _ number: UnsafeMutablePointer<CGWindowID>) -> AXError

let settle = 0.05 // OmniWM can move a window and then resize it ~25 ms later
let noMoveLimit = 0.5 // in case the command doesn't move the window after all

let argv = Array(CommandLine.arguments.dropFirst())
let numbers = argv.prefix(6).compactMap { Double($0) }
guard numbers.count == 6 else {
    fputs("usage: set_frame <pid> <window-number> <x> <y> <width> <height> [command...]\n", stderr)
    exit(2)
}
let command = Array(argv.dropFirst(6))
let pid = pid_t(numbers[0])
let number = CGWindowID(numbers[1])
var origin = CGPoint(x: numbers[2], y: numbers[3])
var size = CGSize(width: numbers[4], height: numbers[5])

let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 1) // don't hang on an app that's stuck
var value: CFTypeRef?
guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
      let windows = value as? [AXUIElement],
      let window = windows.first(where: { element in
          var n: CGWindowID = 0
          return axWindowNumber(element, &n) == .success && n == number
      })
else {
    fputs("set_frame: no window \(number) in process \(pid)\n", stderr)
    exit(1)
}

var lastMove: CFAbsoluteTime? // set by the observer (a C callback, so a global)

if !command.isEmpty {
    // Watch before running the command, so no move is missed.
    var observer: AXObserver?
    AXObserverCreate(pid, { _, _, _, _ in lastMove = CFAbsoluteTimeGetCurrent() }, &observer)
    if let observer {
        AXObserverAddNotification(observer, window, kAXMovedNotification as CFString, nil)
        AXObserverAddNotification(observer, window, kAXResizedNotification as CFString, nil)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = command
    process.standardOutput = FileHandle.nullDevice
    do { try process.run() } catch {
        fputs("set_frame: can't run \(command[0]): \(error)\n", stderr)
        exit(1)
    }
    process.waitUntilExit()

    let start = CFAbsoluteTimeGetCurrent()
    while true {
        let deadline = lastMove.map { $0 + settle } ?? start + noMoveLimit
        let remaining = deadline - CFAbsoluteTimeGetCurrent()
        if remaining <= 0 { break }
        CFRunLoopRunInMode(.defaultMode, remaining, true) // returns on each notification
    }
}

func set(_ attribute: String, _ type: AXValueType, _ pointer: UnsafeRawPointer) {
    if let axValue = AXValueCreate(type, pointer) {
        AXUIElementSetAttributeValue(window, attribute as CFString, axValue)
    }
}

// Move before resizing, since some apps cut a resize short where it would run
// off the screen; then move again in case the resize shifted it.
set(kAXPositionAttribute, .cgPoint, &origin)
set(kAXSizeAttribute, .cgSize, &size)
set(kAXPositionAttribute, .cgPoint, &origin)
