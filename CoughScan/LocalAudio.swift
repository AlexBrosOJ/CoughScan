import AVFoundation
import Foundation

nonisolated struct AudioWindow: Sendable {
    let id = UUID()
    let timestamp: Int64
    let rate: Int
    let samples: [Float]

    func buffer() throws -> AVAudioPCMBuffer {
        let count = AVAudioFrameCount(samples.count)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channel = pcm.floatChannelData else { throw DetectionError.audio }
        // Preserve the old mono PCM16 amplitude grid without encoding a WAV.
        for i in samples.indices {
            channel[0][i] = min(32767,max(-32768,(samples[i]*32768).rounded(.toNearestOrEven)))/32768
        }
        pcm.frameLength = count
        return pcm
    }
}

// The tap owns the source only until it returns. Copy channel zero and split
// by sample count so a delayed main queue never stretches a detector window.
nonisolated final class AudioWindowBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let rate: Int
    private var timestamp: Int64?
    private var partial = [Float]()
    private var ready = [AudioWindow]()
    private var closed = false

    init(rate: Int) {
        self.rate = rate
        partial.reserveCapacity(rate)
    }

    func append(_ buffer: AVAudioPCMBuffer) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        let count = Int(buffer.frameLength)
        guard rate > 0, Double(rate) == buffer.format.sampleRate,
              let source = buffer.floatChannelData, buffer.stride == 1 else { throw DetectionError.audio }
        guard count > 0 else { return false }
        if timestamp == nil {
            timestamp = Int64(Date().timeIntervalSince1970*1000) - Int64(count*1000/rate)
        }
        let empty = ready.isEmpty
        var offset = 0
        while offset < count {
            guard ready.count < 30 else { throw DetectionError.audio }
            let n = min(rate-partial.count,count-offset)
            partial.append(contentsOf: UnsafeBufferPointer(start: source[0]+offset, count: n))
            offset += n
            if partial.count == rate { seal() }
        }
        return empty && !ready.isEmpty
    }

    private func seal() {
        guard let start = timestamp, !partial.isEmpty else { return }
        ready.append(AudioWindow(timestamp: start, rate: rate, samples: partial))
        timestamp = start+1000
        partial = []
    }

    func take(finishing: Bool = false) -> [AudioWindow] {
        lock.lock(); defer { lock.unlock() }
        if finishing { closed = true; seal() }
        defer { ready = [] }
        return ready
    }
}

nonisolated enum AnalysisInput: Sendable {
    case memory(AudioWindow)
    case legacy(PendingFileInfo)

    var timestamp: Int64 {
        switch self {
        case .memory(let window): window.timestamp
        case .legacy(let file): file.timestamp
        }
    }

    var key: String {
        switch self {
        case .memory(let window): window.id.uuidString
        case .legacy(let file): file.filePath
        }
    }
}
