import AppKit
import Foundation

let activateNotification = Notification.Name("dev.abdus.apps.wp.activate")
var version = "dev"

let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
let usage = """
Usage: wp [image|dir ...]

With no arguments, images come from the folders set in Settings → Sources.

  --version, -v   Print version and exit
  --help, -h      Show this help and exit

Environment:
  PORT            If set, starts an HTTP server on this port for remote control,
                  overriding Settings → General → HTTP API for this run:
                     /next   Show the next image (add ?current_display=true to target only the display under the cursor)
                     /prev   Show the previous image (same query param supported)
                     /blur   Toggle blur
                     /auto-cycle   Toggle automatic image cycling at the configured interval
"""

if args == ["--version"] || args == ["-v"] {
    print("wp \(version)")
    exit(0)
}
if args == ["--help"] || args == ["-h"] {
    print(usage)
    exit(0)
}

let lockPath = FileManager.default.temporaryDirectory.appendingPathComponent("dev.abdus.apps.wp.lock").path
let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
if lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    DistributedNotificationCenter.default().postNotificationName(
        activateNotification, object: nil, userInfo: nil, deliverImmediately: true)
    if !args.isEmpty {
        fputs("wp: already running; quit it first to start with other paths\n", stderr)
        exit(1)
    }
    exit(0)
}

let appState = AppState()
let images = collectImages(from: args.isEmpty ? appState.enabledSourcePaths : args)
if !args.isEmpty && images.isEmpty {
    fputs("wp: no images found\n", stderr)
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = WallpaperController(images: images, state: appState, sourcesOverridden: !args.isEmpty)
if images.isEmpty { controller.openSettings() }
app.run()
