import SwiftUI

struct ContentView: View {
    @State private var model = MainScreenModel(
        store: ReadingProgressStore(defaults: .standard),
        fetcher: URLSessionHTMLFetcher(),
        searcher: URLSessionYouTubeSearchFetcher(),
        apiKey: YouTubeAPIKey.read(from: Bundle.main.infoDictionary),
        calendar: .current,
        now: { Date() },
        failureLog: FailureLogStore(defaults: .standard)
    )

    var body: some View {
        NavigationStack {
            MainScreenView(model: model)
        }
        #if DEBUG
        .task { await ResignLaunch.onAppLaunch() }
        #endif
    }
}
