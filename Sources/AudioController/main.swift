import SwiftUI

@main
struct AudioControllerApp: App {
    @StateObject private var model = AudioControllerModel()

    var body: some Scene {
        MenuBarExtra {
            AudioControllerView(model: model)
                .frame(width: 390)
                .preferredColorScheme(.dark)
        } label: {
            Image(systemName: "speaker.wave.2.fill")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }
}
