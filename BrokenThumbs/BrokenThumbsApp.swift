import SwiftUI

@main
struct BrokenThumbsApp: App {
    @State private var viewModel = BrokenThumbsViewModel()

    var body: some Scene {
        Window("Broken Thumbs", id: "main") {
            ContentView(viewModel: viewModel)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 420, height: 360)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Session…") {
                    viewModel.chooseFile()
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Button("How Broken Thumbs Works…") {
                    viewModel.showingHowItWorks = true
                }
            }
        }
    }
}
