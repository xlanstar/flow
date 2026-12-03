import FlowModuleAPI
import Testing

struct LatestMailboxTests {
    @Test func keepsOnlyTheLatest() {
        let mailbox = LatestMailbox<Int>()
        #expect(mailbox.take() == nil)
        for value in 0..<100 { mailbox.post(value) }
        #expect(mailbox.hasValue)
        #expect(mailbox.take() == 99)
        #expect(mailbox.take() == nil)
        mailbox.post(5)
        #expect(mailbox.take() == 5)
    }

    @Test func releasesReplacedAndLeftValues() {
        final class Tracked {
            let live: ManagedCounter
            init(_ live: ManagedCounter) {
                self.live = live
                live.increment()
            }

            deinit { live.decrement() }
        }
        let live = ManagedCounter()
        do {
            let mailbox = LatestMailbox<Tracked>()
            for _ in 0..<10 { mailbox.post(Tracked(live)) }
            #expect(live.value == 1, "Replaced values are released by `post`")
            _ = mailbox.take()
            #expect(live.value == 0)
            mailbox.post(Tracked(live))
        }
        #expect(live.value == 0, "Released with the mailbox")
    }

    @Test(.timeLimit(.minutes(1)))
    func takesIncreasingValuesAcrossThreads() async {
        let mailbox = LatestMailbox<Int>()
        let total = 1_000_000
        let regressions = ManagedCounter()
        async let producer: Void = onThread("producer") {
            for value in 0..<total { mailbox.post(value) }
        }
        async let consumer: Void = onThread("consumer") {
            var last = -1
            while last < total - 1 {
                guard let value = mailbox.take() else { continue }
                if value <= last { regressions.increment() }
                last = value
            }
        }
        _ = await (producer, consumer)
        #expect(regressions.value == 0)
    }
}
