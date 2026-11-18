<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Ban,
  CheckCircle2,
  Edit3,
  Plus,
  RefreshCw,
  Search,
  Trash2,
  UserCog,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import { useAuthStore } from '@/stores/auth'
import type { UserInfo, UserRole } from '@/types/api'
import { formatBandwidthKbps, formatDateTime } from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Card } from '@/components/ui/card'
import { Button } from '@/components/ui/button'
import { Badge } from '@/components/ui/badge'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import { NativeSelect } from '@/components/ui/select'
import { Alert, AlertDescription } from '@/components/ui/alert'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'

const auth = useAuthStore()
const { toast } = useToast()

const users = ref<UserInfo[]>([])
const loading = ref(false)
const errorMsg = ref('')
const searchQuery = ref('')

// Create User Modal
const createOpen = ref(false)
const createUsername = ref('')
const createPassword = ref('')
const createRole = ref<UserRole>('user')
const createMaxNodes = ref(20)
const createRelayKbps = ref(4096)
const creating = ref(false)

// Edit User Modal
const editOpen = ref(false)
const editTarget = ref<UserInfo | null>(null)
const editRole = ref<UserRole>('user')
const editDisabled = ref(false)
const editMaxNodes = ref(20)
const editRelayKbps = ref(4096)
const editNewPassword = ref('')
const updating = ref(false)

// Delete User Modal
const deleteOpen = ref(false)
const deleteTarget = ref<UserInfo | null>(null)
const deleting = ref(false)

async function loadUsers() {
  loading.value = true
  errorMsg.value = ''
  try {
    users.value = await api.admin.listUsers()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '获取用户列表失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadUsers)

const filteredUsers = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  if (!q) return users.value
  return users.value.filter(
    (u) => u.username.toLowerCase().includes(q) || u.role.toLowerCase().includes(q),
  )
})

function openCreateModal() {
  createUsername.value = ''
  createPassword.value = ''
  createRole.value = 'user'
  createMaxNodes.value = 20
  createRelayKbps.value = 4096
  createOpen.value = true
}

async function submitCreateUser() {
  if (!createUsername.value.trim() || !createPassword.value) {
    toast({ title: '请填写用户名与初始密码', variant: 'destructive' })
    return
  }
  creating.value = true
  try {
    const created = await api.admin.createUser({
      username: createUsername.value.trim(),
      password: createPassword.value,
      role: createRole.value,
      maxNodes: Math.max(0, Math.floor(Number(createMaxNodes.value) || 0)),
      relayKbpsCap: Math.max(0, Math.floor(Number(createRelayKbps.value) || 0)),
    })
    users.value = [created, ...users.value]
    toast({
      title: '账号创建成功',
      description: `@${created.username} (${created.role}) 已生效`,
      variant: 'success',
    })
    createOpen.value = false
  } catch (err) {
    toast({
      title: '创建用户失败',
      description: err instanceof Error ? err.message : '请检查用户名是否重复',
      variant: 'destructive',
    })
  } finally {
    creating.value = false
  }
}

function openEditModal(user: UserInfo) {
  editTarget.value = user
  editRole.value = user.role === 'admin' ? 'admin' : 'user'
  editDisabled.value = user.disabled
  editMaxNodes.value = user.maxNodes
  editRelayKbps.value = user.relayKbpsCap
  editNewPassword.value = ''
  editOpen.value = true
}

async function submitEditUser() {
  if (!editTarget.value) return
  updating.value = true
  try {
    const payload = {
      disabled: editDisabled.value,
      role: editRole.value,
      maxNodes: Math.max(0, Math.floor(Number(editMaxNodes.value) || 0)),
      relayKbpsCap: Math.max(0, Math.floor(Number(editRelayKbps.value) || 0)),
      ...(editNewPassword.value.trim() ? { newPassword: editNewPassword.value.trim() } : {}),
    }
    const updated = await api.admin.updateUser(editTarget.value.id, payload)
    users.value = users.value.map((u) => (u.id === updated.id ? updated : u))
    if (auth.user?.id === updated.id) {
      await auth.refreshProfile()
    }
    toast({
      title: '用户策略与配额已更新',
      description: `@${updated.username} 的配置已立即生效`,
      variant: 'success',
    })
    editOpen.value = false
  } catch (err) {
    toast({
      title: '更新失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    updating.value = false
  }
}

async function quickToggleDisabled(user: UserInfo) {
  try {
    const updated = await api.admin.updateUser(user.id, {
      disabled: !user.disabled,
      role: user.role,
      maxNodes: user.maxNodes,
      relayKbpsCap: user.relayKbpsCap,
    })
    users.value = users.value.map((u) => (u.id === updated.id ? updated : u))
    toast({
      title: updated.disabled ? '账号已停用' : '账号已恢复启用',
      description: `@${updated.username}`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '状态变更失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  }
}

function openDeleteModal(user: UserInfo) {
  deleteTarget.value = user
  deleteOpen.value = true
}

async function confirmDeleteUser() {
  if (!deleteTarget.value) return
  const target = deleteTarget.value
  deleting.value = true
  try {
    await api.admin.deleteUser(target.id)
    users.value = users.value.filter((u) => u.id !== target.id)
    toast({
      title: '用户已永久删除',
      description: `账号 @${target.username} 及其名下设备已清理`,
      variant: 'success',
    })
    deleteOpen.value = false
  } catch (err) {
    toast({
      title: '删除用户失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    deleting.value = false
  }
}
</script>

<template>
  <div class="space-y-6">
    <!-- Top Action Bar -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="relative w-full sm:w-72">
        <Search class="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
        <Input v-model="searchQuery" placeholder="搜索用户名或角色..." class="pl-9" />
      </div>

      <div class="flex items-center gap-2">
        <Button variant="outline" size="default" :disabled="loading" @click="loadUsers">
          <RefreshCw class="h-4 w-4" :class="loading ? 'animate-spin' : ''" />
          刷新
        </Button>
        <Button @click="openCreateModal">
          <Plus class="h-4 w-4" />
          新建用户账号
        </Button>
      </div>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <Card class="overflow-hidden">
      <Table>
        <TableHeader>
          <TableRow>
            <TableHead>账号名称</TableHead>
            <TableHead>系统角色</TableHead>
            <TableHead>账号状态</TableHead>
            <TableHead>最大节点配额</TableHead>
            <TableHead>中继带宽上限 (relayKbpsCap)</TableHead>
            <TableHead>创建时间</TableHead>
            <TableHead class="text-right">操作管理</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          <TableRow v-if="filteredUsers.length === 0">
            <TableCell colspan="7" class="py-12 text-center text-muted-foreground">
              暂无匹配的用户记录
            </TableCell>
          </TableRow>

          <TableRow v-for="u in filteredUsers" :key="u.id">
            <TableCell>
              <div class="flex items-center gap-2">
                <span class="font-semibold text-foreground">@{{ u.username }}</span>
                <Badge v-if="auth.user?.id === u.id" variant="outline" class="text-[10px]">
                  当前登录
                </Badge>
              </div>
              <div class="font-mono text-[11px] text-muted-foreground">{{ u.id.slice(0, 12) }}</div>
            </TableCell>

            <TableCell>
              <Badge :variant="u.role === 'admin' ? 'default' : 'secondary'">
                {{ u.role === 'admin' ? '管理员 (admin)' : '普通用户 (user)' }}
              </Badge>
            </TableCell>

            <TableCell>
              <Badge :variant="u.disabled ? 'destructive' : 'success'">
                <Ban v-if="u.disabled" class="h-3 w-3" />
                <CheckCircle2 v-else class="h-3 w-3" />
                {{ u.disabled ? '已禁用' : '正常启用' }}
              </Badge>
            </TableCell>

            <TableCell class="font-mono text-xs">
              {{ u.maxNodes === 0 ? '不限节点' : `${u.maxNodes} 台` }}
            </TableCell>

            <TableCell class="font-mono text-xs">
              {{ formatBandwidthKbps(u.relayKbpsCap) }}
            </TableCell>

            <TableCell class="text-xs text-muted-foreground">
              {{ formatDateTime(u.createdAt) }}
            </TableCell>

            <TableCell class="text-right">
              <div class="inline-flex items-center justify-end gap-1.5">
                <Button variant="outline" size="sm" @click="openEditModal(u)">
                  <Edit3 class="h-3.5 w-3.5" />
                  配额与密保
                </Button>
                <Button
                  v-if="auth.user?.id !== u.id"
                  variant="ghost"
                  size="sm"
                  :class="u.disabled ? 'text-emerald-500' : 'text-amber-500'"
                  @click="quickToggleDisabled(u)"
                >
                  {{ u.disabled ? '启用' : '禁用' }}
                </Button>
                <Button
                  v-if="auth.user?.id !== u.id"
                  variant="ghost"
                  size="icon"
                  class="h-8 w-8 hover:text-destructive"
                  title="删除用户"
                  @click="openDeleteModal(u)"
                >
                  <Trash2 class="h-3.5 w-3.5" />
                </Button>
              </div>
            </TableCell>
          </TableRow>
        </TableBody>
      </Table>
    </Card>

    <!-- Create User Dialog -->
    <Dialog v-model:open="createOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle class="flex items-center gap-2">
            <UserCog class="h-4 w-4 text-primary" />
            新建平台用户账号
          </DialogTitle>
          <DialogDescription>
            手动创建租户或管理员账号，并指定设备上限与中继转发带宽配额。
          </DialogDescription>
        </DialogHeader>

        <form @submit.prevent="submitCreateUser" class="space-y-4">
          <div class="space-y-2">
            <Label for="new-user-name">用户名</Label>
            <Input id="new-user-name" v-model="createUsername" placeholder="输入登录用户名" />
          </div>

          <div class="space-y-2">
            <Label for="new-user-pass">初始登录密码</Label>
            <Input
              id="new-user-pass"
              v-model="createPassword"
              type="password"
              placeholder="设置初始密码"
            />
          </div>

          <div class="space-y-2">
            <Label>系统角色 (role)</Label>
            <NativeSelect v-model="createRole">
              <option value="user">普通用户 (user)</option>
              <option value="admin">系统管理员 (admin)</option>
            </NativeSelect>
          </div>

          <div class="grid gap-3 sm:grid-cols-2">
            <div class="space-y-2">
              <Label for="new-user-nodes">最大节点数 (0=不限)</Label>
              <Input id="new-user-nodes" v-model="createMaxNodes" type="number" min="0" />
            </div>

            <div class="space-y-2">
              <Label for="new-user-kbps">中继带宽上限 (Kbps)</Label>
              <Input id="new-user-kbps" v-model="createRelayKbps" type="number" min="0" />
            </div>
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" @click="createOpen = false">取消</Button>
            <Button type="submit" :disabled="creating">
              {{ creating ? '创建中...' : '确认创建' }}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Edit User Quota / Role / Reset Password Dialog -->
    <Dialog v-model:open="editOpen">
      <DialogContent class="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>编辑用户 @{{ editTarget?.username }} 配额与权限</DialogTitle>
          <DialogDescription>
            调整账号角色、封禁状态、节点数上限、中继速率配额或重置密码。
          </DialogDescription>
        </DialogHeader>

        <form @submit.prevent="submitEditUser" class="space-y-4">
          <div class="grid gap-4 sm:grid-cols-2">
            <div class="space-y-2">
              <Label>系统角色</Label>
              <NativeSelect
                v-model="editRole"
                :disabled="auth.user?.id === editTarget?.id"
              >
                <option value="user">普通用户 (user)</option>
                <option value="admin">系统管理员 (admin)</option>
              </NativeSelect>
            </div>

            <div class="flex items-center justify-between rounded-lg border border-border px-3.5 py-2.5">
              <div>
                <div class="text-xs font-medium">禁用此账号 (disabled)</div>
                <div class="text-[11px] text-muted-foreground">阻断登录与信令连接</div>
              </div>
              <Switch
                v-model="editDisabled"
                :disabled="auth.user?.id === editTarget?.id"
              />
            </div>
          </div>

          <div class="grid gap-4 sm:grid-cols-2">
            <div class="space-y-2">
              <Label for="edit-max-nodes">最大设备配额 (maxNodes)</Label>
              <Input id="edit-max-nodes" v-model="editMaxNodes" type="number" min="0" />
              <p class="text-[11px] text-muted-foreground">设为 0 表示不限制注册节点数</p>
            </div>

            <div class="space-y-2">
              <Label for="edit-relay-kbps">中继带宽上限 (Kbps)</Label>
              <Input id="edit-relay-kbps" v-model="editRelayKbps" type="number" min="0" />
              <div class="flex flex-wrap gap-1 text-[11px] text-muted-foreground">
                <button
                  v-for="preset in [1024, 4096, 10240, 0]"
                  :key="preset"
                  type="button"
                  class="rounded border border-border px-1.5 py-0.5 hover:border-primary/50 hover:text-foreground"
                  @click="editRelayKbps = preset"
                >
                  {{ preset === 0 ? '0 不限' : `${preset / 1024}Mbps` }}
                </button>
              </div>
            </div>
          </div>

          <div class="space-y-2">
            <Label for="edit-reset-pass">重置登录密码 (可选，留空则不修改)</Label>
            <Input
              id="edit-reset-pass"
              v-model="editNewPassword"
              type="password"
              autocomplete="new-password"
              placeholder="如需强制重置密码请输入新密码"
            />
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" @click="editOpen = false">取消</Button>
            <Button type="submit" :disabled="updating">
              {{ updating ? '保存中...' : '保存变更' }}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Delete User Dialog -->
    <Dialog v-model:open="deleteOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>确认删除用户 @{{ deleteTarget?.username }}</DialogTitle>
          <DialogDescription>
            删除该账号将同步清理其名下注册的所有组网节点、共享码与跨账号授权，此操作不可恢复。
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" @click="deleteOpen = false">取消</Button>
          <Button
            type="button"
            variant="destructive"
            :disabled="deleting"
            @click="confirmDeleteUser"
          >
            {{ deleting ? '删除中...' : '确认永久删除' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
