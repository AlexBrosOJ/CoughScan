import Foundation
import AVFoundation
import Combine
import UIKit

@MainActor
final class MonitoringManager: ObservableObject {
    static let shared = MonitoringManager()
    @Published var isMonitoring = false
    @Published private(set) var isPaused = false
    @Published var pendingQueueSize = 0
    @Published var monitoringTime = 0
    @Published var lastResult: UploadResponse?
    @Published var errorMessage: String?
    @Published private(set) var analysisError: String?
    @Published private(set) var analysisErrorAt: Date?
    @Published private(set) var lastAnalysisAt: Date?
    @Published private(set) var isAnalyzing = false
    private let worker = AnalysisWorker()
    private var generation = UUID()
    private var modelUnavailable = false
    private var failed = Set<String>()

    private var engine: AVAudioEngine?
    private var capture: AudioWindowBuffer?
    private var windows = [AudioWindow]()
    private var uptimeTimer: Timer?
    private var saveTimer: Timer?
    private var sessionStart: Date?
    private var previousMonitoringTime = 0
    private var lastMonitoringSave = Date()
    private var audioGeneration = UUID()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTaskToken: UUID?
    private var observers: [NSObjectProtocol] = []

    private init() {
        recoverChunks()
        updateQueueCounts(CoughStorage.shared.pendingQueue)
        Task { processQueue() }
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification,
                     UIApplication.protectedDataDidBecomeAvailableNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch name {
                    case UIApplication.didBecomeActiveNotification:
                        self.endBackgroundTask()
                        self.retryAnalysis()
                        self.resumeAfterInterruption()
                    case UIApplication.protectedDataDidBecomeAvailableNotification:
                        self.retryAnalysis()
                    default:
                        self.beginBackgroundCompletion()
                        self.processQueue()
                    }
                }
            })
        }
        let session = AVAudioSession.sharedInstance()
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: .main
        ) { [weak self] notification in
            guard let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                    as? AVAudioSession.DeactivationContext, context.source == .system else { return }
            DispatchQueue.main.async { self?.pauseForInterruption() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.resumptionRecommendationNotification, object: session, queue: .main
        ) { [weak self] notification in
            guard let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                    as? AVAudioSession.ResumptionContext, context.recommendation == .shouldResume else { return }
            DispatchQueue.main.async { self?.resumeAfterInterruption() }
        })
        for name in [AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                if notification.name == AVAudioSession.routeChangeNotification {
                    let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                    guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                          reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue else { return }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    if name == AVAudioSession.routeChangeNotification {
                        guard self.isMonitoring else { return }
                        self.pauseForInterruption()
                        self.resumeAfterInterruption()
                        return
                    }
                    guard self.isMonitoring || self.isPaused else { return }
                    self.stop()
                    self.errorMessage = "Аудиосистема перезапустилась. Запустите мониторинг снова."
                }
            })
        }
    }

    func start() {
        guard !isMonitoring, !isPaused else { return }
        guard windows.count < 30 else { retryAnalysis(); return }
        modelUnavailable = false
        previousMonitoringTime = 0
        monitoringTime = 0
        startAudio(resuming: false)
    }

    // Keep elapsed time and statistics ticking during scrolling.
    private func monitoringTimer(every interval: TimeInterval,
                                 action: @escaping @MainActor @Sendable () -> Void) -> Timer {
        let timer = Timer(fire: Date(timeIntervalSinceNow: interval), interval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func startAudio(resuming: Bool) {
        errorMessage = nil
        let token = UUID()
        audioGeneration = token
        var sessionActivated = false
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
            try session.setActive(true)
            sessionActivated = true
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw NSError(domain: "CoughScan.Audio", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Микрофон недоступен"])
            }
            let capture = AudioWindowBuffer(rate: Int(format.sampleRate))
            self.capture = capture
            self.engine = engine
            engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                do {
                    if try capture.append(buffer) {
                        DispatchQueue.main.async {
                            guard let self, self.audioGeneration == token else { return }
                            self.collectWindows()
                            self.processQueue()
                        }
                    }
                }
                catch {
                    let message = error.localizedDescription
                    DispatchQueue.main.async {
                        guard let self, self.isMonitoring, self.audioGeneration == token else { return }
                        self.stop()
                        self.errorMessage = "Ошибка записи: \(message)"
                    }
                }
            }
            engine.prepare()
            try engine.start()
            endBackgroundTask()
            isPaused = false
            isMonitoring = true
            let now = Date()
            sessionStart = now
            lastMonitoringSave = now
            uptimeTimer = monitoringTimer(every: 1) { [weak self] in
                guard let self, let start = self.sessionStart else { return }
                guard self.engine?.isRunning == true else { self.pauseForInterruption(); return }
                self.monitoringTime = self.previousMonitoringTime + max(0, Int(Date().timeIntervalSince(start)))
            }
            saveTimer = monitoringTimer(every: 60) { [weak self] in
                self?.saveElapsedMonitoring()
            }
            processQueue()
        } catch {
            stopAudio(deactivate: sessionActivated)
            collectWindows(finishing: true)
            let action = resuming ? "возобновить" : "запустить"
            errorMessage = "Не удалось \(action) запись: \(error.localizedDescription)"
            processQueue()
        }
    }

    func stop() {
        guard isMonitoring || isPaused else { return }
        isPaused = false
        errorMessage = nil
        if isMonitoring { finishRecordingSegment(deactivate: true) }
        processQueue()
    }

    private func pauseForInterruption() {
        guard isMonitoring else { return }
        isPaused = true
        finishRecordingSegment(deactivate: false)
        processQueue()
    }

    private func resumeAfterInterruption() {
        guard isPaused else { return }
        startAudio(resuming: true)
    }

    private func finishRecordingSegment(deactivate: Bool) {
        let endedAt = Date()
        if let start = sessionStart {
            previousMonitoringTime += max(0, Int(endedAt.timeIntervalSince(start)))
        }
        monitoringTime = previousMonitoringTime
        isMonitoring = false
        sessionStart = nil
        beginBackgroundCompletion()
        stopAudio(deactivate: deactivate)
        collectWindows(finishing: true)
        saveElapsedMonitoring(until: endedAt)
    }

    private func stopAudio(deactivate: Bool = true) {
        audioGeneration = UUID()
        uptimeTimer?.invalidate(); uptimeTimer = nil
        saveTimer?.invalidate(); saveTimer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        if deactivate {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func collectWindows(finishing: Bool = false) {
        guard let capture else { return }
        windows += capture.take(finishing: finishing)
        if finishing { self.capture = nil }
        updateQueueCounts(CoughStorage.shared.pendingQueue)
        if windows.count >= 30 && isMonitoring {
            stop()
            errorMessage = "Анализ не успевает за записью. Мониторинг остановлен."
        }
    }

    func clearAllData() {
        generation = UUID()
        isAnalyzing = false
        failed.removeAll()
        isPaused = false
        if isMonitoring {
            stopAudio()
            _ = capture?.take(finishing: true)
            capture = nil
            isMonitoring = false
            sessionStart = nil
        }
        endBackgroundTask()
        windows.removeAll()
        CoughStorage.shared.clearAllData()
        updateQueueCounts([])
        monitoringTime = 0
        lastResult = nil; errorMessage = nil
        analysisError = nil; analysisErrorAt = nil; lastAnalysisAt = nil
    }

    private func recoverChunks() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // Old server retry flags have no meaning for local inference.
        var queue = CoughStorage.shared.pendingQueue.map { item in
            let url = dir.appendingPathComponent(URL(fileURLWithPath: item.filePath).lastPathComponent)
            return PendingFileInfo(filePath: url.path, timestamp: item.timestamp)
        }
        let known = Set(queue.map { URL(fileURLWithPath: $0.filePath).lastPathComponent })
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            guard url.lastPathComponent.hasPrefix("chunk_"), url.pathExtension == "wav",
                  !known.contains(url.lastPathComponent),
                  let part = url.deletingPathExtension().lastPathComponent.split(separator: "_").dropFirst().first,
                  let timestamp = Int64(part) else { continue }
            if let file = try? AVAudioFile(forReading: url), file.length > 0 {
                queue.append(PendingFileInfo(filePath: url.path, timestamp: timestamp))
            }
        }
        CoughStorage.shared.pendingQueue = queue.sorted { $0.timestamp < $1.timestamp }
    }

    private func updateQueueCounts(_ queue: [PendingFileInfo]) {
        pendingQueueSize = queue.count + windows.count
    }

    func retryAnalysis() {
        modelUnavailable = false
        failed.removeAll()
        processQueue()
    }

    private func processQueue() {
        guard !isAnalyzing, !modelUnavailable else { return }
        let item: AnalysisInput
        if let window = windows.first(where: { !failed.contains($0.id.uuidString) }) {
            item = .memory(window)
        } else if let file = CoughStorage.shared.pendingQueue.first(where: { !failed.contains($0.filePath) }) {
            item = .legacy(file)
        } else {
            endBackgroundTask()
            return
        }
        beginBackgroundCompletion()
        guard isMonitoring || UIApplication.shared.applicationState != .background ||
              backgroundTask != .invalid else { return }
        let token = generation
        isAnalyzing = true
        Task {
            do {
                let response = try await worker.analyze(item)
                guard token == generation else { return }
                CoughStorage.shared.saveCoughRecord(timestamp: item.timestamp, probability: response.probability,
                    coughDetected: response.coughDetected, coughCount: response.coughCount)
                switch item {
                case .memory(let window):
                    windows.removeAll { $0.id == window.id }
                case .legacy(let file):
                    var queue = CoughStorage.shared.pendingQueue
                    queue.removeAll { $0.filePath == file.filePath }
                    CoughStorage.shared.pendingQueue = queue
                    try? FileManager.default.removeItem(atPath: file.filePath)
                }
                updateQueueCounts(CoughStorage.shared.pendingQueue)
                lastResult = response
                lastAnalysisAt = Date()
                if failed.isEmpty { analysisError = nil; analysisErrorAt = nil }
            } catch {
                guard token == generation else { return }
                if case DetectionError.resource = error {
                    modelUnavailable = true
                    if isMonitoring || isPaused { stop() }
                    endBackgroundTask()
                }
                failed.insert(item.key)
                analysisError = error.localizedDescription
                analysisErrorAt = Date()
            }
            isAnalyzing = false
            processQueue()
        }
    }

    private func beginBackgroundCompletion() {
        guard UIApplication.shared.applicationState == .background, !isMonitoring,
              pendingQueueSize > 0, backgroundTask == .invalid else { return }
        let token = UUID()
        backgroundTaskToken = token
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "LocalAnalysis") { [weak self] in
            guard let self, self.backgroundTaskToken == token else { return }
            self.endBackgroundTask()
            if !self.isMonitoring {
                self.generation = UUID()
                self.isAnalyzing = false
            }
        }
    }

    private func endBackgroundTask() {
        backgroundTaskToken = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func saveElapsedMonitoring(until now: Date = Date()) {
        // Split time at midnight and retain the fractional remainder.
        while lastMonitoringSave < now {
            let midnight = Calendar.current.startOfDay(for: lastMonitoringSave)
            guard let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: midnight) else { break }
            let end = min(now, nextDay)
            let seconds = Int(end.timeIntervalSince(lastMonitoringSave))
            if seconds > 0 {
                CoughStorage.shared.addMonitoringTime(
                    dateCode: CoughStorage.dateCode(from: Int64(lastMonitoringSave.timeIntervalSince1970 * 1000)), seconds: seconds)
            }
            if end == nextDay { lastMonitoringSave = nextDay }
            else { lastMonitoringSave = lastMonitoringSave.addingTimeInterval(Double(seconds)); break }
        }
    }
}
