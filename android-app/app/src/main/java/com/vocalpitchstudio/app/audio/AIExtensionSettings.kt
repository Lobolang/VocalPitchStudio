package com.vocalpitchstudio.app.audio

import android.content.Context
import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class AICoachProviderPreset(
    val id: String,
    val displayName: String,
    val defaultBaseUrl: String,
    val defaultModel: String
) {
    DEEPSEEK("deepseek", "DeepSeek", "https://api.deepseek.com/v1", "deepseek-chat"),
    QWEN("qwen", "通义千问", "https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-plus"),
    GEMINI("gemini", "Gemini", "https://generativelanguage.googleapis.com/v1beta/openai", "gemini-2.5-flash"),
    OPENAI("openai", "OpenAI", "https://api.openai.com/v1", "gpt-4o-mini"),
    CUSTOM("custom", "自定义", "http://127.0.0.1:11434/v1", "qwen2.5:7b");

    companion object {
        fun fromId(id: String?): AICoachProviderPreset =
            entries.firstOrNull { it.id == id } ?: DEEPSEEK
    }
}

data class AIExtensionSnapshot(
    val enableNeuralF0: Boolean = true,
    val useNeuralF0ForReference: Boolean = true,
    val useNeuralF0ForReview: Boolean = true,
    val enableSpeakerPurifyExtension: Boolean = true,
    val enableSoftVoiceSpeakerGate: Boolean = false,
    val coachProvider: AICoachProviderPreset = AICoachProviderPreset.DEEPSEEK,
    val coachBaseUrl: String = AICoachProviderPreset.DEEPSEEK.defaultBaseUrl,
    val coachModelName: String = AICoachProviderPreset.DEEPSEEK.defaultModel,
    val coachApiKey: String = ""
) {
    val isCoachConfigured: Boolean
        get() = coachBaseUrl.trim().isNotEmpty() &&
            coachModelName.trim().isNotEmpty() &&
            coachApiKey.trim().isNotEmpty()

    val maskedApiKey: String
        get() {
            val trimmed = coachApiKey.trim()
            if (trimmed.isEmpty()) return "未配置 API Key"
            if (trimmed.length <= 8) return "••••••••"
            return "${trimmed.take(3)}••••••••${trimmed.takeLast(4)}"
        }
}

/**
 * 全局可选 AI 扩展配置中心（所有扩展独立开关，关闭后 100% 保持原功能行为不变）
 */
object AIExtensionSettings {
    private const val PREF_NAME = "vps_ai_extensions"
    private const val K_NEURAL_F0 = "enable_neural_f0"
    private const val K_NEURAL_REF = "neural_f0_ref"
    private const val K_NEURAL_REV = "neural_f0_review"
    private const val K_PURIFY_EXT = "speaker_purify_ext"
    private const val K_SOFT_GATE = "soft_speaker_gate"
    private const val K_PROVIDER = "coach_provider"
    private const val K_BASE_URL = "coach_base_url"
    private const val K_MODEL = "coach_model"
    private const val K_API_KEY = "coach_api_key"

    @Volatile
    private var prefs: SharedPreferences? = null

    private val _state = MutableStateFlow(AIExtensionSnapshot())
    val state: StateFlow<AIExtensionSnapshot> = _state.asStateFlow()

    val current: AIExtensionSnapshot
        get() = _state.value

    fun init(context: Context) {
        if (prefs != null) return
        val p = context.applicationContext.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
        prefs = p
        val preset = AICoachProviderPreset.fromId(p.getString(K_PROVIDER, null))
        _state.value = AIExtensionSnapshot(
            enableNeuralF0 = p.getBoolean(K_NEURAL_F0, true),
            useNeuralF0ForReference = p.getBoolean(K_NEURAL_REF, true),
            useNeuralF0ForReview = p.getBoolean(K_NEURAL_REV, true),
            enableSpeakerPurifyExtension = p.getBoolean(K_PURIFY_EXT, true),
            enableSoftVoiceSpeakerGate = p.getBoolean(K_SOFT_GATE, false),
            coachProvider = preset,
            coachBaseUrl = p.getString(K_BASE_URL, preset.defaultBaseUrl) ?: preset.defaultBaseUrl,
            coachModelName = p.getString(K_MODEL, preset.defaultModel) ?: preset.defaultModel,
            coachApiKey = p.getString(K_API_KEY, "") ?: ""
        )
    }

    private fun update(transform: (AIExtensionSnapshot) -> AIExtensionSnapshot) {
        val next = transform(_state.value)
        _state.value = next
        prefs?.edit()
            ?.putBoolean(K_NEURAL_F0, next.enableNeuralF0)
            ?.putBoolean(K_NEURAL_REF, next.useNeuralF0ForReference)
            ?.putBoolean(K_NEURAL_REV, next.useNeuralF0ForReview)
            ?.putBoolean(K_PURIFY_EXT, next.enableSpeakerPurifyExtension)
            ?.putBoolean(K_SOFT_GATE, next.enableSoftVoiceSpeakerGate)
            ?.putString(K_PROVIDER, next.coachProvider.id)
            ?.putString(K_BASE_URL, next.coachBaseUrl)
            ?.putString(K_MODEL, next.coachModelName)
            ?.putString(K_API_KEY, next.coachApiKey)
            ?.apply()
    }

    fun setEnableNeuralF0(v: Boolean) = update { it.copy(enableNeuralF0 = v) }
    fun setUseNeuralF0ForReference(v: Boolean) = update { it.copy(useNeuralF0ForReference = v) }
    fun setUseNeuralF0ForReview(v: Boolean) = update { it.copy(useNeuralF0ForReview = v) }
    fun setEnableSpeakerPurifyExtension(v: Boolean) = update { it.copy(enableSpeakerPurifyExtension = v) }
    fun setEnableSoftVoiceSpeakerGate(v: Boolean) = update { it.copy(enableSoftVoiceSpeakerGate = v) }

    fun selectProviderPreset(preset: AICoachProviderPreset) = update {
        it.copy(
            coachProvider = preset,
            coachBaseUrl = preset.defaultBaseUrl,
            coachModelName = preset.defaultModel
        )
    }

    fun setCoachBaseUrl(url: String) = update { it.copy(coachBaseUrl = url) }
    fun setCoachModelName(model: String) = update { it.copy(coachModelName = model) }
    fun setCoachApiKey(key: String) = update { it.copy(coachApiKey = key) }
}
