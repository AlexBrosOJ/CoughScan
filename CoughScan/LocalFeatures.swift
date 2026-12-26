import Foundation
import Accelerate

nonisolated enum DetectionError: LocalizedError {
    case resource, audio, output
    var errorDescription: String? {
        switch self {
        case .resource: "Не удалось загрузить модель распознавания."
        case .audio: "Не удалось прочитать аудиофрагмент."
        case .output: "Модель вернула некорректный результат."
        }
    }
}

nonisolated private final class Spectrum {
    let n: Int
    let window: [Float]
    let setup: FFTSetup
    let power: vDSP_Length

    init(_ n: Int, length: Int) throws {
        self.n = n
        power = vDSP_Length(n.trailingZeroBitCount)
        guard let plan = vDSP_create_fftsetup(power, FFTRadix(kFFTRadix2)) else { throw DetectionError.resource }
        setup = plan
        window = (0..<length).map { Float(0.5 - 0.5*cos(2 * Double.pi * Double($0) / Double(length))) }
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func magnitude(_ samples: [Float], _ start: Int) -> [Float] {
        var real = [Float](repeating: 0, count: n)
        var imag = real
        for i in max(0,-start)..<max(0,min(window.count, samples.count-start)) {
            real[i] = samples[start+i] * window[i]
        }
        var result = [Float](repeating: 0, count: n/2+1)
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(setup, &z, 1, power, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&z, 1, &result, 1, vDSP_Length(n/2+1))
            }
        }
        return result
    }
}

nonisolated final class LocalFeatures {
    private let short: Spectrum
    private let long: Spectrum
    private let yam, mel, dct: [Float]

    init(directory: URL) throws {
        short = try Spectrum(512, length: 400)
        long = try Spectrum(2048, length: 2048)
        let data = try Data(contentsOf: directory.appendingPathComponent("Filters.bin"))
        let a = 64*257, b = a + 128*1025
        guard data.count == (b+13*128)*4 else { throw DetectionError.resource }
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        yam = Array(values[..<a])
        mel = Array(values[a..<b])
        dct = Array(values[b...])
    }

    private func project(_ matrix: [Float], _ vector: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: matrix.count/vector.count)
        vDSP_mmul(matrix,1,vector,1,&out,1, vDSP_Length(out.count),1,vDSP_Length(vector.count))
        return out
    }

    // One second gives two overlapping, zero-padded YAMNet patches.
    func patches(_ audio: [Float]) -> [[Float]] {
        var frames = [Float]()
        for t in 0..<144 {
            frames += project(yam,short.magnitude(audio,t*160)).map { log($0+0.001) }
        }
        return [Array(frames.prefix(6144)),Array(frames.suffix(6144))]
    }

    private func mean(_ values: [Float]) -> Float { values.reduce(0,+)/Float(values.count) }

    func statistics(_ audio: [Float]) -> [Float] {
        var db = [[Float]](), centroid = [Float](), bandwidth = [Float]()
        var rms = [Float](), zcr = [Float]()
        for center in stride(from: 0, to: audio.count, by: 512) {
            var crossings = 0
            let first = max(0,center-1024), end = min(audio.count,center+1024)
            for i in (first+1)..<end {
                if (audio[i-1] < -1e-10) != (audio[i] < -1e-10) { crossings += 1 }
            }
            zcr.append(Float(crossings)/2048)
            let mag = long.magnitude(audio,center-1024)
            let power = mag.map { $0*$0 }
            db.append(project(mel,power).map { 10*log10(max($0,1e-10)) })
            let sum = max(mag.reduce(0,+),1e-30)
            let c = mag.indices.reduce(Float.zero) { $0 + Float($1)*mag[$1] } / sum
            centroid.append(c*7.8125)
            var variance: Float = 0
            for i in mag.indices {
                let delta = Float(i)-c
                variance += delta*delta*mag[i]
            }
            bandwidth.append(sqrt(variance/sum)*7.8125)
            rms.append(sqrt(audio[first..<end].reduce(Float.zero) { $0+$1*$1 } / 2048))
        }
        let floorDB = (db.flatMap { $0 }.max() ?? 0)-80
        let mfcc = db.map { project(dct,$0.map { max(floorDB,$0) }) }
        var averages = [Float](), std = [Float]()
        for i in 0..<13 {
            let column = mfcc.map { $0[i] }
            let avg = mean(column)
            averages.append(avg)
            std.append(sqrt(mean(column.map { ($0-avg)*($0-avg) })))
        }
        let c = mean(centroid)
        let features = averages + std + [c,sqrt(mean(centroid.map { ($0-c)*($0-c) })),
            mean(bandwidth),mean(zcr),mean(rms)]
        return features
    }
}
