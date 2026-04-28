// BusinessAssistant.swift
// GlassesFramework
//
// Top-level facade that wires VoicePipeline + LLMService together.
// Usage:
//   BusinessAssistant.shared.apiKey = "sk-ant-..."
//   BusinessAssistant.shared.start(mode: .memo)

import Foundation
import Combine

public class BusinessAssistant: ObservableObject {

    public static let shared = BusinessAssistant()

    // MARK: - Public state

    @Published public private(set) var isActive = false
    @Published public private(set) var currentMode: VoiceMode = .memo
    @Published public private(set) var liveTranscript = ""
    @Published public private(set) var lastResponse: LLMResponse?
    @Published public private(set) var isProcessing = false

    /// Set before calling start().
    public var apiKey: String {
        get { LLMService.shared.apiKey }
        set { LLMService.shared.apiKey = newValue }
    }

    /// Called after every successful LLM response (in addition to TTS playback).
    public var onResponse: ((LLMResponse) -> Void)?

    /// Called on any error in the pipeline.
    public var onError: ((Error) -> Void)?

    // MARK: - Private

    private let pipeline = VoicePipeline.shared
    private var cancellables = Set<AnyCancellable>()

    private init() {
        setupPipeline()
        setupVoiceWakeup()
    }

    // MARK: - Public API

    /// Activate voice listening in the chosen business mode.
    public func start(mode: VoiceMode) {
        guard !isActive else { return }
        currentMode = mode
        isActive = true
        pipeline.start(mode: mode)
        print("🟢 BusinessAssistant started: \(mode.rawValue)")
    }

    /// Deactivate voice listening.
    public func stop() {
        guard isActive else { return }
        pipeline.stop()
        isActive = false
        print("🔴 BusinessAssistant stopped")
    }

    /// Switch mode without stopping/restarting the audio engine.
    public func switchMode(_ mode: VoiceMode) {
        currentMode = mode
        pipeline.currentMode = mode
        print("🔄 Mode switched to: \(mode.rawValue)")
    }

    // MARK: - Private

    private func setupPipeline() {
        pipeline.onPartialTranscript = { [weak self] partial in
            DispatchQueue.main.async { self?.liveTranscript = partial }
        }

        pipeline.onUtteranceReady = { [weak self] result in
            guard let self else { return }
            DispatchQueue.main.async { self.isProcessing = true }

            LLMService.shared.process(result) { [weak self] outcome in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.liveTranscript = ""
                    switch outcome {
                    case .success(let response):
                        self.lastResponse = response
                        self.onResponse?(response)
                    case .failure(let error):
                        print("❌ LLMService error: \(error.localizedDescription)")
                        self.onError?(error)
                    }
                }
            }
        }

        pipeline.onError = { [weak self] error in
            DispatchQueue.main.async {
                self?.onError?(error)
            }
        }
    }

    private func setupVoiceWakeup() {
        // When glasses voice wakeup fires, start listening in the current mode.
        // The glasses send a BLE notification which arrives via QCSDKManagerDelegate;
        // BluetoothManager re-broadcasts it as a Notification so we can observe here.
        NotificationCenter.default.publisher(for: .glassesVoiceWakeup)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !self.isActive else { return }
                print("🗣️ Voice wakeup detected — starting \(self.currentMode.rawValue)")
                self.start(mode: self.currentMode)
            }
            .store(in: &cancellables)
    }
}

// MARK: - Notification names

public extension Notification.Name {
    /// Posted by BluetoothManager when the glasses voice wakeup fires.
    static let glassesVoiceWakeup = Notification.Name("glassesVoiceWakeup")
}
