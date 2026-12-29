import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Studio-One-Style Pro Vocal Rack & Mixer Console (macOS)

struct ProRackStudioView: View {
    @Binding var settings: ProRackSettings
    private let liveModel: SessionModel?
    private let liveAuHost: ProAudioUnitHost?
    private let telemetryProvider: () -> ProRackLiveTelemetry
    private let headerTitle: String
    private let isTakeEditor: Bool
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var userPresetStore = ProUserPresetStore.shared
    @State private var selectedTab: WorkspaceTab = .rack
    @State private var selectedModule: ProModuleID = .eq
    @State private var selectedEqBand: Int = 3
    @State private var smartMatching = false
    @State private var smartProgress: Float = 0
    @State private var smartMessage: String? = nil
    @State private var telemetry = ProRackLiveTelemetry()
    @State private var showSavePresetPopover = false
    @State private var savePresetName = ""

    private let pollTimer = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()

    init(model: SessionModel, auHost: ProAudioUnitHost) {
        self._settings = Binding(get: { model.proRackSettings }, set: { model.proRackSettings = $0 })
        self.liveModel = model
        self.liveAuHost = auHost
        self.telemetryProvider = { model.audio.proRackTelemetry() }
        self.headerTitle = "KTake Pro 调音工作台"
        self.isTakeEditor = false
    }

    init(takeTitle: String, settings: Binding<ProRackSettings>, telemetryProvider: @escaping () -> ProRackLiveTelemetry) {
        self._settings = settings
        self.liveModel = nil
        self.liveAuHost = nil
        self.telemetryProvider = telemetryProvider
        self.headerTitle = "录音专业调音 · \(takeTitle)"
        self.isTakeEditor = true
    }

    enum WorkspaceTab: String, CaseIterable {
        case rack = "人声机架"
        case plugins = "AU 插件插槽"
        case mixer = "混音台与路由"
    }

    private var availableTabs: [WorkspaceTab] {
        isTakeEditor ? [.rack, .mixer] : WorkspaceTab.allCases
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if selectedTab == .rack {
                        moduleChainStrip
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                interactiveEqSpectrumPanel
                                selectedModuleInspector
                            }
                            .padding(16)
                        }
                    } else if selectedTab == .plugins, let auHost = liveAuHost {
                        ProAUPluginRackTabView(auHost: auHost)
                    } else {
                        proMixerConsoleView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                masterMeterSidebar
                    .frame(width: 146)
            }
        }
        .frame(minWidth: 1020, idealWidth: 1080, minHeight: 700, idealHeight: 720)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(pollTimer) { _ in
            telemetry = telemetryProvider()
        }
        .onAppear {
            if let auHost = liveAuHost, auHost.availablePlugins.isEmpty {
                auHost.scanInstalledPlugins()
            }
        }
    }

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.below.square.and.square.filled")
                    .foregroundStyle(Color.accentColor)
                Text(headerTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text("v1.1.0")
                    .font(.system(size: 10, design: .monospaced))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
            }

            Picker("", selection: $selectedTab) {
                ForEach(availableTabs, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: isTakeEditor ? 210 : 290)

            Spacer()

            // Preset selector (User Presets + Built-in Studio Presets + .ktpreset Import/Export)
            Menu {
                if !userPresetStore.presets.isEmpty {
                    Section("我的自定义预设") {
                        ForEach(userPresetStore.presets) { up in
                            Button {
                                applyUserPreset(up)
                            } label: {
                                if let badge = up.pluginSummary {
                                    Text("★ \(up.name)（\(badge)）")
                                } else {
                                    Text("★ \(up.name)")
                                }
                            }
                        }
                    }
                    Divider()
                }
                Section("官方棚级预设") {
                    ForEach(ProRackSettings.studioPresets) { preset in
                        Button {
                            settings = preset.settings
                        } label: {
                            Text("\(preset.name) — \(preset.subtitle)")
                        }
                    }
                }
                Divider()
                Button("保存当前调音为预设…") {
                    savePresetName = currentPresetLabel == "自定义机架" ? "" : currentPresetLabel
                    showSavePresetPopover = true
                }
                if !userPresetStore.presets.isEmpty {
                    Menu("删除自定义预设") {
                        ForEach(userPresetStore.presets) { up in
                            Button("删除「\(up.name)」", role: .destructive) {
                                userPresetStore.delete(id: up.id)
                            }
                        }
                    }
                }
                Divider()
                Button("导入 .ktpreset 预设…") { importPreset() }
                Button("导出 .ktpreset 预设…") { exportPreset() }
            } label: {
                Label(currentPresetLabel, systemImage: "sparkles.rectangle.stack")
                    .font(.system(size: 11, weight: .medium))
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .popover(isPresented: $showSavePresetPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("保存为自定义预设").font(.system(size: 13, weight: .semibold))
                    if let auHost = liveAuHost, !auHost.slots.isEmpty {
                        Text("将同时记忆当前挂载的 \(auHost.slots.count) 个 AU 插件及其全部内部参数。")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        Text("保存后可在「实时返听」与「录音回听」中随时一键载入。")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    TextField("输入预设名称（例如：我的流行主唱链）", text: $savePresetName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                    HStack {
                        Spacer()
                        Button("取消") { showSavePresetPopover = false }.controlSize(.small)
                        Button("保存") {
                            let capturedAU = liveAuHost?.captureFullStates()
                            let saved = userPresetStore.save(
                                name: savePresetName,
                                settings: settings,
                                auPlugins: (capturedAU?.isEmpty == false) ? capturedAU : nil
                            )
                            settings.presetId = saved.id
                            showSavePresetPopover = false
                            if let badge = saved.pluginSummary {
                                smartMessage = "已保存预设「\(saved.name)」（\(badge)）"
                            } else {
                                smartMessage = "已保存自定义预设「\(saved.name)」"
                            }
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                }
                .padding(14)
            }

            // 5s Smart Voice Match
            Button {
                startSmartVoiceMatch()
            } label: {
                if smartMatching {
                    Label(String(format: "分析声线 %d%%", Int(smartProgress * 100)), systemImage: "waveform.badge.magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                } else {
                    Label("5秒智能声线", systemImage: "wand.and.stars")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(smartMatching)

            // Instant A/B Bypass
            Button {
                settings.bypassAll.toggle()
            } label: {
                Text(settings.bypassAll ? "A/B 旁路中" : "A/B 对比")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(settings.bypassAll ? .white : .primary)
            }
            .buttonStyle(.borderedProminent)
            .tint(settings.bypassAll ? .orange : Color.secondary.opacity(0.28))
            .controlSize(.small)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var currentPresetLabel: String {
        userPresetStore.preset(forID: settings.presetId)?.name
            ?? ProRackSettings.studioPresets.first(where: { $0.id == settings.presetId })?.name
            ?? (settings.presetId == "auto_mix_mapped" ? "自动混音映射参数"
                : (settings.presetId == "smart_matched" ? "智能匹配声线" : "自定义机架"))
    }

    // MARK: - Reorderable Modular Chain Strip

    private var moduleChainStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(settings.moduleOrder.enumerated()), id: \.element.id) { idx, mod in
                        let isOn = settings.isModuleEnabled(mod)
                        let isSel = selectedModule == mod
                        HStack(spacing: 5) {
                            Button {
                                settings.toggleModule(mod)
                            } label: {
                                Circle()
                                    .fill(isOn ? Color.green : Color.secondary.opacity(0.35))
                                    .frame(width: 8, height: 8)
                            }
                            .buttonStyle(.plain)

                            Text(mod.label)
                                .font(.system(size: 11, weight: isSel ? .semibold : .medium))
                                .lineLimit(1)

                            if isSel {
                                HStack(spacing: 2) {
                                    Button { moveModule(idx, -1) } label: { Image(systemName: "chevron.left").font(.system(size: 8)) }
                                        .buttonStyle(.plain).disabled(idx == 0)
                                    Button { moveModule(idx, 1) } label: { Image(systemName: "chevron.right").font(.system(size: 8)) }
                                        .buttonStyle(.plain).disabled(idx == settings.moduleOrder.count - 1)
                                }
                                .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSel ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.05))
                        )
                        .overlay(alignment: .bottomLeading) {
                            let meter = moduleActivityMeter(for: mod)
                            if meter.fraction > 0.01 {
                                GeometryReader { geo in
                                    Rectangle()
                                        .fill(meter.color)
                                        .frame(width: geo.size.width * meter.fraction, height: 2.5)
                                }
                                .frame(height: 2.5)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(isSel ? Color.accentColor : Color.clear, lineWidth: 1.2)
                        )
                        .onTapGesture { selectedModule = mod }

                        if idx < settings.moduleOrder.count - 1 {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    // AU Plugin Insert summary chip (live stage only)
                    if let auHost = liveAuHost {
                        Button { selectedTab = .plugins } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "puzzlepiece.extension")
                                    .font(.system(size: 10))
                                Text("AU (\(auHost.slots.count))")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.purple.opacity(0.18)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .frame(height: 48)
            if let smartMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text(smartMessage).font(.system(size: 11))
                    Spacer()
                    Button("关闭") { self.smartMessage = nil }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
            }
        }
        .background(Color.primary.opacity(0.025))
    }

    private func moduleActivityMeter(for mod: ProModuleID) -> (fraction: CGFloat, color: Color) {
        switch mod {
        case .gateDenoise:
            return (CGFloat(min(1, max(0, telemetry.gateGrDb / 24.0))), .orange)
        case .autoTune:
            guard telemetry.pitchVoiced && settings.autoTuneEnabled else { return (0, .cyan) }
            return (CGFloat(min(1, max(0.08, abs(telemetry.pitchCorrectionCents) / 50.0))), .cyan)
        case .deEsser:
            return (CGFloat(min(1, max(0, telemetry.deEsserGrDb / 14.0))), .orange)
        case .dualComp:
            return (CGFloat(min(1, max(0, (telemetry.fetGrDb + telemetry.optoGrDb) / 18.0))), .orange)
        default:
            return (0, .clear)
        }
    }

    private func moveModule(_ idx: Int, _ delta: Int) {
        let target = idx + delta
        guard target >= 0 && target < settings.moduleOrder.count else { return }
        settings.moduleOrder.swapAt(idx, target)
    }

    // MARK: - Interactive 6-Band Parametric/Dynamic EQ + Real-Time 64-Bin FFT Spectrum

    private var interactiveEqSpectrumPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("实时频谱与 6 段参数/动态均衡器（拖拽圆点实时调音）")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                let pitchLabel: String = {
                    guard telemetry.pitchVoiced else { return "实时音高: --" }
                    let noteIdx = ((Int(round(telemetry.detectedPitchMidi)) % 12) + 12) % 12
                    let oct = Int(round(telemetry.detectedPitchMidi)) / 12 - 1
                    return "实时音高: \(ProRackSettings.keyNames[noteIdx])\(oct)"
                }()
                Text(pitchLabel)
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(telemetry.pitchVoiced ? Color.cyan : Color.secondary.opacity(0.45))
                    .frame(width: 104, alignment: .trailing)
                    .lineLimit(1)
                Toggle("启用 EQ", isOn: $settings.eqEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(red: 0.07, green: 0.075, blue: 0.11))

                    Canvas { ctx, size in
                        // Frequency & dB grid
                        let gridFreqs: [Double] = [50, 100, 200, 500, 1000, 2000, 5000, 10000, 16000]
                        for f in gridFreqs {
                            let x = freqToX(f, width: size.width)
                            var p = Path()
                            p.move(to: CGPoint(x: x, y: 0))
                            p.addLine(to: CGPoint(x: x, y: size.height))
                            ctx.stroke(p, with: .color(.white.opacity(0.07)), lineWidth: 1)
                        }
                        for db in stride(from: -12.0, through: 12.0, by: 6.0) {
                            let y = dbToY(db, height: size.height)
                            var p = Path()
                            p.move(to: CGPoint(x: 0, y: y))
                            p.addLine(to: CGPoint(x: size.width, y: y))
                            ctx.stroke(p, with: .color(.white.opacity(db == 0 ? 0.18 : 0.06)), lineWidth: 1)
                        }

                        // 64-bin real-time FFT spectrum fill
                        var specPath = Path()
                        specPath.move(to: CGPoint(x: 0, y: size.height))
                        for i in 0..<telemetry.spectrumDb.count {
                            let t = Double(i) / Double(max(1, telemetry.spectrumDb.count - 1))
                            let x = t * size.width
                            let norm = max(0, min(1, (Double(telemetry.spectrumDb[i]) + 84.0) / 84.0))
                            let y = size.height * (1.0 - norm * 0.92)
                            specPath.addLine(to: CGPoint(x: x, y: y))
                        }
                        specPath.addLine(to: CGPoint(x: size.width, y: size.height))
                        specPath.closeSubpath()
                        ctx.fill(specPath, with: .linearGradient(
                            Gradient(colors: [Color.cyan.opacity(0.32), Color.purple.opacity(0.06)]),
                            startPoint: CGPoint(x: 0, y: 0),
                            endPoint: CGPoint(x: 0, y: size.height)
                        ))

                        // Combined 6-band EQ Bode response curve
                        if settings.eqEnabled {
                            var curve = Path()
                            let steps = 140
                            for s in 0...steps {
                                let t = Double(s) / Double(steps)
                                let f = 30.0 * pow(18000.0 / 30.0, t)
                                var totalDb = 0.0
                                for band in settings.eqBands {
                                    totalDb += band.magnitudeDb(at: f)
                                }
                                let pt = CGPoint(x: t * size.width, y: dbToY(totalDb, height: size.height))
                                if s == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
                            }
                            ctx.stroke(curve, with: .color(Color(red: 1.0, green: 0.78, blue: 0.28)), lineWidth: 2.2)
                        }
                    }

                    // Draggable EQ Band handles
                    ForEach(0..<settings.eqBands.count, id: \.self) { idx in
                        let band = settings.eqBands[idx]
                        let pt = CGPoint(
                            x: freqToX(Double(band.freqHz), width: w),
                            y: dbToY((band.type == .hpf12 || band.type == .hpf24 || band.type == .lpf12) ? 0 : Double(band.gainDb), height: h)
                        )
                        ZStack {
                            Circle()
                                .fill(band.enabled ? (selectedEqBand == idx ? Color.yellow : Color.accentColor) : Color.gray)
                                .frame(width: selectedEqBand == idx ? 18 : 14, height: selectedEqBand == idx ? 18 : 14)
                            Text("\(idx + 1)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.black)
                        }
                        .position(pt)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { g in
                                    selectedEqBand = idx
                                    selectedModule = .eq
                                    let f = xToFreq(g.location.x, width: w)
                                    settings.eqBands[idx].freqHz = Float(max(25, min(16000, f)))
                                    if band.type != .hpf12 && band.type != .hpf24 && band.type != .lpf12 {
                                        let db = yToDb(g.location.y, height: h)
                                        settings.eqBands[idx].gainDb = Float(max(-15, min(15, db)))
                                    }
                                }
                        )
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .frame(height: 176)
        }
    }

    private func freqToX(_ freq: Double, width: CGFloat) -> CGFloat {
        let t = log(max(30, min(18000, freq)) / 30.0) / log(18000.0 / 30.0)
        return CGFloat(t) * width
    }

    private func xToFreq(_ x: CGFloat, width: CGFloat) -> Double {
        let t = max(0, min(1, Double(x / max(1, width))))
        return 30.0 * pow(18000.0 / 30.0, t)
    }

    private func dbToY(_ db: Double, height: CGFloat) -> CGFloat {
        let clamped = max(-16, min(16, db))
        return CGFloat((16.0 - clamped) / 32.0) * height
    }

    private func yToDb(_ y: CGFloat, height: CGFloat) -> Double {
        let norm = max(0, min(1, Double(y / max(1, height))))
        return 16.0 - norm * 32.0
    }

    // MARK: - Selected Module Inspector

    @ViewBuilder
    private var selectedModuleInspector: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch selectedModule {
            case .gateDenoise: gateDenoiseInspector
            case .autoTune:    autoTuneInspector
            case .eq:          eqBandInspector
            case .deEsser:     deEsserInspector
            case .dualComp:    dualCompInspector
            case .saturation:  saturationInspector
            case .delay:       delayInspector
            case .reverb:      reverbInspector
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private var gateDenoiseInspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("AI 实时谱降噪 & 迟滞噪声门").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(String(format: "Gate: -%.1f dB", telemetry.gateGrDb))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(telemetry.gateGrDb > 0.3 ? .orange : .secondary)
                    .frame(width: 96, alignment: .trailing)
                Toggle("AI 降噪", isOn: $settings.denoiseEnabled).toggleStyle(.switch).controlSize(.mini)
                Toggle("噪声门", isOn: $settings.gateEnabled).toggleStyle(.switch).controlSize(.mini)
            }
            proSlider("AI 降噪强度", $settings.denoiseAmount, 0...1, fmt: "\(Int(settings.denoiseAmount * 100))%")
                .disabled(!settings.denoiseEnabled)
            Divider()
            proSlider("门限阈值", $settings.gateThresholdDb, -70...(-15), fmt: String(format: "%.0f dB", settings.gateThresholdDb))
            proSlider("衰减深度", $settings.gateRangeDb, -60...0, fmt: String(format: "%.0f dB", settings.gateRangeDb))
            proSlider("起音时间", $settings.gateAttackMs, 0.5...20, fmt: String(format: "%.1f ms", settings.gateAttackMs))
            proSlider("释放时间", $settings.gateReleaseMs, 25...400, fmt: String(format: "%.0f ms", settings.gateReleaseMs))
        }
    }

    private var autoTuneInspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("低延迟锁相实时修音 (Live Auto-Tune ~13ms)").font(.system(size: 13, weight: .semibold))
                Spacer()
                Toggle("启用实时修音", isOn: $settings.autoTuneEnabled).toggleStyle(.switch).controlSize(.mini)
            }
            HStack(spacing: 12) {
                Picker("调性根音", selection: $settings.keyRoot) {
                    ForEach(0..<12, id: \.self) { i in
                        Text(ProRackSettings.keyNames[i]).tag(Int32(i))
                    }
                }.frame(width: 140)
                Picker("音阶调式", selection: $settings.scaleType) {
                    ForEach(ProScaleType.allCases) { s in Text(s.label).tag(s) }
                }.frame(width: 180)
                Spacer()
                let tuneText = (telemetry.pitchVoiced && settings.autoTuneEnabled)
                    ? String(format: "纠偏 %+.0f 音分", telemetry.pitchCorrectionCents)
                    : "纠偏 -- 音分"
                Text(tuneText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(telemetry.pitchVoiced && settings.autoTuneEnabled ? Color.cyan : Color.secondary.opacity(0.45))
                    .frame(width: 96, alignment: .trailing)
            }
            proSlider("回正速度 (越低越电音)", $settings.retuneSpeedMs, 2...120, fmt: String(format: "%.0f ms", settings.retuneSpeedMs))
            proSlider("人性化颤音保留", $settings.humanize, 0...1, fmt: "\(Int(settings.humanize * 100))%")
            proSlider("共振峰保护", $settings.formantPreserve, 0...1, fmt: "\(Int(settings.formantPreserve * 100))%")
            proSlider("微调偏移", $settings.detuneCents, -50...50, fmt: String(format: "%+.0f c", settings.detuneCents))
            proSlider("修正强度", $settings.autoTuneMix, 0...1, fmt: "\(Int(settings.autoTuneMix * 100))%")
        }
    }

    private var eqBandInspector: some View {
        let bIdx = min(max(0, selectedEqBand), settings.eqBands.count - 1)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(0..<settings.eqBands.count, id: \.self) { i in
                    Button("频段 \(i + 1)") { selectedEqBand = i }
                        .buttonStyle(.borderedProminent)
                        .tint(selectedEqBand == i ? Color.accentColor : Color.secondary.opacity(0.25))
                        .controlSize(.small)
                }
                Spacer()
                Toggle("启用本段", isOn: $settings.eqBands[bIdx].enabled).toggleStyle(.switch).controlSize(.mini)
            }
            HStack(spacing: 12) {
                Picker("滤波器类型", selection: $settings.eqBands[bIdx].type) {
                    ForEach(ProEqFilterType.allCases) { t in Text(t.label).tag(t) }
                }.frame(width: 180)
                Toggle("动态均衡 (Dynamic EQ)", isOn: $settings.eqBands[bIdx].dynamicEnabled)
                    .toggleStyle(.switch).controlSize(.mini)
            }
            proSlider("中心频率", $settings.eqBands[bIdx].freqHz, 30...16000, fmt: String(format: "%.0f Hz", settings.eqBands[bIdx].freqHz))
            proSlider("增益 Gain", $settings.eqBands[bIdx].gainDb, -15...15, fmt: String(format: "%+.1f dB", settings.eqBands[bIdx].gainDb))
            proSlider("带宽 Q 值", $settings.eqBands[bIdx].q, 0.35...8.0, fmt: String(format: "%.2f", settings.eqBands[bIdx].q))
            if settings.eqBands[bIdx].dynamicEnabled {
                proSlider("动态阈值", $settings.eqBands[bIdx].dynamicThreshDb, -48...0, fmt: String(format: "%.0f dB", settings.eqBands[bIdx].dynamicThreshDb))
                proSlider("动态压制范围", $settings.eqBands[bIdx].dynamicRangeDb, -12...6, fmt: String(format: "%+.1f dB", settings.eqBands[bIdx].dynamicRangeDb))
            }
        }
    }

    private var deEsserInspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("精准分频去齿音 (De-Esser)").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(String(format: "GR: -%.1f dB", telemetry.deEsserGrDb))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(telemetry.deEsserGrDb > 0.3 ? .orange : .secondary)
                    .frame(width: 84, alignment: .trailing)
                Toggle("宽频模式", isOn: $settings.deEsserWideband).toggleStyle(.switch).controlSize(.mini)
                Toggle("启用", isOn: $settings.deEsserEnabled).toggleStyle(.switch).controlSize(.mini)
            }
            proSlider("齿音中心频率", $settings.deEsserFreqHz, 3500...10500, fmt: String(format: "%.0f Hz", settings.deEsserFreqHz))
            proSlider("触发阈值", $settings.deEsserThresholdDb, -42...(-6), fmt: String(format: "%.0f dB", settings.deEsserThresholdDb))
            proSlider("最大压制量", $settings.deEsserRangeDb, 0...18, fmt: String(format: "%.1f dB", settings.deEsserRangeDb))
            proSlider("检测 Q 值", $settings.deEsserQ, 0.8...4.0, fmt: String(format: "%.2f", settings.deEsserQ))
        }
    }

    private var dualCompInspector: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("前级 · 1176 FET 快抓峰").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text(String(format: "-%.1f dB", telemetry.fetGrDb))
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.orange)
                        .frame(width: 56, alignment: .trailing)
                    Toggle("", isOn: $settings.fetEnabled).toggleStyle(.switch).controlSize(.mini)
                }
                proSlider("阈值", $settings.fetThresholdDb, -40...0, fmt: String(format: "%.0f dB", settings.fetThresholdDb))
                proSlider("比率", $settings.fetRatio, 1.5...16, fmt: String(format: "%.1f:1", settings.fetRatio))
                proSlider("起音", $settings.fetAttackMs, 0.2...15, fmt: String(format: "%.1f ms", settings.fetAttackMs))
                proSlider("释放", $settings.fetReleaseMs, 20...280, fmt: String(format: "%.0f ms", settings.fetReleaseMs))
                proSlider("侧链高通", $settings.fetScHpfHz, 20...250, fmt: String(format: "%.0f Hz", settings.fetScHpfHz))
                proSlider("补偿增益", $settings.fetMakeupDb, -6...14, fmt: String(format: "%+.1f dB", settings.fetMakeupDb))
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("后级 · LA-2A 光电稳压").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text(String(format: "-%.1f dB", telemetry.optoGrDb))
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.orange)
                        .frame(width: 56, alignment: .trailing)
                    Toggle("", isOn: $settings.optoEnabled).toggleStyle(.switch).controlSize(.mini)
                }
                proSlider("阈值", $settings.optoThresholdDb, -40...0, fmt: String(format: "%.0f dB", settings.optoThresholdDb))
                proSlider("比率", $settings.optoRatio, 1.2...6, fmt: String(format: "%.1f:1", settings.optoRatio))
                proSlider("软拐点 Knee", $settings.optoKneeDb, 0...12, fmt: String(format: "%.0f dB", settings.optoKneeDb))
                proSlider("起音", $settings.optoAttackMs, 8...50, fmt: String(format: "%.0f ms", settings.optoAttackMs))
                proSlider("释放", $settings.optoReleaseMs, 80...700, fmt: String(format: "%.0f ms", settings.optoReleaseMs))
                proSlider("补偿增益", $settings.optoMakeupDb, -6...14, fmt: String(format: "%+.1f dB", settings.optoMakeupDb))
                proSlider("平行压缩 Mix", $settings.compMix, 0...1, fmt: "\(Int(settings.compMix * 100))%")
            }
        }
    }

    private var saturationInspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("模拟饱和 & 高频空气激励器").font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("", selection: $settings.satMode) {
                    Text("电子管 Tube").tag(Int32(0))
                    Text("磁带 Tape").tag(Int32(1))
                    Text("控台 Console").tag(Int32(2))
                }.pickerStyle(.segmented).frame(width: 240)
                Toggle("启用", isOn: $settings.satEnabled).toggleStyle(.switch).controlSize(.mini)
            }
            proSlider("饱和激励 Drive", $settings.satDrive, 0...1, fmt: "\(Int(settings.satDrive * 100))%")
            proSlider("音色明暗 Tone", $settings.satTone, -1...1, fmt: String(format: "%+.0f%%", settings.satTone * 100))
            proSlider("空气感激励 Air Exciter", $settings.exciterAir, 0...1, fmt: "\(Int(settings.exciterAir * 100))%")
            proSlider("混合比例 Mix", $settings.satMix, 0...1, fmt: "\(Int(settings.satMix * 100))%")
        }
    }

    private var delayInspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("BPM 同步立体声乒乓延迟 (并行发送)").font(.system(size: 13, weight: .semibold))
                Spacer()
                Toggle("同步 BPM", isOn: $settings.delaySyncBpm).toggleStyle(.switch).controlSize(.mini)
                Toggle("启用", isOn: $settings.delayEnabled).toggleStyle(.switch).controlSize(.mini)
            }
            if settings.delaySyncBpm {
                HStack(spacing: 12) {
                    proSlider("曲速 BPM", $settings.bpm, 50...200, fmt: String(format: "%.0f BPM", settings.bpm))
                    Picker("拍型", selection: $settings.delayDivision) {
                        Text("1/4 拍").tag(Int32(0))
                        Text("1/8 拍").tag(Int32(1))
                        Text("附点 1/8").tag(Int32(2))
                        Text("1/16 拍").tag(Int32(3))
                        Text("1/2 拍").tag(Int32(4))
                    }.frame(width: 140)
                }
            } else {
                proSlider("延迟时间", $settings.delayTimeMs, 30...900, fmt: String(format: "%.0f ms", settings.delayTimeMs))
            }
            proSlider("发送量 Mix", $settings.delayMix, 0...0.8, fmt: "\(Int(settings.delayMix * 100))%")
            proSlider("反馈 Feedback", $settings.delayFeedback, 0...0.78, fmt: "\(Int(settings.delayFeedback * 100))%")
            proSlider("乒乓声场宽度", $settings.delayPingPong, 0...1, fmt: "\(Int(settings.delayPingPong * 100))%")
            proSlider("唱时自动闪避 Ducking", $settings.delayDucking, 0...0.85, fmt: "\(Int(settings.delayDucking * 100))%")
        }
    }

    private var reverbInspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("8 通道 FDN 棚级混响 / 自定义 IR 卷积").font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("", selection: $settings.reverbType) {
                    Text("录音室").tag(Int32(0))
                    Text("复古板式").tag(Int32(1))
                    Text("音乐厅").tag(Int32(2))
                    Text("大教堂").tag(Int32(3))
                    Text("自定义 IR").tag(Int32(4))
                }.pickerStyle(.segmented).frame(width: 310)
                Toggle("启用", isOn: $settings.reverbEnabled).toggleStyle(.switch).controlSize(.mini)
            }
            if settings.reverbType == 4 {
                HStack {
                    Button("导入 WAV 脉冲响应 (IR)…") { importIrFile() }.buttonStyle(.bordered).controlSize(.small)
                    if let path = settings.customIrPath {
                        Text(URL(fileURLWithPath: path).lastPathComponent).font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("清除") { settings.customIrPath = nil }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.red)
                    } else {
                        Text("支持导入 Lexicon / Bricasti / 录音棚等任意 WAV IR 文件").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            proSlider("发送湿声 Mix", $settings.reverbMix, 0...0.85, fmt: "\(Int(settings.reverbMix * 100))%")
            proSlider("预延迟 Pre-Delay", $settings.reverbPreDelayMs, 0...100, fmt: String(format: "%.0f ms", settings.reverbPreDelayMs))
            proSlider("混响时间 RT60", $settings.reverbDecaySec, 0.4...6.5, fmt: String(format: "%.1f s", settings.reverbDecaySec))
            proSlider("高频阻尼 Damping", $settings.reverbDamping, 0.05...0.85, fmt: "\(Int(settings.reverbDamping * 100))%")
            proSlider("立体声宽度 Width", $settings.reverbWidth, 0...1.5, fmt: "\(Int(settings.reverbWidth * 100))%")
            proSlider("唱时混响闪避 Ducking", $settings.reverbDucking, 0...0.85, fmt: "\(Int(settings.reverbDucking * 100))%")
        }
    }

    // MARK: - Multi-Channel Pro Mixer & Hardware Routing Tab

    private var proMixerConsoleView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("多通道混音台 & 硬件低延迟路由").font(.system(size: 14, weight: .semibold))

                HStack(alignment: .top, spacing: 14) {
                    // Strip 1: Mic Input Utility
                    mixerStripCard(title: "Mic 人声输入") {
                        proSlider("前级增益", $settings.inputGainDb, -18...20, fmt: String(format: "%+.1f dB", settings.inputGainDb))
                        proSlider("声像 Pan", $settings.pan, -1...1, fmt: panLabel(settings.pan))
                        proSlider("输出增益", $settings.outputGainDb, -18...12, fmt: String(format: "%+.1f dB", settings.outputGainDb))
                        Toggle("相位反转 (Ø)", isOn: $settings.phaseInvert).toggleStyle(.switch).controlSize(.mini)
                    }

                    // Strip 2: Backing + Sidechain Ducking
                    mixerStripCard(title: "伴奏轨 & 侧链闪避") {
                        Toggle("开口自动闪避伴奏 (Sidechain Ducking)", isOn: $settings.backingDuckEnabled)
                            .toggleStyle(.switch).controlSize(.mini)
                        proSlider("闪避压低深度", $settings.backingDuckDepthDb, 0...12, fmt: String(format: "-%.1f dB", settings.backingDuckDepthDb))
                            .disabled(!settings.backingDuckEnabled)
                        proSlider("人声触发阈值", $settings.backingDuckThreshDb, -42...(-8), fmt: String(format: "%.0f dB", settings.backingDuckThreshDb))
                            .disabled(!settings.backingDuckEnabled)
                        proSlider("恢复速度", $settings.backingDuckReleaseMs, 60...600, fmt: String(format: "%.0f ms", settings.backingDuckReleaseMs))
                            .disabled(!settings.backingDuckEnabled)
                        if settings.backingDuckEnabled {
                            Text(String(format: "当前伴奏闪避：-%.1f dB", telemetry.backingDuckGrDb))
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.cyan)
                        }
                    }

                    // Strip 3: Master Bus & Limiter
                    mixerStripCard(title: "Master 母线限制器") {
                        Toggle("防爆音真峰值限制器", isOn: $settings.limiterEnabled).toggleStyle(.switch).controlSize(.mini)
                        proSlider("上限 Ceiling", $settings.limiterCeilingDb, -6...(-0.1), fmt: String(format: "%.1f dBTP", settings.limiterCeilingDb))
                        proSlider("响度推力 Drive", $settings.limiterDriveDb, 0...10, fmt: String(format: "+%.1f dB", settings.limiterDriveDb))
                        proSlider("释放时间", $settings.limiterReleaseMs, 15...220, fmt: String(format: "%.0f ms", settings.limiterReleaseMs))
                        Text(String(format: "Limiter GR: -%.1f dB · LUFS: %.1f", telemetry.limiterGrDb, telemetry.momentaryLufs))
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.orange)
                    }
                }

                Divider()

                if let liveModel {
                    ProCoreAudioHardwareBar(model: liveModel)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                        Text("录音编辑专业模式：全部内置棚级模块（6 段动态 EQ、去齿音、1176/LA-2A 双压、饱和、乒乓延迟、FDN/IR 混响、伴奏侧链闪避与母带限幅）实时生效并 1:1 渲染进 WAV / M4A / MP4 导出（不包含外部 AU 插件）。")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                }
            }
            .padding(16)
        }
    }

    private func mixerStripCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
    }

    // MARK: - Right Master Meter Sidebar

    private var masterMeterSidebar: some View {
        VStack(spacing: 12) {
            Text("实时电平 / LUFS").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)

            HStack(spacing: 12) {
                meterBar(title: "IN", peakDb: telemetry.inputPeakDb, rmsDb: telemetry.inputRmsDb, color: .cyan)
                meterBar(title: "OUT", peakDb: telemetry.outputPeakDb, rmsDb: telemetry.outputRmsDb, color: .green)
            }
            .frame(height: 180)

            VStack(spacing: 4) {
                Text("Momentary LUFS").font(.system(size: 9)).foregroundStyle(.secondary)
                Text(telemetry.momentaryLufs <= -68 ? "-∞" : String(format: "%.1f", telemetry.momentaryLufs))
                    .font(.system(size: 18, weight: .bold, design: .monospaced))
                    .foregroundStyle(telemetry.momentaryLufs > -10 ? .orange : .primary)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))

            VStack(alignment: .leading, spacing: 5) {
                grRow("Gate", telemetry.gateGrDb)
                HStack {
                    Text("Tune").font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    let activeTune = telemetry.pitchVoiced && settings.autoTuneEnabled
                    Text(activeTune ? String(format: "%+.0fc", telemetry.pitchCorrectionCents) : "--")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(activeTune ? .cyan : .secondary)
                }
                grRow("De-Ess", telemetry.deEsserGrDb)
                grRow("FET", telemetry.fetGrDb)
                grRow("Opto", telemetry.optoGrDb)
                grRow("Limit", telemetry.limiterGrDb)
                grRow("Duck", telemetry.backingDuckGrDb)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))

            Spacer()

            Button("恢复默认棚级") {
                settings = ProRackSettings()
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(12)
    }

    private func meterBar(title: String, peakDb: Float, rmsDb: Float, color: Color) -> some View {
        let peakNorm = CGFloat(max(0, min(1, (peakDb + 60) / 60)))
        let rmsNorm = CGFloat(max(0, min(1, (rmsDb + 60) / 60)))
        return VStack(spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1))
                    RoundedRectangle(cornerRadius: 4)
                        .fill(peakDb > -1.2 ? Color.red : color.opacity(0.45))
                        .frame(height: geo.size.height * peakNorm)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(color)
                        .frame(height: geo.size.height * rmsNorm)
                }
            }
            .frame(width: 18)
            Text(title).font(.system(size: 9, weight: .semibold, design: .monospaced))
            Text(peakDb <= -59 ? "-∞" : String(format: "%.0f", peakDb))
                .font(.system(size: 9, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .center)
                .lineLimit(1)
        }
    }

    private func grRow(_ label: String, _ db: Float) -> some View {
        HStack {
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
            Spacer()
            Text(db > 0.1 ? String(format: "-%.1fdB", db) : "0.0dB")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(db > 0.5 ? .orange : .secondary)
        }
    }

    private func proSlider(_ title: String, _ value: Binding<Float>, _ range: ClosedRange<Float>, fmt: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 11)).frame(width: 118, alignment: .leading)
            Slider(value: value, in: range).controlSize(.small)
            Text(fmt).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 68, alignment: .trailing)
        }
    }

    private func panLabel(_ p: Float) -> String {
        if abs(p) < 0.03 { return "居中 C" }
        return p < 0 ? String(format: "L %d%%", Int(-p * 100)) : String(format: "R %d%%", Int(p * 100))
    }

    // MARK: - Actions (Smart Match / IR / .ktpreset Import & Export)

    private func startSmartVoiceMatch() {
        smartMatching = true
        smartProgress = 0
        smartMessage = isTakeEditor ? "正在分析当前播放人声 5 秒（请确保正在播放录音）…" : "请对着麦克风正常试唱或朗读 5 秒…"
        Task {
            var collected: [ProRackLiveTelemetry] = []
            for step in 1...50 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                collected.append(telemetryProvider())
                smartProgress = Float(step) / 50.0
            }
            let (rec, summary) = ProVoiceAnalyzer.recommendSettings(from: collected, base: settings)
            settings = rec
            smartMatching = false
            smartMessage = summary
        }
    }

    private func importIrFile() {
        let panel = NSOpenPanel()
        panel.title = "选择自定义混响脉冲响应（WAV / AIFF）"
        panel.allowedContentTypes = [.wav, .aiff, .audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.customIrPath = url.path
            settings.reverbType = 4
        }
    }

    private func applyUserPreset(_ up: ProUserPreset) {
        settings = up.settings
        if let auHost = liveAuHost, let auList = up.auPlugins {
            Task { @MainActor in
                let res = await auHost.restoreSlots(auList)
                if !res.missing.isEmpty {
                    smartMessage = "已载入「\(up.name)」（跳过未安装 AU：\(res.missing.joined(separator: "、"))）"
                } else if res.restored > 0 {
                    smartMessage = "已载入「\(up.name)」并恢复 \(res.restored) 个 AU 插件及参数"
                } else {
                    smartMessage = "已载入自定义预设「\(up.name)」"
                }
            }
        } else {
            smartMessage = isTakeEditor && (up.auPlugins?.isEmpty == false)
                ? "已载入「\(up.name)」（录音编辑模式仅载入内置棚级链，已自动跳过外部 AU 插件）"
                : "已载入自定义预设「\(up.name)」"
        }
    }

    private func exportPreset() {
        let panel = NSSavePanel()
        panel.title = "导出 KTake Pro 跨平台机架预设"
        panel.nameFieldStringValue = "MyVocalRack.ktpreset"
        if panel.runModal() == .OK, let url = panel.url {
            let capturedAU = liveAuHost?.captureFullStates()
            let file = KTakeProPresetFile(
                name: url.deletingPathExtension().lastPathComponent,
                createdAt: ISO8601DateFormatter().string(from: Date()),
                settings: settings,
                auPlugins: (capturedAU?.isEmpty == false) ? capturedAU : nil
            )
            if let data = try? JSONEncoder().encode(file) {
                try? data.write(to: url, options: .atomic)
                let auCnt = capturedAU?.count ?? 0
                smartMessage = auCnt > 0
                    ? "已导出预设：\(url.lastPathComponent)（含 \(auCnt) 个 AU 插件及参数快照）"
                    : "已导出跨端预设：\(url.lastPathComponent)"
            }
        }
    }

    private func importPreset() {
        let panel = NSOpenPanel()
        panel.title = "导入 KTake Pro 机架预设 (.ktpreset)"
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(KTakeProPresetFile.self, from: data) {
            settings = decoded.settings
            if let auHost = liveAuHost, let auList = decoded.auPlugins {
                Task { @MainActor in
                    let res = await auHost.restoreSlots(auList)
                    if !res.missing.isEmpty {
                        smartMessage = "已导入「\(decoded.name)」（跳过未安装 AU：\(res.missing.joined(separator: "、"))）"
                    } else if res.restored > 0 {
                        smartMessage = "已导入「\(decoded.name)」并恢复 \(res.restored) 个 AU 插件及参数"
                    } else {
                        smartMessage = "已导入机架预设：\(decoded.name)"
                    }
                }
            } else {
                smartMessage = isTakeEditor && (decoded.auPlugins?.isEmpty == false)
                    ? "已导入「\(decoded.name)」（录音编辑模式仅载入内置棚级链）"
                    : "已导入机架预设：\(decoded.name)"
            }
        }
    }
}

private struct ProAUPluginRackTabView: View {
    @ObservedObject var auHost: ProAudioUnitHost
    @State private var auSearchQuery: String = ""

    private var filteredAuPlugins: [AvailableAUPlugin] {
        let q = auSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return auHost.availablePlugins }
        return auHost.availablePlugins.filter {
            $0.name.lowercased().contains(q) || $0.manufacturer.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("macOS 原生第三方插件机架（AUv2 / AUv3）").font(.system(size: 14, weight: .semibold))
                    Text("直接挂载电脑中已安装的 FabFilter、Waves、Valhalla、Auto-Tune、UAD 等 Audio Unit 插件，点击即可打开原厂界面。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    auHost.scanInstalledPlugins()
                } label: {
                    Label(auHost.isScanning ? "扫描中…" : "重新扫描插件", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered).controlSize(.small)
            }

            if let err = auHost.lastError {
                Text(err).font(.system(size: 11)).foregroundStyle(.red)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("已挂载实时插槽（最多 \(ProAudioUnitHost.maxSlots) 个，串联在 KTake Pro 通道条之后）")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                if auHost.slots.isEmpty {
                    Text("暂未挂载第三方 AU 插件，可从下方列表双击或点击「挂载」加入实时效果链。")
                        .font(.system(size: 12)).foregroundStyle(.tertiary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4])).foregroundStyle(.secondary.opacity(0.4)))
                } else {
                    ForEach(Array(auHost.slots.enumerated()), id: \.element.id) { idx, slot in
                        HStack(spacing: 10) {
                            Text("#\(idx + 1)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            Button {
                                auHost.toggleBypass(slot.id)
                            } label: {
                                Circle().fill(slot.bypassed ? Color.secondary.opacity(0.4) : Color.green).frame(width: 10, height: 10)
                            }.buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(slot.name).font(.system(size: 12, weight: .semibold))
                                Text(slot.manufacturer).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("打开插件界面") { auHost.openEditor(for: slot.id) }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                            Button { auHost.moveSlot(slot.id, offset: -1) } label: { Image(systemName: "arrow.up") }
                                .buttonStyle(.bordered).controlSize(.small).disabled(idx == 0)
                            Button { auHost.moveSlot(slot.id, offset: 1) } label: { Image(systemName: "arrow.down") }
                                .buttonStyle(.bordered).controlSize(.small).disabled(idx == auHost.slots.count - 1)
                            Button { auHost.removeSlot(slot.id) } label: { Image(systemName: "trash").foregroundStyle(.red) }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    }
                }
            }

            Divider()

            HStack {
                TextField("搜索已安装的 AU 插件（如 FabFilter / Waves / Valhalla / Apple）…", text: $auSearchQuery)
                    .textFieldStyle(.roundedBorder)
                Text("共 \(filteredAuPlugins.count) 个").font(.system(size: 11)).foregroundStyle(.secondary)
            }

            List(filteredAuPlugins) { plugin in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plugin.name).font(.system(size: 12, weight: .medium))
                        Text("\(plugin.manufacturer) · \(plugin.typeName)").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("挂载") {
                        Task { await auHost.addPlugin(plugin) }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(auHost.slots.count >= ProAudioUnitHost.maxSlots)
                }
            }
            .listStyle(.inset)
        }
        .padding(16)
    }
}

private struct ProCoreAudioHardwareBar: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CoreAudio 硬件缓冲与采样率（告别第三方虚拟声卡跳线）").font(.system(size: 13, weight: .semibold))
            HStack(spacing: 16) {
                Picker("IO 缓冲帧数", selection: $model.proHardwareBufferFrames) {
                    Text("自动").tag(0)
                    Text("64 帧 (~1.3ms · 极致低延迟)").tag(64)
                    Text("128 帧 (~2.7ms · 推荐稳定)").tag(128)
                    Text("256 帧 (~5.3ms · 大插件链)").tag(256)
                    Text("512 帧 (~10.7ms · 省 CPU)").tag(512)
                }
                .frame(width: 260)

                Picker("硬件采样率", selection: $model.proHardwareSampleRate) {
                    Text("跟随设备").tag(0)
                    Text("44.1 kHz").tag(44100)
                    Text("48 kHz（推荐）").tag(48000)
                    Text("96 kHz（母带级）").tag(96000)
                }
                .frame(width: 190)

                Button("立即应用并重连引擎") {
                    model.applyProHardwareAudioSettings()
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
            }
            Text("当前硬件状态：\(model.audio.bufferDescription) · \(model.audio.deviceDescription)")
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
    }
}
