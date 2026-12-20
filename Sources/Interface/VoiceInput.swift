import AVFoundation
import Combine
import Speech

/// Dictation is an explicit, local operation. Nothing is sent on a pause or when the panel closes.
@MainActor
final class VoiceInput: ObservableObject {
    @Published private(set) var listening = false
    private var engine: AVAudioEngine?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var generation = UUID()
    private var recognizer: SFSpeechRecognizer?

    var needsPermissionPrompt: Bool {
        SFSpeechRecognizer.authorizationStatus() == .notDetermined ||
        AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
    }

    func toggle(in workspace: DesktopWorkspace) {
        if listening { stop(); return }
        guard !workspace.blocked else { return }
        let session = workspace.chat
        let prefix = session.draft.isEmpty || session.draft.last?.isWhitespace == true ? session.draft : session.draft + " "
        let id = UUID()
        generation = id
        listening = true
        Task { [self, workspace] in
            do {
                guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")),
                      recognizer.supportsOnDeviceRecognition else {
                    throw SuperGemError("Локальная диктовка на русском недоступна на этом Mac. Проверьте языки диктовки в настройках клавиатуры.")
                }
                let status = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                }
                guard generation == id else { return }
                guard status == .authorized, await AVCaptureDevice.requestAccess(for: .audio) else {
                    throw SuperGemError("Разрешите доступ к микрофону и распознаванию речи в настройках конфиденциальности macOS.")
                }
                guard generation == id else { return }
                self.recognizer = recognizer
                let request = SFSpeechAudioBufferRecognitionRequest()
                request.requiresOnDeviceRecognition = true
                request.shouldReportPartialResults = true
                request.addsPunctuation = true
                self.request = request
                let engine = AVAudioEngine()
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    throw SuperGemError("Микрофон недоступен.")
                }
                input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    request.append(buffer)
                }
                self.engine = engine
                engine.prepare()
                try engine.start()
                task = recognizer.recognitionTask(with: request) { [weak self, weak workspace] result, error in
                    let text = result?.bestTranscription.formattedString
                    let final = result?.isFinal == true
                    Task { @MainActor in
                        guard let self, self.generation == id, let workspace else { return }
                        guard workspace.chat === session, !session.busy else { self.stop(); return }
                        if let text { session.draft = prefix + text }
                        if let error { workspace.message = error.localizedDescription }
                        if final || error != nil { self.stop(); workspace.focus += 1 }
                    }
                }
            } catch {
                guard generation == id else { return }
                stop()
                workspace.message = error.localizedDescription
            }
        }
    }

    func stop() {
        generation = UUID()
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        engine = nil
        listening = false
    }
}
