import Foundation
import os

private let log = Logger(subsystem: "dev.local.TVMonitorControl", category: "tv")

@MainActor
final class TVController: ObservableObject {
    @Published private(set) var statuses: [UUID: String] = [:]

    private let store: ConfigStore
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var desiredOn: Bool?

    /// Volume commands are suspended while the screens are meant to be off.
    lazy var volume = VolumeController(store: store) { [weak self] in
        MainActor.assumeIsolated { self?.desiredOn != false }
    }

    init(store: ConfigStore) {
        self.store = store
    }

    // MARK: Entry points

    /// Called by the power monitor. Ignores repeated events for the same state.
    func screensChanged(on: Bool) {
        if on {
            guard desiredOn != true else { return }
            setAll(on: true)
        } else if desiredOn == false {
            // Already meant to be off, but a TV may have been switched back on since (a remote
            // screen-sharing session wakes the displays, the TV remote, a failed earlier attempt).
            // Off is idempotent, so re-send it, except to TVs still working on it.
            for tv in store.tvs where tv.enabled && statuses[tv.id] != Self.turningOffStatus {
                set(tv.id, on: false)
            }
        } else {
            setAll(on: false)
        }
    }

    private static let turningOffStatus = "Turning off…"

    /// Manual trigger (menu / test buttons); always acts.
    func setAll(on: Bool) {
        desiredOn = on
        if !on { volume.disconnectAll() }
        for tv in store.tvs where tv.enabled { set(tv.id, on: on) }
    }

    func set(_ id: UUID, on: Bool) {
        tasks[id]?.cancel()
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            if on { await self.turnOn(id) } else { await self.turnOff(id) }
        }
    }

    func status(_ id: UUID) -> String { statuses[id] ?? "" }

    // MARK: Pairing / discovery

    /// Connects (showing the pairing prompt on the TV if needed), stores the key,
    /// fills in the MAC and the list of inputs.
    func pair(_ id: UUID) async {
        guard let tv = store.tv(id) else { return }
        setStatus(id, "Connecting… accept the prompt on the TV if it appears")
        let client = tv.tvType.makeConnection(host: tv.ip, credential: tv.clientKey)
        defer { client.close() }
        do {
            try await client.connect(pairingTimeout: 60)
            store.update(id) { $0.clientKey = client.credential }
            let inputs = await client.listInputs()
            if !inputs.isEmpty { store.update(id) { $0.knownInputs = inputs } }
            if store.tv(id)?.mac.isEmpty == true, let mac = await WakeOnLAN.lookupMAC(ip: tv.ip) {
                store.update(id) { $0.mac = mac }
            }
            setStatus(id, "Paired")
        } catch {
            setStatus(id, "Pairing failed: \(error.localizedDescription)")
        }
    }

    /// Sets the input source name on every enabled TV that has the option switched on.
    func applyInputNames() {
        for tv in store.tvs where tv.enabled && tv.setInputName {
            Task { await applyInputName(tv.id) }
        }
    }

    /// Sets the input source name on one TV (the "Set now" button), regardless of its toggle.
    func applyInputName(_ id: UUID) async {
        guard let tv = store.tv(id), !tv.inputLabel.isEmpty else { return }
        setStatus(id, "Setting input name…")
        let client = tv.tvType.makeConnection(host: tv.ip, credential: tv.clientKey)
        defer { client.close() }
        do {
            try await client.connect(pairingTimeout: 5)
            persistKey(id, client)
            try await client.setInputName(tv.inputLabel, input: tv.inputId)
            setStatus(id, "Input name set to \"\(tv.inputLabel)\"")
        } catch {
            setStatus(id, "Setting input name failed: \(error.localizedDescription)")
        }
    }

    func detectMAC(_ id: UUID) async {
        guard let tv = store.tv(id) else { return }
        setStatus(id, "Looking up MAC address…")
        if let mac = await WakeOnLAN.lookupMAC(ip: tv.ip) {
            store.update(id) { $0.mac = mac }
            setStatus(id, "MAC detected: \(mac)")
        } else {
            setStatus(id, "Could not find MAC (is the TV on and on the same subnet?)")
        }
    }

    // MARK: Operations

    private func turnOff(_ id: UUID) async {
        guard let tv = store.tv(id) else { return }
        setStatus(id, Self.turningOffStatus)
        // Retry like turnOn does: one TV can be briefly unreachable (network settling after a
        // screen-sharing session, TV still busy) while the others respond immediately.
        let deadline = Date().addingTimeInterval(60)
        var lastError = "TV did not respond"
        while !Task.isCancelled, Date() < deadline {
            let client = tv.tvType.makeConnection(host: tv.ip, credential: tv.clientKey)
            do {
                try await client.connect(pairingTimeout: 5)
                persistKey(id, client)
                // A newer on/off request replaced this task while we were connecting; never
                // send a stale command after it.
                guard !Task.isCancelled else { client.close(); return }
                try await client.turnOff(mode: tv.mode)
                client.close()
                setStatus(id, "Off")
                return
            } catch {
                lastError = error.localizedDescription
                client.close()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        if !Task.isCancelled {
            log.error("turnOff \(tv.name) failed: \(lastError)")
            setStatus(id, "Turn off failed: \(lastError)")
        }
    }

    private func turnOn(_ id: UUID) async {
        guard let tv = store.tv(id) else { return }
        setStatus(id, "Waking…")
        let deadline = Date().addingTimeInterval(90)
        var lastWoL = Date.distantPast
        var lastError = "TV did not respond"

        while !Task.isCancelled, Date() < deadline {
            if Date().timeIntervalSince(lastWoL) > 4 {
                WakeOnLAN.send(mac: tv.mac, ip: tv.ip)
                lastWoL = Date()
            }
            let client = tv.tvType.makeConnection(host: tv.ip, credential: tv.clientKey)
            do {
                try await client.connect(pairingTimeout: 5)
                persistKey(id, client)
                guard !Task.isCancelled else { client.close(); return }
                try await client.turnOn(mode: tv.mode, input: tv.inputId)
                client.close()
                setStatus(id, "On (\(tv.inputId))")
                return
            } catch {
                lastError = error.localizedDescription
                client.close()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        if !Task.isCancelled {
            log.error("turnOn \(tv.name) failed: \(lastError)")
            setStatus(id, "Wake failed: \(lastError)")
        }
    }

    private func persistKey(_ id: UUID, _ client: TVConnection) {
        if let key = client.credential, store.tv(id)?.clientKey != key {
            store.update(id) { $0.clientKey = key }
        }
    }

    private func setStatus(_ id: UUID, _ text: String) {
        statuses[id] = text
        log.info("\(self.store.tv(id)?.name ?? "?"): \(text)")
    }
}
