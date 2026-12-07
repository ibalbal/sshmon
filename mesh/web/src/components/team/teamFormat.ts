import { API_ORIGIN, ApiError } from '@/lib/api'
import { formatDateTime, formatRelativeTime } from '@/lib/utils'
import type {
  ConnectorProvider,
  RelayRegionInfo,
  TeamRole,
} from '@/types/team'

export const TEAM_SLUG_PATTERN = /^[a-z0-9][a-z0-9-]{1,47}$/
export const RELAY_REGION_CODE_PATTERN = /^[a-z]{2,8}(-[a-z0-9]{1,12}){0,3}$/
export const CONNECTOR_SECRET_MIN_BYTES = 16
export const CONNECTOR_SECRET_MAX_BYTES = 512

export const TEAM_ROLES: TeamRole[] = [
  'owner',
  'admin',
  'operator',
  'approver',
  'viewer',
]

export interface RoleMeta {
  role: TeamRole
  label: string
  description: string
  pillClass: string
}

const ROLE_META_MAP: Record<TeamRole, RoleMeta> = {
  owner: {
    role: 'owner',
    label: 'owner · 所有者',
    description: '全部团队治理、授权与成员管理权限',
    pillClass:
      'border-amber-500/30 bg-amber-500/12 text-amber-800 dark:border-amber-400/30 dark:bg-amber-400/12 dark:text-amber-300',
  },
  admin: {
    role: 'admin',
    label: 'admin · 管理员',
    description: '管理普通成员、导出审计日志与轮换连接器密钥',
    pillClass:
      'border-indigo-500/30 bg-indigo-500/12 text-indigo-700 dark:border-indigo-400/30 dark:bg-indigo-400/12 dark:text-indigo-300',
  },
  operator: {
    role: 'operator',
    label: 'operator · 运维执行',
    description: '执行节点运维与受控终端协作任务',
    pillClass:
      'border-sky-500/30 bg-sky-500/12 text-sky-700 dark:border-sky-400/30 dark:bg-sky-400/12 dark:text-sky-300',
  },
  approver: {
    role: 'approver',
    label: 'approver · 审批人',
    description: '复核与签署受控门禁审批（Tier C 仍需 Ed25519 本地签名）',
    pillClass:
      'border-emerald-500/30 bg-emerald-500/12 text-emerald-700 dark:border-emerald-400/30 dark:bg-emerald-400/12 dark:text-emerald-300',
  },
  viewer: {
    role: 'viewer',
    label: 'viewer · 只读观察',
    description: '仅可查看成员列表、审计链与中继状态',
    pillClass:
      'border-border bg-secondary text-secondary-foreground',
  },
}

export function getRoleMeta(role?: string | null): RoleMeta {
  if (role && role in ROLE_META_MAP) {
    return ROLE_META_MAP[role as TeamRole]
  }
  return ROLE_META_MAP.viewer
}

export function canManageTeam(role?: TeamRole | string | null): boolean {
  return role === 'owner' || role === 'admin'
}

export function assignableRolesFor(callerRole?: TeamRole | string | null): TeamRole[] {
  if (callerRole === 'owner') return TEAM_ROLES
  if (callerRole === 'admin') return ['operator', 'approver', 'viewer']
  return []
}

export function getMemberActionGuard(
  callerRole: TeamRole | string | null | undefined,
  targetRole: TeamRole | string,
  ownerCount: number,
): { canEditRole: boolean; canRemove: boolean; reason: string } {
  if (!canManageTeam(callerRole)) {
    return {
      canEditRole: false,
      canRemove: false,
      reason: '仅 owner 或 admin 可变更团队成员',
    }
  }
  if (targetRole === 'owner' && ownerCount <= 1) {
    return {
      canEditRole: false,
      canRemove: false,
      reason: '无法降级或移除团队唯一的所有者 (owner)',
    }
  }
  if (callerRole === 'admin' && (targetRole === 'owner' || targetRole === 'admin')) {
    return {
      canEditRole: false,
      canRemove: false,
      reason: '仅 owner 可调整 owner / admin 成员',
    }
  }
  return { canEditRole: true, canRemove: true, reason: '' }
}

export function isLicenseUpgradeError(err: unknown): boolean {
  return err instanceof ApiError && err.status === 402
}

export function formatErrorMessage(err: unknown, fallback: string): string {
  if (err instanceof Error && err.message.trim()) {
    return err.message.trim()
  }
  return fallback
}

export function utf8ByteLength(value: string): number {
  return new TextEncoder().encode(value).length
}

export function formatUnixMs(ms?: number | null): string {
  if (!ms || !Number.isFinite(ms) || ms <= 0) return '—'
  return formatDateTime(new Date(ms).toISOString())
}

export function formatRelativeUnixMs(ms?: number | null): string {
  if (!ms || !Number.isFinite(ms) || ms <= 0) return '从未'
  return formatRelativeTime(new Date(ms).toISOString())
}

export function formatUnixSec(sec?: number | null): string {
  if (!sec || !Number.isFinite(sec) || sec <= 0) return '永久有效'
  return formatDateTime(new Date(sec * 1000).toISOString())
}

export function truncateHash(hash?: string | null, head = 10, tail = 8): string {
  const clean = (hash ?? '').trim()
  if (!clean) return '—'
  if (clean.length <= head + tail + 1) return clean
  return `${clean.slice(0, head)}…${clean.slice(-tail)}`
}

export function isGenesisHash(hash?: string | null): boolean {
  return /^0{64}$/.test((hash ?? '').trim())
}

export function sanitizeFilenameSegment(raw?: string | null): string {
  const cleaned = (raw ?? '')
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, '-')
    .replace(/^-+|-+$/g, '')
  return cleaned || 'team'
}

export function slugifyTeamName(name: string): string {
  return name
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9-]+/g, '-')
    .replace(/-{2,}/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 48)
}

export function validateRelayEndpointUrl(
  raw: string,
): { valid: true; normalized: string } | { valid: false; message: string } {
  const trimmed = raw.trim()
  if (!trimmed) {
    return { valid: false, message: '请输入中继访问地址（https:// 或 wss://）' }
  }
  let parsed: URL
  try {
    parsed = new URL(trimmed)
  } catch {
    return { valid: false, message: 'URL 格式无效，请以 https:// 或 wss:// 开头' }
  }
  if (parsed.protocol !== 'https:' && parsed.protocol !== 'wss:') {
    return { valid: false, message: '出于安全策略，仅允许 https:// 或 wss:// 协议' }
  }
  if (parsed.username || parsed.password) {
    return { valid: false, message: '地址中不得包含内嵌账号或密码凭据' }
  }
  if (!parsed.hostname) {
    return { valid: false, message: '缺少有效的主机名或域名' }
  }
  return { valid: true, normalized: trimmed }
}

export function sortRelaysRecommended(list: RelayRegionInfo[]): RelayRegionInfo[] {
  return [...list].sort((a, b) => {
    if (a.healthy !== b.healthy) return a.healthy ? -1 : 1
    if (a.weight !== b.weight) return b.weight - a.weight
    if (a.rttMsHint !== b.rttMsHint) return a.rttMsHint - b.rttMsHint
    return a.regionCode.localeCompare(b.regionCode)
  })
}

export function connectorWebhookUrl(provider: ConnectorProvider, teamId: string): string {
  const base =
    API_ORIGIN || (typeof window !== 'undefined' ? window.location.origin : '')
  const encodedTeam = encodeURIComponent(teamId)
  if (provider === 'slack') {
    return `${base}/api/v1/connectors/slack/events/${encodedTeam}`
  }
  return `${base}/api/v1/connectors/linear/webhook/${encodedTeam}`
}

export function getLicenseTierMeta(tier?: string | null): {
  label: string
  subtitle: string
  pillClass: string
} {
  switch (tier) {
    case 'enterprise':
      return {
        label: 'Enterprise',
        subtitle: '企业版 · 多席位 RBAC / 多区域中继 / 完整合规审计',
        pillClass:
          'border-indigo-500/30 bg-indigo-500/12 text-indigo-700 dark:border-indigo-400/30 dark:bg-indigo-400/12 dark:text-indigo-300',
      }
    case 'team':
      return {
        label: 'Team',
        subtitle: '团队协作版 · 多席位 RBAC 与多区域中继集群',
        pillClass:
          'border-emerald-500/30 bg-emerald-500/12 text-emerald-700 dark:border-emerald-400/30 dark:bg-emerald-400/12 dark:text-emerald-300',
      }
    default:
      return {
        label: 'Free Personal',
        subtitle: '个人免费版 · 最多 5 台节点、单席位团队与单区域中继',
        pillClass: 'border-border bg-secondary text-secondary-foreground',
      }
  }
}

export function getLicenseStateMeta(state?: string | null): {
  label: string
  pillClass: string
} {
  switch (state) {
    case 'active':
      return {
        label: '有效 (Active)',
        pillClass:
          'border-emerald-500/30 bg-emerald-500/12 text-emerald-700 dark:border-emerald-400/30 dark:bg-emerald-400/12 dark:text-emerald-300',
      }
    case 'expired_grace':
      return {
        label: '已过期 · 宽限期',
        pillClass:
          'border-amber-500/35 bg-amber-500/12 text-amber-800 dark:border-amber-400/35 dark:bg-amber-400/12 dark:text-amber-300',
      }
    case 'expired_capped':
      return {
        label: '已过期 · 配额受限',
        pillClass:
          'border-rose-500/35 bg-rose-500/12 text-rose-700 dark:border-rose-400/35 dark:bg-rose-400/12 dark:text-rose-300',
      }
    case 'invalid':
      return {
        label: '签名无效 · 已降级',
        pillClass:
          'border-rose-500/35 bg-rose-500/12 text-rose-700 dark:border-rose-400/35 dark:bg-rose-400/12 dark:text-rose-300',
      }
    default:
      return {
        label: '默认免费模式',
        pillClass: 'border-border bg-secondary text-secondary-foreground',
      }
  }
}

export async function copyToClipboard(value: string): Promise<boolean> {
  if (!value) return false
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(value)
      return true
    }
    const el = document.createElement('textarea')
    el.value = value
    el.setAttribute('readonly', '')
    el.style.position = 'fixed'
    el.style.opacity = '0'
    document.body.appendChild(el)
    el.select()
    const ok = document.execCommand('copy')
    document.body.removeChild(el)
    return ok
  } catch {
    return false
  }
}
