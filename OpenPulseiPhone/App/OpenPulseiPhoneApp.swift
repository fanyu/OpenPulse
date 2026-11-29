import SwiftUI

@main
struct OpenPulseiPhoneApp: App {
    /// Hosted test runs must not start real iCloud transports or background observers.
    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var store = QuotaAppStore()

    var body: some Scene {
        WindowGroup {
            QuotaRootView()
                .environment(store)
                .onOpenURL { url in
                    store.handleDeepLink(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    guard !Self.isRunningTests, newPhase == .active else { return }
                    Task {
                        await store.refresh(preferCloudKit: false)
                    }
                }
        }
    }
}
