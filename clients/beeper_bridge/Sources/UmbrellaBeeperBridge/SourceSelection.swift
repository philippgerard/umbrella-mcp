import Foundation

public struct SelectedBeeperAccount: Equatable, Sendable {
    public let account: BeeperAccount
    public let network: SupportedNetwork
    public let accountLaneID: String
    public let sourceComplete: Bool
}

public enum SourceSelection {
    public static func accounts(_ accounts: [BeeperAccount]) -> [SelectedBeeperAccount] {
        let candidates = accounts.compactMap { account -> SelectedBeeperAccount? in
            guard account.status == "connected",
                  account.user.isSelf == true,
                  let network = SupportedNetwork.from(bridgeType: account.bridge.type),
                  BridgeValidation.boundedOpaqueSourceID(account.accountID) != nil,
                  BridgeValidation.boundedOpaqueSourceID(account.bridge.id) != nil,
                  BridgeValidation.boundedOpaqueSourceID(account.bridge.provider) != nil,
                  let lane = try? BridgeIdentity.accountLaneID(
                      bridgeType: account.bridge.type,
                      selfUserID: account.user.id
                  )
            else { return nil }

            return SelectedBeeperAccount(
                account: account,
                network: network,
                accountLaneID: lane,
                sourceComplete: true
            )
        }

        return Dictionary(grouping: candidates, by: \.accountLaneID)
            .values
            .compactMap { $0.count == 1 ? $0[0] : nil }
            .sorted { $0.accountLaneID < $1.accountLaneID }
    }

    public static func directPeer(
        chat: BeeperChat,
        account: BeeperAccount
    ) throws -> PeerProfile {
        guard chat.type == "single",
              chat.accountID == account.accountID,
              BridgeValidation.boundedOpaqueSourceID(chat.id) != nil,
              !chat.participants.hasMore,
              chat.participants.total == 2,
              chat.participants.items.count == chat.participants.total,
              chat.participants.items.allSatisfy({ participant in
                  participant.isPending != true && participant.isNetworkBot != true &&
                      BridgeValidation.boundedOpaqueSourceID(participant.id) != nil
              })
        else { throw BridgeFailure.ambiguousPeer }

        let participants = chat.participants.items
        guard participants[0].id != participants[1].id else {
            throw BridgeFailure.ambiguousPeer
        }

        let explicitlySelf = participants.indices.filter {
            participants[$0].isSelf == true
        }
        let selfIndex: Int
        if explicitlySelf.count == 1 {
            selfIndex = explicitlySelf[0]
            let peerIndex = selfIndex == 0 ? 1 : 0
            guard participants[peerIndex].id != account.user.id else {
                throw BridgeFailure.ambiguousPeer
            }
        } else if explicitlySelf.isEmpty {
            let selfByID = participants.indices.filter {
                participants[$0].id == account.user.id
            }
            guard selfByID.count == 1,
                  participants[selfByID[0]].isSelf != false
            else { throw BridgeFailure.ambiguousPeer }
            selfIndex = selfByID[0]
        } else {
            throw BridgeFailure.ambiguousPeer
        }

        let peerIndex = selfIndex == 0 ? 1 : 0
        let peer = participants[peerIndex]
        guard peer.isSelf != true, peer.id != participants[selfIndex].id else {
            throw BridgeFailure.ambiguousPeer
        }
        return try PeerProfile(participant: peer)
    }
}
