import Foundation

/// A separate privileged build; the ordinary developer-connection edition is unchanged.
enum PokiJailbreakBuild {
    #if POKI_JAILBREAK
    static let enabled = true
    #else
    static let enabled = false
    #endif

    static func setOwnerEnabled(_ enabled: Bool) {
        #if POKI_JAILBREAK
        (PKInProcess.shared() as? PKJailbreakInProcess)?.setOwnerEnabled(enabled)
        #endif
    }
}
