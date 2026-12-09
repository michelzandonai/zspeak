import SwiftUI
import UIKit

@main
struct ZSpeakIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var manager = CompanionSessionManager(
        localEngine: FluidAudioEngineAdapter()
    )

    init() {
        PairingConfigStore.sharedUserDefaults().set(UIDevice.current.name, forKey: "zspeak.remote.deviceName")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(manager)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    manager.handleIncomingURL(url)
                }
                .onChange(of: scenePhase, initial: true) { _, newPhase in
                    if newPhase == .active {
                        Task {
                            await manager.refreshLocalModelState()
                            await manager.ensureBackgroundSessionIfAuthorized()
                            await manager.syncCloudNow(userInitiated: false)
                            await manager.checkForUpdates(force: false)
                        }
                    } else if newPhase == .background {
                        manager.notifyEnteredBackground()
                    }
                }
        }
    }
}
