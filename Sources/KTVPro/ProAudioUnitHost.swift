import AppKit
import AudioToolbox
import AVFoundation
import CoreAudioKit
import SwiftUI

// MARK: - macOS Native Audio Unit (AUv2 / AUv3) Plugin Host

struct AvailableAUPlugin: Identifiable, Hashable {
    let id: String
    let name: String
    let manufacturer: String
    let typeName: String
    let componentType: OSType
    let componentSubType: OSType
    let componentManufacturer: OSType

    var description: AudioComponentDescription {
        AudioComponentDescription(
            componentType: componentType,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }
}

struct AUInsertSlotConfig: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var manufacturer: String
    var componentType: UInt32
    var componentSubType: UInt32
    var componentManufacturer: UInt32
    var bypassed: Bool = false
    var fullStateData: Data? = nil

    var description: AudioComponentDescription {
        AudioComponentDescription(
            componentType: componentType,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }
}

@MainActor
final class ProAudioUnitHost: ObservableObject {
    static let maxSlots = 4

    @Published private(set) var availablePlugins: [AvailableAUPlugin] = []
    @Published private(set) var isScanning = false
    @Published var slots: [AUInsertSlotConfig] = []
    @Published private(set) var loadedUnits: [UUID: AVAudioUnit] = [:]
    @Published var lastError: String?

    private var openWindows: [UUID: NSWindow] = [:]
    private var windowObservers: [UUID: NSObjectProtocol] = [:]
    var onChainChanged: (() -> Void)?

    func scanInstalledPlugins() {
        guard !isScanning else { return }
        isScanning = true
        Task.detached(priority: .userInitiated) {
            let manager = AVAudioUnitComponentManager.shared()
            let effectDesc = AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            let musicEffectDesc = AudioComponentDescription(
                componentType: kAudioUnitType_MusicEffect,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            let raw = manager.components(matching: effectDesc) + manager.components(matching: musicEffectDesc)
            var seen = Set<String>()
            var result: [AvailableAUPlugin] = []
            for comp in raw {
                let d = comp.audioComponentDescription
                let key = "\(d.componentType)-\(d.componentSubType)-\(d.componentManufacturer)"
                guard seen.insert(key).inserted else { continue }
                let plugin = AvailableAUPlugin(
                    id: key,
                    name: comp.name,
                    manufacturer: comp.manufacturerName,
                    typeName: comp.typeName,
                    componentType: d.componentType,
                    componentSubType: d.componentSubType,
                    componentManufacturer: d.componentManufacturer
                )
                result.append(plugin)
            }
            // Sort third-party plugins (FabFilter, Waves, Valhalla, UAD, Antares...) above Apple built-ins
            result.sort { a, b in
                let aApple = a.manufacturer == "Apple"
                let bApple = b.manufacturer == "Apple"
                if aApple != bApple { return !aApple }
                if a.manufacturer != b.manufacturer { return a.manufacturer.localizedStandardCompare(b.manufacturer) == .orderedAscending }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            await MainActor.run {
                self.availablePlugins = result
                self.isScanning = false
            }
        }
    }

    func addPlugin(_ plugin: AvailableAUPlugin) async {
        guard slots.count < Self.maxSlots else {
            lastError = "最多同时串联 \(Self.maxSlots) 个第三方 AU 插件。"
            return
        }
        lastError = nil
        let slot = AUInsertSlotConfig(
            name: plugin.name,
            manufacturer: plugin.manufacturer,
            componentType: plugin.componentType,
            componentSubType: plugin.componentSubType,
            componentManufacturer: plugin.componentManufacturer,
            bypassed: false
        )
        do {
            let unit = try await instantiateUnit(for: slot)
            slots.append(slot)
            loadedUnits[slot.id] = unit
            onChainChanged?()
        } catch {
            lastError = "无法加载插件「\(plugin.name)」：\(error.localizedDescription)"
        }
    }

    func removeSlot(_ id: UUID) {
        closeEditor(for: id)
        slots.removeAll { $0.id == id }
        loadedUnits.removeValue(forKey: id)
        onChainChanged?()
    }

    func toggleBypass(_ id: UUID) {
        guard let idx = slots.firstIndex(where: { $0.id == id }) else { return }
        slots[idx].bypassed.toggle()
        loadedUnits[id]?.auAudioUnit.shouldBypassEffect = slots[idx].bypassed
    }

    func moveSlot(_ id: UUID, offset: Int) {
        guard let idx = slots.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + offset
        guard target >= 0 && target < slots.count else { return }
        slots.swapAt(idx, target)
        onChainChanged?()
    }

    func activeAudioUnits() -> [AVAudioUnit] {
        slots.compactMap { slot in
            guard let unit = loadedUnits[slot.id] else { return nil }
            unit.auAudioUnit.shouldBypassEffect = slot.bypassed
            return unit
        }
    }

    func captureFullStates() -> [AUInsertSlotConfig] {
        slots.map { slot in
            var copy = slot
            if let state = loadedUnits[slot.id]?.auAudioUnit.fullState,
               let data = try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0) {
                copy.fullStateData = data
            }
            return copy
        }
    }

    @discardableResult
    func restoreSlots(_ saved: [AUInsertSlotConfig]) async -> (restored: Int, missing: [String]) {
        for id in Array(openWindows.keys) { closeEditor(for: id) }
        slots = []
        loadedUnits = [:]
        var restoredCount = 0
        var missingNames: [String] = []
        for item in saved.prefix(Self.maxSlots) {
            if let unit = try? await instantiateUnit(for: item) {
                if let data = item.fullStateData,
                   let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                    unit.auAudioUnit.fullState = plist
                }
                unit.auAudioUnit.shouldBypassEffect = item.bypassed
                slots.append(item)
                loadedUnits[item.id] = unit
                restoredCount += 1
            } else {
                missingNames.append(item.name)
            }
        }
        onChainChanged?()
        return (restoredCount, missingNames)
    }

    func openEditor(for id: UUID) {
        guard let slot = slots.first(where: { $0.id == id }),
              let unit = loadedUnits[id] else { return }

        if let existing = openWindows[id] {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        unit.auAudioUnit.requestViewController { [weak self] vc in
            Task { @MainActor in
                guard let self else { return }
                let hostVC: NSViewController
                if let vc {
                    hostVC = vc
                } else {
                    // Fallback generic parameter inspector for headless / legacy AUv2 plugins
                    hostVC = NSHostingController(rootView: GenericAUParameterView(title: slot.name, unit: unit.auAudioUnit))
                }
                let win = NSWindow(contentViewController: hostVC)
                win.title = "\(slot.manufacturer) · \(slot.name)"
                win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                win.isReleasedWhenClosed = false
                win.center()
                win.makeKeyAndOrderFront(nil)
                self.openWindows[id] = win
                if let prevObs = self.windowObservers.removeValue(forKey: id) {
                    NotificationCenter.default.removeObserver(prevObs)
                }
                let obs = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.openWindows.removeValue(forKey: id)
                        if let token = self.windowObservers.removeValue(forKey: id) {
                            NotificationCenter.default.removeObserver(token)
                        }
                    }
                }
                self.windowObservers[id] = obs
            }
        }
    }

    func closeEditor(for id: UUID) {
        if let token = windowObservers.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(token)
        }
        if let win = openWindows.removeValue(forKey: id) {
            win.close()
        }
    }

    private func instantiateUnit(for slot: AUInsertSlotConfig) async throws -> AVAudioUnit {
        try await withCheckedThrowingContinuation { cont in
            AVAudioUnit.instantiate(with: slot.description, options: []) { unit, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let unit {
                    unit.auAudioUnit.shouldBypassEffect = slot.bypassed
                    cont.resume(returning: unit)
                } else {
                    cont.resume(throwing: AppFailure(message: "插件实例化返回空对象"))
                }
            }
        }
    }
}

private struct GenericAUParameterView: View {
    let title: String
    let unit: AUAudioUnit
    @State private var values: [AUParameterAddress: Float] = [:]

    private var params: [AUParameter] {
        unit.parameterTree?.allParameters.prefix(24).map { $0 } ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                if params.isEmpty {
                    Text("此 Audio Unit 未暴露可调参数。").foregroundStyle(.secondary)
                } else {
                    ForEach(params, id: \.address) { p in
                        let binding = Binding<Float>(
                            get: { values[p.address] ?? p.value },
                            set: { v in
                                values[p.address] = v
                                p.value = v
                            }
                        )
                        HStack {
                            Text(p.displayName).font(.system(size: 11)).frame(width: 140, alignment: .leading)
                            Slider(value: binding, in: p.minValue...max(p.minValue + 0.001, p.maxValue))
                            Text(String(format: "%.2f %@", binding.wrappedValue, p.unitName ?? ""))
                                .font(.system(size: 10, design: .monospaced))
                                .frame(width: 68, alignment: .trailing)
                        }
                    }
                }
            }
            .padding(16)
        }
        .frame(minWidth: 380, minHeight: 280)
    }
}
