import AVFoundation
import FluidAudio
import os
import Speech
import Synchronization

enum DictationFailure: LocalizedError {
    case microphone, unavailable, input, empty, interrupted
    var errorDescription: String? {
        switch self {
        case .microphone: "Allow microphone access for Neon Ink in System Settings → Privacy & Security."
        case .unavailable: "Speech recognition isn’t available for this language. Choose another transcription provider."
        case .input: "Recording stopped. Check your microphone and try again."
        case .empty: "We didn’t hear any words. Check your microphone and try again."
        case .interrupted: "The note changed. Dictation stopped without inserting text."
        }
    }
}

typealias SpeechFrames = AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, Error>
typealias PartialTranscript = @MainActor @Sendable (String) -> Void

@MainActor
protocol TranscriptionProvider {
    func prepare() async throws -> AVAudioFormat
    func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String
}

@MainActor
final class AppleTranscription: TranscriptionProvider {
    private var prepared: (SpeechTranscriber, SpeechAnalyzer)?

    func prepare() async throws -> AVAudioFormat {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else {
            throw DictationFailure.unavailable
        }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        try Task.checkCancellation()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw DictationFailure.unavailable
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.prepareToAnalyze(in: format)
        prepared = (module, analyzer)
        return format
    }

    func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String {
        guard let (module, analyzer) = prepared else { throw DictationFailure.unavailable }
        let results = Task {
            var committed = ""
            for try await result in module.results {
                try Task.checkCancellation()
                let current = committed + String(result.text.characters)
                if result.isFinal { committed = current }
                preview(current)
            }
            return committed
        }
        do {
            _ = try await analyzer.analyzeSequence(frames.map { AnalyzerInput(buffer: AVAudioPCMBuffer(copying: $0)) })
            try Task.checkCancellation()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            let value = try await results.value
            try Task.checkCancellation()
            return value
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}

@MainActor
final class ParakeetTranscription: TranscriptionProvider {
    private let directory: URL
    private let manager: StreamingUnifiedAsrManager
    private let loaded: Bool
    private let recycle: (StreamingUnifiedAsrManager) -> Void

    init(directory: URL, warmed: StreamingUnifiedAsrManager?, recycle: @escaping (StreamingUnifiedAsrManager) -> Void) {
        self.directory = directory
        manager = warmed ?? StreamingUnifiedAsrManager()
        loaded = warmed != nil
        self.recycle = recycle
    }

    func prepare() async throws -> AVAudioFormat {
        if !loaded { try await manager.loadModels(from: directory) }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1) else {
            throw DictationFailure.input
        }
        return format
    }

    func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String {
        let text = try await Self.consume(manager, frames, preview)
        // Never hand a canceled or partially reset recognizer to another session.
        if await (try? manager.reset()) != nil, !Task.isCancelled { recycle(manager) }
        try Task.checkCancellation()
        return text
    }

    @concurrent private static func consume(_ manager: StreamingUnifiedAsrManager, _ frames: SpeechFrames, _ preview: @escaping PartialTranscript) async throws -> String {
        var last = ""
        for try await frame in frames {
            try Task.checkCancellation()
            try await manager.appendAudio(AVAudioPCMBuffer(copying: frame))
            try await manager.processBufferedAudio()
            let next = await manager.getPartialTranscript()
            if next != last { Task { @MainActor in preview(next) }; last = next }
        }
        try Task.checkCancellation()
        let text = try await manager.finish()
        try Task.checkCancellation()
        return text
    }
}

@MainActor
protocol DictationInput: AnyObject {
    func authorize() async throws
    func start(format: AVAudioFormat, level: @escaping @MainActor @Sendable (Double) -> Void) throws -> SpeechFrames
    func stop()
}

@MainActor
final class DictationMicrophone: DictationInput {
    func authorize() async throws {
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil,
              await AVCaptureDevice.requestAccess(for: .audio) else { throw DictationFailure.microphone }
    }

    private let engine = AVAudioEngine()
    private var configurationObserver: NSObjectProtocol?
    private var output: SpeechFrames.Continuation?

    func start(format: AVAudioFormat, level: @escaping @MainActor @Sendable (Double) -> Void) throws -> SpeechFrames {
        let input = engine.inputNode
        let source = input.outputFormat(forBus: 0)
        guard source.channelCount > 0, source.sampleRate > 0,
              let converter = AVAudioConverter(from: source, to: format) else { throw DictationFailure.input }
        let (frames, sink) = SpeechFrames.makeStream(bufferingPolicy: .bufferingOldest(120))
        try input.installAudioTap(onBus: 0, bufferSize: 2048, format: nil, tapProvider: Self.tap(Conversion(converter), sink, level))
        output = sink
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            sink.finish(throwing: DictationFailure.input)
        }
        do { try engine.start() } catch { stop(); throw error }
        return frames
    }

    /// The tap runs on an audio thread. Each conversion owns a fresh output buffer.
    nonisolated static func tap(_ conversion: Conversion, _ sink: SpeechFrames.Continuation,
                                _ level: @escaping @MainActor @Sendable (Double) -> Void) -> @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void {
        { frame, _ in
            conversion.value.withLock { converter in
                let buffer = AVAudioPCMBuffer(copying: frame)
                let format = converter.outputFormat
                guard buffer.format == converter.inputFormat else { sink.finish(throwing: DictationFailure.input); return }
                let capacity = ceil(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
                guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)) else {
                    sink.finish(throwing: DictationFailure.input)
                    return
                }
                let supplied = OSAllocatedUnfairLock(initialState: false)
                var error: NSError?
                let status = converter.convert(to: converted, error: &error) { _, state in
                    let used = supplied.withLock { flag in defer { flag = true }; return flag }
                    state.pointee = used ? .noDataNow : .haveData
                    return used ? nil : AVAudioPCMBuffer(copying: frame)
                }
                guard status != .error else { sink.finish(throwing: DictationFailure.input); return }
                if let data = buffer.floatChannelData?[0] {
                    var peak: Float = 0
                    for index in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[index])) }
                    let value = min(1, Double(peak).squareRoot() * 2)
                    Task { @MainActor in level(value) }
                }
                if converted.frameLength > 0, case .dropped = sink.yield(AVReadOnlyAudioPCMBuffer(copying: converted)) {
                    sink.finish(throwing: DictationFailure.input)
                }
            }
        }
    }

    func stop() {
        guard let output else { return }
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        output.finish()
        self.output = nil
    }
}

final class Conversion: Sendable {
    let value: Mutex<AVAudioConverter>
    init(_ converter: sending AVAudioConverter) { value = Mutex(converter) }
}
