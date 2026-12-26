//
//  OfflinePrefetcherTests.swift
//  MorningDevotionTests
//
//  F-12 prefetch walk (DESIGN 3-4). Shared fakes live in OfflineCacheTests.swift.
//  Decisions applied (all "예"): stop after 7 empty days, skip a devotion whose article/chapter fails to parse,
//  old/new run concurrently, HTTP errors stop the testament and are recorded.
//

import Foundation
import Testing
@testable import MorningDevotion

@MainActor
struct OfflinePrefetcherTests {

    private static func isOld(_ request: String) -> Bool {
        request.hasPrefix("search=2025/") || request.hasPrefix("no=3") || request.hasPrefix("bible=pro")
    }

    private static func assertComplete(_ env: OfflineEnv, _ devotions: ArraySlice<OfflineDevotion>,
                                       _ testament: Testament, sourceLocation: SourceLocation = #_sourceLocation) {
        let records = env.store.manifest().records(for: testament)
        for d in devotions {
            guard let r = records.first(where: { $0.date == d.date.storageString }) else {
                Issue.record("no record for \(d.date)", sourceLocation: sourceLocation)
                continue
            }
            #expect(r == d.record, sourceLocation: sourceLocation)
            #expect(env.store.isComplete(r), "\(d.date)", sourceLocation: sourceLocation)
        }
    }

    // AC-5: empty store → 7 consecutive complete records per testament
    @Test(.timeLimit(.minutes(1)))
    func ac5_fillsSevenPerTestament() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let new = OfflineChain.new(7)
        let network = try OfflineNetwork.standard(old: old, new: new)

        await env.prefetcher(network).prefetch(progressStore: env.progress)

        #expect(env.dates(.oldTestament) == old.map(\.date.storageString))
        #expect(env.dates(.newTestament) == new.map(\.date.storageString))
        Self.assertComplete(env, old[...], .oldTestament)
        Self.assertComplete(env, new[...], .newTestament)
        let expectedKeys = Set(old.flatMap(\.record.keys) + new.flatMap(\.record.keys))
        #expect(env.store.storedKeys() == expectedKeys)
        #expect(env.invariantHolds())
        // stops at 7: the 8th date is never searched
        #expect(await network.requested.contains("search=2025/09/18") == false)
        #expect(await network.requested.contains("search=2020/07/19") == false)
    }

    // AC-6: second run over a complete store makes no requests
    @Test(.timeLimit(.minutes(1)))
    func ac6_completeStoreMakesNoRequests() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let network = try OfflineNetwork.standard(old: OfflineChain.old(7), new: OfflineChain.new(7))
        let prefetcher = env.prefetcher(network)
        await prefetcher.prefetch(progressStore: env.progress)
        await network.clearLog()

        await prefetcher.prefetch(progressStore: env.progress)
        #expect(await network.requested == [])
    }

    // AC-7: connection failure on the 3rd old article stops old only, records nothing;
    // the next run fetches only what is missing
    @Test(.timeLimit(.minutes(1)))
    func ac7_connectionFailureStopsAndResumes() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let new = OfflineChain.new(7)
        let spy = OfflineFailureSpy()
        let first = try OfflineNetwork.standard(old: old, new: new)
        await first.set("no=\(old[2].articleNo)", .failure(URLError(.notConnectedToInternet)))

        await env.prefetcher(first, failureLog: spy).prefetch(progressStore: env.progress)

        #expect(env.dates(.oldTestament) == old[0..<3].map(\.date.storageString))
        Self.assertComplete(env, old[0..<2], .oldTestament)
        let third = try #require(env.store.manifest().records(for: .oldTestament).last)
        #expect(env.store.isComplete(third) == false)
        #expect(await first.requested.filter(Self.isOld).last == "no=\(old[2].articleNo)")
        #expect(spy.items == [])
        Self.assertComplete(env, new[...], .newTestament)

        let succeeded = Set(await first.succeeded)
        let second = try OfflineNetwork.standard(old: old, new: new)
        await env.prefetcher(second, failureLog: spy).prefetch(progressStore: env.progress)

        #expect(Set(await second.requested).isDisjoint(with: succeeded))
        #expect(await second.requested.contains("no=\(old[2].articleNo)"))
        #expect(env.dates(.oldTestament) == old.map(\.date.storageString))
        Self.assertComplete(env, old[...], .oldTestament)
        #expect(spy.items == [])
    }

    // AC-8: a devotion whose book has no code needs no chapter and is complete with chapters == []
    @Test(.timeLimit(.minutes(1)))
    func ac8_noBookCodeIsCompleteWithoutChapter() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let noCode = OfflineDevotion(date: OfflineFixture.date(2025, 9, 11), title: "2025/09/11(목) 고린도전 6:12-20",
                                     articleNo: 30000, chapterName: nil)
        let network = try OfflineNetwork.standard(old: [noCode], new: OfflineChain.new(7))

        await env.prefetcher(network).prefetch(progressStore: env.progress)

        let record = try #require(env.store.manifest().records(for: .oldTestament).first)
        #expect(record.date == "2025/09/11")
        #expect(record.chapters == [])
        #expect(record.articleNo == 30000)
        #expect(env.store.isComplete(record))
        #expect(await network.requested.contains { $0.hasPrefix("bible=") && !$0.hasPrefix("bible=jhn") } == false)
    }

    // AC-9: an unparseable article is recorded once (.article, .parse) and not stored;
    // a connection-only run records nothing (see AC-7)
    @Test(.timeLimit(.minutes(1)))
    func ac9_parseFailureIsRecordedNotStored() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let spy = OfflineFailureSpy()
        let network = try OfflineNetwork.standard(old: old, new: OfflineChain.new(7))
        await network.set("no=\(old[1].articleNo)", .html("<html></html>"))

        await env.prefetcher(network, failureLog: spy).prefetch(progressStore: env.progress)

        let items = spy.items
        try #require(items.count == 1)
        #expect(items[0].surface == .article)
        #expect(items[0].cause == .parse(.articleBodyDiv))
        #expect(items[0].identifier == FailureIdentifier.article(try old[1].entry()))
        #expect(env.store.storedKeys().contains(old[1].articleKey) == false)
        #expect(env.fileExists(old[1].articleKey) == false)
    }

    // AC-18: a second prefetch while one runs returns at once and adds no requests
    @Test(.timeLimit(.minutes(1)))
    func ac18_overlappingRunIsIgnored() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let network = try OfflineNetwork.standard(old: OfflineChain.old(7), new: OfflineChain.new(7))
        let firstSearch = "search=2025/09/11"
        await network.gate(firstSearch)
        let prefetcher = env.prefetcher(network)

        let running = Task { await prefetcher.prefetch(progressStore: env.progress) }
        let parked = await offlineEventually { await network.waitingCount(firstSearch) == 1 }
        try #require(parked)
        #expect(prefetcher.isRunning == true)

        await prefetcher.prefetch(progressStore: env.progress)   // must return while the first is parked
        #expect(await network.waitingCount(firstSearch) == 1)

        await network.open(firstSearch)
        await running.value
        #expect(prefetcher.isRunning == false)
        let total = await network.requested.count
        #expect(await network.requested.filter { $0 == firstSearch }.count == 1)

        let baselineEnv = try OfflineEnv()
        defer { baselineEnv.cleanup() }
        let baseline = try OfflineNetwork.standard(old: OfflineChain.old(7), new: OfflineChain.new(7))
        await baselineEnv.prefetcher(baseline).prefetch(progressStore: baselineEnv.progress)
        #expect(total == (await baseline.requested.count))
    }

    // AC-19: prefetch never writes reading progress; connection-only failures leave the failure log alone
    @Test(.timeLimit(.minutes(1)))
    func ac19_progressAndFailureLogUntouched() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let spy = OfflineFailureSpy()
        let network = try OfflineNetwork.standard(old: OfflineChain.old(7), new: OfflineChain.new(7))
        await network.setOffline(true)
        #expect(env.rawSnapshot() == [nil, nil])

        await env.prefetcher(network, failureLog: spy).prefetch(progressStore: env.progress)

        #expect(env.rawSnapshot() == [nil, nil])
        #expect(spy.items == [])
        #expect(env.store.storedKeys().isEmpty)
    }

    // AC-19 with stored progress: raw values identical after a successful run
    @Test(.timeLimit(.minutes(1)))
    func ac19_storedProgressUnchanged() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        env.defaults.set("2025/09/10", forKey: "readingProgress.lastSeenOld")
        env.defaults.set("2020/07/11", forKey: "readingProgress.lastSeenNew")
        let network = try OfflineNetwork.standard(old: OfflineChain.old(7), new: OfflineChain.new(7))

        await env.prefetcher(network).prefetch(progressStore: env.progress)

        #expect(env.rawSnapshot() == ["2025/09/10", "2020/07/11"])
        #expect(env.dates(.oldTestament).count == 7)
    }

    // AC-20 ([결정] 5 예): HTTP 500 on a date search stops that testament and records (.main, .httpStatus(500))
    @Test(.timeLimit(.minutes(1)))
    func ac20_httpErrorStopsAndRecords() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let spy = OfflineFailureSpy()
        let new = OfflineChain.new(7)
        let network = try OfflineNetwork.standard(old: OfflineChain.old(7), new: new)
        await network.set("search=2025/09/11", .failure(DevotionLoadError.badStatus(500)))

        await env.prefetcher(network, failureLog: spy).prefetch(progressStore: env.progress)

        #expect(await network.requested.filter(Self.isOld) == ["search=2025/09/11"])
        #expect(env.store.manifest().records(for: .oldTestament).isEmpty)
        #expect(spy.items == [OfflineFailureSpy.Item(
            surface: .main, cause: .httpStatus(500),
            identifier: FailureIdentifier.main(after: OfflineFixture.date(2025, 9, 10)))])
        Self.assertComplete(env, new[...], .newTestament)
    }

    // AC-21 ([결정] 1 예): 7 empty days after the 3rd old devotion stop old; empty searches are not stored;
    // the next run re-asks only those 7 days
    @Test(.timeLimit(.minutes(1)))
    func ac21_sevenEmptyDaysStop() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(offsets: [0, 1, 2, 10])   // 09/11, 09/12, 09/13, then 09/21 (= 3rd + 8)
        let new = OfflineChain.new(7)
        let network = try OfflineNetwork.standard(old: old, new: new)

        await env.prefetcher(network).prefetch(progressStore: env.progress)

        let emptyDays = allStyles((14...20).map { "search=2025/09/\($0)" })
        #expect(env.dates(.oldTestament) == old[0..<3].map(\.date.storageString))
        Self.assertComplete(env, old[0..<3], .oldTestament)
        let requested = await network.requested
        #expect(Set(emptyDays).isSubset(of: Set(requested)))
        #expect(requested.contains("search=2025/09/21") == false)
        #expect(requested.contains("no=\(old[3].articleNo)") == false)
        for day in 14...20 {
            for query in DevotionSearchQuery.all(for: OfflineFixture.date(2025, 9, day)) {
                #expect(env.store.storedKeys().contains(.search(query.date, query.style)) == false)
            }
        }
        Self.assertComplete(env, new[...], .newTestament)

        await network.clearLog()
        await env.prefetcher(network).prefetch(progressStore: env.progress)
        #expect(await network.requested == emptyDays)
    }

    // AC-22 ([결정] 2 예): the 2nd old article fails to parse → skipped, 3rd-7th still complete
    @Test(.timeLimit(.minutes(1)))
    func ac22_parseFailureSkipsOneDevotion() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let network = try OfflineNetwork.standard(old: old, new: OfflineChain.new(7))
        await network.set("no=\(old[1].articleNo)", .html("<html></html>"))

        await env.prefetcher(network).prefetch(progressStore: env.progress)

        #expect(env.dates(.oldTestament) == old.map(\.date.storageString))
        Self.assertComplete(env, old[0..<1], .oldTestament)
        Self.assertComplete(env, old[2..<7], .oldTestament)
        let second = try #require(env.store.manifest().records(for: .oldTestament).first { $0.date == old[1].date.storageString })
        #expect(env.store.isComplete(second) == false)
    }

    // AC-24 ([결정] 4 예): old and new walk concurrently — a parked old search does not hold back new
    @Test(.timeLimit(.minutes(1)))
    func ac24_testamentsRunConcurrently() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let new = OfflineChain.new(7)
        let network = try OfflineNetwork.standard(old: old, new: new)
        let firstOld = "search=2025/09/11"
        await network.gate(firstOld)
        let prefetcher = env.prefetcher(network)

        let running = Task { await prefetcher.prefetch(progressStore: env.progress) }
        let parked = await offlineEventually { await network.waitingCount(firstOld) == 1 }
        try #require(parked)
        let newStarted = await offlineEventually { await network.requested.contains { $0.hasPrefix("search=2020/") } }
        #expect(newStarted)
        #expect(await network.waitingCount(firstOld) == 1)

        await network.open(firstOld)
        await running.value
        Self.assertComplete(env, old[...], .oldTestament)
        Self.assertComplete(env, new[...], .newTestament)
    }

    // AC-26 (a): "다 봤어요" on an EARLIER date while the 4th old article is in flight
    @Test(.timeLimit(.minutes(1)))
    func ac26a_markSeenEarlierDuringWalk() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(12)
        let network = try OfflineNetwork.standard(old: old, new: OfflineChain.new(7))
        let fourth = "no=\(old[3].articleNo)"
        await network.gate(fourth)
        let prefetcher = env.prefetcher(network)

        let running = Task { await prefetcher.prefetch(progressStore: env.progress) }
        let parked = await offlineEventually { await network.waitingCount(fourth) == 1 }
        try #require(parked)
        env.progress.markSeen(.oldTestament, date: old[1].date)
        env.store.prune(.oldTestament, lastSeen: old[1].date)
        await network.open(fourth)
        await running.value

        let cutoff = old[1].date.storageString
        #expect(env.dates(.oldTestament).allSatisfy { $0 >= cutoff })
        #expect(env.dates(.oldTestament).isEmpty == false)
        #expect(env.store.storedKeys().contains(old[0].articleKey) == false)
        #expect(env.store.storedKeys().contains(old[0].searchKey) == false)
        #expect(env.invariantHolds())

        await prefetcher.prefetch(progressStore: env.progress)
        let after = env.store.manifest().records(for: .oldTestament).filter { $0.date > cutoff }
        #expect(after.map(\.date) == old[2..<9].map(\.date.storageString))
        Self.assertComplete(env, old[2..<9], .oldTestament)
        #expect(env.invariantHolds())
    }

    // AC-26 (b): "다 봤어요" on a LATER date (5th) while the 4th old article is in flight → no orphan files
    @Test(.timeLimit(.minutes(1)))
    func ac26b_markSeenLaterDuringWalkLeavesNoOrphans() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(12)
        let network = try OfflineNetwork.standard(old: old, new: OfflineChain.new(7))
        let fourth = "no=\(old[3].articleNo)"
        await network.gate(fourth)
        let prefetcher = env.prefetcher(network)

        let running = Task { await prefetcher.prefetch(progressStore: env.progress) }
        let parked = await offlineEventually { await network.waitingCount(fourth) == 1 }
        try #require(parked)
        env.progress.markSeen(.oldTestament, date: old[4].date)
        env.store.prune(.oldTestament, lastSeen: old[4].date)
        await network.open(fourth)
        await running.value

        let cutoff = old[4].date.storageString
        #expect(env.dates(.oldTestament).allSatisfy { $0 >= cutoff })
        let keys = env.store.storedKeys()
        #expect(keys.contains(old[3].articleKey) == false)
        #expect(env.fileExists(old[3].articleKey) == false)
        for d in old[0..<4] {
            #expect(keys.contains(d.searchKey) == false, "\(d.date)")
            #expect(keys.contains(d.articleKey) == false, "\(d.date)")
        }
        #expect(env.invariantHolds())

        await prefetcher.prefetch(progressStore: env.progress)
        let after = env.store.manifest().records(for: .oldTestament).filter { $0.date > cutoff }
        #expect(after.map(\.date) == old[5..<12].map(\.date.storageString))
        Self.assertComplete(env, old[5..<12], .oldTestament)
        #expect(env.invariantHolds())
    }

    // AC-28: a thrown .notUTF8 on the 2nd old article is recorded as (.article, .notUTF8), not stored,
    // and handled like a parse failure ([결정] 2 예 → 3rd-7th complete)
    @Test(.timeLimit(.minutes(1)))
    func ac28_thrownUnreadableErrorIsParseFailure() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let spy = OfflineFailureSpy()
        let network = try OfflineNetwork.standard(old: old, new: OfflineChain.new(7))
        await network.set("no=\(old[1].articleNo)", .failure(DevotionLoadError.notUTF8))

        await env.prefetcher(network, failureLog: spy).prefetch(progressStore: env.progress)

        #expect(spy.items == [OfflineFailureSpy.Item(
            surface: .article, cause: .notUTF8, identifier: FailureIdentifier.article(try old[1].entry()))])
        #expect(env.store.storedKeys().contains(old[1].articleKey) == false)
        Self.assertComplete(env, old[0..<1], .oldTestament)
        Self.assertComplete(env, old[2..<7], .oldTestament)
    }

    // 3-4 step 4 boundary: CancellationError stops quietly (no record) — it is not a parse failure
    @Test(.timeLimit(.minutes(1)))
    func cancellationIsNotRecorded() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(7)
        let spy = OfflineFailureSpy()
        let network = try OfflineNetwork.standard(old: old, new: OfflineChain.new(7))
        await network.set("no=\(old[1].articleNo)", .failure(CancellationError()))

        await env.prefetcher(network, failureLog: spy).prefetch(progressStore: env.progress)

        #expect(spy.items == [])
        #expect(env.dates(.oldTestament) == old[0..<2].map(\.date.storageString))
        #expect(await network.requested.filter(Self.isOld).last == "no=\(old[1].articleNo)")
    }
}
