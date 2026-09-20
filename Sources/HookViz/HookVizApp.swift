import SwiftUI
import AppKit
import UserNotifications
import HookCore

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if let url = URL(string: "hookviz://review/" + (response.notification.request.content.userInfo["hookID"] as? String ?? "")) { NSWorkspace.shared.open(url) }
        completionHandler()
    }
}

@main struct HookVizApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup("Hook Viz") {
            MainView(model: model)
                .frame(minWidth: 1040, minHeight: 700)
                .tint(Color.accentGreen)
                .onOpenURL { url in
                    model.page = url.lastPathComponent == "settings" ? "设置" : url.path.contains("source:") ? "变更记录" : "待审核"
                    model.focusHookID = url.lastPathComponent
                    model.refresh()
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .defaultSize(width: 1180, height: 790)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appSettings) { Button("刷新配置") { model.send(Request("scan")) }.keyboardShortcut("r") }
        }
    }
}
