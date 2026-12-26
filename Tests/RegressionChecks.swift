import Foundation
import AVFoundation

@main struct RegressionChecks {
    @MainActor static func main() throws {
        let name = "CoughScan.Regression.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = CoughStorage(defaults: defaults, documentsDirectory: directory)
        func timestamp(_ day: Int) -> Int64 {
            Int64(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: day, hour: 12))!.timeIntervalSince1970 * 1000)
        }
        storage.addMonitoringTime(dateCode: 20261115, seconds: 60)
        assert(storage.getPeriodStats(startDateCode: 20261101, endDateCode: 20261130).totalMonitoringSeconds == 60)
        storage.saveCoughRecord(timestamp: timestamp(14), probability: 0.1, coughDetected: true)
        storage.saveCoughRecord(timestamp: timestamp(15), probability: 0.9, coughDetected: true, coughCount: 9)
        let stats = storage.getPeriodStats(startDateCode: 20261101, endDateCode: 20261130)
        assert(stats.totalCoughs == 10 && stats.totalRecordings == 2)
        assert(abs(stats.avgProbability - 0.82) < 0.0001)
        assert(storage.getDailyStats(dateCode: 20261114).totalCoughs == 1)
        let oldDate = Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 25, hour: 9))!
        storage.saveCoughRecord(timestamp: Int64(oldDate.timeIntervalSince1970 * 1000),
                                probability: 0.8, coughDetected: true, coughCount: 2)
        let reopenedStorage = CoughStorage(defaults: defaults, documentsDirectory: directory)
        let history = reopenedStorage.getAllPeriodStats()
        assert(reopenedStorage.hasHistory)
        assert(history?.startDate == "25.04.2026" && history?.endDate == "15.11.2026")
        assert(history?.totalCoughs == 12 && history?.hourlyCoughs[9] == 2)
        assert(history?.dailyStats.last?.hourlyRecordings[9] == 1)
        assert(reopenedStorage.getPeriodStats(startDateCode: 20261101, endDateCode: 20261130).totalCoughs == 10)
        let valid = Data(#"{"probability":0.8,"cough_detected":true,"cough_count":3}"#.utf8)
        let decoded = try UploadResponse.decodeServerResponse(valid)
        assert(decoded.coughCount == 3)
        try checkUploadQueue()
        for json in [#"{}"#, #"{"status":"error"}"#, #"{"probability":2,"cough_detected":false}"#,
                     #"{"status":"error","probability":0,"cough_detected":false}"#] {
            do { _ = try UploadResponse.decodeServerResponse(Data(json.utf8)); fatalError("Accepted invalid response") }
            catch {}
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data([0]).write(to: file)
        storage.pendingQueue = [PendingFileInfo(filePath: file.path, timestamp: timestamp(14))]
        storage.patientInfo = PatientInfo(lastName: "Test")
        storage.clearAllData()
        assert(!FileManager.default.fileExists(atPath: file.path))
        assert(storage.pendingQueue.isEmpty && storage.patientInfo.isEmpty)
        assert(!storage.hasHistory && storage.getAllPeriodStats() == nil)
        assert(storage.getTodayStats().totalRecordings == 0)
        let csv = stats.toCSV(patient: PatientInfo(lastName: "=A;B", notes: "строка\nдругая"))
        assert(csv.contains("\"'=A;B\"") && csv.contains("\"строка\nдругая\""))
        let writer = AudioChunkWriter(directory: directory)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buffer.frameLength = 4800
        for channel in 0..<2 {
            for index in 0..<4800 { buffer.floatChannelData![channel][index] = 0.1 }
        }
        try writer.open(format: format)
        try writer.write(buffer)
        let (audioURL, _) = writer.close()!
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let audio = try AVAudioFile(forReading: audioURL)
        assert(audio.length == 4800 && audio.fileFormat.channelCount == 1)
        assert(writer.close() == nil)
        print("PASS: stereo WAV finalization;")
        print("PASS: monitoring, weighted statistics, event dates, old history, count, response validation, deletion, CSV")
    }

    static func checkUploadQueue() throws {
        let now = Date()
        let oldData = Data(#"{"filePath":"old.wav","timestamp":10,"retryCount":3}"#.utf8)
        var rejected = try JSONDecoder().decode(PendingFileInfo.self, from: oldData)
        assert(rejected.retryAfter == nil && rejected.rejectedHTTPStatus == nil && rejected.retryOn == nil)

        let url = URL(string: "https://example.invalid/upload")!
        let status = HTTPURLResponse(url: url, statusCode: 422, httpVersion: nil, headerFields: nil)!
        let refusedBody = Data(#"{"message":"Cannot decode audio"}"#.utf8)
        let refusal = UploadResponse.uploadResult(data: refusedBody, response: status, error: nil)
        guard case .failure(let failure) = refusal, let code = failure.rejectedHTTPStatus else {
            fatalError("Expected rejection of the individual recording")
        }
        assert(failure.localizedDescription == "HTTP 422 — Cannot decode audio")
        rejected.rejectedHTTPStatus = code
        var delayed = PendingFileInfo(filePath: "retry.wav", timestamp: 11)
        delayed.retryAfter = now.addingTimeInterval(10)
        delayed.retryOn = .network
        let healthy = PendingFileInfo(filePath: "next.wav", timestamp: 12)
        let pending = [rejected, delayed, healthy]
        let restored = try JSONDecoder().decode([PendingFileInfo].self, from: JSONEncoder().encode(pending))
        assert(restored[0].rejectedHTTPStatus == 422)
        assert(PendingFileInfo.nextUpload(in: restored, at: now, serverRetryAfter: nil).item?.filePath == healthy.filePath)
        assert(PendingFileInfo.nextUpload(in: [delayed], at: now, serverRetryAfter: nil).retryAt == delayed.retryAfter)

        let throttled = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "20"])!
        let retry = UploadResponse.uploadResult(data: nil, response: throttled, error: nil)
        guard case .failure(let throttle) = retry, throttle.rejectedHTTPStatus == nil,
              let retryAt = throttle.serverRetryDate(now: now, itemDelay: 2) else {
            fatalError("Expected queue backoff")
        }
        let wait = PendingFileInfo.nextUpload(in: pending, at: now, serverRetryAfter: retryAt)
        assert(wait.item == nil && wait.retryAt == now.addingTimeInterval(20))

        var recovered = restored[1]
        let wokeOnNetwork = recovered.prepareForRetry(.network)
        assert(wokeOnNetwork && recovered.retryAfter == nil && recovered.filePath == delayed.filePath)
        let fair = PendingFileInfo.nextUpload(in: [recovered, healthy], at: now, serverRetryAfter: nil,
                                              preferOtherThan: recovered.filePath)
        assert(fair.item?.filePath == healthy.filePath)
        let only = PendingFileInfo.nextUpload(in: [recovered], at: now, serverRetryAfter: nil,
                                              preferOtherThan: recovered.filePath)
        assert(only.item?.filePath == recovered.filePath)

        var refused = restored[0]
        let keptRejected = !refused.prepareForRetry(.foreground)
        assert(keptRejected && refused.rejectedHTTPStatus == 422)
        let manuallyRetried = refused.prepareForRetry(.manual)
        assert(manuallyRetried && refused.rejectedHTTPStatus == nil && refused.retryCount == 0 &&
               refused.filePath == rejected.filePath)

        let transport = UploadResponse.uploadResult(data: nil, response: nil, error: URLError(.timedOut))
        guard case .failure(let timeout) = transport else { fatalError("Expected a transport failure") }
        assert(timeout.retryEvent == .network && timeout.localizedDescription.contains("NSURLErrorDomain -1001"))
        assert(UploadFailure.backgroundExpired.retryEvent == .foreground)
        print("PASS: old queue migration, retry on reconnect, manual retry, fairness, HTTP backoff and diagnostics")
    }
}
