// LLMService.swift
// GlassesFramework
//
// Claude API client for processing voice pipeline results.
// Handles text-only and vision (text + image) requests for all use cases.

import Foundation
import AVFoundation

// MARK: - Response

public struct LLMResponse {
    public let mode: VoiceMode
    public let content: String
    public let timestamp: Date

    public init(mode: VoiceMode, content: String) {
        self.mode = mode
        self.content = content
        self.timestamp = Date()
    }
}

// MARK: - Service

public class LLMService {

    public static let shared = LLMService()

    // Set your Claude API key before use, e.g. from Keychain or environment.
    public var apiKey: String = ""

    private let model = "claude-sonnet-4-6"
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private let session = URLSession.shared

    private let synthesizer = AVSpeechSynthesizer()

    private init() {}

    // MARK: - Public API

    /// Process a VoicePipelineResult through Claude and return the response.
    /// Automatically speaks the response aloud via TTS.
    public func process(
        _ result: VoicePipelineResult,
        completion: @escaping (Result<LLMResponse, Error>) -> Void
    ) {
        guard !apiKey.isEmpty else {
            completion(.failure(LLMServiceError.missingAPIKey))
            return
        }

        let body = buildRequestBody(result)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            completion(.failure(error))
            return
        }

        session.dataTask(with: request) { [weak self] data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }

            guard let data = data else {
                completion(.failure(LLMServiceError.emptyResponse))
                return
            }

            do {
                let parsed = try self?.parseResponse(data: data, mode: result.mode)
                if let parsed = parsed {
                    self?.speak(parsed.content)
                    completion(.success(parsed))
                }
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    // MARK: - Private

    private func buildRequestBody(_ result: VoicePipelineResult) -> [String: Any] {
        var contentBlocks: [[String: Any]] = []

        // Add image block for vision-capable modes if image data is present
        if let imageData = result.imageData,
           result.mode == .inspection || result.mode == .anomaly {
            contentBlocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": imageData.base64EncodedString()
                ]
            ])
        }

        contentBlocks.append([
            "type": "text",
            "text": result.transcript
        ])

        return [
            "model": model,
            "max_tokens": 1024,
            "system": result.mode.systemPrompt,
            "messages": [
                ["role": "user", "content": contentBlocks]
            ]
        ]
    }

    private func parseResponse(data: Data, mode: VoiceMode) throws -> LLMResponse {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let contentArray = json["content"] as? [[String: Any]],
              let firstBlock = contentArray.first,
              let text = firstBlock["text"] as? String else {
            // Surface API errors if present
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errorObj = json["error"] as? [String: Any],
               let message = errorObj["message"] as? String {
                throw LLMServiceError.apiError(message)
            }
            throw LLMServiceError.parseError
        }
        return LLMResponse(mode: mode, content: text)
    }

    // MARK: - TTS

    /// Speak the response through the device speaker (routed to glasses via BT HFP).
    public func speak(_ text: String, locale: Locale = Locale(identifier: "ja-JP")) {
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: locale.identifier)
        utterance.rate = 0.5
        synthesizer.speak(utterance)
    }

    public func stopSpeaking() {
        synthesizer.stopSpeaking(at: .immediate)
    }
}

// MARK: - Errors

public enum LLMServiceError: LocalizedError {
    case missingAPIKey
    case emptyResponse
    case parseError
    case apiError(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:    return "API キーが設定されていません"
        case .emptyResponse:    return "Claude からの応答が空です"
        case .parseError:       return "応答の解析に失敗しました"
        case .apiError(let m):  return "Claude API エラー: \(m)"
        }
    }
}
