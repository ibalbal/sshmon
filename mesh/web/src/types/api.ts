export type UserRole = 'admin' | 'user'

export type NATType =
  | 'unknown'
  | 'public_or_ipv6'
  | 'easy_cone'
  | 'sequential_symmetric'
  | 'hard_symmetric'

export type SubnetMode = 'none' | 'lan_auto' | 'custom_list'

export type LinkType = 'disconnected' | 'direct' | 'relay'

export interface UserInfo {
  id: string
  username: string
  role: UserRole | string
  disabled: boolean
  maxNodes: number
  relayKbpsCap: number
  totpEnabled?: boolean
  passkeyCount?: number
  requireNodeApproval?: boolean
  createdAt: string
}

export interface PasskeyInfo {
  id: string
  name: string
  credentialId: string
  aaguid?: string
  transports?: string[]
  backupEligible?: boolean
  backupState?: boolean
  lastUsedAt?: string | null
  lastUsedIP?: string
  createdAt: string
}

export interface PasskeysListResponse {
  passkeys: PasskeyInfo[] | null
}

export interface PasskeyChallengeResponse {
  challengeId: string
  publicKey: Record<string, unknown>
}

export interface AuthRequest {
  username: string
  password: string
  totpCode?: string
}

export interface AuthResponse {
  accessToken: string
  refreshToken: string
  expiresAt: number
  serverPublicKey: string
  user: UserInfo
}

export interface TOTPSetupResponse {
  secret: string
  otpauthUrl: string
  account: string
  issuer: string
}

export interface TOTPEnableResponse {
  ok: boolean
  recoveryCodes: string[]
}

export interface ChangePasswordRequest {
  currentPassword: string
  newPassword: string
}

export interface ChangePasswordResponse {
  ok: boolean
  accessToken?: string
  refreshToken?: string
  expiresAt?: number
  serverPublicKey?: string
  user?: UserInfo
}

export interface SubnetPolicy {
  mode: SubnetMode
  allowedRules?: string[]
}

export interface NodeSelfPolicy {
  allowHostMetrics: boolean
  allowHostPTY: boolean
  allowHostSSH?: boolean
  hostSSHPort?: number
  hostSSHUser?: string
  actAsConnector: boolean
  subnetPolicy: SubnetPolicy
}

export interface CandidateEndpoint {
  addr: string
  kind: string
  stride: number
}

export interface NodeInfo {
  id: string
  ownerUserId: string
  ownerUsername: string
  name: string
  hostname: string
  osType: string
  version: string
  publicKey: string
  keyFingerprint?: string
  keyVerified?: boolean
  pendingApproval?: boolean
  natType: NATType
  online: boolean
  endpoints?: CandidateEndpoint[]
  lanSubnets?: string[]
  allowHostMetrics: boolean
  allowHostPTY: boolean
  allowHostSSH?: boolean
  hostSSHPort?: number
  hostSSHUser?: string
  actAsConnector: boolean
  subnetPolicy: SubnetPolicy
  isSharedWithMe?: boolean
  grantId?: string
  grantTicket?: string
  lastSeenAt: string
  createdAt: string
}

export interface NodesListResponse {
  nodes: NodeInfo[] | null
}

export interface CreateShareRequest {
  nodeId: string
  note: string
  allowHostMetrics: boolean
  allowHostPTY: boolean
  allowHostSSH?: boolean
  hostSSHPort?: number
  subnetPolicy: SubnetPolicy
  maxUses: number
  maxSessions: number
  expiresInSeconds: number
}

export interface ShareCodeInfo {
  id: string
  code: string
  shareUrl: string
  nodeId: string
  nodeName: string
  ownerUserId: string
  ownerUsername: string
  note: string
  allowHostMetrics: boolean
  allowHostPTY: boolean
  allowHostSSH?: boolean
  hostSSHPort?: number
  subnetPolicy: SubnetPolicy
  maxUses: number
  usedCount: number
  maxSessions: number
  expiresAt?: string | null
  revokedAt?: string | null
  createdAt: string
}

export interface RedeemShareRequest {
  code: string
}

export interface ShareGrantInfo {
  id: string
  shareCodeId: string
  code: string
  nodeId: string
  nodeName: string
  ownerUserId: string
  ownerUsername: string
  granteeUserId: string
  granteeUsername: string
  allowHostMetrics: boolean
  allowHostPTY: boolean
  allowHostSSH?: boolean
  hostSSHPort?: number
  subnetPolicy: SubnetPolicy
  maxSessions: number
  usedSessions: number
  expiresAt?: string | null
  revokedAt?: string | null
  grantTicket?: string
  createdAt: string
}

export interface SharesListResponse {
  created: ShareCodeInfo[] | null
  grantsGiven: ShareGrantInfo[] | null
  grantsReceived: ShareGrantInfo[] | null
}

export type APNsEnvironment = 'production' | 'sandbox'

export interface ServerSettings {
  allowOpenRegistration: boolean
  defaultMaxNodes: number
  defaultRelayKbpsCap: number
  publicServerUrl: string
  stunPort1: number
  stunPort2: number
  apnsEnabled: boolean
  apnsTeamId: string
  apnsKeyId: string
  apnsBundleId: string
  apnsEnvironment: APNsEnvironment | string
  apnsPrivateKey?: string
  apnsKeyConfigured: boolean
}

export interface DashboardStats {
  totalUsers: number
  totalNodes: number
  onlineNodes: number
  activeShareCodes: number
  activeGrants: number
  activeRelaySessions: number
  relayBytesForwarded: number
  natDistribution: Record<string, number> | null
}

export interface AdminUsersListResponse {
  users: UserInfo[] | null
}

export interface AdminCreateUserRequest {
  username: string
  password: string
  role: UserRole
  maxNodes: number
  relayKbpsCap: number
}

export interface AdminUpdateUserRequest {
  disabled: boolean
  role: string
  maxNodes: number
  relayKbpsCap: number
  newPassword?: string
}

export interface AdminSharesListResponse {
  shares: ShareCodeInfo[] | null
  grants: ShareGrantInfo[] | null
}

export interface OkResponse {
  ok: boolean
}

export interface AlertRuleItem {
  metric: 'cpu' | 'memory' | 'disk' | string
  enabled: boolean
  threshold: number
  recoveryThreshold: number
  consecutiveSamples: number
  cooldownSeconds: number
}

export interface AlertRulesConfig {
  enabled: boolean
  cpuThreshold: number
  memoryThreshold: number
  diskThreshold: number
  recoveryDelta: number
  consecutiveSamples: number
  cooldownSeconds: number
  offlineEnabled: boolean
  offlineSeconds: number
  offlineRecoverySeconds: number
  rules: AlertRuleItem[]
}

export interface AlertEventInfo {
  id: string
  hostID: string
  hostName: string
  metric: string
  kind: string
  value: number
  threshold: number
  message: string
  sampledAt: number
  createdAt: string
}

export interface AlertEventsListResponse {
  events: AlertEventInfo[] | null
}

export interface SnapshotPoint {
  sampledAt: number
  value?: number | null
}

export interface HostSnapshot {
  schemaVersion: number
  hostID: string
  name: string
  status: 'connecting' | 'connected' | 'disconnected' | 'error' | string
  sampledAt?: number | null
  cpuPercent?: number | null
  memoryPercent?: number | null
  temperatureCelsius?: number | null
  receiveBytesPerSecond?: number | null
  sendBytesPerSecond?: number | null
  diskPercent?: number | null
  cpuHistory: SnapshotPoint[]
  memoryHistory: SnapshotPoint[]
}

export interface WatchCatalog {
  schemaVersion: number
  generatedAt: number
  hosts: HostSnapshot[]
}

export interface WatchTokenResponse {
  token: string
  createdAt: string
}
