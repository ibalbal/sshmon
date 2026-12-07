<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { Check, CheckCircle2, Copy, Plus, Trash2, XCircle } from 'lucide-vue-next'
import { teamApi } from '@/lib/teamApi'
import type { RelayRegionInfo } from '@/types/team'
import { useToast } from '@/composables/useToast'
import {
  copyToClipboard,
  formatErrorMessage,
  formatRelativeUnixMs,
  sortRelaysRecommended,
} from '@/components/team/teamFormat'
import RegisterRelayDialog from '@/components/team/RegisterRelayDialog.vue'
import { Alert, AlertDescription } from '@/components/ui/alert'
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from '@/components/ui/alert-dialog'
import { Button } from '@/components/ui/button'
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import { Skeleton } from '@/components/ui/skeleton'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'

const props = defineProps<{
  relays: RelayRegionInfo[]
  loading: boolean
  errorMsg: string
  isAdmin: boolean
}>()

const emit = defineEmits<{
  (e: 'refresh'): void
  (e: 'open-license'): void
}>()

const { toast } = useToast()

const registerOpen = ref(false)
const deleteTarget = ref<RelayRegionInfo | null>(null)
const deleteOpen = ref(false)
const deleting = ref(false)
const actionError = ref('')
const copiedId = ref<string | null>(null)
let copyTimer: number | null = null
let deleteGen = 0

const orderedRelays = computed(() => sortRelaysRecommended(props.relays))

watch(
  () => props.isAdmin,
  (isAdmin) => {
    if (!isAdmin) {
      deleteGen++
      deleting.value = false
      deleteOpen.value = false
      deleteTarget.value = null
      registerOpen.value = false
    }
  },
)

onBeforeUnmount(() => {
  deleteGen++
  if (copyTimer !== null) {
    window.clearTimeout(copyTimer)
    copyTimer = null
  }
})

async function copyEndpoint(relay: RelayRegionInfo) {
  const ok = await copyToClipboard(relay.endpointUrl)
  if (!ok) {
    toast({ title: '复制地址失败', variant: 'destructive' })
    return
  }
  copiedId.value = relay.id
  if (copyTimer !== null) window.clearTimeout(copyTimer)
  copyTimer = window.setTimeout(() => {
    if (copiedId.value === relay.id) copiedId.value = null
  }, 1600)
  toast({
    title: '已复制中继地址',
    description: relay.endpointUrl,
    variant: 'success',
  }, 1800)
}

function onRelayCreated(code: string) {
  actionError.value = ''
  toast({
    title: '已注册中继区域',
    description: `区域 ${code} 已加入多区域调度表`,
    variant: 'success',
  })
  emit('refresh')
}

function promptDelete(relay: RelayRegionInfo) {
  if (!props.isAdmin || deleting.value) return
  deleteTarget.value = relay
  deleteOpen.value = true
}

function handleDeleteOpenChange(next: boolean) {
  if (!next && deleting.value) return
  deleteOpen.value = next
}

async function confirmDelete() {
  if (!props.isAdmin || !deleteTarget.value || deleting.value) return
  const target = deleteTarget.value
  const gen = ++deleteGen
  deleting.value = true
  actionError.value = ''
  try {
    await teamApi.deleteAdminRelay(target.id)
    if (gen !== deleteGen) return
    toast({
      title: '已删除中继区域',
      description: `区域 ${target.regionCode} (${target.displayName}) 已移除`,
      variant: 'success',
    })
    deleteOpen.value = false
    deleteTarget.value = null
    emit('refresh')
  } catch (err) {
    if (gen !== deleteGen) return
    actionError.value = formatErrorMessage(err, '删除中继区域失败')
  } finally {
    if (gen === deleteGen) deleting.value = false
  }
}
</script>

<template>
  <section class="space-y-4">
    <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
      <div>
        <h2 class="text-base font-semibold text-foreground">多区域中继集群</h2>
        <p class="mt-0.5 text-sm text-muted-foreground">
          按健康状态、调度权重与参考 RTT 排序，供 AirTTY 端到端加密穿透优先回退。
        </p>
      </div>
      <Button v-if="isAdmin" type="button" size="sm" @click="registerOpen = true">
        <Plus class="size-3.5" />
        注册中继区域
      </Button>
    </div>

    <Alert v-if="errorMsg || actionError" variant="destructive">
      <AlertDescription>{{ actionError || errorMsg }}</AlertDescription>
    </Alert>

    <ScrollArea class="w-full rounded-lg border">
      <Table>
        <TableHeader>
          <TableRow>
            <TableHead class="min-w-[140px]">区域代码</TableHead>
            <TableHead class="min-w-[230px]">名称与入口地址</TableHead>
            <TableHead class="min-w-[100px]">健康状态</TableHead>
            <TableHead class="min-w-[96px] text-right">活跃会话</TableHead>
            <TableHead class="min-w-[80px] text-right">权重</TableHead>
            <TableHead class="min-w-[96px] text-right">RTT 参考</TableHead>
            <TableHead class="min-w-[110px] text-right">更新时间</TableHead>
            <TableHead v-if="isAdmin" class="w-[72px] text-right">操作</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          <template v-if="loading && orderedRelays.length === 0">
            <TableRow v-for="n in 3" :key="n">
              <TableCell :colspan="isAdmin ? 8 : 7">
                <Skeleton class="h-8 w-full" />
              </TableCell>
            </TableRow>
          </template>

          <TableRow v-else-if="orderedRelays.length === 0">
            <TableCell :colspan="isAdmin ? 8 : 7" class="py-10 text-center text-sm text-muted-foreground">
              暂无已注册的区域中继节点{{ isAdmin ? '，可点击右上角「注册中继区域」添加。' : '。' }}
            </TableCell>
          </TableRow>

          <TableRow v-for="relay in orderedRelays" v-else :key="relay.id">
            <TableCell class="mono text-xs font-semibold text-foreground">
              {{ relay.regionCode }}
            </TableCell>
            <TableCell>
              <div class="text-xs font-medium text-foreground">{{ relay.displayName }}</div>
              <div class="mt-0.5 flex items-center gap-1">
                <span class="mono max-w-[240px] truncate text-[11px] text-muted-foreground">
                  {{ relay.endpointUrl }}
                </span>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon-xs"
                  :aria-label="`复制 ${relay.regionCode} 中继地址`"
                  @click="copyEndpoint(relay)"
                >
                  <Check v-if="copiedId === relay.id" class="size-3 text-emerald-600 dark:text-emerald-400" />
                  <Copy v-else class="size-3 text-muted-foreground" />
                </Button>
              </div>
              <div v-if="relay.udpRelayHost && relay.udpRelayPort > 0" class="mono text-[11px] text-muted-foreground">
                UDP {{ relay.udpRelayHost }}:{{ relay.udpRelayPort }}
              </div>
            </TableCell>
            <TableCell>
              <span
                :class="[
                  'inline-flex items-center gap-1 rounded-full border px-2 py-0.5 text-xs font-medium',
                  relay.healthy
                    ? 'border-emerald-500/30 bg-emerald-500/12 text-emerald-700 dark:text-emerald-300'
                    : 'border-rose-500/35 bg-rose-500/12 text-rose-700 dark:text-rose-300',
                ]"
              >
                <CheckCircle2 v-if="relay.healthy" class="size-3" />
                <XCircle v-else class="size-3" />
                {{ relay.healthy ? '健康' : '异常' }}
              </span>
            </TableCell>
            <TableCell class="mono text-right text-xs tabular-nums">
              {{ relay.activeSessions }}
            </TableCell>
            <TableCell class="mono text-right text-xs tabular-nums">
              {{ relay.weight }}
            </TableCell>
            <TableCell class="mono text-right text-xs tabular-nums">
              {{ relay.rttMsHint > 0 ? `${relay.rttMsHint} ms` : '—' }}
            </TableCell>
            <TableCell class="text-right text-xs text-muted-foreground tabular-nums">
              {{ formatRelativeUnixMs(relay.updatedAtUnixMs) }}
            </TableCell>
            <TableCell v-if="isAdmin" class="text-right">
              <Button
                type="button"
                variant="ghost"
                size="icon-sm"
                class="text-muted-foreground hover:text-destructive"
                :aria-label="`删除中继区域 ${relay.regionCode}`"
                @click="promptDelete(relay)"
              >
                <Trash2 class="size-3.5" />
              </Button>
            </TableCell>
          </TableRow>
        </TableBody>
      </Table>
      <ScrollBar orientation="horizontal" />
    </ScrollArea>

    <RegisterRelayDialog
      v-model:open="registerOpen"
      @created="onRelayCreated"
      @open-license="emit('open-license')"
    />

    <AlertDialog :open="deleteOpen" @update:open="handleDeleteOpenChange">
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>确认删除中继区域？</AlertDialogTitle>
          <AlertDialogDescription>
            将从调度注册表移除 <span class="mono font-medium text-foreground">{{ deleteTarget?.regionCode }}</span>
            （{{ deleteTarget?.displayName }}）。新连接将不再调度至该区域。
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel :disabled="deleting">取消</AlertDialogCancel>
          <AlertDialogAction
            class="bg-destructive text-white hover:bg-destructive/90"
            :disabled="deleting"
            @click.prevent="confirmDelete"
          >
            {{ deleting ? '删除中...' : '确认删除' }}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  </section>
</template>
