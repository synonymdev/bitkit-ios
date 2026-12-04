@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class LightningServiceConfigTests: XCTestCase {
    func testNodeConfigLoadsNoPaykitServerAccountAtBuild() {
        XCTAssertTrue(LightningService.nodeConfig(walletIndex: 0).onchainWalletAccounts.isEmpty)
    }

    func testAccountLoadRetriesATransientFailureThenSyncs() async {
        var attempts = 0
        var syncs = 0

        await LightningService.loadWatchOnlyAccounts(
            isCurrent: { true },
            reconcile: {
                attempts += 1
                if attempts == 1 {
                    throw NodeError.PersistenceFailed(message: "vss write failed")
                }
            },
            sync: { syncs += 1 },
            retryDelay: .zero
        )

        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(syncs, 1)
    }

    func testAccountLoadSyncsWithoutRetryWhenTheNodeRejectsAnAccount() async {
        var attempts = 0
        var syncs = 0

        await LightningService.loadWatchOnlyAccounts(
            isCurrent: { true },
            reconcile: {
                attempts += 1
                throw AppError(error: NodeError.InvalidSeedBytes(message: "xpub mismatch"))
            },
            sync: { syncs += 1 },
            retryDelay: .zero
        )

        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(syncs, 1)
    }

    func testAccountLoadStopsOnceTheNodeIsReplaced() async {
        var attempts = 0

        await LightningService.loadWatchOnlyAccounts(
            isCurrent: { attempts < 2 },
            reconcile: {
                attempts += 1
                throw NodeError.PersistenceFailed(message: "vss write failed")
            },
            sync: { XCTFail("Expected no sync") },
            retryDelay: .zero
        )

        XCTAssertEqual(attempts, 2)
    }

    func testAccountLoadSkipsTheSyncOnceTheNodeIsReplacedDuringTheLoad() async {
        var isCurrent = true

        await LightningService.loadWatchOnlyAccounts(
            isCurrent: { isCurrent },
            reconcile: { isCurrent = false },
            sync: { XCTFail("Expected no sync") },
            retryDelay: .zero
        )
    }

    func testAccountLoadReportsATransientFailureAheadOfARejectedAccount() {
        let rejected = NodeError.InvalidSeedBytes(message: "xpub mismatch")
        let transient = NodeError.PersistenceFailed(message: "vss write failed")

        let failure = LightningService.watchOnlyAccountLoadFailure([rejected, transient])

        XCTAssertFalse(failure.map(LightningService.isRejectedPaykitServerAccount) ?? true)
    }

    func testNodeConfigTrustsNoPeer() {
        let config = LightningService.nodeConfig(walletIndex: 0)

        XCTAssertTrue(config.trustedPeers0conf.isEmpty)
        XCTAssertEqual(config.anchorChannelsConfig?.trustedPeersNoReserve, [])
        XCTAssertEqual(config.anchorChannelsConfig?.perChannelReserveSats, 1)
    }

    func testIdlePeersAreStoredPeersWithNoChannelAndNoClaimableBalance() {
        let channel = ChannelDetails.mock()
        let peers = [
            peer("idle"),
            peer(channel.counterpartyNodeId),
            peer("withClaim"),
            peer("notStored", isPersisted: false),
        ]
        let claims: [LightningBalance] = [
            .claimableAwaitingConfirmations(
                channelId: "closed",
                counterpartyNodeId: "withClaim",
                amountSatoshis: 1000,
                confirmationHeight: 100,
                source: .holderForceClosed
            ),
        ]

        let idle = LightningService.idlePeerIds(peers: peers, channels: [channel], lightningBalances: claims, pendingSweeps: [])

        XCTAssertEqual(idle, ["idle"])
    }

    func testNoPeerIsIdleWhileAClosedChannelAwaitsItsSweep() {
        let sweeps: [PendingSweepBalance] = [.pendingBroadcast(channelId: "closed", amountSatoshis: 1000)]

        let idle = LightningService.idlePeerIds(peers: [peer("idle")], channels: [], lightningBalances: [], pendingSweeps: sweeps)

        XCTAssertTrue(idle.isEmpty)
    }

    func testAChannelPeerListedAtAnotherAddressHasMoved() {
        let channel = ChannelDetails.mock()
        let nodeId = channel.counterpartyNodeId

        let bare = ILspNode(alias: "", pubkey: nodeId, connectionStrings: ["10.0.0.2:9735"], readonly: nil)

        let moved = LightningService.movedPeers(peers: [peer(nodeId)], channels: [channel], lspNodes: [bare])

        XCTAssertEqual(moved, [LnPeer(nodeId: nodeId, host: "10.0.0.2", port: 9735)])
    }

    func testPeersWithoutAChannelOrAtTheListedAddressHaveNotMoved() {
        let channel = ChannelDetails.mock()
        let nodeId = channel.counterpartyNodeId

        let moved = LightningService.movedPeers(
            peers: [peer(nodeId), peer("noChannel")],
            channels: [channel],
            lspNodes: [lspNode(nodeId, "127.0.0.1:9735"), lspNode("noChannel", "10.0.0.2:9735")]
        )
        let notStored = LightningService.movedPeers(
            peers: [peer(nodeId, isPersisted: false)], channels: [channel], lspNodes: [lspNode(nodeId, "10.0.0.2:9735")]
        )

        XCTAssertTrue(moved.isEmpty)
        XCTAssertTrue(notStored.isEmpty)
    }

    private func lspNode(_ pubkey: String, _ address: String) -> ILspNode {
        ILspNode(alias: "", pubkey: pubkey, connectionStrings: ["\(pubkey)@\(address)"], readonly: nil)
    }

    private func peer(_ nodeId: String, isPersisted: Bool = true) -> PeerDetails {
        PeerDetails(nodeId: nodeId, address: "127.0.0.1:9735", isPersisted: isPersisted, isConnected: true)
    }
}
