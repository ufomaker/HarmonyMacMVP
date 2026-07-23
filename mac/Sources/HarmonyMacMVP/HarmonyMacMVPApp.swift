import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await ADBController.shared.stopScreenStream()
            await ADBController.shared.restoreUserInputMethod()
            await MainActor.run { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}

@main
struct HarmonyMacMVPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Harmony Mac 协同") {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 300, height: 677)
    }
}
