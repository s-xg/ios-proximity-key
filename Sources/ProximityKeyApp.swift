import SwiftUI

@main
struct ProximityKeyApp: App {
    @StateObject private var model = ProximityKeyModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
    }
}
