import Foundation
import PlatformServices
import XCTest
@testable import PlatformWindows

final class WindowsStatusItemTests: XCTestCase {
    private final class Transport: WindowsTrayTransport {
        var adds: [(item: WindowsTrayItem, reply: (Bool) -> Void)] = []
        var modifies: [WindowsTrayItem] = []
        var removed: [UInt64] = []
        var observers: [(WindowsTrayEvent) -> Void] = []

        func add(_ item: WindowsTrayItem, reply: @escaping (Bool) -> Void) {
            adds.append((item, reply))
        }

        func modify(_ item: WindowsTrayItem) {
            modifies.append(item)
        }

        func remove(id: UInt64) {
            removed.append(id)
        }

        func observe(_ handler: @escaping (WindowsTrayEvent) -> Void) -> PlatformObservation {
            observers.append(handler)
            return PlatformBlockObservation({})
        }

        func accept(_ value: Bool, at index: Int = 0) {
            adds[index].reply(value)
        }

        func send(_ event: WindowsTrayEvent) {
            observers.forEach { $0(event) }
        }
    }

    private func menu(_ title: String = "Open") -> [PlatformStatusMenuItem] {
        [
            PlatformStatusMenuItem(id: "open", title: title),
            .separator(id: "sep"),
            PlatformStatusMenuItem(id: "mute", title: "Mute", isChecked: true, children: [PlatformStatusMenuItem(id: "child", title: "Child")]),
            PlatformStatusMenuItem(id: "disabled", title: "Disabled", isEnabled: false),
        ]
    }

    func testRegistrationActivationAndMenuCommands() {
        let transport = Transport()
        let item = WindowsStatusItem(transport: transport, title: "Telegram", icon: PlatformStatusIcon(name: "tg"), tooltip: "Telegram", menu: menu())
        XCTAssertEqual(transport.adds.count, 1)
        let registered = transport.adds[0].item
        XCTAssertGreaterThan(registered.id, 0)
        XCTAssertEqual(registered.tooltip, "Telegram")
        XCTAssertFalse(item.isAvailable)
        transport.accept(true)
        XCTAssertTrue(item.isAvailable)

        var activations = 0
        var actions: [String] = []
        item.onActivate = { activations += 1 }
        item.onMenuAction = { actions.append($0) }
        transport.send(.activated)
        let commands = registered.menu
        transport.send(.menuCommand(commands[0].commandID))
        transport.send(.menuCommand(commands[2].children[0].commandID))
        transport.send(.menuCommand(commands[3].commandID))
        transport.send(.menuCommand(9999))
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(actions, ["open", "child"])
    }

    func testMenuUpdatesUseMonotonicCommandIDsAndIgnoreStaleCommands() {
        let transport = Transport()
        let item = WindowsStatusItem(transport: transport, title: "Telegram", menu: menu())
        transport.accept(true)
        let old = transport.adds[0].item.menu.map(\.commandID)
        item.setMenu(menu())
        XCTAssertTrue(transport.modifies.isEmpty)
        item.setMenu([PlatformStatusMenuItem(id: "new", title: "New")])
        XCTAssertEqual(transport.modifies.count, 1)
        let newMenu = transport.modifies[0].menu
        XCTAssertEqual(newMenu.count, 1)
        XCTAssertGreaterThan(newMenu[0].commandID, old.max()!)
        var actions: [String] = []
        item.onMenuAction = { actions.append($0) }
        transport.send(.menuCommand(old[0]))
        transport.send(.menuCommand(newMenu[0].commandID))
        XCTAssertEqual(actions, ["new"])
    }

    func testTooltipSanitizationAndIdempotentUpdates() {
        let transport = Transport()
        let item = WindowsStatusItem(transport: transport, title: "Telegram", tooltip: "old")
        transport.accept(true)
        item.setTooltip("old")
        XCTAssertTrue(transport.modifies.isEmpty)
        let long = "\0" + String(repeating: "a", count: 126) + "😀" + "\0tail"
        item.setTooltip(long)
        XCTAssertEqual(transport.modifies.count, 1)
        let tip = transport.modifies[0].tooltip
        XCTAssertFalse(tip.contains("\0"))
        XCTAssertEqual(tip.utf16.count, 126)
        XCTAssertEqual(WindowsStatusItem.sanitizeTooltip("😀" + String(repeating: "b", count: 126)).utf16.count, 127)
        XCTAssertEqual(WindowsStatusItem.sanitizeTooltip("a\0b"), "ab")
        item.setIcon(PlatformStatusIcon(name: "one"))
        XCTAssertEqual(transport.modifies.count, 2)
        item.setIcon(PlatformStatusIcon(name: "one"))
        XCTAssertEqual(transport.modifies.count, 2)
    }

    func testPendingUpdateAndStaleRegistrationReplies() {
        let transport = Transport()
        let item = WindowsStatusItem(transport: transport, title: "Telegram", tooltip: "one")
        let firstID = transport.adds[0].item.id
        item.setTooltip("two")
        XCTAssertTrue(transport.modifies.isEmpty)
        transport.accept(true, at: 0)
        XCTAssertEqual(transport.modifies.count, 1)
        XCTAssertEqual(transport.modifies[0].tooltip, "two")

        transport.send(.shellLost)
        XCTAssertFalse(item.isAvailable)
        transport.send(.taskbarCreated)
        XCTAssertEqual(transport.adds.count, 2)
        let secondID = transport.adds[1].item.id
        XCTAssertGreaterThan(secondID, firstID)
        transport.send(.taskbarCreated)
        XCTAssertEqual(transport.adds.count, 3)
        transport.accept(false, at: 2)
        XCTAssertFalse(item.isAvailable)
        transport.accept(true, at: 1)
        XCTAssertFalse(item.isAvailable)
        transport.accept(true, at: 2)
        XCTAssertTrue(item.isAvailable)
        transport.accept(false, at: 0)
        XCTAssertTrue(item.isAvailable)
    }

    func testRejectedRegistrationCanRetryAndRemovalIsIdempotent() {
        let transport = Transport()
        let item = WindowsStatusItem(transport: transport, title: "Telegram")
        transport.accept(false)
        XCTAssertFalse(item.isAvailable)
        transport.send(.taskbarCreated)
        XCTAssertEqual(transport.adds.count, 2)
        transport.accept(true, at: 1)
        XCTAssertTrue(item.isAvailable)
        let id = transport.adds[1].item.id

        var actions = 0
        item.onActivate = { actions += 1 }
        item.remove()
        item.remove()
        XCTAssertEqual(transport.removed, [id])
        transport.send(.activated)
        transport.send(.menuCommand(1))
        transport.send(.taskbarCreated)
        XCTAssertEqual(actions, 0)
        XCTAssertEqual(transport.adds.count, 2)
    }
}
