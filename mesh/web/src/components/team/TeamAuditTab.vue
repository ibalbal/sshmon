<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { Check, Copy, Download, Plus, RotateCcw, Search, ShieldCheck } from 'lucide-vue-next'
import { teamApi } from '@/lib/teamApi'
import type { AuditChainVerification, TeamAuditEntry, TeamSummary } from '@/types/team'
import { useToast } from '@/composables/useToast'
import {
  canManageTeam, copyToClipboard, formatErrorMessage, formatUnixMs,
  isGenesisHash, sanitizeFilenameSegment, truncateHash,
} from '@/components/team/teamFormat'
import TeamAuditVerifyBanner from '@/components/team/TeamAuditVerifyBanner.vue'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import { Skeleton } from '@/components/ui/skeleton'
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table'
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip'

const props = defineProps<{
  team: TeamSummary | null
  entries: TeamAuditEntry[]
  nextBeforeSeq: number
  loading: boolean
  loadingMore: boolean
  errorMsg: string
  verification: AuditChainVerification | null
  verifying: boolean
}>()

const emit = defineEmits<{
  (e: 'filter', payload: { action: string; actor: string }): void
  (e: 'load-more'): void
  (e: 'verify'): void
  (e: 'create-team'): void
}>()

const { toast } = useToast()

const actionFilter = ref('')
const actorFilter = ref('')
const exporting = ref(false)
const copiedKey = ref<string | null>(null)
let copyTimer: number | null = null
let exportGen = 0
let exportAbort: AbortController | null = null

const canExport = computed(() => canManageTeam(props.team?.myRole))
const hasActiveFilters = computed(() => Boolean(actionFilter.value.trim() || actorFilter.value.trim()))

function cancelPendingExport() {
  exportGen++
  if (exportAbort) {
    exportAbort.abort()
    exportAbort = null
  }
  exporting.value = false
}

watch(
  () => props.team?.id,
  () => {
    actionFilter.value = ''
    actorFilter.value = ''
    cancelPendingExport()
  },
)

onBeforeUnmount(() => {
  cancelPendingExport()
  if (copyTimer !== null) {
    window.clearTimeout(copyTimer)
    copyTimer = null
  }
})

function applyFilter() {
  emit('filter', { action: actionFilter.value.trim(), actor: actorFilter.value.trim() })
}

function resetFilter() {
  actionFilter.value = ''
  actorFilter.value = ''
  emit('filter', { action: '', actor: '' })
}

async function copyHash(value: string, key: string, label: string) {
  const ok = await copyToClipboard(value)
  if (!ok) {
    toast({ title: `复制${label}失败`, description: '请手动选中复制', variant: 'destructive' })
    return
  }
  copiedKey.value = key
  if (copyTimer !== null) window.clearTimeout(copyTimer)
  copyTimer = window.setTimeout(() => {
    if (copiedKey.value === key) copiedKey.value = null
  }, 1800)
  toast({ title: `已复制${label}`, description: truncateHash(value, 16, 12), variant: 'success' }, 2000)
}

async function handleExportNdjson() {
  if (!props.team || !canExport.value || exporting.value) return
  const teamId = props.team.id
  const slugSeg = sanitizeFilenameSegment(props.team.slug)
  const gen = ++exportGen
  const controller = new AbortController()
  exportAbort = controller
  exporting.value = true
  try {
    const ndjson = await teamApi.exportAuditNdjson(teamId, 1000, controller.signal)
    if (gen !== exportGen || controller.signal.aborted) return
    const blob = new Blob([ndjson], { type: 'application/x-ndjson;charset=utf-8' })
    const url = URL.createObjectURL(blob)
    const link = document.createElement('a')
    try {
      link.href = url
      link.download = `airtty-audit-${slugSeg}.ndjson`
      link.rel = 'noopener'
      document.body.appendChild(link)
      link.click()
    } finally {
      if (link.parentNode) link.parentNode.removeChild(link)
      window.setTimeout(() => URL.revokeObjectURL(url), 1000)
    }
    const lineCount = ndjson ? ndjson.trim().split('\n').filter(Boolean).length : 0
    toast({ title: '审计日志已导出 (NDJSON)', description: `已下载 ${lineCount} 条哈希链条目`, variant: 'success' })
  } catch (err) {
    if (gen !== exportGen || controller.signal.aborted) return
    toast({
      title: '导出审计日志失败',
      description: formatErrorMessage(err, '请确认拥有 owner 或 admin 权限'),
      variant: 'destructive',
    })
  } finally {
    if (gen === exportGen) {
      exporting.value = false
      exportAbort = null
    }
  }
}
</script>

<template>
  <div class="space-y-5 p-6">
    <div
      v-if="!team"
      class="flex flex-col items-center justify-center rounded-lg border border-dashed px-6 py-14 text-center"
    >
      <div class="mb-3 flex size-10 items-center justify-center rounded-lg bg-muted text-muted-foreground">
        <ShieldCheck class="size-5" />
      </div>
      <h2 class="text-base font-semibold text-foreground">创建团队以启用 SHA-256 审计链</h2>
      <p class="mt-1 max-w-md text-sm text-muted-foreground">
        每个 AirTTY 团队维护独立串行的哈希链账本，记录成员变更、连接器密钥轮换与外部事件摄取。
      </p>
      <Button class="mt-4" size="sm" @click="emit('create-team')">
        <Plus class="size-4" />
        新建团队
      </Button>
    </div>

    <template v-else>
      <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h2 class="text-base font-semibold text-foreground">防篡改 SHA-256 审计链</h2>
          <p class="mt-0.5 text-sm text-muted-foreground">
            每条记录按规范 JSON 数组与前序哈希串行摘要（域前缀 <span class="mono">airtty-audit-v1:</span>），摘要文本已服务端脱敏。
          </p>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <Button type="button" variant="outline" size="sm" :disabled="verifying" @click="emit('verify')">
            <ShieldCheck class="size-3.5" />
            {{ verifying ? '校验中...' : '校验完整性' }}
          </Button>
          <Button v-if="canExport" type="button" variant="outline" size="sm" :disabled="exporting" @click="handleExportNdjson">
            <Download class="size-3.5" />
            {{ exporting ? '导出中...' : '导出 NDJSON' }}
          </Button>
        </div>
      </div>

      <TeamAuditVerifyBanner
        v-if="verification"
        :verification="verification"
        :copied="copiedKey === 'headHash'"
        @copy-head="copyHash($event, 'headHash', '链头哈希')"
      />

      <form class="flex flex-col gap-2.5 sm:flex-row sm:items-center" @submit.prevent="applyFilter">
        <div class="relative flex-1">
          <Search class="pointer-events-none absolute top-1/2 left-2.5 size-3.5 -translate-y-1/2 text-muted-foreground" />
          <Input
            v-model="actionFilter"
            class="h-8 pl-8 text-xs"
            placeholder="按动作过滤（如 team.create、member.add）"
            aria-label="按审计动作过滤"
          />
        </div>
        <Input
          v-model="actorFilter"
          class="h-8 text-xs sm:w-52"
          placeholder="按操作者用户名 / ID 过滤"
          aria-label="按操作者过滤"
        />
        <div class="flex items-center gap-1.5">
          <Button type="submit" size="sm" variant="secondary" :disabled="loading">筛选</Button>
          <Button v-if="hasActiveFilters" type="button" size="sm" variant="ghost" :disabled="loading" @click="resetFilter">
            <RotateCcw class="size-3.5" />
            重置
          </Button>
        </div>
      </form>

      <Alert v-if="errorMsg" variant="destructive">
        <AlertDescription>{{ errorMsg }}</AlertDescription>
      </Alert>

      <ScrollArea class="w-full rounded-lg border">
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead class="w-[76px]">序号</TableHead>
              <TableHead class="min-w-[140px]">时间</TableHead>
              <TableHead class="min-w-[130px]">操作者</TableHead>
              <TableHead class="min-w-[170px]">动作 / 目标</TableHead>
              <TableHead class="min-w-[240px]">脱敏摘要</TableHead>
              <TableHead class="min-w-[180px]">SHA-256 哈希</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            <template v-if="loading && entries.length === 0">
              <TableRow v-for="n in 4" :key="n">
                <TableCell colspan="6"><Skeleton class="h-8 w-full" /></TableCell>
              </TableRow>
            </template>
            <TableRow v-else-if="entries.length === 0">
              <TableCell colspan="6" class="py-10 text-center text-sm text-muted-foreground">
                未找到匹配的审计链记录
              </TableCell>
            </TableRow>
            <TableRow v-for="entry in entries" v-else :key="entry.id || entry.seq">
              <TableCell class="mono text-xs font-medium text-foreground tabular-nums">#{{ entry.seq }}</TableCell>
              <TableCell class="text-xs text-muted-foreground tabular-nums">{{ formatUnixMs(entry.createdAtUnixMs) }}</TableCell>
              <TableCell>
                <div class="text-xs font-medium text-foreground">
                  {{ entry.actorUsername ? `@${entry.actorUsername}` : 'system' }}
                </div>
                <div v-if="entry.actorUserId" class="mono text-[11px] text-muted-foreground">
                  {{ truncateHash(entry.actorUserId, 8, 4) }}
                </div>
              </TableCell>
              <TableCell>
                <div class="mono text-xs font-medium text-foreground">{{ entry.action }}</div>
                <div v-if="entry.targetType || entry.targetId" class="mono text-[11px] text-muted-foreground">
                  {{ entry.targetType }}{{ entry.targetId ? `:${truncateHash(entry.targetId, 8, 4)}` : '' }}
                </div>
              </TableCell>
              <TableCell class="max-w-[320px] text-xs break-words whitespace-normal text-foreground/90">
                {{ entry.summaryRedacted || '—' }}
              </TableCell>
              <TableCell>
                <div class="flex items-center gap-1">
                  <Tooltip>
                    <TooltipTrigger as-child>
                      <code class="mono text-[11px] text-foreground">{{ truncateHash(entry.entryHash, 8, 6) }}</code>
                    </TooltipTrigger>
                    <TooltipContent side="left" class="mono max-w-sm space-y-1 break-all text-xs">
                      <div>entry: {{ entry.entryHash }}</div>
                      <div class="text-muted-foreground">
                        prev: {{ isGenesisHash(entry.prevHash) ? 'GENESIS (0×64)' : entry.prevHash }}
                      </div>
                    </TooltipContent>
                  </Tooltip>
                  <Button
                    v-if="entry.entryHash"
                    type="button"
                    variant="ghost"
                    size="icon-xs"
                    :aria-label="`复制条目 #${entry.seq} 哈希`"
                    @click="copyHash(entry.entryHash, `entry-${entry.seq}`, `条目 #${entry.seq} 哈希`)"
                  >
                    <Check v-if="copiedKey === `entry-${entry.seq}`" class="size-3 text-emerald-600 dark:text-emerald-400" />
                    <Copy v-else class="size-3 text-muted-foreground" />
                  </Button>
                </div>
                <div class="mono text-[11px] text-muted-foreground">
                  prev {{ isGenesisHash(entry.prevHash) ? 'genesis' : truncateHash(entry.prevHash, 6, 4) }}
                </div>
              </TableCell>
            </TableRow>
          </TableBody>
        </Table>
        <ScrollBar orientation="horizontal" />
      </ScrollArea>

      <div class="flex flex-wrap items-center justify-between gap-2 text-xs text-muted-foreground">
        <span class="tabular-nums">当前已加载 {{ entries.length }} 条记录</span>
        <Button
          v-if="nextBeforeSeq > 0"
          type="button"
          variant="outline"
          size="sm"
          :disabled="loadingMore || loading"
          @click="emit('load-more')"
        >
          {{ loadingMore ? '加载中...' : `加载更早记录 (< #${nextBeforeSeq})` }}
        </Button>
        <span v-else-if="entries.length > 0">已到达最早条目</span>
      </div>
    </template>
  </div>
</template>
