import AppKit
import Darwin
import ShiinaGUI
import SwiftUI

@main
struct ShiinaGUIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: ShiinaAppModel

    init() {
        switch LaunchOptions.parse(arguments: CommandLine.arguments) {
        case .run(let options):
            _model = State(initialValue: ShiinaAppModel(options: options))
        case .help:
            print(LaunchOptions.usage)
            exit(0)
        case .version:
            print("shiina-gui 0.1.0")
            exit(0)
        }
    }

    var body: some Scene {
        Window("shiina", id: "main") {
            ContentView(model: model)
                .onAppear {
                    appDelegate.model = model
                }
        }
        .defaultSize(width: 1240, height: 840)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: ShiinaAppModel?
    private var terminationInFlight = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.needsGracefulShutdown, !terminationInFlight else {
            return .terminateNow
        }
        terminationInFlight = true
        Task { @MainActor in
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
