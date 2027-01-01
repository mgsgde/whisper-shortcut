import Foundation

enum ChatModelCommandOutcome: Equatable {
  case usage(current: PromptModel)
  case applied(model: PromptModel)
  case ambiguous(candidates: [PromptModel])
  case noMatch(query: String)
}

/// Pure resolver: maps a fuzzy `/model` argument to a `PromptModel` outcome.
/// Used by `ChatViewModel.handleModelCommand` so the matching logic can
/// be reasoned about without UI/state.
enum ChatModelCommandResolver {
  static func resolve(
    argument: String,
    currentSelection: PromptModel
  ) -> ChatModelCommandOutcome {
    let q = argument.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.isEmpty {
      return .usage(current: currentSelection)
    }

    // OpenInference / custom endpoint aliases before provider-family detection.
    var normalizedEarly = q.lowercased().replacingOccurrences(of: "-", with: " ")
    while normalizedEarly.contains("  ") {
      normalizedEarly = normalizedEarly.replacingOccurrences(of: "  ", with: " ")
    }
    if normalizedEarly == "openrouter" || normalizedEarly == "open router" {
      return .applied(model: .openRouterChat)
    }
    // "chatgpt" contains "gpt", so without this it would be routed to the OpenAI API models below.
    if ChatGPTPlanPreferences.isAvailableInThisBuild,
      normalizedEarly == "chatgpt" || normalizedEarly == "chat gpt" || normalizedEarly == "chatgpt plan" {
      return .applied(model: .chatGPTPlanChat)
    }
    if normalizedEarly == "custom"
      || normalizedEarly.contains("openinference")
      || normalizedEarly.contains("open inference")
      || normalizedEarly.contains("glm")
    {
      return .applied(model: .customOpenAIEndpoint)
    }

    // Exact rawValue match wins (after migrating removed 2.0 IDs), but only
    // for models eligible for chat — audio-only models live in Dictate Prompt.
    if let exact = PromptModel(rawValue: PromptModel.migrateLegacyPromptRawValue(q)) {
      let migrated = PromptModel.migrateIfDeprecated(exact)
      if PromptModel.chatModels.contains(migrated) {
        return .applied(model: migrated)
      }
    }

    // Normalize: lowercase, dashes → spaces, collapse whitespace.
    var normalized = q.lowercased().replacingOccurrences(of: "-", with: " ")
    while normalized.contains("  ") {
      normalized = normalized.replacingOccurrences(of: "  ", with: " ")
    }
    let padded = " \(normalized) "

    // Detect provider family first.
    let hasGrok = normalized.contains("grok")
    let hasClaude = !hasGrok && (
      normalized.contains("claude") ||
      normalized.contains("anthropic") ||
      normalized.contains("sonnet") ||
      normalized.contains("opus") ||
      normalized.contains("haiku")
    )
    // "gpt"/"openai"/"4o" pull the user toward OpenAI before the generic " 3 "
    // branch can mis-route "gpt 3" to Gemini 3. "terra" is OpenAI-only (GPT-6.1 Terra,
    // and legacy "5.6 terra"), so a bare "/model terra" enters the same branch.
    let hasOpenAI = !hasGrok && !hasClaude && (
      normalized.contains("openai") ||
      normalized.contains("gpt") ||
      normalized.contains("4o") ||
      normalized.contains("terra")
    )

    // Native image generation (Nano Banana) — match before the version branches so "image"
    // or "nano banana" routes to the image model regardless of any "3.1"/"flash" it contains.
    // Guarded by !grok/!openai/!claude so a hypothetical "gpt image" wouldn't get hijacked.
    let wantsImage = !hasGrok && !hasOpenAI && !hasClaude
      && (padded.contains(" image ") || normalized.contains("nano banana"))

    // Detect version family (order matters).
    var candidates: [PromptModel]
    if wantsImage {
      // Both image tiers; the "pro" keyword narrowing below picks Nano Banana Pro,
      // and a bare "image"/"nano banana" defaults to the free Flash tier further down.
      candidates = [.geminiImage, .geminiImagePro]
    } else if hasGrok {
      // 4.20 variants (-> 4.3) and 4.5/4.6 (-> 4.7) were removed and forward via
      // migrateLegacyPromptRawValue. Offer 4.3 (cheap/1M) and 4.7 (flagship).
      if normalized.contains("4.3") {
        candidates = [.grok43]
      } else if normalized.contains("4.7") {
        candidates = [.grok47]
      } else if normalized.contains("4.6") || normalized.contains("4.5") {
        // Removed 2026-10-19; resolve to the model that replaced them.
        candidates = [.grok47]
      } else {
        candidates = [.grok43, .grok47]
      }
    } else if hasClaude {
      // Older Opus/Sonnet and Fable were removed (forwarded via migrateLegacyPromptRawValue);
      // "fable" resolves to Opus 5.6.
      if normalized.contains("opus") || normalized.contains("fable") {
        candidates = [.claudeOpus56]
      } else if normalized.contains("haiku") {
        candidates = [.claudeHaiku55]
      } else if normalized.contains("sonnet") {
        if normalized.contains("5.5") {
          candidates = [.claudeSonnet55]
        } else {
          candidates = [.claudeSonnet56]
        }
      } else if normalized.contains("5.6") {
        candidates = [.claudeSonnet56]
      } else {
        candidates = [.claudeSonnet55, .claudeOpus56, .claudeHaiku55, .claudeSonnet56]
      }
    } else if hasOpenAI {
      // openaiGPT4oAudio is Dictate-Prompt only (supportsTextChat=false), so the chat resolver
      // returns only the text-capable OpenAI models.
      // The 5.x chat models are Pareto-dominated by GPT-6 and no longer offered; "5.5"/"5.4"
      // and legacy "5.6 terra" still resolve to Sol, the model that replaced them. Bare
      // "terra" is GPT-6.1 Terra. "mini" keeps 5.4 Mini.
      if normalized.contains("mini") {
        candidates = [.openaiGPT5Mini]
      } else if normalized.contains("luna") {
        candidates = [.openaiGPT6Luna]
      } else if normalized.contains("terra") && !normalized.contains("5.6") {
        candidates = [.openaiGPT61Terra]
      } else if normalized.contains("sol") || normalized.contains("5.6")
        || normalized.contains("5.5") || normalized.contains("5.4") || normalized.contains("6") {
        candidates = [.openaiGPT6Sol]
      } else {
        candidates = [.openaiGPT5Mini, .openaiGPT6Luna, .openaiGPT61Terra, .openaiGPT6Sol]
      }
    } else if normalized.contains("helium") || normalized.contains("hydrogen") {
      candidates = [.geminiHelium]
    } else if normalized.contains("neon") {
      candidates = [.gemini4Neon]
    } else if normalized.contains("argon") || padded.contains(" 4 ") {
      // Argon was retired 2026-11-20 and forwards to Neon; bare "gemini 4" is Neon too.
      candidates = [.gemini4Neon]
    } else if normalized.contains("3.8") {
      candidates = [.gemini38Flash]
    } else if normalized.contains("3.7") || normalized.contains("3.6") {
      // 3.7 and 3.6 were removed; Google routes 3.7 to 3.8.
      candidates = [.gemini38Flash]
    } else if normalized.contains("3.5") {
      candidates = [.gemini35FlashLite]
    } else if normalized.contains("3.1") {
      candidates = [.gemini31Pro, .gemini31FlashLite]
    } else if padded.contains(" 3 ") {
      // Bare "Gemini 3" → the current 3-series default Flash.
      candidates = [.gemini38Flash]
    } else {
      candidates = PromptModel.chatModels
    }

    // Keyword narrowing.
    let hasFlash = normalized.contains("flash")
    let hasLite = normalized.contains("lite")
    let hasFast = normalized.contains("fast")
    let hasPro = padded.contains(" pro") || normalized.hasPrefix("pro")
    let hasMini = normalized.contains("mini")

    if hasFast {
      let fasts = candidates.filter { isFast($0) }
      if !fasts.isEmpty { candidates = fasts }
    } else if hasLite {
      // "lite" (with or without "flash") narrows to the FlashLite variant; must precede the
      // plain `hasFlash` branch so "flash lite" doesn't get coerced to non-lite Flash.
      let lites = candidates.filter { isFlashLite($0) }
      if !lites.isEmpty { candidates = lites }
    } else if hasPro {
      let pros = candidates.filter { isPro($0) }
      if !pros.isEmpty { candidates = pros }
    } else if hasFlash {
      let flashesNoLite = candidates.filter { isFlash($0) && !isFlashLite($0) }
      if !flashesNoLite.isEmpty { candidates = flashesNoLite }
    } else if hasMini {
      let minis = candidates.filter { isMini($0) }
      if !minis.isEmpty { candidates = minis }
    }

    // When the user typed ONLY the provider name (e.g. `/model grok`, `/model openai`)
    // with no version or variant, pick that provider's canonical default. Source of
    // truth lives on `ChatModelProvider.defaultChatModel` so this branch, the bare
    // `/gemini` / `/grok` / `/gpt` dispatch in ChatView, and the autocomplete hint
    // never disagree. If the user typed any qualifier (e.g. `/model grok 4.20`,
    // `/model openai gpt-5`) we leave the candidate list alone so an explicit
    // version doesn't get silently coerced to the family default.
    let lowered = q.lowercased()
    if lowered == "grok" && candidates.count > 1 {
      let preferred = ChatModelProvider.grok.defaultChatModel
      if candidates.contains(preferred) { candidates = [preferred] }
    }
    if lowered == "openai" && candidates.count > 1 {
      let preferred = ChatModelProvider.openai.defaultChatModel
      if candidates.contains(preferred) { candidates = [preferred] }
    }
    if (lowered == "claude" || lowered == "anthropic") && candidates.count > 1 {
      let preferred = ChatModelProvider.anthropic.defaultChatModel
      if candidates.contains(preferred) { candidates = [preferred] }
    }
    // Same idea for the image family: an image request without a "pro" qualifier
    // ("image", "nano banana", "gemini image", …) picks the free Flash tier;
    // "image pro" / "nano banana pro" were already narrowed to Pro above.
    if wantsImage && candidates.count > 1, candidates.contains(.geminiImage) {
      candidates = [.geminiImage]
    }

    // Stable order based on PromptModel.allCases.
    let order = PromptModel.allCases
    candidates.sort { (a, b) in
      (order.firstIndex(of: a) ?? 0) < (order.firstIndex(of: b) ?? 0)
    }

    if candidates.count == 1 {
      return .applied(model: PromptModel.migrateIfDeprecated(candidates[0]))
    }
    if candidates.isEmpty {
      return .noMatch(query: argument)
    }
    return .ambiguous(candidates: candidates)
  }

  private static func isFlashLite(_ m: PromptModel) -> Bool {
    switch m {
    case .gemini31FlashLite, .gemini35FlashLite: return true
    default: return false
    }
  }

  private static func isFlash(_ m: PromptModel) -> Bool {
    switch m {
    case .gemini31FlashLite, .gemini35FlashLite,
         .gemini38Flash, .geminiImage: return true  // "flash image" → the Flash-tier image model
    default: return false
    }
  }

  private static func isPro(_ m: PromptModel) -> Bool {
    switch m {
    case .gemini31Pro, .geminiImagePro: return true
    default: return false
    }
  }

  private static func isFast(_ m: PromptModel) -> Bool {
    switch m {
    case .grok47: return true  // xAI: current flagship; same "fastest" claim as former 4.5/4.6.
    case .claudeHaiku55: return true
    default: return false
    }
  }

  private static func isMini(_ m: PromptModel) -> Bool {
    switch m {
    case .openaiGPT5Mini: return true
    default: return false
    }
  }
}
