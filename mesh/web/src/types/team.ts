export type TeamRole = 'owner' | 'admin' | 'operator' | 'approver' | 'viewer'

export interface TeamSummary {
  id: string
  name: string
  slug: string
  myRole: TeamRole
  memberCount: number
  createdAtUnixMs: number
}

export interface TeamsListResponse {
  teams: TeamSummary[] | null
}

export interface CreateTeamRequest {
  name: string
  slug: string
}

export interface CreateTeamResponse {
  team: TeamSummary
}

export interface TeamMemberRecord {
  id: string
  teamId: string
  userId: string
  username: string
  role: TeamRole
  addedByUserId: string
  createdAtUnixMs: number
}

export interface TeamMembersResponse {
  members: TeamMemberRecord[] | null
}

export interface AddTeamMemberRequest {
  username: string
  role: TeamRole
}

export interface UpdateTeamMemberRoleRequest {
  role: TeamRole
}

export interface TeamAuditEntry {
  seq: number
  id: string
  teamId: string
  actorUserId: string
  actorUsername: string
  action: string
  targetType: string
  targetId: string
  summaryRedacted: string
  prevHash: string
  entryHash: string
  createdAtUnixMs: number
}

export interface TeamAuditQuery {
  action?: string
  actor?: string
  beforeSeq?: number
  limit?: number
}

export interface TeamAuditResponse {
  entries: TeamAuditEntry[] | null
  nextBeforeSeq: number
}

export interface AuditChainVerification {
  teamId: string
  valid: boolean
  checkedCount: number
  headSeq: number
  headHash: string
  firstBrokenSeq: number
  error: string
}

export type ConnectorProvider = 'slack' | 'linear'

export interface ConnectorStatus {
  provider: ConnectorProvider | string
  configured: boolean
  teamId: string
  lastEventAtUnixMs: number
  lastStatus: string
}

export interface TeamConnectorsResponse {
  connectors: ConnectorStatus[] | null
}

export interface RotateConnectorSecretRequest {
  signingSecret: string
}

export interface RotateConnectorSecretResponse {
  provider: string
  configured: boolean
}

export interface RelayRegionInfo {
  id: string
  regionCode: string
  displayName: string
  endpointUrl: string
  udpRelayHost: string
  udpRelayPort: number
  weight: number
  healthy: boolean
  activeSessions: number
  rttMsHint: number
  updatedAtUnixMs: number
}

export interface RelayRegionsResponse {
  relays: RelayRegionInfo[] | null
}

export interface CreateRelayRegionRequest {
  regionCode: string
  displayName: string
  endpointUrl: string
  udpRelayHost?: string
  udpRelayPort?: number
  weight: number
  healthy?: boolean
  rttMsHint?: number
}

export type LicenseTier = 'free_personal' | 'team' | 'enterprise'

export type LicenseState =
  | 'free_default'
  | 'active'
  | 'expired_grace'
  | 'expired_capped'
  | 'invalid'

export interface LicenseStatus {
  configured: boolean
  valid: boolean
  state: LicenseState | string
  tier: LicenseTier | string
  licenseId?: string
  subject?: string
  licensedMaxNodes: number
  effectiveMaxNodes: number
  activeNodes: number
  remainingNodes: number
  issuedAtUnix?: number
  expiresAtUnix?: number
  graceActive: boolean
  graceEndsAtUnix?: number
  graceDaysRemaining?: number
  features?: string[]
  warning?: string
  error?: string
}

export type ShareCollabMode = 'readonly_spectate' | 'collab_approve'

export interface ShareCollabPolicy {
  shareId: string
  mode: ShareCollabMode
  allowApprovalTierA: boolean
  allowApprovalTierB: boolean
  allowApprovalTierC: boolean
  updatedAtUnixMs: number
}
