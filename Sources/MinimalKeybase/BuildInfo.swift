import Foundation

/// Fixed metadata from this app's signed bundle, never the current checkout.
enum BuildInfo {
    static var displayVersion: String {
        displayVersion(info: Bundle.main.infoDictionary ?? [:])
    }

    static func displayVersion(info: [String: Any]) -> String {
        let version: String
        if let candidate = info["CFBundleShortVersionString"] as? String,
           candidate.range(of: #"\A[0-9]{1,3}(\.[0-9]{1,3}){1,2}\z"#, options: .regularExpression) != nil {
            version = candidate
        } else {
            version = "Development build"
        }
        guard let revision = info["KeybaseMinimalSourceRevision"] as? String,
              revision.range(of: #"\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z"#, options: .regularExpression) != nil,
              let state = info["KeybaseMinimalSourceState"] as? String,
              state == "clean" || state == "modified" else {
            return "\(version) (revision unavailable)"
        }
        let modified = state == "modified" ? ", modified source" : ""
        return "\(version) (\(revision.prefix(12))\(modified))"
    }
}
