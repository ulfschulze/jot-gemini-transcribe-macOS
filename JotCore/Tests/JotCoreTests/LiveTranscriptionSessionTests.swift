// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import XCTest
@testable import JotCore

/// Every way a live session can end, driven against a scripted socket so the
/// failure modes that matter are exercised on every build rather than only when
/// someone's wifi drops mid-sentence.
final class LiveTranscriptionSessionTests: XCTestCase {

    /// A socket that says what the test tells it to say.
    final class FakeTransport: LiveTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var inbox: [Data]
        private var afterActivityEnd: [Data]
        private let afterActivityEndDelayNanos: UInt64
        private var activityEndWaiter: CheckedContinuation<Void, Never>?
        private var activityEndSeen = false
        private(set) var sent: [Data] = []
        var connectError: Error?
        var sendErrorAfter: Int?
        var receiveHangs = false
        private(set) var closeCount = 0

        init(script: [Data], afterActivityEnd: [Data] = [], afterActivityEndDelayNanos: UInt64 = 0) {
            self.inbox = script
            self.afterActivityEnd = afterActivityEnd
            self.afterActivityEndDelayNanos = afterActivityEndDelayNanos
        }

        func connect() async throws {
            if let connectError { throw connectError }
        }

        func send(_ data: Data) async throws {
            let (count, limit) = lock.withLock { (sent.count, sendErrorAfter) }
            if let limit, count >= limit {
                throw URLError(.networkConnectionLost)
            }
            let isActivityEnd = Self.frameKind(data) == "activityEnd"
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                sent.append(data)
                guard isActivityEnd else { return nil }
                activityEndSeen = true
                let w = activityEndWaiter
                activityEndWaiter = nil
                return w
            }
            waiter?.resume()
        }

        func receive() async throws -> Data {
            if receiveHangs {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                throw URLError(.timedOut)
            }
            if let next = lock.withLock({ inbox.isEmpty ? nil : inbox.removeFirst() }) {
                return next
            }
            if lock.withLock({ !afterActivityEnd.isEmpty }) {
                await waitForActivityEnd()
                if afterActivityEndDelayNanos > 0 {
                    try await Task.sleep(nanoseconds: afterActivityEndDelayNanos)
                }
                if let next = lock.withLock({ afterActivityEnd.isEmpty ? nil : afterActivityEnd.removeFirst() }) {
                    return next
                }
            }
            // Nothing left to say: park rather than spinning, like a real socket
            // waiting on a server that has gone quiet.
            try await Task.sleep(nanoseconds: 30_000_000_000)
            throw URLError(.timedOut)
        }

        private func waitForActivityEnd() async {
            await withCheckedContinuation { continuation in
                let alreadySeen = lock.withLock { () -> Bool in
                    if activityEndSeen { return true }
                    activityEndWaiter = continuation
                    return false
                }
                if alreadySeen { continuation.resume() }
            }
        }

        func close() {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                closeCount += 1
                let w = activityEndWaiter
                activityEndWaiter = nil
                return w
            }
            waiter?.resume()
        }

        private static func frameKind(_ data: Data) -> String? {
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            if root["setup"] != nil { return "setup" }
            guard let realtime = root["realtimeInput"] as? [String: Any] else { return nil }
            if realtime["activityStart"] != nil { return "activityStart" }
            if realtime["activityEnd"] != nil { return "activityEnd" }
            if realtime["audio"] != nil { return "audio" }
            return nil
        }

        /// What was actually put on the wire, in order, as decoded JSON keys.
        var sentKinds: [String] {
            lock.withLock { sent.compactMap(Self.frameKind) }
        }
    }

    private func frame(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func setupCompleteFrame() -> Data { frame(["setupComplete": [:] as [String: Any]]) }
    private func finalFrame(_ text: String, turnComplete: Bool = false) -> Data {
        var content: [String: Any] = ["inputTranscription": ["text": text]]
        if turnComplete { content["turnComplete"] = true }
        return frame(["serverContent": content])
    }
    private func partialFrame(_ text: String) -> Data {
        frame(["serverContent": ["interimInputTranscription": ["text": text]]])
    }
    private func turnCompleteFrame() -> Data {
        frame(["serverContent": ["turnComplete": true]])
    }

    private func makeSession(_ transport: FakeTransport, ring: PCMRing = PCMRing()) -> LiveTranscriptionSession {
        LiveTranscriptionSession(transport: transport, setup: LiveSetup(), ring: ring)
    }

    // MARK: - The happy path

    func testCleanSessionCompletesWithFinalText() async throws {
        let transport = FakeTransport(
            script: [setupCompleteFrame()],
            afterActivityEnd: [finalFrame("Ship it on Friday.", turnComplete: true)]
        )
        let session = makeSession(transport)
        try await session.start()
        session.enqueue(Data(repeating: 0x01, count: 3_328))
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 2.0)
        XCTAssertEqual(outcome, .completed("Ship it on Friday."))
    }

    func testFinishWaitsForPostActivityEndFinalAndMatchesMode() async throws {
        // Mid-turn final lands before activityEnd; the authoritative completion
        // arrives 120ms AFTER activityEnd. Both modes must wait for turnComplete.
        let smartTransport = FakeTransport(
            script: [setupCompleteFrame(), finalFrame("Ship it")],
            afterActivityEnd: [finalFrame("Ship it on Friday.", turnComplete: true)],
            afterActivityEndDelayNanos: 120_000_000
        )
        let smartSession = LiveTranscriptionSession(transport: smartTransport, setup: LiveSetup(smart: true))
        try await smartSession.start()
        try await Task.sleep(nanoseconds: 80_000_000)
        let smartOutcome = await smartSession.finish(deadline: 2.0)
        XCTAssertEqual(smartOutcome, .completed("Ship it on Friday."),
                       "SMART must wait for turnComplete and replace earlier cumulative finals")

        let verbatimTransport = FakeTransport(
            script: [setupCompleteFrame(), finalFrame("Ship it.")],
            afterActivityEnd: [finalFrame("On Friday."), frame(["serverContent": ["generationComplete": true]])],
            afterActivityEndDelayNanos: 120_000_000
        )
        let verbatimSession = LiveTranscriptionSession(transport: verbatimTransport, setup: LiveSetup(smart: false))
        try await verbatimSession.start()
        try await Task.sleep(nanoseconds: 80_000_000)
        let verbatimOutcome = await verbatimSession.finish(deadline: 2.0)
        XCTAssertEqual(verbatimOutcome, .completed("Ship it. On Friday."),
                       "VERBATIM must wait for generationComplete/turnComplete and append segments")
    }

    func testMidTurnFinalWithoutTurnCompletionFallsBack() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("Ship it")])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 80_000_000)
        let outcome = await session.finish(deadline: 0.3)
        guard case .unusable(let why) = outcome else {
            return XCTFail("unconfirmed turn must not insert a potentially truncated transcript: \(outcome)")
        }
        XCTAssertEqual(LiveStats.classify(why), .noFinal)
    }

    func testCombinedInterimAndFinalAndSmartClearAreDecoded() async throws {
        let combined = frame([
            "serverContent": [
                "interimInputTranscription": ["text": "maybe"],
                "inputTranscription": ["text": "approved"],
                "turnComplete": true,
            ],
        ])
        let combinedSession = LiveTranscriptionSession(
            transport: FakeTransport(script: [setupCompleteFrame(), combined]),
            setup: LiveSetup(smart: true)
        )
        try await combinedSession.start()
        let combinedOutcome = await combinedSession.finish(deadline: 2.0)
        XCTAssertEqual(combinedOutcome, .completed("approved"))

        // Voice edit clearing text emits inputTranscription with text omitted.
        let clearFrame = frame([
            "serverContent": [
                "inputTranscription": [:] as [String: Any],
                "turnComplete": true,
            ],
        ])
        let clearedSession = LiveTranscriptionSession(
            transport: FakeTransport(
                script: [setupCompleteFrame(), finalFrame("old words")],
                afterActivityEnd: [clearFrame]
            ),
            setup: LiveSetup(smart: true)
        )
        try await clearedSession.start()
        try await Task.sleep(nanoseconds: 80_000_000)
        let clearedOutcome = await clearedSession.finish(deadline: 2.0)
        guard case .unusable = clearedOutcome else {
            return XCTFail("SMART clear frame must wipe prior text, got \(clearedOutcome)")
        }
    }

    /// The ordering guarantee that stops the user's last words being cut off:
    /// activityEnd must reach the wire AFTER every audio chunk queued before it.
    func testActivityEndNeverOvertakesQueuedAudio() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("done", turnComplete: true)])
        let session = makeSession(transport)
        try await session.start()
        for _ in 0..<12 { session.enqueue(Data(repeating: 0x02, count: 3_328)) }
        _ = await session.finish(deadline: 2.0)

        let kinds = transport.sentKinds
        let endIndex = try XCTUnwrap(kinds.firstIndex(of: "activityEnd"))
        let audioIndices = kinds.enumerated().filter { $0.element == "audio" }.map(\.offset)
        XCTAssertFalse(audioIndices.isEmpty, "audio must actually have been sent")
        XCTAssertTrue(audioIndices.allSatisfy { $0 < endIndex },
                      "every audio chunk must precede activityEnd — the server finalizes on what it has")
    }

    func testSetupIsSentBeforeActivityStart() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("x", turnComplete: true)])
        let session = makeSession(transport)
        try await session.start()
        _ = await session.finish(deadline: 1.0)
        let kinds = transport.sentKinds
        XCTAssertEqual(kinds.first, "setup")
        XCTAssertEqual(kinds.dropFirst().first, "activityStart")
    }

    // MARK: - Everything that must fall back

    /// The failure the whole design is arranged around: dropped audio yields a
    /// fluent-but-truncated transcript. It must NEVER be promoted.
    func testDroppedAudioDisqualifiesTheSession() async throws {
        // A ring so small that streaming more than a second guarantees eviction.
        let ring = PCMRing(seconds: 1.0)
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("…by Friday.", turnComplete: true)])
        let session = LiveTranscriptionSession(transport: transport, setup: LiveSetup(), ring: ring)
        // Fill before start so nothing can drain it: the socket is not pumping yet.
        for _ in 0..<40 { ring.append(Data(repeating: 0x03, count: 3_328)) }
        XCTAssertTrue(ring.didDrop, "precondition: the ring must have evicted")

        try await session.start()
        let outcome = await session.finish(deadline: 1.0)
        guard case .unusable(let why) = outcome else {
            return XCTFail("a truncated stream must be unusable, got \(outcome)")
        }
        XCTAssertTrue(why.contains("truncated"), "the reason should name truncation, got: \(why)")
    }

    func testSetupTimeoutIsThrownNotSwallowed() async {
        let transport = FakeTransport(script: [])
        transport.receiveHangs = true
        let session = makeSession(transport)
        do {
            try await session.start(setupTimeout: 0.2)
            XCTFail("start must throw when setup never completes")
        } catch {
            // Any throw is correct — the caller falls back to batch either way.
        }
    }

    func testConnectFailureThrows() async {
        let transport = FakeTransport(script: [])
        transport.connectError = URLError(.notConnectedToInternet)
        let session = makeSession(transport)
        do {
            try await session.start(setupTimeout: 0.5)
            XCTFail("start must throw when the socket cannot connect")
        } catch {}
    }

    func testServerErrorEnvelopeIsRefused() async {
        let transport = FakeTransport(script: [frame(["error": ["message": "API key not valid"]])])
        let session = makeSession(transport)
        do {
            try await session.start(setupTimeout: 1.0)
            XCTFail("an error envelope during setup must throw")
        } catch {
            XCTAssertEqual(error as? LiveError, .refused("API key not valid"))
        }
    }

    func testNoFinalBeforeDeadlineIsUnusable() async throws {
        // Setup succeeds, then the server says nothing more.
        let transport = FakeTransport(script: [setupCompleteFrame()])
        let session = makeSession(transport)
        try await session.start()
        session.enqueue(Data(repeating: 0x04, count: 1_024))
        let outcome = await session.finish(deadline: 0.4)
        guard case .unusable = outcome else {
            return XCTFail("no final transcript must be unusable, got \(outcome)")
        }
    }

    func testGoAwayMakesTheSessionUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), frame(["goAway": [:] as [String: Any]])])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 0.5)
        guard case .unusable = outcome else {
            return XCTFail("goAway must be unusable, got \(outcome)")
        }
    }

    func testSendFailureMidStreamIsUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("partial words")])
        let session = makeSession(transport)
        try await session.start()
        // setup + activityStart already sent; fail on the next write.
        transport.sendErrorAfter = 2
        for _ in 0..<4 { session.enqueue(Data(repeating: 0x05, count: 3_328)) }
        try await Task.sleep(nanoseconds: 150_000_000)
        let outcome = await session.finish(deadline: 0.5)
        guard case .unusable = outcome else {
            return XCTFail("a mid-stream send failure must be unusable, got \(outcome)")
        }
    }

    // MARK: - Partials must never become the transcript

    func testPartialsAreNeverPromotedToTheOutcome() async throws {
        let transport = FakeTransport(script: [
            setupCompleteFrame(),
            partialFrame("ship it on fry"),
            partialFrame("ship it on friday"),
            finalFrame("Ship it on Friday.", turnComplete: true),
        ])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 200_000_000)
        let outcome = await session.finish(deadline: 1.5)
        XCTAssertEqual(outcome, .completed("Ship it on Friday."),
                       "the outcome must be the FINAL text, never the last interim")
    }

    func testPartialOnlySessionIsUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), partialFrame("half a thought")])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 0.4)
        guard case .unusable = outcome else {
            return XCTFail("interim text alone must never be usable, got \(outcome)")
        }
    }

    // MARK: - Lifecycle

    func testAbortIsIdempotent() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("x")])
        let session = makeSession(transport)
        try await session.start()
        await session.abort()
        await session.abort()
        await session.abort()
        XCTAssertEqual(transport.closeCount, 1, "close must happen exactly once however many aborts arrive")
    }

    func testFinishBeforeStartIsUnusableNotACrash() async {
        let transport = FakeTransport(script: [])
        let session = makeSession(transport)
        let outcome = await session.finish(deadline: 0.2)
        guard case .unusable = outcome else {
            return XCTFail("finishing a session that never started must be unusable")
        }
    }

    func testEmptyFinalIsUnusable() async throws {
        let transport = FakeTransport(script: [setupCompleteFrame(), finalFrame("   ", turnComplete: true)])
        let session = makeSession(transport)
        try await session.start()
        try await Task.sleep(nanoseconds: 120_000_000)
        let outcome = await session.finish(deadline: 0.5)
        guard case .unusable = outcome else {
            return XCTFail("whitespace-only text must not be inserted, got \(outcome)")
        }
    }
}
