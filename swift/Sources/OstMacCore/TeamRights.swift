// TeamRights.swift — who may edit / delete a team's channels (CHANMENU).
//
// Teams lets owners always, and members only while the team's
// memberSettings allow it (allowCreateUpdateChannels for edit,
// allowDeleteChannels for delete). The General channel can never be
// deleted or archived. Anything unknown (a failed read) is denied:
// a refusal is safer than an action the user may not really have,
// and Teams itself re-decides server-side anyway. Private/shared
// channels are owner-only regardless of the team settings (team
// member settings do not apply inside them).
import Foundation

/// One team's member permissions and General channel id. `nil` fields
/// are unknown (the read failed or the tenant omitted them).
public struct TeamMemberSettings: Codable, Sendable, Equatable {
    public var allowDeleteChannels: Bool?
    public var allowCreateUpdateChannels: Bool?
    public var primaryChannelId: String?

    enum CodingKeys: String, CodingKey {
        case allowDeleteChannels = "allow_delete_channels"
        case allowCreateUpdateChannels = "allow_create_update_channels"
        case primaryChannelId = "primary_channel_id"
    }

    public init(allowDeleteChannels: Bool? = nil, allowCreateUpdateChannels: Bool? = nil,
                primaryChannelId: String? = nil) {
        self.allowDeleteChannels = allowDeleteChannels
        self.allowCreateUpdateChannels = allowCreateUpdateChannels
        self.primaryChannelId = primaryChannelId
    }
}

/// A channel write the menu can offer.
public enum ChannelAction: Sendable {
    case edit, delete, archive
}

/// Result of the permission check: enabled, or disabled with the reason
/// shown in the menu.
public enum ChannelPermission: Equatable, Sendable {
    case allowed
    case denied(String)

    public var isAllowed: Bool { self == .allowed }
    public var reason: String? {
        if case .denied(let why) = self { why } else { nil }
    }
}

public enum ChannelRights {
    /// The General channel's usual name; the fallback when the team's
    /// primary channel id could not be read.
    public static let generalName = "General"

    /// Pure gate. `isOwner` nil = ownership unknown; `settings` nil =
    /// member settings unknown. Unknown owner or unknown settings
    /// deny (fail closed). `isPrivateOrShared` marks private/shared
    /// channels, where only owners may act regardless of settings.
    public static func evaluate(
        _ action: ChannelAction, isGeneral: Bool, isOwner: Bool?, settings: TeamMemberSettings?,
        isPrivateOrShared: Bool = false
    ) -> ChannelPermission {
        if action == .delete, isGeneral {
            return .denied("The General channel can't be deleted.")
        }
        if action == .archive, isGeneral {
            return .denied("The General channel can't be archived.")
        }
        if isPrivateOrShared {
            guard isOwner == true else { return .denied(privateSharedReason(action)) }
            return .allowed
        }
        guard let isOwner else { return .denied(unknownReason(action)) }
        if isOwner { return .allowed }
        switch action {
        case .delete:
            guard settings?.allowDeleteChannels == true else {
                return .denied("Only team owners can delete channels in this team.")
            }
        case .edit:
            guard settings?.allowCreateUpdateChannels == true else {
                return .denied("Only team owners can edit channels in this team.")
            }
        case .archive:
            return .denied("Only team owners can archive channels in this team.")
        }
        return .allowed
    }

    /// Refusal for a non-owner (or unknown owner) on a private/shared
    /// channel: only owners may act there.
    public static func privateSharedReason(_ action: ChannelAction) -> String {
        switch action {
        case .delete: return "Only team owners can delete private or shared channels."
        case .edit: return "Only team owners can edit private or shared channels."
        case .archive: return "Only team owners can archive private or shared channels."
        }
    }

    /// Refusal when ownership (or the settings it would consult) could
    /// not be read: fail closed.
    public static func unknownReason(_ action: ChannelAction) -> String {
        switch action {
        case .delete: return "Couldn't confirm team ownership, so this channel can't be deleted."
        case .edit: return "Couldn't confirm team ownership, so this channel can't be edited."
        case .archive: return "Couldn't confirm team ownership, so this channel can't be archived."
        }
    }

    /// Whether `channel` is the team's General channel: the primary id
    /// when known, else the name.
    public static func isGeneral(_ channel: TeamChannel, primaryID: String?) -> Bool {
        if let primaryID, !primaryID.isEmpty { return channel.channelId == primaryID }
        return channel.name.caseInsensitiveCompare(generalName) == .orderedSame
    }

    /// Tree order: General first in each team, the rest keep server
    /// order (stable). `primary` maps teamID → General channel id.
    public static func generalFirst(_ teams: [TeamItem], primary: [String: String] = [:]) -> [TeamItem] {
        teams.map { team in
            let general = team.channels.filter { isGeneral($0, primaryID: primary[team.teamId]) }
            guard !general.isEmpty,
                  let first = team.channels.first, !general.contains(where: { $0.channelId == first.channelId })
            else { return team }
            let rest = team.channels.filter { c in !general.contains { $0.channelId == c.channelId } }
            return team.withChannels(general + rest)
        }
    }
}
