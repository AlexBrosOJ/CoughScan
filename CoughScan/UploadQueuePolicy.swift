import Foundation

nonisolated enum UploadRetryEvent: String, Codable {
    case network, foreground, fileAccess, manual
}

nonisolated enum UploadFailure: LocalizedError {
    case network(NSError)
    case http(Int, retryAfter: TimeInterval?, detail: String?)
    case invalidResponse(String)
    case localRead(NSError)
    case backgroundExpired
    case deadlineExceeded(Int)
    case invalidEndpoint

    var rejectedHTTPStatus: Int? {
        guard case .http(let status, _, _) = self, [400, 413, 415, 422].contains(status) else { return nil }
        return status
    }

    var requestedRetryDelay: TimeInterval? {
        guard case .http(_, let delay, _) = self else { return nil }
        return delay
    }

    var retryEvent: UploadRetryEvent? {
        switch self {
        case .network, .deadlineExceeded: .network
        case .localRead: .fileAccess
        case .backgroundExpired: .foreground
        default: nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .network(let error): "\(error.localizedDescription) (\(error.domain) \(error.code))"
        case .http(let status, _, let detail): "HTTP \(status)\(detail.map { " — \($0)" } ?? "")"
        case .invalidResponse(let reason): reason
        case .localRead(let error): "Чтение WAV: \(error.localizedDescription) (\(error.domain) \(error.code))"
        case .backgroundExpired: "iOS завершила время фоновой отправки. Откройте приложение, чтобы продолжить."
        case .deadlineExceeded(let seconds): "Запрос не завершился за \(seconds) сек. Отправка будет повторена."
        case .invalidEndpoint: "Неверный адрес сервера отправки."
        }
    }

    func serverRetryDate(now: Date, itemDelay: TimeInterval) -> Date? {
        if let requestedRetryDelay {
            return now.addingTimeInterval(max(itemDelay, requestedRetryDelay))
        }
        switch self {
        case .http(500, _, _), .invalidResponse:
            // An individual input can trigger this error. Cool down before trying other files.
            return now.addingTimeInterval(2)
        case .http, .network, .deadlineExceeded, .invalidEndpoint:
            return now.addingTimeInterval(itemDelay)
        case .localRead, .backgroundExpired:
            return nil
        }
    }
}

extension UploadResponse {
    static func uploadResult(data: Data?, response: URLResponse?, error: Error?) -> Result<Self, UploadFailure> {
        if let error { return .failure(.network(error as NSError)) }
        guard let http = response as? HTTPURLResponse else {
            return .failure(.invalidResponse("Ответ сервера не содержит статус HTTP."))
        }
        guard (200..<300).contains(http.statusCode) else {
            let seconds = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            let retryAfter = seconds.flatMap { $0.isFinite && $0 >= 0 ? min($0, 3600) : nil }
            return .failure(.http(http.statusCode, retryAfter: retryAfter, detail: data.flatMap(serverErrorDetail)))
        }
        guard let data, !data.isEmpty else {
            return .failure(.invalidResponse("HTTP \(http.statusCode): пустой ответ сервера."))
        }
        do {
            return .success(try decodeServerResponse(data))
        } catch DecodingError.keyNotFound(let key, _) {
            let reason = serverErrorDetail(data) ?? "в ответе отсутствует поле \(key.stringValue)."
            return .failure(.invalidResponse("HTTP \(http.statusCode): \(reason)"))
        } catch {
            let reason = serverErrorDetail(data) ?? "недопустимый ответ анализа."
            return .failure(.invalidResponse("HTTP \(http.statusCode): \(reason)"))
        }
    }

    nonisolated private static func serverErrorDetail(_ body: Data) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let text = (json["message"] as? String ?? json["detail"] as? String) else { return nil }
        let detail = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(160))
        return detail.isEmpty ? nil : detail
    }
}

extension PendingFileInfo {
    mutating func prepareForRetry(_ event: UploadRetryEvent) -> Bool {
        let changed = retryAfter != nil || rejectedHTTPStatus != nil || retryOn != nil ||
            (event == .manual && retryCount != 0)
        if event == .manual {
            retryCount = 0
            rejectedHTTPStatus = nil
        } else {
            guard retryOn == event || (event == .foreground && retryOn == .network) else { return false }
        }
        retryAfter = nil
        retryOn = nil
        return changed
    }

    static func nextUpload(in queue: [Self], at now: Date, serverRetryAfter: Date?,
                           preferOtherThan previousPath: String? = nil) -> (item: Self?, retryAt: Date?) {
        let availableAt = max(now, serverRetryAfter ?? now)
        var previousFile: Self?
        var nextRetry: Date?
        for file in queue where file.rejectedHTTPStatus == nil {
            let eligibleAt = max(availableAt, file.retryAfter ?? now)
            if eligibleAt <= now {
                if file.filePath != previousPath { return (file, nil) }
                previousFile = file
                continue
            }
            nextRetry = min(nextRetry ?? eligibleAt, eligibleAt)
        }
        return previousFile.map { ($0, nil) } ?? (nil, nextRetry)
    }
}
