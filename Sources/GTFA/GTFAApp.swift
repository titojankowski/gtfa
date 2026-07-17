import SwiftUI

/// Entry point. With command-line arguments the binary runs headless as the
/// `gtfa` CLI; launched normally (Finder, `open`) it starts the SwiftUI app.
@main
enum GTFAMain {
    static func main() {
        let args = CLI.userArguments(CommandLine.arguments)
        if args.isEmpty {
            GTFAApp.main()
        } else {
            CLI.run(args)
        }
    }
}

struct GTFAApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 600, height: 550)
    }
}
