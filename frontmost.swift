import AppKit
if let app = NSWorkspace.shared.frontmostApplication {
    print(app.bundleIdentifier ?? app.localizedName ?? "unknown")
} else {
    print("none")
}
