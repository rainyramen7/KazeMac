import SwiftUI

@main
struct KazeMacApp: App {
    @StateObject private var server = KazeServer()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(server: server)
        } label: {
            HStack(spacing: 3) {
                Text("風")
                    .font(.system(size: 13, weight: .semibold))
                if !server.outboundQueue.isEmpty {
                    Text("\(server.outboundQueue.count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(SuzuriColors.persimmon)
                } else if server.pulsePersimmon {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                        .foregroundStyle(SuzuriColors.persimmon)
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
