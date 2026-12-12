import AVFoundation
import Speech
import SwiftUI

@MainActor
final class MandarinDictation: ObservableObject {
    enum Phase { case idle, preparing, listening, finishing }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var transcript = ""
    @Published private(set) var issue: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var finishTask: Task<Void, Never>?
    private var sessionID = UUID()
    private var tapInstalled = false
    private var audioActive = false
    private var buffer = DictationTranscript()
    private var completion: ((String) -> Void)?

    func start(after draft: String) async {
        guard phase == .idle else { return }
        issue = nil
        buffer = DictationTranscript(after: draft)
        transcript = buffer.text
        let id = UUID()
        sessionID = id
        phase = .preparing
        guard let recognizer else {
            settle(issue: "这台设备暂时不支持普通话语音识别。")
            return
        }
        let speech = await Self.speechAuthorization()
        guard sessionID == id, !Task.isCancelled else { return }
        guard speech == .authorized else {
            settle(issue: "请在设备的「设置 → 隐私与安全性 → 语音识别」允许 Mac 遥控。")
            return
        }
        let microphone = await Self.microphoneAuthorization()
        guard sessionID == id, !Task.isCancelled else { return }
        guard microphone else {
            settle(issue: "请在设备的「设置 → 隐私与安全性 → 麦克风」允许 Mac 遥控。")
            return
        }
        guard recognizer.isAvailable || recognizer.supportsOnDeviceRecognition else {
            settle(issue: "普通话识别暂时不可用，请稍后重试。")
            return
        }

        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.record, mode: .measurement)
            try audio.setActive(true)
            audioActive = true
            try beginRecognition(using: recognizer)
        } catch {
            settle(issue: "麦克风启动失败，请重试。")
        }
    }

    func finish(_ completion: @escaping (String) -> Void) {
        guard phase == .listening else { return }
        phase = .finishing
        self.completion = completion
        stopAudio()
        request?.endAudio()
        let id = sessionID
        finishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1300))
            guard !Task.isCancelled, let self, self.sessionID == id else { return }
            self.settle(issue: nil)
        }
    }

    func cancel() {
        completion = nil
        settle(issue: nil)
    }

    private func beginRecognition(using recognizer: SFSpeechRecognizer) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            settle(issue: "找不到可用的麦克风。")
            return
        }

        let id = UUID()
        sessionID = id
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.taskHint = .dictation
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        self.request = request
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
        tapInstalled = true
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let capture = result?.bestTranscription
            let text = capture?.formattedString ?? ""
            let segments = capture?.segments ?? []
            let timed = segments.filter { $0.timestamp.isFinite && $0.duration.isFinite && $0.duration > 0 }
            let start = timed.first?.timestamp
            let end = timed.last.map { $0.timestamp + $0.duration }
            let range: Range<TimeInterval>? = if let start, let end, start >= 0, end > start {
                start..<end
            } else { nil }
            let final = result?.isFinal == true
            let failed = error != nil
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                self?.receive(text: text, audioRange: range, final: final, failed: failed, at: now, id: id)
            }
        }
        engine.prepare()
        try engine.start()
        phase = .listening
    }

    private func receive(text: String, audioRange: Range<TimeInterval>?, final: Bool, failed: Bool,
                         at now: TimeInterval, id: UUID) {
        guard sessionID == id else { return }
        buffer.update(text, audioRange: audioRange, at: now)
        if transcript != buffer.text { transcript = buffer.text }

        if final && !failed && phase == .listening && buffer.hasLiveText, let recognizer {
            buffer.finishRequest()
            stopTap()
            recognition = nil
            request = nil
            do { try beginRecognition(using: recognizer) }
            catch { settle(issue: "已保留前面的文字，点击「继续录音」可接着说。") }
        } else if final || failed {
            settle(issue: failed && phase != .finishing ? "识别中断，已识别的内容已保留。" : nil)
        }
    }

    private func settle(issue: String?) {
        sessionID = UUID()
        finishTask?.cancel()
        finishTask = nil
        stopAudio()
        request?.endAudio()
        recognition?.cancel()
        recognition = nil
        request = nil
        phase = .idle
        self.issue = issue
        let finisher = completion
        completion = nil
        finisher?(transcript)
    }

    private func stopTap() {
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    private func stopAudio() {
        stopTap()
        if audioActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioActive = false
        }
    }

    private static func speechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard status == .notDetermined else { return status }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    private static func microphoneAuthorization() async -> Bool {
        let audio = AVAudioSession.sharedInstance()
        switch audio.recordPermission {
        case .granted: return true
        case .denied: return false
        default:
            return await withCheckedContinuation { continuation in
                audio.requestRecordPermission { continuation.resume(returning: $0) }
            }
        }
    }
}

struct VoiceInputView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var remote: RemoteController
    @Binding var draft: String
    @StateObject private var dictation = MandarinDictation()
    @State private var sending = false
    @State private var sendIssue: String?
    @FocusState private var editing: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Label(status, systemImage: dictation.phase == .listening ? "waveform" : "mic")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(dictation.phase == .listening ? Color.accentColor : Color.secondary)
                if dictation.phase == .idle {
                    TextEditor(text: $draft)
                        .focused($editing)
                        .accessibilityLabel("识别文字")
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(minHeight: 80)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(draft.isEmpty ? "请开始说话" : draft)
                                .foregroundStyle(draft.isEmpty ? Color.secondary : Color.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                            Color.clear.frame(height: 1).id("dictationEnd")
                        }
                        .onChange(of: draft) { _ in proxy.scrollTo("dictationEnd", anchor: .bottom) }
                    }
                    .frame(minHeight: 80)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if let message = sendIssue ?? dictation.issue {
                    Text(message).font(.footnote).foregroundStyle(.orange)
                }
                if dictation.phase == .listening {
                    Button("结束并发送") {
                        dictation.finish { latest in
                            draft = latest
                            send()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                } else if dictation.phase == .idle {
                    HStack {
                        Button(sending ? "发送中…" : "发送到电脑") { send() }
                            .buttonStyle(.borderedProminent)
                            .disabled(sending || !remote.connected || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button(draft.isEmpty ? "开始录音" : "继续录音") {
                            editing = false
                            sendIssue = nil
                            Task { await dictation.start(after: draft) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(sending)
                    }
                }
            }
            .padding(16)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle("中文语音输入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .task {
            if draft.isEmpty { await dictation.start(after: "") }
        }
        .onChange(of: dictation.transcript) { draft = $0 }
        .onChange(of: scenePhase) { if $0 == .background { endCapture() } }
        .onChange(of: remote.connected) { if !$0 { endCapture() } }
        .onDisappear { endCapture() }
    }

    private func endCapture() {
        if dictation.phase != .idle, !dictation.transcript.isEmpty { draft = dictation.transcript }
        dictation.cancel()
    }

    private var status: String {
        switch dictation.phase {
        case .preparing: return "正在准备麦克风…"
        case .listening: return "正在听写 · 普通话"
        case .finishing: return "正在完成识别…"
        case .idle: return "普通话"
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            sendIssue = "暂未识别到文字，可以再说一次。"
            return
        }
        guard !sending else { return }
        editing = false
        sending = true
        sendIssue = nil
        let submitted = draft
        remote.submitText(text, enter: false) { error in
            sending = false
            if let error {
                sendIssue = error
            } else if draft == submitted {
                draft = ""
                dismiss()
            }
        }
    }
}
