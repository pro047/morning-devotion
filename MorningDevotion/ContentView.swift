import SwiftUI

struct ContentView: View {
    @State private var model = ContentView.makeModel()

    var body: some View {
        NavigationStack {
            MainScreenView(model: model)
        }
        #if DEBUG
        .task { await ResignLaunch.onAppLaunch() }
        #endif
    }

    /// With an offline store the screens read through the cache and a prefetcher fills it;
    /// without one (no Application Support folder) everything goes to the network as before.
    private static func makeModel() -> MainScreenModel {
        let failureLog = FailureLogStore(defaults: .standard)
        let network = URLSessionHTMLFetcher()
        let offlineStore = OfflineDevotionStore.applicationSupport()

        let fetcher: any DevotionHTMLFetching
        let prefetcher: (any DevotionPrefetching)?
        if let offlineStore {
            fetcher = CachedHTMLFetcher(store: offlineStore, network: network)
            prefetcher = OfflinePrefetcher(store: offlineStore, network: network, failureLog: failureLog)
        } else {
            fetcher = network
            prefetcher = nil
        }

        return MainScreenModel(
            store: ReadingProgressStore(defaults: .standard),
            fetcher: fetcher,
            searcher: URLSessionYouTubeSearchFetcher(),
            apiKey: YouTubeAPIKey.read(from: Bundle.main.infoDictionary),
            calendar: .current,
            now: { Date() },
            failureLog: failureLog,
            offlineStore: offlineStore,
            prefetcher: prefetcher
        )
    }
}
