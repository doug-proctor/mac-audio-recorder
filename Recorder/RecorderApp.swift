//
//  RecorderApp.swift
//  Recorder
//

import SwiftUI

@main
struct RecorderApp: App {
    var body: some Scene {
        Window("Recorder", id: "main") {
            ContentView()
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
