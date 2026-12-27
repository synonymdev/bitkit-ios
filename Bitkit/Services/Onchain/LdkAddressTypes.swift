import Foundation
import LDKNode

/// The address types ldk-node monitors, which follow the on-chain wallet's: it pays closed channels to its own addresses.
final class LdkAddressTypes: OnchainAddressTypeWallet, @unchecked Sendable {
    static let shared = LdkAddressTypes(lightning: .shared)

    private let lightning: LightningService

    init(lightning: LightningService) {
        self.lightning = lightning
    }

    func monitoredAddressTypes() async throws -> [AddressType] {
        lightning.listMonitoredAddressTypes().map(AddressType.init(ldk:))
    }

    func setPrimaryAddressType(_ type: AddressType) async throws {
        try await lightning.setPrimaryAddressType(type.ldk)
    }

    func addMonitoredAddressType(_ type: AddressType) async throws {
        try await lightning.addAddressTypeToMonitor(type.ldk)
    }

    func removeMonitoredAddressType(_ type: AddressType) async throws {
        try await lightning.removeAddressTypeFromMonitor(type.ldk)
    }
}
