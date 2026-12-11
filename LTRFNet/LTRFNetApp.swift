import SwiftUI

@main
struct LTRFNetApp: App {
    @State private var tunnel = Tunnel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(tunnel: tunnel)
        } label: {
            Image(tunnel.enabled ? "MenuOn" : "MenuOff")
        }
        Window("LTRFNet Settings", id: "settings") {
            SettingsView(tunnel: tunnel)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

struct MenuView: View {
    let tunnel: Tunnel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if tunnel.installed {
            Toggle("Enabled", isOn: Binding(get: { tunnel.enabled }, set: { on in Task { await tunnel.setEnabled(on) } }))
        } else {
            Button("Install…") { Task { await tunnel.install() } }
        }
        Text(tunnel.status)
        if !tunnel.signedIn {
            Button("Sign in…") { Task { await tunnel.signIn() } }
        }
        Button("Renew Now") { Task { await tunnel.renewNow() } }
        Divider()
        Button("Settings…") {
            openWindow(id: "settings")
            NSApp.activate()
        }
        .keyboardShortcut(",")
        if tunnel.signedIn {
            Button("Sign Out") { tunnel.signOut() }
        }
        if tunnel.installed {
            Button("Uninstall…") { tunnel.uninstall() }
        }
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
