import Accelerate
import AVFoundation
import FluidAudio
import os
import Speech
import Synchronization

enum DictationFailure: LocalizedError {
    case microphone, unavailable, input, empty, interrupted, overflow
    var errorDescription: String? {
        switch self {
        case .microphone: "Allow microphone access for Neon Ink in System Settings → Privacy & Security."
        case .unavailable: "Speech recognition isn’t available for this language. Choose another transcription provider."
        case .overflow: "Recording stopped because transcription couldn’t keep up. Try again with a shorter recording."
        case .input: "Recording stopped. Check your microphone and try again."
        case .empty: "We didn’t hear any words. Check your microphone and try again."
        case .interrupted: "The note changed. Dictation stopped without inserting text."
        }
    }
}

/// Charge the queue by converted samples, independent of the hardware tap size.
final class AudioBudget: Sendable {
    private let remaining: Mutex<Int>
    init(samples: Int) { remaining = Mutex(samples) }

    func reserve(_ count: Int) -> Bool {
        remaining.withLock { available in
            guard count <= available else { return false }
            available -= count
            return true
        }
    }

    func release(_ count: Int) { remaining.withLock { $0 += count } }
}

final class QueuedAudio: Sendable {
    let buffer: AVReadOnlyAudioPCMBuffer
    private let budget: AudioBudget

    init?(_ buffer: AVReadOnlyAudioPCMBuffer, budget: AudioBudget) {
        guard budget.reserve(Int(buffer.frameLength)) else { return nil }
        self.buffer = buffer
        self.budget = budget
    }

    deinit { budget.release(Int(buffer.frameLength)) }
}

typealias SpeechFrames = AsyncThrowingStream<QueuedAudio, Error>
typealias PartialTranscript = @MainActor @Sendable (String) -> Void

@MainActor
protocol TranscriptionProvider {
    func prepare() async throws -> AVAudioFormat
    func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String
}

@MainActor
final class AppleTranscription: TranscriptionProvider {
    private var prepared: (SpeechTranscriber, SpeechAnalyzer, AVAudioFormat)?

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
        prepared = (module, analyzer, format)
        return format
    }

    func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String {
        guard let (module, analyzer, format) = prepared else { throw DictationFailure.unavailable }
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
            try await analyzer.prepareToAnalyze(in: format)
            try Task.checkCancellation()
            _ = try await analyzer.analyzeSequence(frames.map { AnalyzerInput(buffer: AVAudioPCMBuffer(copying: $0.buffer)) })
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
    private let takeModel: () -> Task<StreamingUnifiedAsrManager, Error>
    private let recycle: (StreamingUnifiedAsrManager) -> Void

    init(takeModel: @escaping () -> Task<StreamingUnifiedAsrManager, Error>, recycle: @escaping (StreamingUnifiedAsrManager) -> Void) {
        self.takeModel = takeModel
        self.recycle = recycle
    }

    func prepare() async throws -> AVAudioFormat {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1) else {
            throw DictationFailure.input
        }
        return format
    }

    func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String {
        // The microphone already feeds a bounded stream while Core ML loads.
        try Task.checkCancellation()
        let model = takeModel()
        let manager = try await withTaskCancellationHandler { try await model.value } onCancel: { [model] in model.cancel() }
        try Task.checkCancellation()
        let text: String
        do { text = try await Self.consume(manager, frames, preview) }
        catch DictationFailure.empty {
            if !Task.isCancelled, await (try? manager.reset()) != nil, !Task.isCancelled { recycle(manager) }
            throw DictationFailure.empty
        }
        // Never hand a canceled or partially reset recognizer to another session.
        if await (try? manager.reset()) != nil, !Task.isCancelled { recycle(manager) }
        try Task.checkCancellation()
        return text
    }

    @concurrent private static func consume(_ manager: StreamingUnifiedAsrManager, _ frames: SpeechFrames, _ preview: @escaping PartialTranscript) async throws -> String {
        var last = ""
        for try await frame in frames {
            try Task.checkCancellation()
            try await manager.appendAudio(AVAudioPCMBuffer(copying: frame.buffer))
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
    func start(format: AVAudioFormat, failed: @escaping @MainActor @Sendable (DictationFailure) -> Void, level: @escaping @MainActor @Sendable (Double) -> Void) throws -> SpeechFrames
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
    private var conversion: Conversion?
    private var output: SpeechFrames.Continuation?

    func start(format: AVAudioFormat, failed: @escaping @MainActor @Sendable (DictationFailure) -> Void, level: @escaping @MainActor @Sendable (Double) -> Void) throws -> SpeechFrames {
        let input = engine.inputNode
        let source = input.outputFormat(forBus: 0)
        guard source.channelCount > 0, source.sampleRate > 0,
              let converter = AVAudioConverter(from: source, to: format) else { throw DictationFailure.input }
        // Conversion enforces one minute of audio. Also bound object overhead for tiny packets.
        let (frames, sink) = SpeechFrames.makeStream(bufferingPolicy: .bufferingOldest(65536))
        // The consumer can still be awaiting model setup when the tap fails.
        sink.onTermination = { reason in
            guard case .finished(let error) = reason, let failure = error as? DictationFailure else { return }
            Task { @MainActor in failed(failure) }
        }
        let conversion = Conversion(converter)
        try input.installAudioTap(onBus: 0, bufferSize: 2048, format: nil, tapProvider: Self.tap(conversion, sink, level))
        self.conversion = conversion
        output = sink
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            sink.finish(throwing: DictationFailure.input)
        }
        do { try engine.start() } catch { stop(); throw error }
        return frames
    }

    /// A USB interface may have a silent first channel. Measure all inputs so
    /// speech on another channel can still open the gate.
    nonisolated static func levels(_ buffer: AVAudioPCMBuffer) -> (peak: Float, rms: Float)? {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let count = vDSP_Length(buffer.frameLength)
        var peak: Float = 0
        var rms: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            var maximum: Float = 0
            var energy: Float = 0
            vDSP_maxmgv(data[channel], buffer.stride, &maximum, count)
            vDSP_rmsqv(data[channel], buffer.stride, &energy, count)
            peak = max(peak, maximum)
            rms = max(rms, energy)
        }
        return (peak, rms)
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
                guard converted.frameLength > 0 else { return }
                let activity = levels(buffer)
                if let activity {
                    let value = min(1, Double(activity.peak).squareRoot() * 2)
                    Task { @MainActor in level(value) }
                }
                let duration = Double(converted.frameLength) / format.sampleRate
                conversion.onset.withLock { gate in
                    gate.accept(AVReadOnlyAudioPCMBuffer(copying: converted), duration: duration, rms: activity?.rms ?? 1) { audio in
                        guard let packet = QueuedAudio(audio, budget: conversion.budget) else {
                            sink.finish(throwing: DictationFailure.overflow)
                            return
                        }
                        if case .dropped = sink.yield(packet) { sink.finish(throwing: DictationFailure.overflow) }
                    }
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
        let heard = conversion?.onset.withLock { $0.opened } == true
        conversion = nil
        if heard { output.finish() } else { output.finish(throwing: DictationFailure.empty) }
        self.output = nil
    }
}

final class Conversion: Sendable {
    let budget: AudioBudget
    let onset = Mutex(SpeechOnset<AVReadOnlyAudioPCMBuffer>())
    let value: Mutex<AVAudioConverter>
    init(_ converter: sending AVAudioConverter) {
        budget = AudioBudget(samples: Int(converter.outputFormat.sampleRate * 60))
        value = Mutex(converter)
    }
}
