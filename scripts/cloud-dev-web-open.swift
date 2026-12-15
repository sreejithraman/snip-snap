import AppKit

// Called only by run-cloud-dev.sh, after signature and installation checks.
// Keep the client identifier out of open's command line and Xcode's build log.
guard CommandLine.arguments.count == 3, let token = readLine(), !token.isEmpty else { exit(2) }
let configuration = NSWorkspace.OpenConfiguration()
configuration.createsNewApplicationInstance = true
configuration.environment = [
    "SNIP_SNAP_STORE_PATH": CommandLine.arguments[1],
    "SNIP_SNAP_SHOW_PANEL_ON_LAUNCH": "1",
    "SNIP_SNAP_CLOUDKIT_WEB_API_TOKEN": token,
]
let opened = await withCheckedContinuation { continuation in
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: CommandLine.arguments[2]), configuration: configuration) {
        app, error in
        continuation.resume(returning: app != nil && error == nil)
    }
}
if !opened {
    FileHandle.standardError.write(Data("Could not open the installed Cloud Dev app.\n".utf8))
    exit(1)
}
