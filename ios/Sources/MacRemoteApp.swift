import SwiftUI
import UIKit

private let base = Color(red: 0.04, green: 0.07, blue: 0.12)
private let panel = Color(red: 0.07, green: 0.13, blue: 0.20)
private let accent = Color(red: 0.37, green: 0.86, blue: 0.94)

@main
struct MacRemoteApp: App {
    var body: some Scene {
        WindowGroup {
            RemoteView().preferredColorScheme(.dark).tint(accent)
        }
    }
}

private enum RemoteSheet: String, Identifiable {
    case devices, keyboard, shortcuts, trackpadSettings, voiceInput
    var id: String { rawValue }
}

private struct RemoteView: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var remote = RemoteController()
    @StateObject private var discovery = LocalDiscovery()
    @State private var sheet: RemoteSheet?
    @State private var shownInitialDevices = false
    @State private var keyboardDraft = ""
    @State private var voiceDraft = ""
    @State private var blanked = false
    @State private var resumeVideo = false
    @State private var screenMagnified = false
    @State private var zoomReset = 0
    @State private var priorBrightness: CGFloat?
    @AppStorage("trackpadFullScreen") private var fullScreen = false
    @AppStorage("trackpadSensitivity") private var sensitivity = 1.0
    @AppStorage("threeFingerDrag") private var threeFingerDrag = true
    @AppStorage("darkenFullScreen") private var darkenFullScreen = false
    @AppStorage("adaptMacDisplay") private var adaptMacDisplay = true

    private var immersive: Bool { fullScreen && remote.current != nil }
    private var useBlackScreen: Bool { immersive && blanked }

    var body: some View {
        VStack(spacing: immersive ? 0 : 12) {
            if !immersive { header }
            if remote.current != nil {
                if !immersive { controls }
                trackpad
                if !immersive { actionBar }
            } else {
                Spacer()
                Image(systemName: "display.2").font(.system(size: 46, weight: .light)).foregroundStyle(accent)
                Text("选择一台电脑").font(.title2.weight(.semibold))
                Button(discovery.computers.isEmpty ? "查找局域网设备" : "查看 \(discovery.computers.count) 台设备") {
                    sheet = .devices
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(base)
                Spacer()
            }
        }
        .padding(.horizontal, immersive ? 0 : 16)
        .padding(.vertical, immersive ? 0 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background((useBlackScreen ? Color.black : base).ignoresSafeArea())
        .statusBarHidden(immersive)
        .persistentSystemOverlays(immersive ? .hidden : .automatic)
        .sheet(item: $sheet) { selection in
            switch selection {
            case .devices:
                DevicesView(remote: remote, discovery: discovery)
            case .keyboard:
                KeyboardView(remote: remote, text: $keyboardDraft)
            case .voiceInput:
                VoiceInputView(remote: remote, draft: $voiceDraft)
            case .shortcuts:
                ShortcutsView(remote: remote)
            case .trackpadSettings:
                TrackpadSettings(remote: remote, fullScreen: $fullScreen, sensitivity: $sensitivity,
                                 darkenFullScreen: $darkenFullScreen, threeFingerDrag: $threeFingerDrag,
                                 adaptMacDisplay: $adaptMacDisplay)
            }
        }
        .alert("Mac 遥控", isPresented: Binding(get: { remote.notice != nil }, set: { if !$0 { remote.notice = nil } })) {
            Button("知道了", role: .cancel) { remote.notice = nil }
        } message: {
            Text(remote.notice ?? "")
        }
        .onAppear {
            if !shownInitialDevices && remote.current == nil {
                sheet = .devices
                shownInitialDevices = true
            }
            remote.setFullScreenAwake(immersive)
            remote.setMotionSensitivity(sensitivity)
            remote.setMacDisplayAdaptation(adaptMacDisplay)
            updatePhase(phase)
        }
        .onChange(of: phase) { updatePhase($0) }
        .onChange(of: sheet) { sheet in
            remote.setMotionSuspended(phase != .active || sheet != nil)
            if sheet == nil && phase == .active && useBlackScreen { dimBrightness() }
            if sheet != nil { restoreBrightness() }
        }
        .onChange(of: sensitivity) { remote.setMotionSensitivity($0) }
        .onChange(of: adaptMacDisplay) { remote.setMacDisplayAdaptation($0) }
        .onChange(of: immersive) { immersive in
            remote.setFullScreenAwake(immersive)
            if immersive && darkenFullScreen { setBlanked(true) }
            if !immersive { setBlanked(false) }
        }
        .onChange(of: remote.connected) { connected in
            if connected && immersive && darkenFullScreen { setBlanked(true) }
            if !connected {
                screenMagnified = false
                setBlanked(false)
            }
        }
        .onChange(of: remote.showScreen) { if !$0 { screenMagnified = false } }
        .onChange(of: darkenFullScreen) { enabled in
            if immersive { setBlanked(enabled) }
        }
        .onDisappear { restoreBrightness() }
    }

    private func setBlanked(_ enabled: Bool) {
        guard enabled != blanked else { return }
        if enabled {
            guard immersive, remote.connected else { return }
            resumeVideo = remote.showScreen
            blanked = true
            remote.showScreen = false
            if phase == .active && sheet == nil { dimBrightness() }
        } else {
            blanked = false
            restoreBrightness()
            if resumeVideo && remote.connected { remote.showScreen = true }
            resumeVideo = false
        }
    }

    private func dimBrightness() {
        guard priorBrightness == nil else { return }
        priorBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = 0
    }

    private func restoreBrightness() {
        guard let priorBrightness else { return }
        self.priorBrightness = nil
        if UIScreen.main.brightness <= 0.001 { UIScreen.main.brightness = priorBrightness }
    }

    private func updatePhase(_ phase: ScenePhase) {
        remote.setMotionSuspended(phase != .active || sheet != nil)
        if phase == .active && useBlackScreen && sheet == nil { dimBrightness() }
        if phase != .active { restoreBrightness() }
        if phase == .active {
            discovery.start()
            remote.setActive(true)
        } else if phase == .background {
            discovery.stop()
            remote.setActive(false)
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(remote.current?.name ?? "Mac 遥控").font(.title3.weight(.semibold)).lineLimit(1)
                HStack(spacing: 6) {
                    Circle().fill(remote.connected ? accent : .secondary).frame(width: 6, height: 6)
                    Text(remote.status).lineLimit(1)
                    if let ms = remote.latency { Text("· \(ms) ms").monospacedDigit() }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }
            Spacer()
            Button { sheet = .devices } label: {
                Label("设备", systemImage: "display.2")
            }
            .buttonStyle(.bordered)
            Button { sheet = .voiceInput } label: { Image(systemName: "mic") }
                .buttonStyle(.bordered)
                .disabled(!remote.connected)
                .accessibilityLabel("中文语音输入")
            airMouseButton
            Button { sheet = .trackpadSettings } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("触控板设置")
        }
    }

    private var airMouseTitle: String { remote.airMouseEnabled ? "暂停空中鼠标" : "启用空中鼠标" }

    private var airMouseButton: some View {
        Button { remote.toggleAirMouse() } label: {
            Image(systemName: "gyroscope")
                .foregroundStyle(remote.airMouseEnabled ? accent : Color.secondary)
        }
        .buttonStyle(.bordered)
        .disabled(!remote.connected)
        .accessibilityLabel(airMouseTitle)
    }

    private var controls: some View {
        HStack {
            Toggle(isOn: $remote.showScreen) {
                Label("看屏幕", systemImage: "rectangle.on.rectangle")
            }
            .toggleStyle(.button)
            .accessibilityLabel("看电脑屏幕")
            if remote.showScreen {
                Button {
                    if remote.airMouseEnabled { remote.toggleAirMouse() }
                    remote.directTouch.toggle()
                } label: {
                    Label(remote.directTouch ? "触摸屏" : "触控板",
                          systemImage: remote.directTouch ? "hand.tap" : "rectangle.dashed")
                }
                .buttonStyle(.bordered)
                Button(remote.useVideo ? "H.264" : "JPEG") { remote.changeCodec() }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("切换画面编码，当前为\(remote.useVideo ? "H.264" : "JPEG")")
            }
            Spacer(minLength: 0)
            Button { fullScreen = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("全屏触控板")
        }
        .font(.subheadline.weight(.medium))
        .disabled(!remote.connected)
    }

    private var trackpad: some View {
        ZStack {
            RoundedRectangle(cornerRadius: immersive ? 0 : 20).fill(useBlackScreen ? Color.black : panel)
            if !useBlackScreen && (!remote.showScreen || !remote.videoReady) {
                VStack(spacing: 10) {
                    Image(systemName: remote.showScreen ? "display" : (remote.airMouseEnabled ? "gyroscope" : "hand.draw"))
                        .font(.system(size: 32, weight: .light))
                    if remote.showScreen {
                        Text("等待电脑画面…").font(.callout)
                    } else if remote.airMouseEnabled {
                        Text("转动手机移动光标").font(.callout)
                        Text("轻点左键 · 双指轻点右键").font(.caption)
                    } else {
                        Text("轻点左键，双指滚动").font(.callout)
                        Text(threeFingerDrag ? "双指轻点右键 · 三指拖动" : "双指轻点右键 · 长按拖动").font(.caption)
                    }
                }
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            }
            TouchSurface(remote: remote, sensitivity: sensitivity, threeFingerDrag: threeFingerDrag,
                         blanked: useBlackScreen, zoomReset: zoomReset,
                         monitorsViewport: sheet == nil && phase == .active && !useBlackScreen,
                         magnified: { screenMagnified = $0 }, reveal: { setBlanked(false) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: immersive ? 0 : 20))
        .overlay {
            if !immersive {
                RoundedRectangle(cornerRadius: 20).strokeBorder(accent.opacity(0.15)).allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(edges: immersive ? .all : [])
        .overlay(alignment: .topTrailing) {
            if immersive && !useBlackScreen {
                ViewThatFits(in: .horizontal) {
                    fullScreenToolbar.fixedSize(horizontal: true, vertical: false)
                    compactFullScreenToolbar
                }
                .padding(10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if remote.showScreen && screenMagnified && !useBlackScreen {
                Button {
                    screenMagnified = false
                    zoomReset += 1
                } label: {
                    Text("1×").font(.subheadline.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .background(.regularMaterial, in: Capsule())
                .accessibilityLabel("恢复原始画面大小")
                .padding(12)
            }
        }
    }

    private var fullScreenToolbar: some View {
        HStack(spacing: 2) {
            fullScreenAction(remote.showScreen ? "关闭电脑画面" : "显示电脑画面", "display") {
                remote.showScreen.toggle()
            }
            .disabled(!remote.connected)
            fullScreenAction("键盘", "keyboard") { sheet = .keyboard }
                .disabled(!remote.connected)
            fullScreenAction("中文语音输入", "mic") { sheet = .voiceInput }
                .disabled(!remote.connected)
            fullScreenAction(airMouseTitle, "gyroscope") { remote.toggleAirMouse() }
                .foregroundStyle(remote.airMouseEnabled ? accent : Color.primary)
                .disabled(!remote.connected)
            fullScreenAction("黑屏常亮", "moon") { setBlanked(true) }
                .disabled(!remote.connected)
            fullScreenAction("触控板设置", "gearshape") { sheet = .trackpadSettings }
            fullScreenAction("退出全屏", "arrow.down.right.and.arrow.up.left") { fullScreen = false }
        }
        .padding(3)
        .background(.regularMaterial, in: Capsule())
    }

    private var compactFullScreenToolbar: some View {
        HStack(spacing: 2) {
            Menu {
                Button(remote.showScreen ? "关闭电脑画面" : "显示电脑画面") {
                    remote.showScreen.toggle()
                }
                .disabled(!remote.connected)
                Button("键盘") { sheet = .keyboard }
                    .disabled(!remote.connected)
                Button("中文语音输入") { sheet = .voiceInput }
                    .disabled(!remote.connected)
                Button(airMouseTitle) { remote.toggleAirMouse() }
                    .disabled(!remote.connected)
                Button("黑屏常亮") { setBlanked(true) }
                    .disabled(!remote.connected)
                Button("触控板设置") { sheet = .trackpadSettings }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .accessibilityLabel("遥控工具")
            fullScreenAction("退出全屏", "arrow.down.right.and.arrow.up.left") { fullScreen = false }
        }
        .padding(3)
        .background(.regularMaterial, in: Capsule())
    }

    private func fullScreenAction(_ title: String, _ symbol: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            action("左键", "cursorarrow.click") { remote.send(["t": "click", "b": "left"]) }
            action("右键", "cursorarrow.click.2") { remote.send(["t": "click", "b": "right"]) }
            action("键盘", "keyboard") { sheet = .keyboard }
            action("快捷键", "command") { sheet = .shortcuts }
        }
        .disabled(!remote.connected)
    }

    private func action(_ title: String, _ icon: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: icon).fixedSize(horizontal: true, vertical: false)
                Image(systemName: icon)
            }
            .font(.caption.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 38)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(title)
    }
}

private struct TrackpadSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var remote: RemoteController
    @Binding var fullScreen: Bool
    @Binding var sensitivity: Double
    @Binding var darkenFullScreen: Bool
    @Binding var threeFingerDrag: Bool
    @Binding var adaptMacDisplay: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("全屏触控板", isOn: $fullScreen)
                    Toggle("全屏时黑屏常亮", isOn: $darkenFullScreen)
                } footer: {
                    Text("黑屏时，长按屏幕左上角约一秒恢复显示。")
                }
                Section {
                    Toggle("投屏时适配 Mac 显示器", isOn: $adaptMacDisplay)
                } footer: {
                    Text("仅在查看电脑画面时调整 Mac 显示比例。结束投屏后恢复。")
                }
                Section {
                    LabeledContent("触控板灵敏度", value: "\(Int((sensitivity * 100).rounded()))%")
                    Slider(value: $sensitivity, in: 0.5...2.5, step: 0.05) {
                        Text("触控板灵敏度")
                    }
                    .accessibilityValue("\(Int((sensitivity * 100).rounded()))%")
                    Button("恢复默认") { sensitivity = 1 }
                        .disabled(sensitivity == 1)
                } footer: {
                    Text("灵敏度同时影响触控板和空中鼠标。")
                }
                Section {
                    Toggle("三指拖动", isOn: $threeFingerDrag)
                } footer: {
                    Text("双指滚动或捏合缩放。四指左右滑动切换桌面，上滑打开调度中心。")
                }
                if remote.connected && !remote.windows {
                    Section {
                        Toggle("连接时自动解锁", isOn: Binding(
                            get: { remote.current?.autoUnlock == true },
                            set: { remote.setAutoUnlock($0) }
                        ))
                        Button("立即解锁 Mac") { remote.requestUnlock() }
                            .disabled(remote.unlocking)
                    } header: {
                        Text("解锁 \(remote.current?.name ?? "Mac")")
                    } footer: {
                        Text(remote.supportsUnlock
                             ? "先在这台 Mac 的菜单栏打开「Mac 遥控 → 设置自动解锁密码」。密码保存在 Mac 的钥匙串里。"
                             : "应使用带有「设置自动解锁密码」菜单项的 Mac 遥控服务。")
                    }
                    .disabled(!remote.supportsUnlock)
                }
            }
            .navigationTitle("触控板设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private enum PairingSheet: String, Identifiable {
    case qr, manual
    var id: String { rawValue }
}

private struct DevicesView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var remote: RemoteController
    @ObservedObject var discovery: LocalDiscovery
    @State private var pairing: PairingSheet?
    @State private var host = ""
    @State private var token = ""
    @State private var issue: String?
    @State private var attempted = false

    var body: some View {
        NavigationStack {
            List {
                if !remote.paired.isEmpty {
                    Section("已配对") {
                        ForEach(remote.paired) { computer in
                            Button {
                                attempted = true
                                remote.connect(computer)
                            } label: {
                                deviceRow(computer.name, detail: computer.address.label,
                                          image: "display", active: remote.connected && remote.current?.id == computer.id)
                            }
                            .swipeActions {
                                Button("移除", role: .destructive) { remote.forget(computer) }
                            }
                        }
                    }
                }
                Section {
                    if discovery.computers.isEmpty {
                        HStack(spacing: 12) {
                            if discovery.checking { ProgressView() }
                            Text(discovery.checking ? "正在查找电脑…" : "暂未发现可遥控的电脑")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(discovery.computers) { device in
                        Button {
                            if let computer = remote.select(device.address, discovered: discovery.computers) {
                                attempted = true
                                remote.connect(computer)
                            } else {
                                host = device.address.label
                                token = ""
                                issue = nil
                                pairing = .manual
                            }
                        } label: {
                            let computer = remote.select(device.address, discovered: discovery.computers)
                            deviceRow(device.name, detail: device.address.label, image: "display",
                                      active: remote.connected && computer?.id == remote.current?.id)
                        }
                    }
                } header: {
                    Text("局域网设备")
                } footer: {
                    Text("电脑和 iPhone 需连在同一 Wi-Fi。首次连接请扫描电脑遥控程序里的二维码，或填写连接码。")
                }
                Section {
                    Button { issue = nil; pairing = .qr } label: { Label("扫描电脑二维码", systemImage: "qrcode.viewfinder") }
                    Button { host = ""; token = ""; issue = nil; pairing = .manual } label: { Label("手动配对", systemImage: "plus") }
                    if remote.current != nil {
                        Button("断开连接", role: .destructive) { remote.disconnect() }
                    }
                }
                if attempted && !remote.connected {
                    Text(remote.status).font(.subheadline).foregroundStyle(.secondary)
                }
                if let issue, pairing == nil {
                    Text(issue).font(.footnote).foregroundStyle(.orange)
                }
            }
            .refreshable { discovery.refresh() }
            .navigationTitle("电脑设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { discovery.refresh() } label: { Label("重新搜索", systemImage: "arrow.clockwise") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .onChange(of: remote.connected) { connected in
                if connected && attempted { dismiss() }
            }
            .sheet(item: $pairing) { sheet in
                switch sheet {
                case .qr:
                    NavigationStack {
                        QRScanner { code in
                            if !pair(code, token: "") {
                                host = code
                                token = ""
                                pairing = nil
                            }
                        } onError: { message in
                            issue = message
                            pairing = nil
                        }
                        .overlay(alignment: .bottom) {
                            Text("扫描 Mac 菜单栏或 Windows 托盘里的遥控二维码")
                                .font(.footnote).padding(12).background(.regularMaterial, in: Capsule()).padding(24)
                        }
                        .navigationTitle("扫描二维码")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { pairing = nil } } }
                    }
                case .manual:
                    NavigationStack {
                        Form {
                            TextField("电脑地址或完整遥控链接", text: $host)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            SecureField("连接码（已有完整链接可留空）", text: $token)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            if let issue { Text(issue).foregroundStyle(.orange).font(.footnote) }
                        }
                        .navigationTitle("手动配对")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("取消") { pairing = nil } }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("连接") { _ = pair(host, token: token) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func pair(_ input: String, token manualToken: String) -> Bool {
        guard let parsed = RemoteAddress.parse(input) else {
            issue = "请填写电脑地址，或扫描 Mac 遥控 / PC 遥控提供的二维码。"
            return false
        }
        let credential = (parsed.token ?? manualToken).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !credential.isEmpty, credential.count <= 256,
              credential.rangeOfCharacter(from: .controlCharacters) == nil else {
            issue = "请输入电脑的连接码，或粘贴包含连接码的完整遥控链接。"
            return false
        }
        let found = discovery.computers.first { !parsed.address.secure && $0.isBonjour && $0.matches(parsed.address) }
        let address = found?.address ?? parsed.address
        let computer = SavedComputer(address: address, token: credential, name: found?.name ?? parsed.address.host)
        issue = nil
        pairing = nil
        attempted = true
        remote.connect(computer, rememberAfterHandshake: true)
        return true
    }

    private func deviceRow(_ name: String, detail: String, image: String, active: Bool) -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(.primary)
                    Text(detail).foregroundStyle(.secondary).font(.caption)
                }
            } icon: {
                Image(systemName: image).foregroundStyle(accent)
            }
            Spacer()
            if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(accent) }
        }
    }
}

private struct KeyboardView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var remote: RemoteController
    @Binding var text: String
    @State private var command = false
    @State private var commandText = ""
    @State private var sending = false
    @State private var feedback: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Picker("输入方式", selection: $command) {
                    Text("输入文字").tag(false)
                    Text("语音指令").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(sending)

                ZStack(alignment: .topLeading) {
                    TextEditor(text: command ? $commandText : $text)
                        .scrollContentBackground(.hidden)
                        .focused($focused)
                        .padding(6)
                        .accessibilityLabel(command ? "指令" : "发到电脑的文字")
                    if command ? commandText.isEmpty : text.isEmpty {
                        Text(command ? "例如「打开微信」" : "输入要发到电脑的文字")
                            .foregroundStyle(.secondary)
                            .padding(.top, 14)
                            .padding(.leading, 11)
                            .allowsHitTesting(false)
                    }
                }
                .frame(minHeight: 74)
                .background(panel, in: RoundedRectangle(cornerRadius: 12))

                if let feedback {
                    Text(feedback).font(.footnote)
                } else if command {
                    Text("可以用 iPhone 键盘的麦克风听写。").font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    if command {
                        Button("执行指令") {
                            focused = false
                            remote.command(commandText)
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!remote.connected || commandText.isEmpty)
                    } else {
                        Button(sending ? "发送中…" : "发送") { submit(enter: false) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!remote.connected || text.isEmpty || sending)
                        Button("发送并回车") { submit(enter: true) }
                            .buttonStyle(.bordered)
                            .disabled(!remote.connected || text.isEmpty || sending)
                    }
                }
            }
            .padding(16)
            .frame(maxHeight: .infinity, alignment: .top)
            .navigationTitle("键盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .task {
                await Task.yield()
                guard !Task.isCancelled else { return }
                focused = true
            }
        }
    }

    private func submit(enter: Bool) {
        sending = true
        focused = false
        feedback = nil
        Task { @MainActor in
            await Task.yield()
            let draft = text
            guard !draft.isEmpty else { sending = false; return }
            remote.submitText(draft, enter: enter) { error in
                sending = false
                feedback = error ?? "文字已发送到电脑。"
                if error == nil && text == draft { text = "" }
            }
        }
    }
}

private struct ShortcutsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var remote: RemoteController

    var body: some View {
        NavigationStack {
            List {
                Section("编辑") {
                    key("复制", remote.windows ? "Ctrl+C" : "⌘C", "cmd+c")
                    key("粘贴", remote.windows ? "Ctrl+V" : "⌘V", "cmd+v")
                    key("全选", remote.windows ? "Ctrl+A" : "⌘A", "cmd+a")
                    key("撤销", remote.windows ? "Ctrl+Z" : "⌘Z", "cmd+z")
                    key("回车", "↵", "return")
                    key("退格", "⌫", "delete")
                    key("退出", "Esc", "esc")
                    key("制表键", "Tab", "tab")
                }
                Section("窗口") {
                    key("切换应用", remote.windows ? "Alt+Tab" : "⌘Tab", "cmd+tab")
                    key("显示桌面", remote.windows ? "Win+D" : "F11", "f11")
                    key("关闭窗口", remote.windows ? "Alt+F4" : "⌘W", remote.windows ? "cmd+q" : "cmd+w")
                }
                Section("媒体") {
                    ForEach(["播放", "上一首", "下一首", "静音", "大声", "小声"], id: \.self) { action in
                        Button(action) { remote.command(action); dismiss() }
                    }
                }
            }
            .disabled(!remote.connected)
            .navigationTitle("快捷键")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }

    private func key(_ name: String, _ hint: String, _ value: String) -> some View {
        Button { remote.key(value); dismiss() } label: {
            HStack {
                Text(name)
                Spacer()
                Text(hint).foregroundStyle(.secondary)
            }
        }
    }
}
