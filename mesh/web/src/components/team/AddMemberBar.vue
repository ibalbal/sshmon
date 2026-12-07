<script setup lang="ts">
import { ref, watch } from 'vue'
import { UserPlus } from 'lucide-vue-next'
import type { TeamRole } from '@/types/team'
import { getRoleMeta } from '@/components/team/teamFormat'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'

const props = defineProps<{
  teamId: string
  assignableRoles: TeamRole[]
  busy: boolean
}>()

const emit = defineEmits<{
  (e: 'submit', payload: { username: string; role: TeamRole }): void
}>()

const username = ref('')
const role = ref<TeamRole>('viewer')

watch(
  () => props.teamId,
  () => {
    username.value = ''
    role.value = 'viewer'
  },
)

watch(
  () => props.assignableRoles,
  (roles) => {
    if (roles.length > 0 && !roles.includes(role.value)) {
      role.value = roles[roles.length - 1] ?? 'viewer'
    }
  },
)

function onRoleChange(value: unknown) {
  if (typeof value === 'string' && props.assignableRoles.includes(value as TeamRole)) {
    role.value = value as TeamRole
  }
}

function handleSubmit() {
  const trimmed = username.value.trim()
  if (!trimmed || props.busy) return
  emit('submit', { username: trimmed, role: role.value })
}

defineExpose({
  clear() {
    username.value = ''
  },
})
</script>

<template>
  <form
    class="flex flex-col gap-3 rounded-lg border bg-muted/25 p-4 md:flex-row md:items-end"
    @submit.prevent="handleSubmit"
  >
    <div class="min-w-0 flex-1 space-y-1.5">
      <Label for="add-member-username" class="text-xs">添加成员用户名</Label>
      <Input
        id="add-member-username"
        v-model="username"
        maxlength="64"
        placeholder="输入已有平台账号的 username"
        autocomplete="off"
        :disabled="busy"
      />
    </div>
    <div class="w-full space-y-1.5 md:w-52">
      <Label for="add-member-role" class="text-xs">初始 RBAC 角色</Label>
      <Select :model-value="role" :disabled="busy" @update:model-value="onRoleChange">
        <SelectTrigger id="add-member-role" class="w-full">
          <SelectValue placeholder="选择角色" />
        </SelectTrigger>
        <SelectContent>
          <SelectItem v-for="item in assignableRoles" :key="item" :value="item">
            {{ getRoleMeta(item).label }}
          </SelectItem>
        </SelectContent>
      </Select>
    </div>
    <Button type="submit" size="sm" class="h-9 shrink-0" :disabled="busy || !username.trim()">
      <UserPlus class="size-3.5" />
      {{ busy ? '添加中...' : '添加成员' }}
    </Button>
  </form>
</template>
