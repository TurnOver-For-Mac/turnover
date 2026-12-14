// SPDX-License-Identifier: GPL-3.0-or-later
import AXFixtures
import TurnOverAX
import TurnOverCore

func notificationBannerTests() {
    test("Notification Centre: finds live banners and existing alerts in their window") {
        let fixture = AXFixture(app: "Notification Centre", bundle: "com.apple.notificationcenterui",
                                recorded: "synthetic", root: 1, application: 0, focus: nil, nodes: [
            .init(id: 0, attrs: ["AXRole": .string("AXApplication"), "AXWindows": .elements([1])]),
            .init(id: 1, attrs: ["AXRole": .string("AXWindow"), "AXChildren": .elements([2, 3, 4])]),
            .init(id: 2, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXNotificationCenterAlert"),
                                "AXIdentifier": .string("public-alert")]),
            .init(id: 3, attrs: ["AXRole": .string("AXScrollArea"), "AXChildren": .elements([5])]),
            .init(id: 4, attrs: ["AXRole": .string("AXGroup"), "AXIdentifier": .string("unrelated-group")]),
            .init(id: 5, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXNotificationCenterBanner"),
                                "AXIdentifier": .string("public-banner")]),
        ])
        AXReplay.load(fixture)
        defer { AXReplay.unload() }

        let elements = AXHandler.notificationElements(in: [AXReplay.element(1)])
        expect(elements.compactMap { $0.string("AXIdentifier") }, ["public-banner", "public-alert"])
    }

    test("Notification Centre: a live banner waits for text and is announced only once") {
        func load(_ text: String) {
            AXReplay.load(.init(app: "Public notification", bundle: "test.notification", recorded: "synthetic",
                                root: 1, application: nil, focus: nil, nodes: [
                .init(id: 1, attrs: ["AXRole": .string("AXGroup"), "AXSubrole": .string("AXNotificationCenterBanner"),
                                     "AXIdentifier": .string("public-banner"), "AXChildren": .elements([2])]),
                .init(id: 2, attrs: ["AXRole": .string("AXStaticText"), "AXValue": .string(text)]),
            ]))
        }
        defer { AXReplay.unload() }
        var seen: [String] = []
        load(" ")
        let empty = AXHandler.scanNotifications([AXReplay.element(1)], speak: true, seen: &seen)
        expect(empty.messages, [])
        expect(empty.waiting, true)
        expect(seen, [])

        load("Public sample text")
        let ready = AXHandler.scanNotifications([AXReplay.element(1)], speak: true, seen: &seen)
        expect(ready.messages, ["Public sample text"])
        expect(ready.waiting, false)
        expect(AXHandler.scanNotifications([AXReplay.element(1)], speak: true, seen: &seen).messages, [])

        load("")
        var seeded: [String] = []
        expect(AXHandler.scanNotifications([AXReplay.element(1)], speak: false, seen: &seeded).waiting, false)
        load("Previously visible banner")
        expect(AXHandler.scanNotifications([AXReplay.element(1)], speak: true, seen: &seeded).messages, [])
    }
}
