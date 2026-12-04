import Foundation

// A model's short name and its provider's key, logo asset and monogram, read from a model id.

// MARK: - Model labels

/// Shorten model names for display.
/// `anthropic/claude-sonnet-4-6-20250514` → `sonnet-4-6`
func displayModelName(_ model: String) -> String {
    cleanedModelDisplayName(from: model)
}

/// The provider part of a model id (`anthropic/claude-sonnet-4-6` → `anthropic`), or nil when the
/// id names none.
func modelProviderKey(_ model: String?) -> String? {
    normalizedProviderKey(from: model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
}

func providerLogoAssetName(_ provider: String?) -> String? {
    guard let provider = normalizedProviderKey(provider), !provider.isEmpty else {
        return nil
    }

    let canonical = canonicalProviderBrandKey(provider)
    guard providersWithLogoAsset.contains(canonical) else {
        return nil
    }
    return "provider-\(canonical)"
}

func providerMonogram(_ provider: String?) -> String {
    guard let provider = normalizedProviderKey(provider), !provider.isEmpty else {
        return "?"
    }

    switch canonicalProviderBrandKey(provider) {
    case "anthropic": return "A"
    case "openai", "azure": return "O"
    case "google", "google-vertex": return "G"
    case "deepseek", "ds4": return "D"
    case "openrouter": return "R"
    case "amazon-bedrock": return "B"
    case "mistral", "minimax": return "M"
    case "xai": return "X"
    case "zai": return "Z"
    case "github-copilot", "cerebras": return "C"
    case "groq": return "Q"
    case "huggingface": return "H"
    case "kimi-coding": return "K"
    case "qwen": return "Q"
    case "vercel-ai-gateway": return "V"
    case "lmstudio": return "L"
    case "omlx", "ollama", "opencode": return "O"
    default:
        return provider.first.map { String($0).uppercased() } ?? "?"
    }
}

// MARK: - Model identity parsing

private func cleanedModelDisplayName(from model: String) -> String {
    let raw = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return "unknown" }

    let last = String(raw.split(separator: "/").last ?? Substring(raw))
    let withoutClaudePrefix = last.replacingOccurrences(of: "claude-", with: "")
    let parts = withoutClaudePrefix.split(separator: "-")

    if let tail = parts.last, isReleaseTimestamp(String(tail)) {
        let cleaned = parts.dropLast().joined(separator: "-")
        return cleaned.isEmpty ? withoutClaudePrefix : cleaned
    }

    return withoutClaudePrefix
}

private func normalizedProviderKey(from model: String) -> String? {
    let parts = model.split(separator: "/", maxSplits: 1)
    guard parts.count >= 2 else { return nil }
    return normalizedProviderKey(String(parts[0]))
}

/// A trailing all-digit run of 8 or more is a release timestamp, not a version.
private func isReleaseTimestamp(_ token: String) -> Bool {
    token.count >= 8 && token.allSatisfy(\.isNumber)
}

private let providersWithLogoAsset: Set<String> = [
    "anthropic",
    "cerebras",
    "cursor",
    "deepseek",
    "ds4",
    "fireworks",
    "github-copilot",
    "google",
    "huggingface",
    "kimi-coding",
    "lmstudio",
    "meta",
    "minimax",
    "mistral",
    "mlx-serve",
    "ollama",
    "omlx",
    "openai",
    "opencode",
    "openrouter",
    "qwen",
    "vercel-ai-gateway",
    "xai",
    "zai",
]
