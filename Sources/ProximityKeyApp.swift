import SwiftUI

@main
struct ProximityKeyApp: App {
    @StateObject private var model = ProximityKeyModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        model.appDidBecomeActive()
                    }
                }
        }
    }
}
