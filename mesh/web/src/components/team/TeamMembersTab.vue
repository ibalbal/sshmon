<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { AlertTriangle, Lock, Plus, Trash2, Users } from 'lucide-vue-next'
import { teamApi } from '@/lib/teamApi'
import type { TeamMemberRecord, TeamRole, TeamSummary } from '@/types/team'
import { useToast } from '@/composables/useToast'
import {
  TEAM_ROLES, assignableRolesFor, canManageTeam, formatErrorMessage,
  formatUnixMs, getMemberActionGuard, getRoleMeta, isLicenseUpgradeError,
} from '@/components/team/teamFormat'
import AddMemberBar from '@/components/team/AddMemberBar.vue'
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert'
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent,
  AlertDialogDescription, AlertDialogFooter, AlertDialogHeader, AlertDialogTitle,
} from '@/components/ui/alert-dialog'
import { Button } from '@/components/ui/button'
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select'
import { Skeleton } from '@/components/ui/skeleton'
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table'
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip'

const props = defineProps<{
  team: TeamSummary | null
  members: TeamMemberRecord[]
  loading: boolean
  errorMsg: string
  currentUserId?: string
}>()

const emit = defineEmits<{
  (e: 'refresh'): void
  (e: 'create-team'): void
  (e: 'open-license'): void
}>()

const { toast } = useToast()

const addBarRef = ref<InstanceType<typeof AddMemberBar> | null>(null)
const adding = ref(false)
const busyMembers = ref<Record<string, boolean>>({})
const licenseUpgradeMsg = ref('')
const mutationError = ref('')
const removeTarget = ref<TeamMemberRecord | null>(null)
const removeDialogOpen = ref(false)
let mutationGen = 0

const callerRole = computed<TeamRole | null>(() => props.team?.myRole ?? null)
const canManage = computed(() => canManageTeam(callerRole.value))
const assignableRoles = computed(() => assignableRolesFor(callerRole.value))
const ownerCount = computed(() => props.members.filter((m) => m.role === 'owner').length)
const isRemoveBusy = computed(() => Boolean(removeTarget.value && busyMembers.value[removeTarget.value.id]))

function isMemberBusy(id: string): boolean {
  return Boolean(busyMembers.value[id])
}
function setMemberBusy(id: string, busy: boolean) {
  const next = { ...busyMembers.value }
  if (busy) next[id] = true
  else delete next[id]
  busyMembers.value = next
}

watch(
  () => props.team?.id,
  () => {
    mutationGen++
    adding.value = false
    busyMembers.value = {}
    licenseUpgradeMsg.value = ''
    mutationError.value = ''
    removeTarget.value = null
    removeDialogOpen.value = false
  },
)
onBeforeUnmount(() => {
  mutationGen++
})

function guardFor(member: TeamMemberRecord) {
  return getMemberActionGuard(callerRole.value, member.role, ownerCount.value)
}

async function handleAddMember(payload: { username: string; role: TeamRole }) {
  if (!props.team || !canManage.value || adding.value || !assignableRoles.value.includes(payload.role)) return
  const teamId = props.team.id
  const gen = mutationGen
  adding.value = true
  licenseUpgradeMsg.value = ''
  mutationError.value = ''
  try {
    await teamApi.addMember(teamId, payload)
    if (gen !== mutationGen) return
    addBarRef.value?.clear()
    toast({ title: '已添加团队成员', description: `@${payload.username} 已授予 ${payload.role} 角色`, variant: 'success' })
    emit('refresh')
  } catch (err) {
    if (gen !== mutationGen) return
    if (isLicenseUpgradeError(err)) {
      licenseUpgradeMsg.value = formatErrorMessage(err, '当前 Free Personal 授权仅支持单席位团队；升级至 Team 或 Enterprise 后可添加更多成员。')
    } else {
      mutationError.value = formatErrorMessage(err, '添加成员失败')
    }
  } finally {
    if (gen === mutationGen) adding.value = false
  }
}

async function handleRoleChange(member: TeamMemberRecord, value: unknown) {
  if (!props.team || typeof value !== 'string' || !TEAM_ROLES.includes(value as TeamRole)) return
  const nextRole = value as TeamRole
  if (nextRole === member.role || isMemberBusy(member.id) || !guardFor(member).canEditRole || !assignableRoles.value.includes(nextRole)) return
  const teamId = props.team.id
  const gen = mutationGen
  setMemberBusy(member.id, true)
  licenseUpgradeMsg.value = ''
  mutationError.value = ''
  try {
    await teamApi.updateMemberRole(teamId, member.id, { role: nextRole })
    if (gen !== mutationGen) return
    toast({ title: '成员角色已更新', description: `@${member.username} 已调整为 ${nextRole}`, variant: 'success' })
    emit('refresh')
  } catch (err) {
    if (gen !== mutationGen) return
    if (isLicenseUpgradeError(err)) {
      licenseUpgradeMsg.value = formatErrorMessage(err, '需要升级离线授权以执行此变更')
    } else {
      mutationError.value = formatErrorMessage(err, '更新成员角色失败')
    }
  } finally {
    if (gen === mutationGen) setMemberBusy(member.id, false)
  }
}

function promptRemove(member: TeamMemberRecord) {
  if (!guardFor(member).canRemove || isMemberBusy(member.id)) return
  removeTarget.value = member
  removeDialogOpen.value = true
}

function handleRemoveOpenChange(next: boolean) {
  if (!next && isRemoveBusy.value) return
  removeDialogOpen.value = next
}

async function confirmRemove() {
  if (!props.team || !removeTarget.value || isMemberBusy(removeTarget.value.id)) return
  const teamId = props.team.id
  const teamName = props.team.name
  const target = removeTarget.value
  const gen = mutationGen
  setMemberBusy(target.id, true)
  mutationError.value = ''
  try {
    await teamApi.removeMember(teamId, target.id)
    if (gen !== mutationGen) return
    toast({ title: '已移除团队成员', description: `@${target.username} 已从团队「${teamName}」移除`, variant: 'success' })
    removeDialogOpen.value = false
    removeTarget.value = null
    emit('refresh')
  } catch (err) {
    if (gen !== mutationGen) return
    mutationError.value = formatErrorMessage(err, '移除成员失败')
  } finally {
    if (gen === mutationGen) setMemberBusy(target.id, false)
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
        <Users class="size-5" />
      </div>
      <h2 class="text-base font-semibold text-foreground">尚未加入任何 AirTTY 团队</h2>
      <p class="mt-1 max-w-md text-sm text-muted-foreground">
        创建团队后即可配置五级 RBAC 成员角色、启用防篡改 SHA-256 审计链，并绑定 Slack 与 Linear 只读巡检连接器。
      </p>
      <Button class="mt-4" size="sm" @click="emit('create-team')">
        <Plus class="size-4" />
        新建首个团队
      </Button>
    </div>

    <template v-else>
      <div class="flex flex-col gap-2 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h2 class="text-base font-semibold text-foreground">团队成员与 RBAC 权限</h2>
          <p class="mt-0.5 text-sm text-muted-foreground">
            当前团队 <span class="mono text-foreground">{{ team.slug }}</span> · 您的角色为
            <span class="font-medium text-foreground">{{ team.myRole }}</span>，共
            <span class="font-medium text-foreground tabular-nums">{{ members.length }}</span> 名成员。
          </p>
        </div>
        <p class="text-xs text-muted-foreground tabular-nums">
          所有者数量：{{ ownerCount }}（系统强制保留至少 1 位 owner）
        </p>
      </div>

      <Alert v-if="licenseUpgradeMsg" class="border-amber-500/35 bg-amber-500/10 text-amber-900 dark:border-amber-400/35 dark:text-amber-200">
        <AlertTriangle class="size-4 text-amber-600 dark:text-amber-400" />
        <AlertTitle>需要 Team / Enterprise 授权以添加更多成员</AlertTitle>
        <AlertDescription class="flex flex-wrap items-center justify-between gap-2 pt-0.5">
          <span>{{ licenseUpgradeMsg }}</span>
          <Button type="button" variant="outline" size="xs" @click="emit('open-license')">查看授权与配额</Button>
        </AlertDescription>
      </Alert>

      <Alert v-if="errorMsg || mutationError" variant="destructive">
        <AlertDescription>{{ mutationError || errorMsg }}</AlertDescription>
      </Alert>

      <AddMemberBar v-if="canManage" ref="addBarRef" :team-id="team.id" :assignable-roles="assignableRoles" :busy="adding" @submit="handleAddMember" />
      <div v-else class="flex items-center gap-2 rounded-lg border bg-muted/25 px-3.5 py-2.5 text-xs text-muted-foreground">
        <Lock class="size-3.5 shrink-0" />
        <span>当前角色为 {{ team.myRole }}（只读视图），仅 owner 与 admin 可增删或调整团队成员角色。</span>
      </div>

      <ScrollArea class="w-full rounded-lg border">
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead class="min-w-[180px]">成员账号</TableHead>
              <TableHead class="min-w-[200px]">RBAC 角色</TableHead>
              <TableHead class="min-w-[220px]">权限说明</TableHead>
              <TableHead class="min-w-[140px]">加入时间</TableHead>
              <TableHead class="w-[88px] text-right">操作</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            <template v-if="loading && members.length === 0">
              <TableRow v-for="n in 3" :key="n">
                <TableCell colspan="5"><Skeleton class="h-8 w-full" /></TableCell>
              </TableRow>
            </template>
            <TableRow v-else-if="members.length === 0">
              <TableCell colspan="5" class="py-10 text-center text-sm text-muted-foreground">
                暂无成员记录
              </TableCell>
            </TableRow>
            <TableRow v-for="member in members" v-else :key="member.id">
              <TableCell>
                <div class="flex items-center gap-2">
                  <span class="font-medium text-foreground">@{{ member.username }}</span>
                  <span v-if="currentUserId && member.userId === currentUserId" class="text-xs text-muted-foreground">
                    (当前账号)
                  </span>
                </div>
                <div class="mono text-xs text-muted-foreground">{{ member.userId }}</div>
              </TableCell>
              <TableCell>
                <span
                  v-if="!guardFor(member).canEditRole"
                  :class="['inline-flex items-center rounded-full border px-2.5 py-0.5 text-xs font-medium', getRoleMeta(member.role).pillClass]"
                >
                  {{ getRoleMeta(member.role).label }}
                </span>
                <Select v-else :model-value="member.role" :disabled="isMemberBusy(member.id)" @update:model-value="handleRoleChange(member, $event)">
                  <SelectTrigger class="h-8 w-44 text-xs" :aria-label="`调整 ${member.username} 的角色`"><SelectValue /></SelectTrigger>
                  <SelectContent>
                    <SelectItem v-for="role in assignableRoles" :key="role" :value="role">{{ getRoleMeta(role).label }}</SelectItem>
                  </SelectContent>
                </Select>
              </TableCell>
              <TableCell class="text-xs text-muted-foreground">{{ getRoleMeta(member.role).description }}</TableCell>
              <TableCell class="text-xs text-muted-foreground tabular-nums">{{ formatUnixMs(member.createdAtUnixMs) }}</TableCell>
              <TableCell class="text-right">
                <Tooltip v-if="!guardFor(member).canRemove">
                  <TooltipTrigger as-child>
                    <span class="inline-flex">
                      <Button type="button" variant="ghost" size="icon-sm" disabled :aria-label="guardFor(member).reason">
                        <Trash2 class="size-3.5 text-muted-foreground" />
                      </Button>
                    </span>
                  </TooltipTrigger>
                  <TooltipContent side="left">{{ guardFor(member).reason }}</TooltipContent>
                </Tooltip>
                <Button v-else type="button" variant="ghost" size="icon-sm" class="text-muted-foreground hover:text-destructive" :disabled="isMemberBusy(member.id)" :aria-label="`移除成员 ${member.username}`" @click="promptRemove(member)">
                  <Trash2 class="size-3.5" />
                </Button>
              </TableCell>
            </TableRow>
          </TableBody>
        </Table>
        <ScrollBar orientation="horizontal" />
      </ScrollArea>
    </template>

    <AlertDialog :open="removeDialogOpen" @update:open="handleRemoveOpenChange">
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>确认移除团队成员？</AlertDialogTitle>
          <AlertDialogDescription>
            将把 <span class="font-medium text-foreground">@{{ removeTarget?.username }}</span>（{{ removeTarget?.role }}）从团队「{{ team?.name }}」移除，该操作会立即记录至防篡改审计链。
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel :disabled="isRemoveBusy">取消</AlertDialogCancel>
          <AlertDialogAction class="bg-destructive text-white hover:bg-destructive/90" :disabled="isRemoveBusy" @click.prevent="confirmRemove">
            {{ isRemoveBusy ? '移除中...' : '确认移除' }}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  </div>
</template>
