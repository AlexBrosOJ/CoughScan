import AVFoundation
import Foundation

@main struct OfflineChecks {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let detector = try LocalDetector(directory: root)
        let capture = AudioWindowBuffer(rate: 48000)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048)!
        block.frameLength = 2048
        for n in 0..<49 {
            for i in 0..<2048 { block.floatChannelData![0][i] = Float(n*2048+i) }
            _ = try capture.append(block)
        }
        let complete = capture.take()
        let tail = capture.take(finishing: true)
        precondition(complete.count == 2 && tail.count == 1 && tail[0].samples.count == 4352)
        precondition(complete[1].timestamp == complete[0].timestamp+1000)
        precondition((complete+tail).flatMap { $0.samples } == (0..<(49*2048)).map { Float($0) })
        precondition(capture.take(finishing: true).isEmpty)
        let silence = try detector.score([Float](repeating: 0, count: 16000))
        precondition(silence == 0)
        let short = try detector.score([0.3,0.2])
        precondition((0...1).contains(short))
        do {
            _ = try detector.score([.nan])
            fatalError("Invalid input accepted")
        } catch DetectionError.audio {}
        precondition(!LocalDetector.isCough(0.89) && LocalDetector.isCough(Float(0.89).nextUp))
        // Optional lines of the form <WAV path> <raw classifier score>.
        var count = 0
        while let line = readLine() {
            guard let space = line.lastIndex(of: " "), let expected = Float(line[line.index(after: space)...])
            else { fatalError("Invalid reference row") }
            let url = URL(fileURLWithPath: String(line[..<space]))
            let legacy = try detector.score(detector.read(url))
            let file = try AVAudioFile(forReading: url)
            let stream = AudioWindowBuffer(rate: Int(file.processingFormat.sampleRate))
            let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048)!
            while file.framePosition < file.length {
                try file.read(into: chunk)
                _ = try stream.append(chunk)
            }
            let windows = stream.take(finishing: true)
            precondition(windows.count == 1)
            let score = try detector.score(detector.resample(windows[0].buffer()))
            precondition(abs(score-legacy) < 0.00001)
            precondition(abs(score-expected) < 0.01 && LocalDetector.isCough(score) == (expected > 0.89),line)
            count += 1
        }
        print("PASS: Core ML, silence, partial window, invalid input, reference windows", count)
    }
}
