// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ApplicationServices
import AXFixtures
import TurnOverCore

func calendarEventTests() {
    let meetingAtRoom2 = "Team meeting, Room 2. Starts on 4 May 2030 at 14:00 and ends at 15:00."
    let followUp = "Team meeting follow-up. Starts on 4 May 2030 at 13:00 and ends at 13:30."

    test("Calendar: saving selects the exact event and opening reads one list") {
        replayCalendarSave(first: (nil, followUp), second: (nil, meetingAtRoom2),
                           expectedFocus: 6, checkOpening: true)
    }

    test("Calendar: a localized or multi-day event's explicit title outranks a matching description") {
        let localized = "Team meeting. Commence le 4 mai 2030 à 14 h, se termine le 5 mai 2030 à 15 h."
        replayCalendarSave(first: (nil, meetingAtRoom2), second: ("Team meeting", localized), expectedFocus: 6)
    }

    test("Calendar: a different explicit title disqualifies an otherwise matching description") {
        replayCalendarSave(first: ("Team meeting, Room 2", meetingAtRoom2),
                           second: (nil, meetingAtRoom2), expectedFocus: 6)
    }

    test("Calendar: two matching description headings leave focus on the day") {
        replayCalendarSave(first: (nil, meetingAtRoom2), second: (nil, meetingAtRoom2), expectedFocus: 4)
    }

    test("Calendar: two exact explicit titles leave focus on the day") {
        replayCalendarSave(first: ("Team meeting", meetingAtRoom2),
                           second: ("Team meeting", meetingAtRoom2), expectedFocus: 4)
    }

    test("Calendar: an unrecognized multi-day description alone leaves focus on the day") {
        replayCalendarSave(first: (nil, followUp),
                           second: (nil, "Team meeting. Starts on 4 May 2030 at 14:00 and ends on 5 May 2030 at 15:00."),
                           expectedFocus: 4)
    }
}

private func replayCalendarSave(first: (title: String?, description: String),
                                second: (title: String?, description: String),
                                expectedFocus: Int, checkOpening: Bool = false) {
    guard AXReplay.isAvailable else { return }
    let bundle = "com.apple.iCal"
    var editing = AXFixture(app: "Calendar", bundle: bundle, recorded: "synthetic", root: 1, application: 0, focus: 8, nodes: [
        .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXFocusedWindow": .element(1), "AXFocusedUIElement": .element(8)]),
        .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([2])]),
        .init(id: 2, attrs: ["AXRole": .string("AXSplitGroup"), "AXChildren": .elements([3])]),
        .init(id: 3, attrs: ["AXRole": .string("AXGroup"), "AXIdentifier": .string("week-container"), "AXChildren": .elements([4])]),
        .init(id: 4, attrs: ["AXRole": .string("AXList"), "AXIdentifier": .string("day-column-2030-05-04"), "AXChildren": .elements([5, 6]), "AXParent": .element(3)]),
        // Event rows omit the parent link so shared focus handling cannot reread the day for sibling context.
        .init(id: 5, attrs: ["AXRole": .string("AXStaticText"), "AXDescription": .string(first.description)]),
        .init(id: 6, attrs: ["AXRole": .string("AXButton"), "AXDescription": .string(second.description)]),
        .init(id: 7, attrs: ["AXRole": .string("AXPopover"), "AXChildren": .elements([8, 9, 10])]),
        .init(id: 8, attrs: ["AXRole": .string("AXTextField"), "AXIdentifier": .string("title-field"), "AXValue": .string("Team meeting"), "AXParent": .element(7)]),
        .init(id: 9, attrs: ["AXRole": .string("AXButton"), "AXIdentifier": .string("date-time-button"), "AXDescription": .string("4 May 2030 14:00 – 15:00")]),
        .init(id: 10, attrs: ["AXRole": .string("AXTextField"), "AXIdentifier": .string("location-field"), "AXValue": .string("Room 2")]),
    ])
    editing.nodes[5].attrs["AXTitle"] = first.title.map { .string($0) }
    editing.nodes[6].attrs["AXTitle"] = second.title.map { .string($0) }
    var closed = editing
    closed.nodes[0].attrs["AXFocusedUIElement"] = .element(4)
    closed.focus = 4
    AXReplay.load(editing)
    let savedFocus = API.focusObject, savedAncestors = API.focusAncestors, savedInterceptor = API.focusTreeInterceptor
    let savedPoster = KeyboardGesture.poster, savedReads = AXReplay.reads
    let posted = Locked<[String]>([])
    KeyboardGesture.poster = { gesture in
        posted.lock.withLock { posted.unsafeValue.append(gesture.identifier) }
    }
    defer {
        KeyboardGesture.poster = savedPoster
        AXReplay.reads = savedReads
        API.setFocusObject(savedFocus, ancestors: savedAncestors, interceptor: savedInterceptor)
        AXReplay.unload()
    }
    guard let type = AppModuleHandler.shared.moduleType(for: bundle),
          let enter = KeyboardGesture(identifier: "kb:enter") else {
        check(false, "Calendar and Return are available")
        return
    }
    let module = type.init(pid: AXReplay.floor + 4, bundleIdentifier: bundle, appName: "Calendar")
    defer { module.terminate() }
    guard let save = module.script(for: enter), save.name == "cal_boxSave" else {
        check(false, "Return saves the event box")
        return
    }
    save.handler(enter)
    AXReplay.load(closed)
    AXReplay.reads = []
    let deadline = Date().addingTimeInterval(3)
    while AXReplay.sets.isEmpty, Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    expect(AXReplay.sets.first { $0.attribute == "AXFocused" }?.id, expectedFocus, "focus goes to the matching event or its day")
    if expectedFocus == 4 {
        // Shared focus handling can also read the day when it receives the day's own AX element.
        return
    }
    expect(AXReplay.reads?.filter { $0.id == 4 && $0.attribute == "AXChildren" }.count, 1, "the saved event is taken from the list that matched it")
    guard checkOpening else { return }

    API.setFocusObject(ObjectFactory.make(AXReplay.element(4)), ancestors: [])
    guard let open = module.script(for: enter), open.name == "cal_open" else {
        check(false, "Return opens the saved event")
        return
    }
    AXReplay.reads = []
    open.handler(enter)
    expect(AXReplay.actions.filter { $0.action == "AXPress" }.map(\.id), [6])
    expect(AXReplay.reads?.filter { $0.id == 4 && $0.attribute == "AXChildren" }.count, 1, "opening checks and indexes the same list")

    closed.nodes[4].attrs["AXChildren"] = .elements([5])
    AXReplay.load(closed)
    open.handler(enter)
    check(AXReplay.actions.isEmpty, "a shorter list has no event at the saved index")
    expect(posted.value, [enter.identifier, enter.identifier], "Return goes to Calendar when saving and when the selected event is gone")
}
