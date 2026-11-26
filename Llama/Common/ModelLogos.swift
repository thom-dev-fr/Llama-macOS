import Foundation

/// Maps a model family or brand name to a logo asset in
/// `Assets.xcassets/ModelLogos`. Without a curated catalog the brand is
/// inferred by keyword — the single table here serves both the installed rows
/// (matched on the name parsed from the id) and the Discover rows (matched on the
/// catalog's brand field), so the two can't drift apart.
enum ModelLogos {
  /// Keyword → logo asset. Several Mistral lines share one mark; GLM is z.ai's;
  /// Nemotron is NVIDIA's; Laguna is Poolside's; Clef is Cloudflare's; LFM is Liquid AI's; Muse is Meta's;
  /// Inkling is Thinking Machines'; Granite is IBM's; Bonsai is PrismML's; Command and Aya are Cohere's. Order only
  /// matters where keywords overlap (none do). Aya is matched by line, not bare "aya", which "laya" contains.
  private static let brands: [(keyword: String, asset: String)] = [
    ("qwen", "qwen"),
    ("gemma", "gemma"),
    ("openai", "gpt"),
    ("gpt", "gpt"),
    ("mistral", "mistral"),
    ("ministral", "mistral"),
    ("devstral", "mistral"),
    ("magistral", "mistral"),
    ("voxtral", "mistral"),
    ("pixtral", "mistral"),
    ("codestral", "mistral"),
    ("mixtral", "mistral"),
    ("glm", "z"),
    ("nemotron", "nvidia"),
    ("nvidia", "nvidia"),
    ("laguna", "poolside"),
    ("deepseek", "deepseek"),
    ("clef", "cloudflare"),
    ("cloudflare", "cloudflare"),
    ("lfm", "liquid"),
    ("liquid", "liquid"),
    ("muse", "meta"),
    ("meta", "meta"),
    ("inkling", "inkling"),
    ("thinking machines", "inkling"),
    ("granite", "ibm"),
    ("ibm", "ibm"),
    ("bonsai", "prismml"),
    ("prismml", "prismml"),
    ("command-a", "cohere"),
    ("command-r", "cohere"),
    ("tiny-aya", "cohere"),
    ("aya-expanse", "cohere"),
    ("aya-vision", "cohere"),
    ("aya-23", "cohere"),
    ("aya-101", "cohere"),
    ("cohere", "cohere"),
  ]

  /// Returns the asset name (e.g. "ModelLogos/qwen") for a family/brand name,
  /// or nil when no keyword matches — callers fall back to a generic symbol.
  static func asset(matching name: String) -> String? {
    let haystack = name.lowercased()
    guard let asset = brands.first(where: { haystack.contains($0.keyword) })?.asset
    else { return nil }
    return "ModelLogos/\(asset)"
  }
}
