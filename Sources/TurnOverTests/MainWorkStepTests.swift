// SPDX-License-Identifier: GPL-3.0-or-later
// The step inside the main thread's work, and the slow-question line (4 December 2026). Logic evidence only: the label
// store, the words, and the health check's hook, driven by its clock seam. No app is asked and nothing waits.
import Foundation
import TurnOverCore

func mainWorkStepTests() {
    test("main work step: said after the news, each with its own age; no step leaves the old wording") {
        let w = Core.MainWork(what: "AXValueChanged", pid: 123, at: 1_000_000_000, step: "focus object: its role and value",
                              stepAt: 5_000_000_000)
        expect(Core.describe(w, now: 7_000_000_000),
               "AXValueChanged (pid 123), begun 6.0 s ago; step: focus object: its role and value, begun 2.0 s ago")
        expect(Core.describe(Core.MainWork(what: "AXTitleChanged", pid: 7, at: 0), now: 1_000_000_000),
               "AXTitleChanged (pid 7), begun 1.0 s ago")
    }
    test("main work step: a step keeps the news it belongs to; new news starts with no step, or its own") {
        let saved = Core.mainWork.value
        defer { Core.mainWork.value = saved }
        Core.noteMainWork("AXFocusedUIElementChanged", pid: 42)
        let begun = Core.mainWork.value
        Core.noteMainStep("no role")
        let stepped = Core.mainWork.value
        expect(stepped.what, "AXFocusedUIElementChanged")
        expect(stepped.pid, 42)
        expect(stepped.at, begun.at)
        expect(stepped.step, "no role")
        check(stepped.stepAt >= begun.at, "the step's time is its own")
        Core.noteMainWork("AXLoadComplete", pid: 43)
        expect(Core.mainWork.value.step, "")
        Core.noteMainWork("delayed after page news", pid: 43, step: "whether the page changed, read again if so")
        expect(Core.mainWork.value.step, "whether the page changed, read again if so")
        expect(Core.mainWork.value.stepAt, Core.mainWork.value.at)
    }
    test("slow question line: thread, process, time and attribute; the main thread's step only when it asked") {
        let w = Core.MainWork(what: "AXTitleChanged", pid: 9, at: 1_000_000_000, step: "title news: the focus's name event",
                              stepAt: 1_000_000_000)
        let onMain = AXHealth.SlowQuestion(pid: 9, ns: 2_004_000_000, onMain: true, attribute: "AXTitle")
        expect(Core.slowQuestionLine(onMain, work: w, now: 3_000_000_000),
               "slow question: 2004 ms to pid 9, asking AXTitle, on the main thread, which had begun: AXTitleChanged (pid 9), "
               + "begun 2.0 s ago; step: title news: the focus's name event, begun 2.0 s ago")
        let offMain = AXHealth.SlowQuestion(pid: 10, ns: 600_000_000, onMain: false, attribute: nil)
        expect(Core.slowQuestionLine(offMain, work: w, now: 3_000_000_000),
               "slow question: 600 ms to pid 10, attribute not known here, off the main thread")
    }
    test("not answering line: which thread asked, and what the main thread had begun") {
        let w = Core.MainWork(what: "AXValueChanged", pid: 538, at: 0, step: "valueChange", stepAt: 500_000_000)
        expect(Core.unansweredContext(onMain: true, work: w, now: 2_000_000_000),
               "asked on the main thread; the main thread had begun: AXValueChanged (pid 538), begun 2.0 s ago; step: valueChange, begun 1.5 s ago")
        expect(Core.unansweredContext(onMain: false, work: Core.MainWork(what: "", pid: 0, at: 0), now: 1),
               "asked off the main thread; the main thread had begun: nothing labelled yet")
    }
    test("slow question hook: called once past half a second, with the attribute passed; never for a quick question") {
        let fakePID = pid_t(Int32.max - 120)
        let heard = Locked<[AXHealth.SlowQuestion]>([])
        let saved = AXHealth.onSlowQuestion
        AXHealth.onSlowQuestion = { q in heard.lock.lock(); heard.unsafeValue.append(q); heard.lock.unlock() }
        defer { AXHealth.onSlowQuestion = saved; AXHealth.forget(pid: fakePID) }
        var quick: [UInt64] = [100, 100 + 20_000_000]
        _ = AXHealth.query(pid: fakePID, attribute: "AXRole", clock: { quick.removeFirst() }) { .success }
        expect(heard.value.count, 0)
        var edge: [UInt64] = [100, 100 + AXHealth.slowQuestionNs]
        _ = AXHealth.query(pid: fakePID, attribute: "AXRole", clock: { edge.removeFirst() }) { .success }
        expect(heard.value.count, 0)
        var slow: [UInt64] = [100, 100 + 700_000_000]
        _ = AXHealth.query(pid: fakePID, attribute: "AXValue", clock: { slow.removeFirst() }) { .success }
        expect(heard.value, [AXHealth.SlowQuestion(pid: fakePID, ns: 700_000_000, onMain: Thread.isMainThread, attribute: "AXValue")])
    }
}
