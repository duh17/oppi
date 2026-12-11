import Foundation

/// Integrity verification target for a downloaded Cohere snapshot file.
enum CohereFileChecksum: Equatable, Sendable {
    /// Lowercase hex SHA-256 of the raw file bytes (Hugging Face LFS object ID).
    case sha256(String)
    /// Lowercase hex git blob SHA-1: `SHA1("blob <byte-count>\0" + bytes)`.
    case gitBlobSHA1(String)
}

/// One pinned file inside a Hugging Face model snapshot.
struct CohereModelFile: Equatable, Sendable {
    let name: String
    let expectedBytes: Int64
    let checksum: CohereFileChecksum
    /// True for the bf16 weights file deleted after successful conversion.
    let isWeightsFile: Bool
}

/// Static specification of an on-device Cohere dictation model.
struct CohereModelSpec: Equatable, Sendable {
    let id: String
    /// The name Settings shows on the row: the model and its weights' bit width ("Cohere Nano · 8-bit").
    let displayName: String
    /// The family name used in footer prose ("Cohere Nano"), without the bit-width suffix.
    let familyName: String
    let repository: String
    let repositorySlug: String
    let revision: String
    let modelCardURL: URL
    /// Measured peak runtime footprint used for the 1.5x memory headroom gate.
    /// Set from Mac measurement until device measurement replaces it.
    let measuredPeakBytes: Int
    /// Device RAM fence (~6 GB class). Real devices report slightly below 6 GiB,
    /// while 4 GB devices report <= 4.1 GB.
    let minimumPhysicalMemoryBytes: UInt64
    /// Minimum free disk capacity required before starting a download (download + converted coexist).
    let requiredFreeSpaceBytes: Int64
    /// Expected on-disk footprint after conversion and bf16 deletion (shown before download).
    let expectedConvertedBytes: Int64
    let files: [CohereModelFile]

    /// Minimum free disk capacity required right before converting an already-downloaded snapshot.
    var requiredConversionFreeSpaceBytes: Int64 {
        expectedConvertedBytes + 100_000_000
    }

    var totalDownloadBytes: Int64 {
        files.reduce(0) { $0 + $1.expectedBytes }
    }

    /// `displayName` as VoiceOver says it ("Cohere Nano 8-bit"), without the separator dot.
    var spokenName: String {
        displayName.replacingOccurrences(of: " · ", with: " ")
    }

    /// Canonical Hugging Face resolve URL for a pinned snapshot file.
    func downloadURL(for file: CohereModelFile) -> URL {
        guard let url = URL(
            string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.name)"
        ) else {
            preconditionFailure("Invalid Cohere model file URL for \(file.name)")
        }
        return url
    }

    /// Persistent storage directory: `Application Support/Models/<repoSlug>/<rev>/`.
    func defaultStorageDirectory(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(repositorySlug, isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
    }

    static var nano: Self { CohereModelCatalog.nano }
}

/// Pinned Cohere model definitions, hardware/locale eligibility, and memory gates.
enum CohereModelCatalog {
    /// Languages supported by Cohere Transcribe 2 Nano.
    /// Chinese is Simplified only (`zh-Hant` and `yue` are excluded).
    static let supportedLanguageCodes: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]

    /// Traditional Chinese regions excluded when no explicit `Hans` script is set.
    private static let traditionalChineseRegions: Set<String> = ["TW", "HK", "MO"]

    /// Derived, not yet measured on a device. The 16-bit model's higher device peak, 1.165 GB on iPad
    /// mini A17 Pro (iPad19,1, iOS 27.3, before live text; 1.087 GB on iPhone 16 Pro), minus the drop
    /// the 8-bit model measured on the Mac mini: peak phys_footprint 361.96 MB lower in a live run
    /// (1,139.6 vs 777.7 MB) and 363.2 MB lower on a 30 s take (1,105.6 vs 742.4 MB), taking the
    /// smaller drop; plus the word timer live text loads with the model (51.3 MiB fp32 timing heads
    /// and 1.3 MiB capture scratch, 55.2 MB). 1.165 GB - 362.0 MB + 55.2 MB = 858.2 MB, rounded up.
    static let nanoMeasuredPeakBytes = 860_000_000

    /// Cohere Transcribe 2 Nano, converted with per-row int8 encoder and decoder weights: the only
    /// on-device model offered.
    static let nano: CohereModelSpec = {
        guard let modelCardURL = URL(string: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano") else {
            preconditionFailure("Invalid Cohere Nano model card URL")
        }
        return CohereModelSpec(
            id: "cohere-transcribe-2.0-nano",
            displayName: "Cohere Nano · 8-bit",
            familyName: "Cohere Nano",
            repository: "CohereLabs/cohere-transcribe-2.0-nano",
            repositorySlug: "cohere-transcribe-2.0-nano",
            revision: "5c711e69110b7a9759876fe2e1ad4d831ab7bdc8",
            modelCardURL: modelCardURL,
            measuredPeakBytes: nanoMeasuredPeakBytes,
            minimumPhysicalMemoryBytes: 5_500_000_000,
            requiredFreeSpaceBytes: 1_600_000_000,
            expectedConvertedBytes: 548_459_280,
            files: [
                CohereModelFile(
                    name: "config.json",
                    expectedBytes: 1_936,
                    checksum: .gitBlobSHA1("ed1cfecb6d0c82285e3c34eff01438c7fd34f3f2"),
                    isWeightsFile: false
                ),
                CohereModelFile(
                    name: "generation_config.json",
                    expectedBytes: 250,
                    checksum: .gitBlobSHA1("42c2b9b1b90418714b53765425d19b6ebef69ede"),
                    isWeightsFile: false
                ),
                CohereModelFile(
                    name: "processor_config.json",
                    expectedBytes: 1_187,
                    checksum: .gitBlobSHA1("4a1748576c0244f653a3ca291a5f387b19f66460"),
                    isWeightsFile: false
                ),
                CohereModelFile(
                    name: "tokenizer_config.json",
                    expectedBytes: 4_238,
                    checksum: .gitBlobSHA1("fe9d73ee297dc8a7f1e8eb8b41d5c123ddfcc838"),
                    isWeightsFile: false
                ),
                CohereModelFile(
                    name: "tokenizer.json",
                    expectedBytes: 1_816_684,
                    checksum: .gitBlobSHA1("16371a71ddd4380f565fff11ee3faed9a746fc43"),
                    isWeightsFile: false
                ),
                CohereModelFile(
                    name: "alignment_tokenizer/tokenizer.json",
                    expectedBytes: 1_639_617,
                    checksum: .gitBlobSHA1("6945f556ff731cf5188098aaefa083aac70f6ad3"),
                    isWeightsFile: false
                ),
                CohereModelFile(
                    name: "alignment_tokenizer/tokenizer_config.json",
                    expectedBytes: 269,
                    checksum: .gitBlobSHA1("01ee1ee7e4ef6e812a7b5cc8e14b72a440db3a8e"),
                    isWeightsFile: false
                ),
                CohereModelFile(
                    name: "model.safetensors",
                    expectedBytes: 912_147_414,
                    checksum: .sha256("4b59b6cec716eb988ac7e2e519293d42c5ddd6c615f58914849508f6d2bedc14"),
                    isWeightsFile: true
                ),
            ]
        )
    }()

    /// Required `os_proc_available_memory()` headroom at model load (1.5x peak).
    static func requiredAvailableMemoryBytes(for spec: CohereModelSpec = .nano) -> Int {
        Int(Double(spec.measuredPeakBytes) * 1.5)
    }

    /// Whether the device hardware meets Metal 4 and memory class requirements.
    static func isDeviceSupported(
        support: (metal4: Bool, physicalMemory: UInt64),
        spec: CohereModelSpec = .nano
    ) -> Bool {
        support.metal4 && support.physicalMemory >= spec.minimumPhysicalMemoryBytes
    }

    /// Returns the Cohere ISO-639-1 language code for `locale`, or nil if unsupported.
    ///
    /// Supports `ar de el en es fr it ja ko nl pl pt vi zh`; excludes `yue`
    /// (Cantonese) and Traditional Chinese (`zh-Hant`, `zh-TW`, `zh-HK`, `zh-MO`).
    static func cohereLanguageCode(for locale: Locale) -> String? {
        let components = Locale.Components(identifier: locale.identifier)
        let languageCode = (components.languageComponents.languageCode?.identifier
            ?? locale.language.languageCode?.identifier)?
            .lowercased()
        guard let languageCode, supportedLanguageCodes.contains(languageCode) else {
            return nil
        }

        if languageCode == "zh" {
            let script = (components.languageComponents.script?.identifier
                ?? locale.language.script?.identifier)?
                .lowercased()
            if script == "hant" {
                return nil
            }
            if script == "hans" {
                return "zh"
            }
            // No explicit script: reject Traditional Chinese regions (TW/HK/MO).
            let region = (components.languageComponents.region?.identifier
                ?? locale.region?.identifier)?
                .uppercased()
            if let region, traditionalChineseRegions.contains(region) {
                return nil
            }
            // Defensive check on raw BCP-47 tokens in case a caller passed a non-canonical tag.
            let tokens = locale.identifier
                .lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
            if tokens.contains("hant") {
                return nil
            }
        }

        return languageCode
    }

    /// True when Cohere Transcribe 2 Nano supports dictating in `locale`.
    static func supports(locale: Locale) -> Bool {
        cohereLanguageCode(for: locale) != nil
    }
}
