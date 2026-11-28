import SwiftUI

@main
struct MailExporterApp: App {
    var body: some Scene {
        WindowGroup("Mail Exporter") {
            ContentView()
                .frame(minWidth: 960, minHeight: 680)
        }
        .windowResizability(.contentMinSize)
    }
}
