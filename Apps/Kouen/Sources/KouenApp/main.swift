import AppKit
import KouenCore

// A write to a peer that already closed (sleep helper, daemon socket, LSP stdin) would otherwise
// kill the app silently: SIGPIPE leaves no crash report.
ignoreSIGPIPE()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
