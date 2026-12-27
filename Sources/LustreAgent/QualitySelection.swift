import Foundation
import LustreCore

extension ProviderResolution {
    /// Labels the app shows for "the main file" when it does not know the provider's own label.
    private static let genericLabels: Set<String> = ["MP4", "M4V", "MOV", "WEBM", "MKV", "HLS", "VIDEO", "STREAM"]

    /// Finds the quality a job asked for. A page can list different qualities each time it is
    /// resolved, so the stable selector is tried first, then the label.
    func quality(matching selector: StableQualitySelector?, preferredLabel: String?) -> ResolvedQuality? {
        func labelled(_ label: String, in candidates: [ResolvedQuality]) -> ResolvedQuality? {
            candidates.first { $0.label.caseInsensitiveCompare(label) == .orderedSame }
        }
        if let selector, selector.provider == provider {
            let candidates = qualities.filter {
                $0.mediaKind == selector.mediaKind && (selector.formatSelector == nil || $0.formatSelector == selector.formatSelector)
            }
            if let match = preferredLabel.flatMap({ labelled($0, in: candidates) }) ?? candidates.first { return match }
        }
        guard let label = preferredLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return qualities.first }
        if let exact = labelled(label, in: qualities) { return exact }
        // Providers write "720p MP4" where the app only stored "MP4".
        let generic = label.uppercased()
        guard Self.genericLabels.contains(generic) else { return nil }
        return qualities.first { $0.label.uppercased().split(separator: " ").contains { $0 == generic } }
    }

    func titled(_ title: String?) -> ProviderResolution {
        ProviderResolution(
            sourcePageURL: sourcePageURL, provider: provider, title: title,
            thumbnailURL: thumbnailURL, qualities: qualities, trace: trace
        )
    }
}
