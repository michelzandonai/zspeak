import Foundation
import SystemConfiguration

/// Resolve o nome local do Mac sem disparar consultas DNS/mDNS reversas
/// (`Host.current().localizedName` pode bloquear a Main Thread em VPN/rede corporativa).
enum LocalDeviceName {
    nonisolated static let current: String = resolve()

    nonisolated static func resolve(
        computerNameProvider: () -> String? = { SCDynamicStoreCopyComputerName(nil, nil) as String? },
        hostNameProvider: () -> String = { ProcessInfo.processInfo.hostName }
    ) -> String {
        if let computerName = computerNameProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !computerName.isEmpty {
            return computerName
        }

        let rawHostName = hostNameProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawHostName.isEmpty {
            if rawHostName.lowercased().hasSuffix(".local") {
                let stripped = String(rawHostName.dropLast(".local".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty {
                    return stripped
                }
            }
            return rawHostName
        }

        return "Mac"
    }
}
