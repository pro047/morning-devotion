//
//  OfflineReadingFlowTests.swift
//  MorningDevotionTests
//
//  F-12 screen wiring: prefetch start points, offline reading from the store, article-first / video-later
//  (VideoSlot.loading) and the load generation guard. Shared fakes live in OfflineCacheTests.swift.
//

import Foundation
import Testing
@testable import MorningDevotion

/// Counts calls; every call parks until `releaseAll()` (a prefetch that never finishes on its own).
@MainActor
private final class HangingPrefetcher: DevotionPrefetching {
    private(set) var calls = 0
    private var parked: [CheckedContinuation<Void, Never>] = []

    func prefetch(progressStore: ReadingProgressStore) async {
        calls += 1
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            self.park(c)
        }
    }

    private func park(_ c: CheckedContinuation<Void, Never>) { parked.append(c) }

    func releaseAll() {
        let pending = parked
        parked = []
        pending.forEach { $0.resume() }
    }
}

@MainActor
struct OfflineReadingFlowTests {

    private static let kst: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return c
    }()

    private static let fixedNow = kst.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 7))!

    private static func content(_ state: DevotionScreenState) -> DevotionScreenContent? {
        if case .showing(let c) = state { return c }
        return nil
    }

    private static func screen(_ env: OfflineEnv, _ d: OfflineDevotion, network: OfflineNetwork,
                               youtube: OfflineYouTube, apiKey: String? = "k") throws -> DevotionScreenModel {
        DevotionScreenModel(
            testament: .oldTestament,
            entry: try d.entry(),
            store: env.progress,
            fetcher: CachedHTMLFetcher(store: env.store, network: network),
            searcher: youtube,
            apiKey: apiKey,
            offlineStore: env.store
        )
    }

    private static func offlineNetwork(_ old: [OfflineDevotion] = [], _ new: [OfflineDevotion] = []) async throws -> OfflineNetwork {
        let network = try OfflineNetwork.standard(old: old, new: new)
        await network.setOffline(true)
        return network
    }

    // AC-10: the first appear() starts prefetch without waiting for it; a later appear() does not;
    // becameActive() starts it again
    @Test(.timeLimit(.minutes(1)))
    func ac10_prefetchStartsWithoutBlocking() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let new = OfflineChain.new(7)
        let network = try OfflineNetwork.standard(old: old, new: new)
        let prefetcher = HangingPrefetcher()
        defer { prefetcher.releaseAll() }
        let now = Self.fixedNow
        let model = MainScreenModel(
            store: env.progress, fetcher: network, searcher: OfflineYouTube(.fail), apiKey: "k",
            calendar: Self.kst, now: { now }, prefetcher: prefetcher
        )

        await model.appear()   // returns although the prefetch never finishes
        guard case .ready(let oldRow) = model.row(for: .oldTestament),
              case .ready(let newRow) = model.row(for: .newTestament) else {
            Issue.record("rows not ready: \(model.row(for: .oldTestament)) / \(model.row(for: .newTestament))")
            return
        }
        #expect(oldRow.entry.date == old[0].date)
        #expect(newRow.entry.date == new[0].date)
        #expect(await offlineEventually { prefetcher.calls == 1 })

        await model.appear()
        for _ in 0..<200 { await Task.yield() }
        #expect(prefetcher.calls == 1)

        await model.becameActive()
        #expect(await offlineEventually { prefetcher.calls == 2 })
    }

    // AC-11 (완료 조건): after a prefetch, 7 devotions per testament are readable fully offline —
    // row, article, bible sheet (5 verses), "다 봤어요", return to main
    @Test(.timeLimit(.minutes(1)))
    func ac11_sevenDevotionsOfflinePerTestament() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let new = OfflineChain.new(7)
        await env.prefetcher(try OfflineNetwork.standard(old: old, new: new)).prefetch(progressStore: env.progress)

        let offline = try await Self.offlineNetwork(old, new)
        let now = Self.fixedNow
        let model = MainScreenModel(
            store: env.progress,
            fetcher: CachedHTMLFetcher(store: env.store, network: offline),
            searcher: OfflineYouTube(.fail),
            apiKey: "k",
            calendar: Self.kst,
            now: { now },
            offlineStore: env.store
        )
        await model.appear()

        for (testament, chain) in [(Testament.oldTestament, old), (.newTestament, new)] {
            for (k, d) in chain.enumerated() {
                guard case .ready(let row) = model.row(for: testament) else {
                    Issue.record("\(testament) #\(k + 1): row \(model.row(for: testament))")
                    return
                }
                #expect(row.entry.date == d.date, "\(testament) #\(k + 1)")

                let screen = try #require(model.makeScreenModel(for: testament))
                await screen.load()
                let content = try #require(Self.content(screen.state), "\(testament) #\(k + 1): \(screen.state)")
                #expect(content.entry.date == d.date)

                await screen.openBible()
                guard case .showing(let text) = screen.bibleSheet else {
                    Issue.record("\(testament) #\(k + 1): bible \(screen.bibleSheet)")
                    return
                }
                #expect(text.sections.map(\.verses.count) == [5])
                screen.closeBible()

                screen.requestFinish()
                #expect(screen.isConfirmingFinish)
                screen.confirmFinish()
                #expect(env.progress.storedProgress().lastSeen(for: testament) == d.date)

                await model.refreshOnReturn()
            }
        }

        // Nothing any of the 14 devotions needed went to the network
        let needed = Set((old + new).flatMap { d in
            ["search=\(d.date.storageString)", "no=\(d.articleNo)"] + (d.chapterName.map { ["bible=\($0)"] } ?? [])
        })
        #expect(Set(await offline.requested).isDisjoint(with: needed))
    }

    // AC-12: the article shows while the video search is still running (video .loading, no message)
    @Test(.timeLimit(.minutes(1)))
    func ac12_articleFirstVideoLater() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(1)
        try env.seed(old, .oldTestament)
        let youtube = OfflineYouTube(.gated)
        defer { Task { await youtube.releaseAll() } }
        let screen = try Self.screen(env, old[0], network: try await Self.offlineNetwork(), youtube: youtube)

        let loading = Task { await screen.load() }
        let shown = await offlineEventually { Self.content(screen.state) != nil }
        #expect(shown)
        let content = try #require(Self.content(screen.state))
        #expect(content.entry.date == old[0].date)
        #expect(content.video == .loading)
        #expect(await youtube.waitingCount == 1)

        await youtube.releaseAll()
        await loading.value
        #expect(Self.content(screen.state)?.video == .networkError(.connection))
        #expect(VideoSlot.loading.message == nil)

        // Normal YouTube: after await load() the found video is in place
        let found = OfflineYouTube(.reply(OfflineFixture.youtubeJSON(id: "v1", title: old[0].title)))
        let second = try Self.screen(env, old[0], network: try await Self.offlineNetwork(), youtube: found)
        await second.load()
        #expect(Self.content(second.state)?.video == .video(id: "v1"))
    }

    // AC-13: moving to a stored devotion makes no request; a direction with nothing stored goes to the network
    @Test(.timeLimit(.minutes(1)))
    func ac13_moveUsesStoredPages() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(2)
        try env.seed(old, .oldTestament)
        let network = try await Self.offlineNetwork()

        let screen = try Self.screen(env, old[0], network: network, youtube: OfflineYouTube(.fail), apiKey: nil)
        await screen.load()
        await screen.move(.next)
        #expect(screen.entry.date == old[1].date)
        #expect(Self.content(screen.state)?.entry.date == old[1].date)
        #expect(await network.requested == [])

        let back = try Self.screen(env, old[0], network: network, youtube: OfflineYouTube(.fail), apiKey: nil)
        await back.load()
        #expect(await network.requested == [])
        await back.move(.previous)
        #expect(await network.requested.first == "search=2025/09/10")
        #expect(back.entry.date == old[0].date)
    }

    // AC-14: the same article looks the same from the store and from the network
    @Test(.timeLimit(.minutes(1)))
    func ac14_storedAndNetworkContentAreEqual() async throws {
        let stored = try OfflineEnv()
        defer { stored.cleanup() }
        let fresh = try OfflineEnv()
        defer { fresh.cleanup() }
        let old = OfflineChain.old(1)
        try stored.seed(old, .oldTestament)

        let a = try Self.screen(stored, old[0], network: try await Self.offlineNetwork(), youtube: OfflineYouTube(.fail))
        await a.load()
        let online = try OfflineNetwork.standard(old: old, new: [])
        let b = try Self.screen(fresh, old[0], network: online, youtube: OfflineYouTube(.fail))
        await b.load()

        let fromStore = try #require(Self.content(a.state))
        let fromNetwork = try #require(Self.content(b.state))
        #expect(fromStore == fromNetwork)
        #expect(await online.requested == ["no=\(old[0].articleNo)"])
    }

    // AC-23 ([결정] 3 예): move shows the new article before its video search finishes
    @Test(.timeLimit(.minutes(1)))
    func ac23_moveIsArticleFirst() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(2)
        try env.seed(old, .oldTestament)
        let youtube = OfflineYouTube(.gated)
        defer { Task { await youtube.releaseAll() } }
        let screen = try Self.screen(env, old[0], network: try await Self.offlineNetwork(), youtube: youtube)

        let loading = Task { await screen.load() }
        try #require(await offlineEventually { await youtube.waitingCount == 1 })
        await youtube.release(0, with: nil)
        await loading.value

        let moving = Task { await screen.move(.next) }
        try #require(await offlineEventually { await youtube.callCount == 2 })
        try #require(await offlineEventually { await youtube.waitingCount == 1 })
        #expect(screen.entry.date == old[1].date)
        let content = try #require(Self.content(screen.state))
        #expect(content.entry.date == old[1].date)
        #expect(content.video == .loading)

        await youtube.release(1, with: nil)
        await moving.value
        #expect(Self.content(screen.state)?.entry.date == old[1].date)
        #expect(Self.content(screen.state)?.video == .networkError(.connection))
    }

    // AC-25 (세대 번호): load A then retry B on the same entry — A finishing first is dropped, B wins
    @Test(.timeLimit(.minutes(1)))
    func ac25_staleVideoDroppedWhenOlderLoadFinishesFirst() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(1)
        try env.seed(old, .oldTestament)
        let youtube = OfflineYouTube(.gated)
        defer { Task { await youtube.releaseAll() } }
        let screen = try Self.screen(env, old[0], network: try await Self.offlineNetwork(), youtube: youtube)

        let a = Task { await screen.load() }
        try #require(await offlineEventually { await youtube.waitingCount == 1 })
        let b = Task { await screen.retry() }
        try #require(await offlineEventually { await youtube.callCount == 2 })
        try #require(await offlineEventually { await youtube.waitingCount == 2 })

        await youtube.release(0, with: OfflineFixture.youtubeJSON(id: "a", title: old[0].title))
        await a.value
        #expect(Self.content(screen.state)?.video == .loading)

        await youtube.release(1, with: OfflineFixture.youtubeJSON(id: "b", title: old[0].title))
        await b.value
        #expect(Self.content(screen.state)?.video == .video(id: "b"))
    }

    // AC-25 reverse order: B finishes first, then A — the final video is still B's
    @Test(.timeLimit(.minutes(1)))
    func ac25_staleVideoDroppedWhenOlderLoadFinishesLast() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(1)
        try env.seed(old, .oldTestament)
        let youtube = OfflineYouTube(.gated)
        defer { Task { await youtube.releaseAll() } }
        let screen = try Self.screen(env, old[0], network: try await Self.offlineNetwork(), youtube: youtube)

        let a = Task { await screen.load() }
        try #require(await offlineEventually { await youtube.waitingCount == 1 })
        let b = Task { await screen.retry() }
        try #require(await offlineEventually { await youtube.callCount == 2 })
        try #require(await offlineEventually { await youtube.waitingCount == 2 })

        await youtube.release(1, with: OfflineFixture.youtubeJSON(id: "b", title: old[0].title))
        await b.value
        #expect(Self.content(screen.state)?.video == .video(id: "b"))

        await youtube.release(0, with: OfflineFixture.youtubeJSON(id: "a", title: old[0].title))
        await a.value
        #expect(Self.content(screen.state)?.video == .video(id: "b"))
    }

    // AC-25 move: a load's late video never lands on the entry a move switched to
    @Test(.timeLimit(.minutes(1)))
    func ac25_lateVideoDoesNotFollowMove() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(2)
        try env.seed(old, .oldTestament)
        let youtube = OfflineYouTube(.gated)
        defer { Task { await youtube.releaseAll() } }
        let screen = try Self.screen(env, old[0], network: try await Self.offlineNetwork(), youtube: youtube)

        let a = Task { await screen.load() }
        try #require(await offlineEventually { await youtube.waitingCount == 1 })
        let moving = Task { await screen.move(.next) }
        try #require(await offlineEventually { await youtube.callCount == 2 })
        try #require(await offlineEventually { await youtube.waitingCount == 2 })

        await youtube.release(0, with: OfflineFixture.youtubeJSON(id: "a", title: old[0].title))
        await a.value
        #expect(screen.entry.date == old[1].date)
        let content = try #require(Self.content(screen.state))
        #expect(content.entry.date == old[1].date)
        #expect(content.video == .loading)

        await youtube.release(1, with: OfflineFixture.youtubeJSON(id: "b", title: old[1].title))
        await moving.value
        #expect(Self.content(screen.state)?.entry.date == old[1].date)
        #expect(Self.content(screen.state)?.video == .video(id: "b"))
    }
}
