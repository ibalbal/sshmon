import { type ClassValue, clsx } from 'clsx'
import { twMerge } from 'tailwind-merge'
import type { NATType, SubnetMode, SubnetPolicy } from '@/types/api'

export function cn(...inputs: ClassValue[]) {
  return twMerge(clsx(inputs))
}

export function formatBytes(bytes: number | null | undefined): string {
  if (!bytes || bytes <= 0) return '0 B'
  const units = ['B', 'KB', 'MB', 'GB', 'TB']
  let idx = 0
  let value = bytes
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024
    idx++
  }
  return `${value >= 100 || idx === 0 ? value.toFixed(0) : value >= 10 ? value.toFixed(1) : value.toFixed(2)} ${units[idx]}`
}

export function formatBandwidthKbps(kbps: number | null | undefined): string {
  if (!kbps || kbps <= 0) return '不限速'
  if (kbps >= 1024) {
    const mbps = kbps / 1024
    return `${Number.isInteger(mbps) ? mbps : mbps.toFixed(1)} Mbps (${kbps} Kbps)`
  }
  return `${kbps} Kbps`
}

export function formatDateTime(iso?: string | null): string {
  if (!iso) return '—'
  const date = new Date(iso)
  if (Number.isNaN(date.getTime()) || date.getFullYear() <= 1971) return '—'
  return new Intl.DateTimeFormat('zh-CN', {
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
  }).format(date)
}

export function formatRelativeTime(iso?: string | null): string {
  if (!iso) return '从未'
  const date = new Date(iso)
  if (Number.isNaN(date.getTime()) || date.getFullYear() <= 1971) return '从未'
  const diffSec = Math.floor((Date.now() - date.getTime()) / 1000)
  if (diffSec < 10) return '刚刚'
  if (diffSec < 60) return `${diffSec} 秒前`
  if (diffSec < 3600) return `${Math.floor(diffSec / 60)} 分钟前`
  if (diffSec < 86400) return `${Math.floor(diffSec / 3600)} 小时前`
  if (diffSec < 86400 * 30) return `${Math.floor(diffSec / 86400)} 天前`
  return formatDateTime(iso)
}

export function isExpired(iso?: string | null): boolean {
  if (!iso) return false
  const date = new Date(iso)
  if (Number.isNaN(date.getTime()) || date.getFullYear() <= 1971) return false
  return date.getTime() < Date.now()
}

export function parseShareInput(raw: string): string {
  const trimmed = raw.trim()
  if (!trimmed) return ''

  // Handle sshmon://share/SM-XXXX-XXXX?server=... or URLs containing /share/SM-...
  if (/^sshmon:\/\//i.test(trimmed) || trimmed.includes('/share/')) {
    const withoutQuery = trimmed.split('?')[0] ?? trimmed
    const withoutHash = withoutQuery.split('#')[0] ?? withoutQuery
    const parts = withoutHash.replace(/\/+$/, '').split('/')
    const candidate = parts[parts.length - 1] ?? ''
    if (candidate) {
      return candidate.trim().toUpperCase()
    }
  }

  const match = trimmed.match(/SM-[A-Z0-9]{4}-[A-Z0-9]{4}/i)
  if (match?.[0]) {
    return match[0].toUpperCase()
  }

  return trimmed.toUpperCase()
}

export function parseRulesInput(raw: string): string[] {
  const parts = raw
    .split(/[\n,;，；\s]+/)
    .map((item) => item.trim())
    .filter(Boolean)
  return Array.from(new Set(parts))
}

export function formatOSLabel(osType?: string): string {
  const normalized = (osType || '').toLowerCase()
  if (normalized === 'darwin' || normalized === 'macos' || normalized === 'mac') return 'macOS'
  if (normalized === 'linux') return 'Linux'
  if (normalized === 'windows' || normalized === 'win32') return 'Windows'
  return osType || 'Unknown'
}

export interface NATMeta {
  label: string
  shortLabel: string
  tone: 'success' | 'info' | 'warning' | 'destructive' | 'secondary'
  p2pDirect: boolean
}

export function getNATMeta(natType?: NATType | string): NATMeta {
  switch (natType) {
    case 'public_or_ipv6':
      return {
        label: '公网/IPv6',
        shortLabel: '公网/IPv6',
        tone: 'success',
        p2pDirect: true,
      }
    case 'easy_cone':
      return {
        label: '锥型 Easy NAT · 可直连',
        shortLabel: 'Easy NAT',
        tone: 'success',
        p2pDirect: true,
      }
    case 'sequential_symmetric':
      return {
        label: '顺序对称 NAT',
        shortLabel: '顺序对称',
        tone: 'warning',
        p2pDirect: true,
      }
    case 'hard_symmetric':
      return {
        label: '严格对称 NAT · 走中继',
        shortLabel: '严格对称',
        tone: 'destructive',
        p2pDirect: false,
      }
    default:
      return {
        label: '待探测 NAT',
        shortLabel: '未知',
        tone: 'secondary',
        p2pDirect: false,
      }
  }
}

export function formatSubnetPolicyLabel(
  policy?: SubnetPolicy | null,
  actAsConnector = true,
): { label: string; mode: SubnetMode; detail: string } {
  if (!actAsConnector || !policy || policy.mode === 'none') {
    return { label: '未开启', mode: 'none', detail: '不允许转发内网流量' }
  }
  if (policy.mode === 'lan_auto') {
    return { label: '自动局域网', mode: 'lan_auto', detail: '允许访问节点直连局域网段' }
  }
  const rules = policy.allowedRules ?? []
  return {
    label: '指定白名单',
    mode: 'custom_list',
    detail: rules.length > 0 ? rules.join(', ') : '白名单为空（拒绝所有）',
  }
}
