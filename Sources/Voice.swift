import AVFoundation
import Speech

/// Nghe tiếng Việt, tự dừng khi ngừng nói.
final class Voice {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var timer: Timer?
    private var text = ""
    private(set) var running = false
    var onText: (String) -> Void = { _ in }
    var onFail: () -> Void = {}
    var onListen: () -> Void = {}

    func toggle() {
        if running { finish(); return }
        SFSpeechRecognizer.requestAuthorization { s in
            AVAudioSession.sharedInstance().requestRecordPermission { mic in
                DispatchQueue.main.async {
                    if s == .authorized && mic { self.begin() } else { self.onFail() }
                }
            }
        }
    }

    private func begin() {
        guard !running, let rec = SFSpeechRecognizer(locale: Locale(identifier: "vi-VN")), rec.isAvailable else {
            onFail()
            return
        }
        do {
            let a = AVAudioSession.sharedInstance()
            try a.setCategory(.record, mode: .measurement, options: .duckOthers)
            try a.setActive(true, options: .notifyOthersOnDeactivation)
            let r = SFSpeechAudioBufferRecognitionRequest()
            r.shouldReportPartialResults = true
            request = r
            text = ""
            let node = engine.inputNode
            node.installTap(onBus: 0, bufferSize: 1024, format: node.outputFormat(forBus: 0)) { b, _ in r.append(b) }
            engine.prepare()
            try engine.start()
            running = true
            onListen()
            wait(6)
            task = rec.recognitionTask(with: r) { [weak self] res, err in
                DispatchQueue.main.async {
                    guard let self = self, self.running else { return }
                    if let res = res {
                        self.text = res.bestTranscription.formattedString
                        if res.isFinal { self.finish() } else { self.wait(1.4) }
                    } else if err != nil { self.finish() }
                }
            }
        } catch {
            running = true
            finish()
            onFail()
        }
    }

    private func wait(_ s: Double) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in self?.finish() }
    }

    private func finish() {
        guard running else { return }
        running = false
        timer?.invalidate()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        onText(text)
    }
}
