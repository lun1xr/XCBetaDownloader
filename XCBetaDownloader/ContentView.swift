import SwiftUI
import Playgrounds

@main struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    var body: some View {
        NavigationSplitView {
            List {
                NavigationLink {
                    DownloaderView()
                } label: {
                    Label("Downloads", systemImage: "hammer")
                }
            }
        } detail: {
            
        }
    }
}

struct DownloaderView: View {
    var body: some View {
        VStack {
            Text("Download Latest Beta")
                .font(Font.largeTitle.weight(.bold))
        }
    }
}

#Preview {
    ContentView()
}

#Playground {
    print("hi")
}
