// VoicePipeline.swift
// GlassesFramework
//
// Unified voice input pipeline for business use cases.
// Flow: glasses mic → speech recognition → mode detection → handler callback

import Foundation
import Speech
import AVFoundation
import Combine

// MARK: - Use-case modes

public enum VoiceMode: String, CaseIterable {
    case memo           // ハンズフリーメモ
    case inspection     // 点検レポート
    case meeting        // 会議・議事録
    case anomaly        // 設備異常検知 (テキスト + AI 画像)
    case navigation     // マニュアル読み上げ / ナビ

    var systemPrompt: String {
        switch self {
        case .memo:
            return """
            あなたは現場作業者のアシスタントです。
            ユーザーが話した内容を簡潔なメモとして整形してください。
            箇条書きにし、重要な数値・固有名詞を強調してください。
            """
        case .inspection:
            return """
            あなたは点検レポート作成アシスタントです。
            ユーザーの音声入力と添付画像から点検レポートを作成してください。
            フォーマット: [日時][場所][点検項目][状態][所見][対処]
            問題箇所は明確に記載し、緊急度（高/中/低）を付けてください。
            """
        case .meeting:
            return """
            あなたは議事録作成アシスタントです。
            音声入力を議事録形式に整形してください。
            フォーマット: [発言者?][発言内容][決定事項][アクションアイテム]
            重複は除去し、決定事項とアクションアイテムを最後にまとめてください。
            """
        case .anomaly:
            return """
            あなたは設備異常検知アシスタントです。
            ユーザーの音声説明と添付画像から異常を分析してください。
            フォーマット: [設備名][異常の種類][緊急度（高/中/低）][推奨対処][報告先]
            画像に異常が見られる場合は具体的に場所と状態を記述してください。
            """
        case .navigation:
            return """
            あなたは作業ナビゲーションアシスタントです。
            ユーザーが要求した作業手順を音声案内に適した短い文章で返してください。
            1ステップずつ、明確・簡潔に。専門用語には補足を加えてください。
            """
        }
    }
}

// MARK: - Pipeline result

public struct VoicePipelineResult {
    public let mode: VoiceMode
    public let transcript: String
    public let imageData: Data?
    public let timestamp: Date

    public init(mode: VoiceMode, transcript: String, imageData: Data? = nil) {
        self.mode = mode
        self.transcript = transcript
        self.imageData = imageData
        self.timestamp = Date()
    }
}

// MARK: - Pipeline

/// Orchestrates voice capture → transcription → LLM processing for all business use cases.
public class VoicePipeline: NSObject {

    public static let shared = VoicePipeline()

    // MARK: Public state

    @Published public private(set) var isListening = false
    @Published public private(set) var currentMode: VoiceMode = .memo
    @Published public private(set) var liveTranscript = ""

    /// Called when a complete utterance is ready for LLM processing.
    /// Provides the result; caller is responsible for sending to Claude API.
    public var onUtteranceReady: ((VoicePipelineResult) -> Void)?

    /// Called with partial transcript updates for live display.
    public var onPartialTranscript: ((String) -> Void)?

    /// Called on errors.
    public var onError: ((Error) -> Void)?

    // MARK: Private

    private let speechManager = SpeechRecognitionManager()
    private var pendingImageData: Data?
    private var cancellables = Set<AnyCancellable>()
    private var silenceTimer: Timer?
    private let silenceThreshold: TimeInterval = 2.5 // seconds of silence before finalizing

    private override init() {
        super.init()
        setupAIImageListener()
        setupTranscriptForwarding()
    }

    // MARK: - Public API

    /// Start listening in the specified mode.
    public func start(mode: VoiceMode) {
        currentMode = mode
        pendingImageData = nil
        liveTranscript = ""

        speechManager.requestAuthorization { [weak self] authorized in
            guard authorized else {
                self?.onError?(VoicePipelineError.notAuthorized)
                return
            }
            do {
                try self?.speechManager.startRecognition()
                DispatchQueue.main.async { self?.isListening = true }
                print("🎙️ VoicePipeline started in mode: \(mode.rawValue)")
            } catch {
                self?.onError?(error)
            }
        }
    }

    /// Stop listening and flush any pending transcript.
    public func stop() {
        silenceTimer?.invalidate()
        speechManager.stopRecognition()
        DispatchQueue.main.async { [weak self] in
            self?.isListening = false
        }

        if !liveTranscript.isEmpty {
            flush()
        }
    }

    /// Attach an AI image captured from the glasses to the next utterance.
    public func attachImage(_ data: Data) {
        pendingImageData = data
        print("📎 Image attached to next utterance (\(data.count) bytes)")
    }

    // MARK: - Private

    private func setupTranscriptForwarding() {
        speechManager.onTranscriptionUpdate = { [weak self] partial in
            guard let self else { return }
            DispatchQueue.main.async {
                self.liveTranscript = partial
                self.onPartialTranscript?(partial)
            }
            self.resetSilenceTimer()
        }

        speechManager.onFinalTranscription = { [weak self] final in
            guard let self else { return }
            DispatchQueue.main.async { self.liveTranscript = final }
            self.silenceTimer?.invalidate()
            self.flush()
        }

        speechManager.onError = { [weak self] error in
            self?.onError?(error)
        }
    }

    private func setupAIImageListener() {
        NotificationCenter.default.publisher(for: .aiImageReceived)
            .compactMap { $0.object as? Data }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] imageData in
                self?.attachImage(imageData)
            }
            .store(in: &cancellables)
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: silenceThreshold, repeats: false) { [weak self] _ in
            self?.flush()
        }
    }

    private func flush() {
        let transcript = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { return }

        let result = VoicePipelineResult(
            mode: currentMode,
            transcript: transcript,
            imageData: pendingImageData
        )

        pendingImageData = nil
        liveTranscript = ""

        print("✅ VoicePipeline flushed: mode=\(result.mode.rawValue), chars=\(transcript.count), hasImage=\(result.imageData != nil)")
        onUtteranceReady?(result)
    }
}

// MARK: - Errors

public enum VoicePipelineError: LocalizedError {
    case notAuthorized
    case glassesNotConnected

    public var errorDescription: String? {
        switch self {
        case .notAuthorized:    return "音声認識の権限がありません"
        case .glassesNotConnected: return "グラスが接続されていません"
        }
    }
}
