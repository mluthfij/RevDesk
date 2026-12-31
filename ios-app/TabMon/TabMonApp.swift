import SwiftUI

@main
struct TabMonApp: App {
    @State private var model = SessionModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.phase == .streaming || (model.phase != .idle && model.firstFrameShown) {
                    SessionView(model: model)
                } else {
                    ConnectView(model: model)
                }
            }
            .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: model.enteredBackground()
            case .active: model.becameActive()
            default: break
            }
        }
    }
}
