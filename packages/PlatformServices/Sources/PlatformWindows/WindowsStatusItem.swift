import Foundation
import PlatformServices

public struct WindowsTrayMenuItem: Equatable, Sendable {
    public let commandID: UInt32
    public let title: String
    public let isEnabled: Bool
    public let isChecked: Bool
    public let isSeparator: Bool
    public let children: [WindowsTrayMenuItem]

    public init(commandID: UInt32, title: String, isEnabled: Bool, isChecked: Bool, isSeparator: Bool, children: [WindowsTrayMenuItem]) {
        self.commandID = commandID
        self.title = title
        self.isEnabled = isEnabled
        self.isChecked = isChecked
        self.isSeparator = isSeparator
        self.children = children
    }
}

public struct WindowsTrayItem: Equatable, Sendable {
    public let id: UInt64
    public let title: String
    public let iconName: String?
    public let tooltip: String
    public let menu: [WindowsTrayMenuItem]

    public init(id: UInt64, title: String, iconName: String?, tooltip: String, menu: [WindowsTrayMenuItem]) {
        self.id = id
        self.title = title
        self.iconName = iconName
        self.tooltip = tooltip
        self.menu = menu
    }
}

public enum WindowsTrayEvent: Equatable, Sendable {
    case activated
    case menuCommand(UInt32)
    case taskbarCreated
    case shellLost
}

public protocol WindowsTrayTransport: AnyObject {
    func add(_ item: WindowsTrayItem, reply: @escaping (Bool) -> Void)
    func modify(_ item: WindowsTrayItem)
    func remove(id: UInt64)
    func observe(_ handler: @escaping (WindowsTrayEvent) -> Void) -> PlatformObservation
}

public final class WindowsStatusItem: PlatformStatusItem {
    private let transport: WindowsTrayTransport
    private let title: String
    private let lock = NSLock()
    private var icon: PlatformStatusIcon?
    private var tooltip: String?
    private var menu: [PlatformStatusMenuItem]
    private var currentMenu: [WindowsTrayMenuItem] = []
    private var commands: [UInt32: String] = [:]
    private var nextCommandID: UInt32 = 0
    private var nextItemID: UInt64 = 0
    private var activeID: UInt64 = 0
    private var generation: UInt64 = 0
    private var available = false
    private var removed = false
    private var pendingUpdate = false
    private var observation: PlatformObservation?

    public var onActivate: (() -> Void)?
    public var onMenuAction: ((String) -> Void)?

    public init(transport: WindowsTrayTransport, title: String, icon: PlatformStatusIcon? = nil, tooltip: String? = nil, menu: [PlatformStatusMenuItem] = []) {
        self.transport = transport
        self.title = title
        self.icon = icon
        self.tooltip = tooltip
        self.menu = menu
        currentMenu = buildMenu(menu)
        observation = transport.observe { [weak self] event in self?.handle(event) }
        register()
    }

    deinit {
        observation?.cancel()
    }

    public var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return available
    }

    public func setIcon(_ icon: PlatformStatusIcon?) {
        lock.lock()
        guard icon != self.icon else {
            lock.unlock()
            return
        }
        self.icon = icon
        updateDescriptorLocked()
        lock.unlock()
    }

    public func setTooltip(_ tooltip: String?) {
        lock.lock()
        let sanitized = tooltip.map(Self.sanitizeTooltip)
        guard sanitized != self.tooltip.map(Self.sanitizeTooltip) else {
            lock.unlock()
            return
        }
        self.tooltip = tooltip
        updateDescriptorLocked()
        lock.unlock()
    }

    public func setMenu(_ menu: [PlatformStatusMenuItem]) {
        lock.lock()
        guard menu != self.menu else {
            lock.unlock()
            return
        }
        self.menu = menu
        commands = [:]
        currentMenu = buildMenu(menu)
        updateDescriptorLocked()
        lock.unlock()
    }

    public func remove() {
        lock.lock()
        guard !removed else {
            lock.unlock()
            return
        }
        removed = true
        available = false
        generation += 1
        pendingUpdate = false
        let observation = self.observation
        self.observation = nil
        let id = activeID
        lock.unlock()
        observation?.cancel()
        if id != 0 {
            transport.remove(id: id)
        }
    }

    static func sanitizeTooltip(_ text: String) -> String {
        var result = ""
        var units = 0
        for character in text where character != "\0" {
            let count = character.utf16.count
            if units + count > 127 { break }
            result.append(character)
            units += count
        }
        return result
    }

    private func register() {
        lock.lock()
        guard !removed else {
            lock.unlock()
            return
        }
        generation += 1
        let current = generation
        nextItemID += 1
        let itemID = nextItemID
        activeID = itemID
        available = false
        pendingUpdate = false
        let item = descriptorLocked(id: itemID)
        lock.unlock()
        transport.add(item) { [weak self] accepted in
            self?.registrationReplied(accepted, generation: current, id: itemID)
        }
    }

    private func registrationReplied(_ accepted: Bool, generation current: UInt64, id: UInt64) {
        var descriptor: WindowsTrayItem?
        lock.lock()
        guard !removed, current == generation, id == activeID else {
            lock.unlock()
            return
        }
        available = accepted
        if accepted && pendingUpdate {
            pendingUpdate = false
            descriptor = descriptorLocked(id: id)
        }
        lock.unlock()
        if let descriptor {
            transport.modify(descriptor)
        }
    }

    private func updateDescriptorLocked() {
        guard !removed else { return }
        if available {
            let descriptor = descriptorLocked(id: activeID)
            lock.unlock()
            transport.modify(descriptor)
            lock.lock()
        } else {
            pendingUpdate = true
        }
    }

    private func descriptorLocked(id: UInt64) -> WindowsTrayItem {
        WindowsTrayItem(id: id, title: title, iconName: icon?.name, tooltip: Self.sanitizeTooltip(tooltip ?? ""), menu: currentMenu)
    }

    private func buildMenu(_ items: [PlatformStatusMenuItem]) -> [WindowsTrayMenuItem] {
        items.map { item in
            if item.isSeparator {
                return WindowsTrayMenuItem(commandID: 0, title: "", isEnabled: false, isChecked: false, isSeparator: true, children: [])
            }
            nextCommandID &+= 1
            if nextCommandID == 0 {
                nextCommandID = 1
            }
            let command = nextCommandID
            commands[command] = item.id
            return WindowsTrayMenuItem(commandID: command, title: item.title, isEnabled: item.isEnabled, isChecked: item.isChecked, isSeparator: false, children: buildMenu(item.children))
        }
    }

    private func handle(_ event: WindowsTrayEvent) {
        switch event {
        case .activated:
            lock.lock()
            let active = !removed
            lock.unlock()
            if active { onActivate?() }
        case let .menuCommand(command):
            lock.lock()
            let itemID = removed ? nil : commands[command]
            lock.unlock()
            if let itemID, findItem(itemID, in: menu)?.isEnabled == true {
                onMenuAction?(itemID)
            }
        case .taskbarCreated:
            lock.lock()
            let shouldRegister = !removed
            available = false
            lock.unlock()
            if shouldRegister { register() }
        case .shellLost:
            lock.lock()
            available = false
            lock.unlock()
        }
    }

    private func findItem(_ id: String, in items: [PlatformStatusMenuItem]) -> PlatformStatusMenuItem? {
        for item in items {
            if item.id == id { return item }
            if let nested = findItem(id, in: item.children) { return nested }
        }
        return nil
    }
}
