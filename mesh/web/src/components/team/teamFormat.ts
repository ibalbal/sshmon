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

const MAX_JS_DATE_MS = 8.64e15
const CONTROL_CHAR_PATTERN = /[\u0000-\u001f\u007f]/
const RAW_USERINFO_PATTERN = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^/?#]*@/

function safeIsoFromMs(ms: number): string | null {
  if (!Number.isFinite(ms) || ms <= 0 || ms > MAX_JS_DATE_MS) return null
  const date = new Date(ms)
  return Number.isNaN(date.getTime()) ? null : date.toISOString()
}

export function formatUnixMs(ms?: number | null): string {
  if (!ms) return '—'
  const iso = safeIsoFromMs(ms)
  return iso ? formatDateTime(iso) : '—'
}

export function formatRelativeUnixMs(ms?: number | null): string {
  if (!ms) return '从未'
  const iso = safeIsoFromMs(ms)
  return iso ? formatRelativeTime(iso) : '从未'
}

export function formatUnixSec(sec?: number | null): string {
  if (!sec || !Number.isFinite(sec) || sec <= 0) return '永久有效'
  const iso = safeIsoFromMs(sec * 1000)
  return iso ? formatDateTime(iso) : '—'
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

function isBlockedIPv4Octets(a: number, b: number, c: number): boolean {
  if (a === 0 || a === 10 || a === 127) return true
  if (a === 100 && b >= 64 && b <= 127) return true
  if (a === 169 && b === 254) return true
  if (a === 172 && b >= 16 && b <= 31) return true
  if (a === 192 && b === 0 && (c === 0 || c === 2)) return true
  if (a === 192 && b === 168) return true
  if (a === 198 && (b === 18 || b === 19)) return true
  if (a === 198 && b === 51 && c === 100) return true
  if (a === 203 && b === 0 && c === 113) return true
  if (a >= 224) return true
  return false
}

function parseIPv4Octets(host: string): [number, number, number, number] | null {
  const m = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/)
  if (!m) return null
  const parts = m.slice(1).map(Number)
  if (parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return null
  return [parts[0]!, parts[1]!, parts[2]!, parts[3]!]
}

function parseIPv6Hextets(raw: string): number[] | null {
  const bare = raw.replace(/^\[|\]$/g, '').toLowerCase()
  const zoneIdx = bare.indexOf('%')
  const addr = zoneIdx >= 0 ? bare.slice(0, zoneIdx) : bare
  const halves = addr.split('::')
  if (halves.length > 2) return null

  const parsePart = (part: string): number[] | null => {
    if (!part) return []
    const out: number[] = []
    const tokens = part.split(':')
    for (let i = 0; i < tokens.length; i++) {
      const tok = tokens[i]!
      if (tok.includes('.')) {
        if (i !== tokens.length - 1) return null
        const v4 = parseIPv4Octets(tok)
        if (!v4) return null
        out.push((v4[0] << 8) | v4[1], (v4[2] << 8) | v4[3])
      } else if (/^[0-9a-f]{1,4}$/.test(tok)) {
        out.push(Number.parseInt(tok, 16))
      } else {
        return null
      }
    }
    return out
  }

  const left = parsePart(halves[0]!)
  const right = halves.length === 2 ? parsePart(halves[1]!) : []
  if (!left || !right) return null
  if (halves.length === 1) return left.length === 8 ? left : null
  const missing = 8 - left.length - right.length
  if (missing < 1) return null
  return [...left, ...Array<number>(missing).fill(0), ...right]
}

function isBlockedRelayHostname(hostname: string): boolean {
  const host = hostname.toLowerCase().replace(/\.+$/, '')
  if (!host) return true
  if (
    host === 'localhost' ||
    host.endsWith('.localhost') ||
    host.endsWith('.local') ||
    host.endsWith('.internal')
  ) {
    return true
  }
  const v4 = parseIPv4Octets(host)
  if (v4) return isBlockedIPv4Octets(v4[0], v4[1], v4[2])

  if (host.startsWith('[') && host.endsWith(']')) {
    const h = parseIPv6Hextets(host)
    if (!h) return true
    const allZero = h.every((x) => x === 0)
    const isLoopback = h.slice(0, 7).every((x) => x === 0) && h[7] === 1
    if (allZero || isLoopback) return true
    if ((h[0]! & 0xfe00) === 0xfc00) return true // fc00::/7 ULA
    if ((h[0]! & 0xffc0) === 0xfe80) return true // fe80::/10 link-local
    if ((h[0]! & 0xffc0) === 0xfec0) return true // fec0::/10 site-local
    if ((h[0]! & 0xff00) === 0xff00) return true // ff00::/8 multicast
    if (h[0] === 0x2001 && h[1] === 0x0db8) return true // documentation
    const isV4Mapped = h.slice(0, 5).every((x) => x === 0) && h[5] === 0xffff
    const isNat64 = h[0] === 0x0064 && h[1] === 0xff9b && h.slice(2, 6).every((x) => x === 0)
    if (isV4Mapped || isNat64) {
      const a = (h[6]! >> 8) & 0xff
      const b = h[6]! & 0xff
      const c = (h[7]! >> 8) & 0xff
      return isBlockedIPv4Octets(a, b, c)
    }
  }
  return false
}

export function validateRelayEndpointUrl(
  raw: string,
): { valid: true; normalized: string } | { valid: false; message: string } {
  const trimmed = raw.trim()
  if (!trimmed) {
    return { valid: false, message: '请输入中继访问地址（https:// 或 wss://）' }
  }
  if (CONTROL_CHAR_PATTERN.test(trimmed)) {
    return { valid: false, message: '地址不得包含控制字符或换行符' }
  }
  if (RAW_USERINFO_PATTERN.test(trimmed)) {
    return { valid: false, message: '地址中不得包含内嵌账号、密码或 @ 凭据段' }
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
  if (parsed.hash) {
    return { valid: false, message: '地址不得包含 # 片段标识' }
  }
  if (!parsed.hostname) {
    return { valid: false, message: '缺少有效的主机名或域名' }
  }
  if (isBlockedRelayHostname(parsed.hostname)) {
    return { valid: false, message: '禁止指向本机、内网、链路本地或保留地址' }
  }
  return { valid: true, normalized: parsed.href }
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
  const base = (
    API_ORIGIN || (typeof window !== 'undefined' ? window.location.origin : '')
  ).replace(/\/+$/, '')
  const encodedTeam = encodeURIComponent(teamId.trim())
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
    try {
      el.select()
      return document.execCommand('copy')
    } finally {
      if (el.parentNode) {
        el.parentNode.removeChild(el)
      }
    }
  } catch {
    return false
  }
}
