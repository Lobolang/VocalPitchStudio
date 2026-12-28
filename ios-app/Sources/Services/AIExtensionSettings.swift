import Foundation
import Observation
import Security

/// AI 声乐私教预设服务商（全部采用标准 OpenAI Chat Completions 兼容协议）
public enum AICoachProviderPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case deepseek = "deepseek"
    case qwen = "qwen"
    case gemini = "gemini"
    case openai = "openai"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .qwen: return "通义千问"
        case .gemini: return "Gemini"
        case .openai: return "OpenAI"
        case .custom: return "自定义"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com/v1"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .openai: return "https://api.openai.com/v1"
        case .custom: return "http://127.0.0.1:11434/v1"
        }
    }

    public var defaultModel: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .qwen: return "qwen-plus"
        case .gemini: return "gemini-2.5-flash"
        case .openai: return "gpt-4o-mini"
        case .custom: return "qwen2.5:7b"
        }
    }
}

/// 线程安全只读快照（供后台分离/制谱/评分线程读取，无需切回主线程）
public struct AIExtensionSnapshot: Sendable {
    public let enableNeuralF0: Bool
    public let useNeuralF0ForReference: Bool
    public let useNeuralF0ForReview: Bool
    public let enableSpeakerPurifyExtension: Bool
    public let enableSoftVoiceSpeakerGate: Bool
    public let coachProvider: AICoachProviderPreset
    public let coachBaseURL: String
    public let coachModelName: String
    public let coachAPIKey: String

    public var isCoachConfigured: Bool {
        !coachBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !coachModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !coachAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 全局可选 AI 扩展配置中心（所有扩展开关均独立隔离，关闭后 100% 保持原功能不变）
@MainActor
@Observable
public final class AIExtensionSettings {
    public static let shared = AIExtensionSettings()

    private let defaults = UserDefaults.standard
    private let keychainService = "com.vocalpitchstudio.ai_coach"
    private let keychainAccount = "llm_api_key"

    public var enableNeuralF0: Bool {
        didSet { defaults.set(enableNeuralF0, forKey: Keys.enableNeuralF0); syncSnapshot() }
    }
    public var useNeuralF0ForReference: Bool {
        didSet { defaults.set(useNeuralF0ForReference, forKey: Keys.useNeuralF0ForReference); syncSnapshot() }
    }
    public var useNeuralF0ForReview: Bool {
        didSet { defaults.set(useNeuralF0ForReview, forKey: Keys.useNeuralF0ForReview); syncSnapshot() }
    }
    public var enableSpeakerPurifyExtension: Bool {
        didSet { defaults.set(enableSpeakerPurifyExtension, forKey: Keys.enableSpeakerPurifyExtension); syncSnapshot() }
    }
    /// 默认关闭：只有用户主动打开「外放轻声/气声友好门限」才放宽外放门限，确保默认体验零变动
    public var enableSoftVoiceSpeakerGate: Bool {
        didSet { defaults.set(enableSoftVoiceSpeakerGate, forKey: Keys.enableSoftVoiceSpeakerGate); syncSnapshot() }
    }
    public var coachProvider: AICoachProviderPreset {
        didSet { defaults.set(coachProvider.rawValue, forKey: Keys.coachProvider); syncSnapshot() }
    }
    public var coachBaseURL: String {
        didSet { defaults.set(coachBaseURL, forKey: Keys.coachBaseURL); syncSnapshot() }
    }
    public var coachModelName: String {
        didSet { defaults.set(coachModelName, forKey: Keys.coachModelName); syncSnapshot() }
    }
    public var coachAPIKey: String {
        didSet { saveSecret(coachAPIKey); syncSnapshot() }
    }

    public var isCoachConfigured: Bool {
        snapshotValue.isCoachConfigured
    }

    public var maskedAPIKey: String {
        let trimmed = coachAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "未配置 API Key" }
        if trimmed.count <= 8 { return "••••••••" }
        return "\(trimmed.prefix(3))••••••••\(trimmed.suffix(4))"
    }

    private enum Keys {
        static let enableNeuralF0 = "vps_ext_enable_neural_f0"
        static let useNeuralF0ForReference = "vps_ext_neural_f0_ref"
        static let useNeuralF0ForReview = "vps_ext_neural_f0_review"
        static let enableSpeakerPurifyExtension = "vps_ext_speaker_purify"
        static let enableSoftVoiceSpeakerGate = "vps_ext_soft_speaker_gate"
        static let coachProvider = "vps_ext_coach_provider"
        static let coachBaseURL = "vps_ext_coach_base_url"
        static let coachModelName = "vps_ext_coach_model"
        static let coachAPIKeyFallback = "vps_ext_coach_key_fb"
    }

    private nonisolated(unsafe) static var latestSnapshotLock = NSLock()
    private nonisolated(unsafe) static var latestSnapshotStorage = AIExtensionSnapshot(
        enableNeuralF0: true,
        useNeuralF0ForReference: true,
        useNeuralF0ForReview: true,
        enableSpeakerPurifyExtension: true,
        enableSoftVoiceSpeakerGate: false,
        coachProvider: .deepseek,
        coachBaseURL: AICoachProviderPreset.deepseek.defaultBaseURL,
        coachModelName: AICoachProviderPreset.deepseek.defaultModel,
        coachAPIKey: ""
    )

    public nonisolated static var currentSnapshot: AIExtensionSnapshot {
        latestSnapshotLock.lock()
        defer { latestSnapshotLock.unlock() }
        return latestSnapshotStorage
    }

    private var snapshotValue: AIExtensionSnapshot {
        AIExtensionSnapshot(
            enableNeuralF0: enableNeuralF0,
            useNeuralF0ForReference: useNeuralF0ForReference,
            useNeuralF0ForReview: useNeuralF0ForReview,
            enableSpeakerPurifyExtension: enableSpeakerPurifyExtension,
            enableSoftVoiceSpeakerGate: enableSoftVoiceSpeakerGate,
            coachProvider: coachProvider,
            coachBaseURL: coachBaseURL,
            coachModelName: coachModelName,
            coachAPIKey: coachAPIKey
        )
    }

    private init() {
        let d = UserDefaults.standard
        let preset = AICoachProviderPreset(rawValue: d.string(forKey: Keys.coachProvider) ?? "") ?? .deepseek
        self.enableNeuralF0 = d.object(forKey: Keys.enableNeuralF0) == nil ? true : d.bool(forKey: Keys.enableNeuralF0)
        self.useNeuralF0ForReference = d.object(forKey: Keys.useNeuralF0ForReference) == nil ? true : d.bool(forKey: Keys.useNeuralF0ForReference)
        self.useNeuralF0ForReview = d.object(forKey: Keys.useNeuralF0ForReview) == nil ? true : d.bool(forKey: Keys.useNeuralF0ForReview)
        self.enableSpeakerPurifyExtension = d.object(forKey: Keys.enableSpeakerPurifyExtension) == nil ? true : d.bool(forKey: Keys.enableSpeakerPurifyExtension)
        self.enableSoftVoiceSpeakerGate = d.object(forKey: Keys.enableSoftVoiceSpeakerGate) == nil ? false : d.bool(forKey: Keys.enableSoftVoiceSpeakerGate)
        self.coachProvider = preset
        self.coachBaseURL = d.string(forKey: Keys.coachBaseURL) ?? preset.defaultBaseURL
        self.coachModelName = d.string(forKey: Keys.coachModelName) ?? preset.defaultModel
        self.coachAPIKey = ""
        self.coachAPIKey = loadSecret()
        syncSnapshot()
    }

    public func selectProviderPreset(_ preset: AICoachProviderPreset) {
        coachProvider = preset
        coachBaseURL = preset.defaultBaseURL
        coachModelName = preset.defaultModel
    }

    private func syncSnapshot() {
        let snap = snapshotValue
        Self.latestSnapshotLock.lock()
        Self.latestSnapshotStorage = snap
        Self.latestSnapshotLock.unlock()
    }

    private func saveSecret(_ value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        if !value.isEmpty {
            var add = query
            add[kSecValueData as String] = data
            let status = SecItemAdd(add as CFDictionary, nil)
            if status != errSecSuccess {
                defaults.set(value, forKey: Keys.coachAPIKeyFallback)
            } else {
                defaults.removeObject(forKey: Keys.coachAPIKeyFallback)
            }
        } else {
            defaults.removeObject(forKey: Keys.coachAPIKeyFallback)
        }
    }

    private func loadSecret() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return defaults.string(forKey: Keys.coachAPIKeyFallback) ?? ""
    }
}
