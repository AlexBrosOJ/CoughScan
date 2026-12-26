import Foundation
import AVFoundation
import CoreML
import Accelerate

// A single worker owns both models. No audio or inference work on the UI thread.
actor AnalysisWorker {
    private var detector: LocalDetector?

    func analyze(_ input: AnalysisInput) throws -> UploadResponse {
        if detector == nil {
            guard let url = Bundle.main.resourceURL else { throw DetectionError.resource }
            do { detector = try LocalDetector(directory: url) }
            catch { throw DetectionError.resource }
        }
        guard let detector else { throw DetectionError.resource }
        return try autoreleasepool {
            let samples: [Float]
            switch input {
            case .memory(let window): samples = try detector.resample(window.buffer())
            case .legacy(let file): samples = try detector.read(URL(fileURLWithPath: file.filePath))
            }
            let score = try detector.score(samples)
            let detected = LocalDetector.isCough(score)
            return UploadResponse(status: "ok", probability: score, coughDetected: detected,
                                  message: detected ? "COUGH_DETECTED" : "NO_COUGH",
                                  coughCount: detected ? 1 : 0)
        }
    }
}

nonisolated final class LocalDetector {
    private let taps: [Float]
    static func isCough(_ score: Float) -> Bool { score > 0.89 }

    let frontend: LocalFeatures
    private let embedding, head: MLModel

    init(directory: URL) throws {
        let config = MLModelConfiguration()
        // CPU inference remains available with a locked screen.
        config.computeUnits = .cpuOnly
        let data = try Data(contentsOf: directory.appendingPathComponent("Resampling.bin"))
        guard data.count == 161*1025*4 else { throw DetectionError.resource }
        taps = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        frontend = try LocalFeatures(directory: directory)
        embedding = try MLModel(contentsOf: directory.appendingPathComponent("AudioEmbedding.mlmodelc"), configuration: config)
        head = try MLModel(contentsOf: directory.appendingPathComponent("CoughHead.mlmodelc"), configuration: config)
    }

    func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.channelCount == 1, file.length > 0, format.sampleRate > 0,
              let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate))
        else { throw DetectionError.audio }
        try file.read(into: source)
        return try resample(source)
    }

    func resample(_ source: AVAudioPCMBuffer) throws -> [Float] {
        let format = source.format
        guard source.frameLength > 0 else { throw DetectionError.audio }
        if format.sampleRate == 16000, let channel = source.floatChannelData {
            return Array(UnsafeBufferPointer(start: channel[0], count: Int(source.frameLength)))
        }
        if (format.sampleRate == 48000 || format.sampleRate == 44100), let channel = source.floatChannelData {
            let up = format.sampleRate == 48000 ? 1 : 160
            let down = up == 1 ? 3 : 441
            let offset = up == 1 ? 0 : 1025
            let length = Int(source.frameLength)
            var padded = [Float](repeating: 0, count: length+1024)
            padded.withUnsafeMutableBufferPointer {
                $0.baseAddress!.advanced(by: 512).update(from: channel[0], count: length)
            }
            // librosa pads the rounded output length to ceil. score() handles that padding.
            var output = [Float](repeating: 0, count: max(1,(length*up+down/2)/down))
            taps.withUnsafeBufferPointer { weights in
                padded.withUnsafeBufferPointer { audio in
                    for i in output.indices {
                        let start = audio.baseAddress!.advanced(by: i*down/up)
                        let filter = weights.baseAddress!.advanced(by: offset+(i%up)*1025)
                        vDSP_dotpr(start,1,filter,1,&output[i],1025)
                    }
                }
            }
            return output
        }
        guard let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let result = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 16000)
        else { throw DetectionError.audio }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: result, error: &error) { _, flag in
            if supplied { flag.pointee = .endOfStream; return nil }
            supplied = true
            flag.pointee = .haveData
            return source
        }
        if let error { throw error }
        guard status != .error, result.frameLength > 0, let channel = result.floatChannelData else {
            throw DetectionError.audio
        }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(result.frameLength)))
    }

    private func predict(_ model: MLModel, _ vector: [Float], _ shape: [NSNumber],
                         _ output: String, _ count: Int) throws -> [Float] {
        let input = try MLMultiArray(shape: shape, dataType: .float32)
        guard input.count == vector.count, vector.allSatisfy(\.isFinite) else { throw DetectionError.output }
        input.dataPointer.assumingMemoryBound(to: Float.self).update(from: vector, count: vector.count)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["data": input])
        guard let result = try model.prediction(from: provider).featureValue(for: output)?.multiArrayValue,
              result.count == count else { throw DetectionError.output }
        let values = (0..<count).map { result[$0].floatValue }
        guard values.allSatisfy(\.isFinite) else { throw DetectionError.output }
        return values
    }

    func score(_ samples: [Float]) throws -> Float {
        guard !samples.isEmpty, samples.allSatisfy(\.isFinite) else { throw DetectionError.audio }
        var x = samples.prefix(16000).map { $0 }
        let peak = x.map(abs).max() ?? 0
        if peak == 0 { return 0 }
        x = x.map { $0/(peak+1e-8) }
        x += [Float](repeating: 0, count: 16000-x.count)
        let patches = try frontend.patches(x).map {
            try predict(embedding,$0,[1,96,64],"embedding",1024)
        }
        let pairs = zip(patches[0],patches[1])
        let pooled = pairs.map { ($0+$1)*0.5 } + pairs.map { max($0,$1) }
        return try predict(head, pooled + frontend.statistics(x), [2079], "score", 1)[0]
    }
}
