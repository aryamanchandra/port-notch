import AppKit

setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.contains("--listen") { testServer() }
if CommandLine.arguments.contains("--selftest") { selfTest() }
if CommandLine.arguments.contains("--scan") { printScan() }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
