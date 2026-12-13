import AVFoundation
import Combine
import CoreMotion
import Foundation
import UIKit

struct SavedComputer: Codable, Identifiable {
    let address: RemoteAddress
    let token: String
    let name: String
    var autoUnlock: Bool? = nil
    var id: RemoteAddress { address }
}

private struct PairedDevices: Codable {
    var computers: [SavedComputer] = []
    var last: RemoteAddress?
}

struct ScreenCursorImage {
    let artwork: CGImage
    let size: CGSize
    let hotspot: CGPoint
}

@MainActor
final class RemoteController: ObservableObject {
    @Published private(set) var paired: [SavedComputer] = []
    @Published private(set) var current: SavedComputer?
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var windows = false
    @Published private(set) var supportsUnlock = false
    @Published private(set) var unlocking = false
    @Published private(set) var status = "尚未连接"
    @Published private(set) var latency: Int?
    @Published var notice: String?
    @Published var showScreen = false { didSet { if showScreen != oldValue { updateStream() } } }
    @Published var directTouch = false
    @Published private(set) var airMouseEnabled = false
    @Published private(set) var videoSize = CGSize.zero
    @Published private(set) var videoReady = false
    @Published private(set) var useVideo = true
    @Published private(set) var jpeg: UIImage?

    let videoLayer = AVSampleBufferDisplayLayer()
    let cursorUpdates = PassthroughSubject<Void, Never>()
    private(set) var cursor = CursorTracker()
    private(set) var cursorImage: ScreenCursorImage?
    private var moveSequence = 0
    private var transport: RemoteTransport?
    private var saved = PairedDevices()
    private var heartbeat: Task<Void, Never>?
    private var reconnect: Task<Void, Never>?
    private var unlockTimeout: Task<Void, Never>?
    private var screenTimeout: Task<Void, Never>?
    private var screenResize: Task<Void, Never>?
    private var screenProfile: ScreenStreamProfile?
    private var viewMetrics: ScreenStreamProfile.Viewport?
    private var adaptMacDisplay = true
    private var renderCheck: Task<Void, Never>?
    private var textTimeout: Task<Void, Never>?
    private var supportsTextReceipt = false
    private var supportsLocalCursor = false
    private var textID = 0
    private var textCompletion: ((String?) -> Void)?
    private var retries = 0
    private let clock = ContinuousClock()
    private var lastResponse = ContinuousClock.now
    private var lastPing = ContinuousClock.now
    private var pingID = 0
    private var pendingSave = false
    private var macLocked = false
    private var active = false
    private var fullScreenAwake = false
    private var motionSuspended = false
    private var motionSensitivity = 1.0
    private let motionManager = CMMotionManager()
    private var airPointer = AirPointer()
    private var format: CMVideoFormatDescription?
    private var needsKey = true
    private var lastKeyRequest = Date.distantPast

    init() {
        videoLayer.videoGravity = .resizeAspect
        if let url = Self.storageURL(), let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PairedDevices.self, from: data) {
            saved = decoded
            paired = saved.computers
            current = paired.first { $0.address == saved.last }
        }
    }

    private static func storageURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("RemoteDevices", isDirectory: true).appendingPathComponent("devices.json")
    }

    private func persist() {
        paired = saved.computers
        do {
            guard let url = Self.storageURL() else { return }
            var folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try folder.setResourceValues(properties)
            try JSONEncoder().encode(saved).write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            notice = "连接可用，但本次无法保存配对记录。"
        }
    }

    func setActive(_ active: Bool) {
        guard self.active != active else { return }
        self.active = active
        if active {
            if current != nil { retries = 0; open() }
            updateWakeState()
        } else {
            stopConnection()
        }
    }

    func setFullScreenAwake(_ awake: Bool) {
        fullScreenAwake = awake
        updateWakeState()
    }

    func setMotionSuspended(_ suspended: Bool) {
        guard motionSuspended != suspended else { return }
        motionSuspended = suspended
        updateMotion()
    }

    func setMotionSensitivity(_ sensitivity: Double) {
        motionSensitivity = sensitivity
    }

    func toggleAirMouse() {
        guard connected else { return }
        if !airMouseEnabled {
            guard motionManager.isDeviceMotionAvailable else {
                notice = "这台设备暂时无法读取体感数据。"
                return
            }
            directTouch = false
        }
        airMouseEnabled.toggle()
        updateMotion()
        updateWakeState()
    }

    private func updateMotion() {
        guard airMouseEnabled, active, connected, !motionSuspended else {
            motionManager.stopDeviceMotionUpdates()
            airPointer = AirPointer()
            return
        }
        guard !motionManager.isDeviceMotionActive else { return }
        airPointer = AirPointer()
        motionManager.deviceMotionUpdateInterval = 1 / 60
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] sample, error in
            guard let self, self.airMouseEnabled, self.connected, !self.motionSuspended,
                  self.motionManager.isDeviceMotionActive else { return }
            if error != nil {
                self.airMouseEnabled = false
                self.updateMotion()
                self.updateWakeState()
                self.notice = "无法启动空中鼠标，请检查设备的体感权限。"
                return
            }
            guard let sample else { return }
            let r = sample.rotationRate
            let g = sample.gravity
            let delta = self.airPointer.movement(rotation: SIMD3(r.x, r.y, r.z),
                                                 gravity: SIMD3(g.x, g.y, g.z),
                                                 time: sample.timestamp, sensitivity: self.motionSensitivity)
            self.movePointer(dx: delta.x, dy: delta.y)
        }
    }

    private func updateWakeState() {
        UIApplication.shared.isIdleTimerDisabled = active && connected && (showScreen || fullScreenAwake || airMouseEnabled)
    }

    func connect(_ computer: SavedComputer, rememberAfterHandshake: Bool = false) {
        if current?.id != computer.id { showScreen = false }
        stopConnection()
        current = computer
        pendingSave = rememberAfterHandshake
        retries = 0
        open()
    }

    func select(_ address: RemoteAddress, discovered: [DiscoveredComputer]) -> SavedComputer? {
        paired.first { saved in
            saved.address == address || (!saved.address.secure && !address.secure && discovered.contains {
                $0.matches(address) && $0.matches(saved.address)
            })
        }
    }

    func forget(_ computer: SavedComputer) {
        if current?.id == computer.id { disconnect() }
        saved.computers.removeAll { $0.id == computer.id }
        if saved.last == computer.id { saved.last = nil }
        persist()
    }

    func setAutoUnlock(_ enabled: Bool) {
        guard connected, supportsUnlock, var computer = current,
              let index = saved.computers.firstIndex(where: { $0.id == computer.id }) else { return }
        computer.autoUnlock = enabled
        saved.computers[index] = computer
        current = computer
        persist()
        if enabled && macLocked { requestUnlock() }
    }

    func requestUnlock(automatically: Bool = false) {
        guard connected, supportsUnlock, !unlocking else { return }
        unlocking = true
        status = "正在解锁 Mac…"
        send(["t": "unlock", "auto": automatically])
        unlockTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self else { return }
            self.finishUnlock(status: "Mac 已连接")
            self.notice = "Mac 尚未确认解锁。请检查电脑是否仍在唤醒状态。"
        }
    }

    private func finishUnlock(status: String) {
        unlockTimeout?.cancel()
        unlockTimeout = nil
        unlocking = false
        self.status = status
    }

    func disconnect() {
        showScreen = false
        stopConnection()
        current = nil
        pendingSave = false
        saved.last = nil
        persist()
        status = "尚未连接"
    }

    private func open() {
        guard active, let current, transport == nil,
              let socket = RemoteTransport(address: current.address, token: current.token) else { return }
        connecting = true
        connected = false
        status = "正在连接…"
        transport = socket
        lastResponse = clock.now
        socket.onMessage = { [weak self, weak socket] data, binary in
            guard let self, let socket, self.transport === socket else { return }
            self.receive(data, binary: binary)
        }
        socket.onFailure = { [weak self, weak socket] reason in
            guard let self, let socket, self.transport === socket else { return }
            self.failed(reason)
        }
        socket.start()
        heartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                if self.lastResponse.duration(to: self.clock.now) > .seconds(self.connected ? 12 : 8) {
                    self.failed("连接超时。请确认电脑已启动遥控服务，并和此设备处于同一局域网。")
                    return
                }
                if self.connected {
                    self.lastPing = self.clock.now
                    self.pingID += 1
                    self.send(["t": "ping", "id": self.pingID])
                }
            }
        }
    }

    private func failed(_ reason: String, retry: Bool = true) {
        stopConnection()
        status = reason
        guard active, retry, !pendingSave, retries < 2 else {
            notice = reason
            if pendingSave || !retry {
                current = nil
                pendingSave = false
            }
            return
        }
        retries += 1
        reconnect = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.open()
        }
    }

    private func stopConnection() {
        screenResize?.cancel()
        screenResize = nil
        screenProfile = nil
        reconnect?.cancel()
        reconnect = nil
        heartbeat?.cancel()
        heartbeat = nil
        transport?.stop()
        transport = nil
        connected = false
        connecting = false
        airMouseEnabled = false
        updateMotion()
        updateWakeState()
        latency = nil
        supportsTextReceipt = false
        supportsLocalCursor = false
        supportsUnlock = false
        macLocked = false
        unlockTimeout?.cancel()
        unlockTimeout = nil
        unlocking = false
        finishText("连接中断，草稿已保留。")
        resetVideo()
    }

    private func receive(_ data: Data, binary: Bool) {
        lastResponse = clock.now
        if binary {
            if connected && showScreen { render(data) }
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let message = object as? [String: Any], let kind = message["t"] as? String else { return }
        switch kind {
        case "hello":
            guard let current, !connected else { return }
            connected = true
            updateWakeState()
            connecting = false
            retries = 0
            windows = message["os"] as? String == "windows"
            supportsTextReceipt = message["textReceipt"] as? Bool == true
            supportsLocalCursor = !windows || message["localCursor"] as? Bool == true
            supportsUnlock = !windows && message["unlock"] is Bool
            status = windows ? "Windows 已连接" : "Mac 已连接"
            if windows { updateWindowsDesktop(message) }
            if pendingSave {
                saved.computers.removeAll { $0.address == current.address }
                saved.computers.insert(current, at: 0)
                pendingSave = false
            }
            saved.last = current.address
            persist()
            if !windows && message["locked"] as? Bool == true {
                macLocked = true
                status = "Mac 已锁屏"
                if current.autoUnlock == true && message["unlock"] as? Bool == true {
                    requestUnlock(automatically: true)
                }
            }
            if showScreen { updateStream() }
        case "locked":
            if !windows {
                macLocked = true
                if !unlocking { status = "Mac 已锁屏" }
            }
        case "pong":
            if windows { updateWindowsDesktop(message) }
            if message["id"] as? Int == pingID {
                let duration = lastPing.duration(to: clock.now).components
                latency = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
            }
        case "screen":
            if message["ok"] as? Bool == false {
                showScreen = false
                notice = message["text"] as? String ?? "电脑无法共享画面。"
            } else if message["codec"] as? String == "jpeg" {
                useVideo = false
            }
        case "screenInfo":
            if showScreen, let w = message["w"] as? Double, let h = message["h"] as? Double {
                cursor.setDisplaySize(CGSize(width: w, height: h))
                cursorUpdates.send()
            }
        case "cur":
            if showScreen, supportsLocalCursor, message["visible"] as? Bool == false {
                cursor.hide()
                cursorUpdates.send()
            } else if showScreen, supportsLocalCursor, let x = message["x"] as? Double, let y = message["y"] as? Double,
               let sequence = message["s"] as? Int {
                let previous = cursor.position
                cursor.report(CGPoint(x: x, y: y), through: sequence, now: ProcessInfo.processInfo.systemUptime)
                if previous != cursor.position { cursorUpdates.send() }
            }
        case "curImg":
            if showScreen && supportsLocalCursor { updateCursorImage(message) }
        case "error":
            failed(message["text"] as? String ?? "配对失败，请重新扫码。", retry: false)
        case "textReceipt":
            if message["id"] as? Int == textID {
                finishText(message["ok"] as? Bool == true ? nil
                    : (message["text"] as? String ?? "电脑未能输入文字，草稿已保留。"))
            }
        case "reply":
            guard let text = message["text"] as? String, !text.isEmpty else { return }
            if unlocking {
                switch text {
                case "正在解锁 Mac……": return
                case "Mac 已解锁", "Mac 没有锁屏":
                    macLocked = false
                    finishUnlock(status: "Mac 已连接")
                    return
                default:
                    if text.contains("解锁") && message["ok"] as? Bool == false {
                        finishUnlock(status: "Mac 已锁屏")
                    }
                }
            }
            notice = text
        default: break
        }
    }

    private func updateWindowsDesktop(_ message: [String: Any]) {
        guard let blocked = message["secureDesktop"] as? Bool else { return }
        status = blocked ? "Windows 锁屏或安全桌面" : "Windows 已连接"
    }

    func send(_ message: [String: Any]) {
        guard connected else { return }
        transport?.send(message)
    }

    func movePointer(dx: CGFloat, dy: CGFloat) {
        guard connected, dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return }
        moveSequence += 1
        send(["t": "move", "dx": dx, "dy": dy, "s": moveSequence])
        if showScreen && supportsLocalCursor {
            cursor.move(by: CGPoint(x: dx, y: dy), sequence: moveSequence)
            cursorUpdates.send()
        }
    }

    func placePointer(at point: CGPoint, button: String? = nil) {
        guard connected else { return }
        var message: [String: Any] = ["t": button == nil ? "moveTo" : "clickAt", "x": point.x, "y": point.y]
        if let button { message["b"] = button }
        send(message)
        if showScreen && supportsLocalCursor {
            cursor.place(at: point, now: ProcessInfo.processInfo.systemUptime)
            cursorUpdates.send()
        }
    }

    private func updateCursorImage(_ message: [String: Any]) {
        guard let png = message["png"] as? String, png.utf8.count <= 512 * 1024,
              let data = Data(base64Encoded: png), let image = UIImage(data: data)?.cgImage,
              let width = message["w"] as? Double, let height = message["h"] as? Double,
              let hx = message["hx"] as? Double, let hy = message["hy"] as? Double,
              (1...512).contains(width), (1...512).contains(height),
              (0...width).contains(hx), (0...height).contains(hy) else { return }
        cursorImage = ScreenCursorImage(artwork: image, size: CGSize(width: width, height: height),
                                        hotspot: CGPoint(x: hx, y: hy))
        cursorUpdates.send()
    }

    func key(_ key: String) { send(["t": "key", "key": key]) }
    func command(_ text: String) { send(["t": "cmd", "text": text, "quiet": true]) }
    func submitText(_ text: String, enter: Bool, completion: @escaping (String?) -> Void) {
        guard connected, let transport else { completion("请连接电脑后再发送。"); return }
        guard textCompletion == nil else { completion("正在等上一条文字发送。"); return }
        textID += 1
        let id = textID
        textCompletion = completion
        textTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.finishText("没有收到电脑确认，草稿已保留。请先检查电脑有无收到，再决定是否重发。")
        }
        func written(_ ok: Bool) {
            guard id == textID else { return }
            if !ok { finishText("发送中断，草稿已保留。") }
            else if !supportsTextReceipt { finishText(nil) }
        }

        if supportsTextReceipt {
            transport.send(["t": "text", "text": text, "paste": true, "id": id, "enter": enter], completion: written)
        } else {
            transport.send(["t": "text", "text": text, "paste": true]) { [weak transport] ok in
                if ok, enter, let transport {
                    transport.send(["t": "key", "key": "return"], completion: written)
                } else {
                    written(ok)
                }
            }
        }
    }

    private func finishText(_ error: String?) {
        textTimeout?.cancel()
        textTimeout = nil
        let completion = textCompletion
        textCompletion = nil
        completion?(error)
    }

    func changeCodec() {
        guard showScreen, connected else { return }
        subscribe(video: !useVideo)
    }

    func updateViewport(points: CGSize, nativeScale: CGFloat) {
        guard let metrics = ScreenStreamProfile.Viewport(points: points, nativeScale: nativeScale),
              metrics != viewMetrics else { return }
        viewMetrics = metrics
        scheduleProfileRefresh()
    }

    func setMacDisplayAdaptation(_ enabled: Bool) {
        guard enabled != adaptMacDisplay else { return }
        adaptMacDisplay = enabled
        scheduleProfileRefresh()
    }

    private func scheduleProfileRefresh() {
        guard active, connected, showScreen else { return }
        screenResize?.cancel()
        screenResize = Task { @MainActor [weak self] in
            // Wait for rotation, split-screen resizing and toolbar changes to settle.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, self.active, self.connected, self.showScreen else { return }
            self.screenResize = nil
            self.subscribe(video: self.useVideo)
        }
    }

    private func updateStream() {
        updateWakeState()
        if showScreen && connected {
            subscribe(video: true)
        } else {
            screenResize?.cancel()
            screenResize = nil
            screenProfile = nil
            resetVideo()
            send(ScreenStreamProfile.stopMessage)
        }
    }

    private func subscribe(video: Bool) {
        guard active, showScreen, connected else { return }
        let profile = ScreenStreamProfile(viewport: viewMetrics, video: video, windows: windows,
                                          localCursor: supportsLocalCursor, adaptMac: adaptMacDisplay,
                                          tablet: UIDevice.current.userInterfaceIdiom == .pad)
        guard screenProfile != profile else { return }
        screenResize?.cancel()
        screenResize = nil
        screenProfile = profile
        resetVideo()
        useVideo = video
        send(profile.message)
        screenTimeout = Task { @MainActor [weak self] in
            let timeout = profile.fitWidth == nil ? (video ? 4 : 6) : 7
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self, self.showScreen, self.connected, !self.videoReady else { return }
            if video {
                self.subscribe(video: false)
            } else {
                self.notice = "还没收到屏幕画面，请检查电脑的屏幕录制权限。"
            }
        }
    }

    private func resetVideo() {
        screenTimeout?.cancel()
        screenTimeout = nil
        renderCheck?.cancel()
        renderCheck = nil
        videoLayer.flushAndRemoveImage()
        format = nil
        needsKey = true
        lastKeyRequest = .distantPast
        videoReady = false
        jpeg = nil
        videoSize = .zero
        cursor = CursorTracker()
        cursorImage = nil
        cursorUpdates.send()
    }

    private func render(_ data: Data) {
        if data.starts(with: [0xff, 0xd8]) {
            guard !useVideo else { return }
            defer { send(["t": "screenAck"]) }
            guard let image = UIImage(data: data) else { return }
            jpeg = image
            videoSize = image.size
            videoReady = true
            return
        }
        guard useVideo, let kind = data.first else { return }
        if kind == 1 {
            videoLayer.flush()
            format = H264Packet.configuration(data)
            needsKey = true
            if let format {
                let size = CMVideoFormatDescriptionGetDimensions(format)
                videoSize = CGSize(width: Int(size.width), height: Int(size.height))
            } else {
                subscribe(video: false)
            }
            return
        }
        guard kind == 2 || kind == 3 else { return }
        defer { send(["t": "screenAck"]) }
        if videoLayer.status == .failed {
            subscribe(video: false)
            return
        }
        if videoLayer.requiresFlushToResumeDecoding {
            videoLayer.flush()
            needsKey = true
        }
        if !videoLayer.isReadyForMoreMediaData {
            videoLayer.flush()
            needsKey = true
        }
        guard let format, !needsKey || kind == 2,
              let sample = H264Packet.sample(data, format: format,
                                             timestamp: CMClockGetTime(CMClockGetHostTimeClock())) else {
            if Date().timeIntervalSince(lastKeyRequest) > 1 {
                lastKeyRequest = Date()
                send(["t": "screenKey"])
            }
            return
        }
        needsKey = false
        videoLayer.enqueue(sample)
        if videoLayer.status == .rendering {
            videoReady = true
        } else if renderCheck == nil {
            renderCheck = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, let self, self.showScreen, self.useVideo else { return }
                self.renderCheck = nil
                if self.videoLayer.status == .rendering {
                    self.videoReady = true
                } else if self.videoLayer.status == .failed {
                    self.subscribe(video: false)
                }
            }
        }
    }
}
