import SwiftUI

@main
struct WrecIOSApp: App {
    @State private var model = WrecAppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onOpenURL { url in
                    Task { await model.pairWithURI(url.absoluteString) }
                }
        }
    }
}
