import SwiftUI
import UIKit
import AVFoundation
import Combine

private enum SoundLabel: String, CaseIterable {
    case cough, speech, laughter, sneeze, throat, music, tv, street, home, silence, other

    var title: String {
        switch self {
        case .cough: "Кашель"
        case .speech: "Речь"
        case .laughter: "Смех"
        case .sneeze: "Чихание"
        case .throat: "Прочистка горла"
        case .music: "Музыка"
        case .tv: "Телевизор"
        case .street: "Улица"
        case .home: "Бытовой шум"
        case .silence: "Тишина"
        case .other: "Другой звук"
        }
    }

    var seconds: Int {
        switch self {
        case .cough, .laughter, .sneeze, .throat: 10
        default: 30
        }
    }
}

@MainActor
private final class Contribution: ObservableObject {
    enum Phase { case ready, permission, waiting, recording, review, playing, sending, sent }
    @Published var phase = Phase.ready
    @Published var label = SoundLabel.cough
    @Published var seconds = 0
    @Published var consent = false
    @Published var error: String?
    private var clip = UUID()
    private var file: URL { FileManager.default.temporaryDirectory.appendingPathComponent("sample-\(clip).wav") }
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var clock: Task<Void, Never>?
    private var active = false

    private func releaseAudio() {
        clock?.cancel()
        clock = nil
        recorder?.stop()
        recorder = nil
        player?.stop()
        player = nil
        if active {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
    }

    func reset() {
        releaseAudio()
        try? FileManager.default.removeItem(at: file)
        clip = UUID()
        consent = false
        error = nil
        seconds = 0
        phase = .ready
    }

    func record() {
        reset()
        phase = .permission
        clock = Task {
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled else { return }
            guard allowed else {
                reset()
                error = "Разрешите доступ к микрофону в настройках iPhone."
                return
            }
            guard UIApplication.shared.applicationState != .background else { reset(); return }
            phase = .waiting
            do {
                for count in (1...3).reversed() {
                    seconds = count
                    try await Task.sleep(for: .seconds(1))
                }
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
                try session.setActive(true)
                active = true
                let mic = try AVAudioRecorder(url: file, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000.0,
                    AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
                ])
                recorder = mic
                guard mic.record(forDuration: Double(label.seconds)) else { throw URLError(.cannotCreateFile) }
                phase = .recording
                seconds = 0
                while mic.isRecording {
                    try await Task.sleep(for: .milliseconds(100))
                    seconds = Int(mic.currentTime)
                }
                finish()
            } catch is CancellationError { return }
            catch {
                reset()
                self.error = "Не удалось начать запись. Проверьте микрофон и свободное место."
            }
        }
    }

    func finish() {
        releaseAudio()
        guard let sound = try? AVAudioPlayer(contentsOf: file), sound.duration >= 1 else {
            reset()
            error = "Запишите хотя бы одну секунду."
            return
        }
        seconds = Int(sound.duration.rounded())
        phase = .review
    }

    func listen() {
        if phase == .playing { finish(); return }
        error = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback)
            try session.setActive(true)
            active = true
            let sound = try AVAudioPlayer(contentsOf: file)
            player = sound
            guard sound.play() else { throw URLError(.cannotDecodeContentData) }
            phase = .playing
            clock = Task {
                while sound.isPlaying {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                if !Task.isCancelled { finish() }
            }
        } catch {
            releaseAudio()
            self.error = "Не удалось воспроизвести запись."
        }
    }

    func send() async {
        guard consent, phase == .review else { return }
        phase = .sending
        error = nil
        defer { if phase == .sending { phase = .review } }
        let key = "training_participant_v1"
        let participant = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString
        UserDefaults.standard.set(participant, forKey: key)
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "ContributionURL") as? String,
              var endpoint = URLComponents(string: raw), endpoint.host != nil else {
            error = "Проверьте адрес сервера."
            return
        }
        endpoint.scheme = "https"
        endpoint.path = "/dataset/samples"
        endpoint.queryItems = [
            .init(name: "platform", value: "iOS"), .init(name: "category", value: label.rawValue),
            .init(name: "participant", value: participant), .init(name: "clip", value: clip.uuidString),
            .init(name: "consent", value: "v1")
        ]
        guard let url = endpoint.url else { error = "Некорректный адрес сервера."; return }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            struct Receipt: Decodable { let id: UUID }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200 where (try? JSONDecoder().decode(Receipt.self, from: data))?.id == clip:
                reset()
                phase = .sent
            case 507: error = "В библиотеке нет места. Запись не принята."
            case 413, 422: error = "Сервер отклонил формат записи. Попробуйте перезаписать."
            default: error = "Сервер не подтвердил приём. Попробуйте позже."
            }
        } catch { self.error = "Нет подтверждения от сервера. Проверьте соединение и повторите отправку." }
    }
}

struct ContributionView: View {
    @StateObject private var sample = Contribution()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Text("Мониторинг выключен. Запись не попадёт в статистику. После выхода мониторинг можно запустить вручную.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if sample.phase == .sent {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 60)).foregroundStyle(.green)
                        Text("Спасибо! Запись принята").font(.title3.bold())
                        Button("Записать ещё") { sample.reset() }.buttonStyle(.borderedProminent)
                    } else {
                        VStack(spacing: 16) {
                            Picker("Что записываем?", selection: $sample.label) {
                                ForEach(SoundLabel.allCases, id: \.self) { label in
                                    Text(label.title).tag(label)
                                }
                            }.pickerStyle(.menu).disabled(sample.phase != .ready)
                            Image(systemName: sample.phase == .recording ? "mic.fill" : "waveform")
                                .font(.system(size: 46)).foregroundStyle(sample.phase == .recording ? Color.red : Color.brand)
                            controls
                        }.frame(maxWidth: .infinity).card(padding: DS.Spacing.l)
                        if let error = sample.error { Text(error).font(.callout).foregroundStyle(.red) }
                        if sample.phase == .review || sample.phase == .sending {
                            Toggle("Согласен передать запись для обучения и проверки моделей CoughScan", isOn: $sample.consent)
                                .font(.subheadline).disabled(sample.phase == .sending)
                            Button {
                                Task { await sample.send() }
                            } label: {
                                Label(sample.phase == .sending ? "Отправляем…" : "Отправить запись", systemImage: "arrow.up.circle.fill")
                                    .frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent).disabled(!sample.consent || sample.phase == .sending)
                        }
                        Text("Участие добровольное. Отправляем звук, категорию, платформу и случайный код установки без ФИО. Голос может быть узнаваемым. Не записывайте личные сведения и чужие голоса без разрешения. При выходе черновик удалится.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding()
            }
            .screenBackground()
            .navigationTitle("Улучшить CoughScan").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("Закрыть") { dismiss() }.disabled(sample.phase == .sending)
            } }
        }
        .interactiveDismissDisabled(sample.phase == .sending)
        .onDisappear { sample.reset() }
        .onChange(of: scene) { _, value in
            if value == .background || (value == .inactive && sample.phase != .permission) {
                switch sample.phase {
                case .recording, .playing: sample.finish()
                case .permission, .waiting: sample.reset()
                default: break
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        switch sample.phase {
        case .ready:
            Text(sample.label == .cough ? "Запишите кашель, когда он возникнет. До 10 секунд." : "Запишите выбранный звук без кашля. До \(sample.label.seconds) секунд.")
                .multilineTextAlignment(.center)
            Button("Начать запись", systemImage: "mic.fill") { sample.record() }.buttonStyle(.borderedProminent)
        case .permission:
            ProgressView("Доступ к микрофону")
        case .waiting:
            Text("Начало через \(sample.seconds)").font(.title2.monospacedDigit())
            Button("Отменить") { sample.reset() }
        case .recording:
            Text("\(sample.seconds) / \(sample.label.seconds) сек.").font(.title.monospacedDigit())
            Button("Остановить", systemImage: "stop.fill") { sample.finish() }.buttonStyle(.borderedProminent).tint(.red)
        case .review, .playing, .sending:
            Text("\(sample.seconds) сек.").font(.title2.monospacedDigit())
            Button(sample.phase == .playing ? "Остановить" : "Прослушать", systemImage: sample.phase == .playing ? "stop.fill" : "play.fill") {
                sample.listen()
            }.buttonStyle(.bordered).disabled(sample.phase == .sending)
            HStack {
                Button("Перезаписать") { sample.record() }
                Spacer()
                Button("Удалить", role: .destructive) { sample.reset() }
            }.disabled(sample.phase == .sending)
        case .sent: EmptyView()
        }
    }
}
