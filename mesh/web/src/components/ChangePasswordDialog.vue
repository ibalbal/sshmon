<script setup lang="ts">
import { ref, watch } from 'vue'
import { AlertCircle, Eye, EyeOff, KeyRound } from 'lucide-vue-next'
import { useAuthStore } from '@/stores/auth'
import { useToast } from '@/composables/useToast'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'

const props = defineProps<{
  open: boolean
}>()

const emit = defineEmits<{
  'update:open': [value: boolean]
}>()

const auth = useAuthStore()
const { toast } = useToast()

const currentPassword = ref('')
const newPassword = ref('')
const confirmPassword = ref('')
const showPasswords = ref(false)
const submitting = ref(false)
const errorMsg = ref('')

watch(
  () => props.open,
  (isOpen) => {
    if (isOpen) {
      currentPassword.value = ''
      newPassword.value = ''
      confirmPassword.value = ''
      showPasswords.value = false
      errorMsg.value = ''
    }
  },
)

async function handleSubmit() {
  errorMsg.value = ''
  if (!currentPassword.value || !newPassword.value) {
    errorMsg.value = '请填写当前密码与新密码'
    return
  }
  if (newPassword.value.length < 6) {
    errorMsg.value = '新密码长度至少为 6 位字符'
    return
  }
  if (newPassword.value !== confirmPassword.value) {
    errorMsg.value = '两次输入的新密码不一致'
    return
  }

  submitting.value = true
  try {
    await auth.changePassword({
      currentPassword: currentPassword.value,
      newPassword: newPassword.value,
    })
    toast({
      title: '密码修改成功',
      description: '您的账号登录凭证已安全更新',
      variant: 'success',
    })
    emit('update:open', false)
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '修改密码失败'
  } finally {
    submitting.value = false
  }
}
</script>

<template>
  <Dialog :open="open" @update:open="(val) => emit('update:open', val)">
    <DialogContent
      class="sm:max-w-[400px] border-[var(--border-hairline)] bg-[var(--card-bg)] p-6 shadow-xl"
    >
      <DialogHeader>
        <DialogTitle class="flex items-center gap-2 text-[15px] font-semibold text-[var(--ink-primary)]">
          <span
            class="inline-flex h-6 w-6 items-center justify-center rounded-[6px] border border-[var(--border-hairline)] bg-[var(--surface-subtle)] text-[var(--ink-primary)]"
          >
            <KeyRound class="h-3.5 w-3.5" />
          </span>
          修改账号登录密码
        </DialogTitle>
        <DialogDescription class="text-[12px] text-[var(--ink-tertiary)]">
          修改后当前浏览器会话保持有效，其他终端刷新令牌时需重新登录。
        </DialogDescription>
      </DialogHeader>

      <form class="space-y-3.5" @submit.prevent="handleSubmit">
        <div
          v-if="errorMsg"
          role="alert"
          class="flex items-start gap-2 rounded-[8px] border border-[var(--rose-border)] bg-[var(--rose-soft)] px-3 py-2 text-[12px] text-[var(--rose)]"
        >
          <AlertCircle class="mt-0.5 h-3.5 w-3.5 shrink-0" />
          <span>{{ errorMsg }}</span>
        </div>

        <div class="space-y-1.5">
          <div class="flex items-center justify-between">
            <Label for="cur-pass" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
              当前密码
            </Label>
            <button
              type="button"
              class="inline-flex items-center gap-1 text-[11.5px] text-[var(--ink-tertiary)] hover:text-[var(--ink-primary)]"
              @click="showPasswords = !showPasswords"
            >
              <EyeOff v-if="showPasswords" class="h-3 w-3" />
              <Eye v-else class="h-3 w-3" />
              <span>{{ showPasswords ? '隐藏明文' : '显示明文' }}</span>
            </button>
          </div>
          <Input
            id="cur-pass"
            v-model="currentPassword"
            :type="showPasswords ? 'text' : 'password'"
            autocomplete="current-password"
            placeholder="输入当前登录密码"
            class="h-9 bg-[var(--control-bg)] text-[13px]"
          />
        </div>

        <div class="space-y-1.5">
          <Label for="new-pass" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
            新密码
          </Label>
          <Input
            id="new-pass"
            v-model="newPassword"
            :type="showPasswords ? 'text' : 'password'"
            autocomplete="new-password"
            placeholder="至少 6 位字符"
            class="h-9 bg-[var(--control-bg)] text-[13px]"
          />
        </div>

        <div class="space-y-1.5">
          <Label for="confirm-pass" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
            确认新密码
          </Label>
          <Input
            id="confirm-pass"
            v-model="confirmPassword"
            :type="showPasswords ? 'text' : 'password'"
            autocomplete="new-password"
            placeholder="再次输入新密码"
            class="h-9 bg-[var(--control-bg)] text-[13px]"
          />
        </div>

        <DialogFooter class="pt-2">
          <Button
            type="button"
            variant="outline"
            size="sm"
            class="h-8 text-[12.5px]"
            @click="emit('update:open', false)"
          >
            取消
          </Button>
          <Button type="submit" size="sm" class="h-8 text-[12.5px] font-semibold" :disabled="submitting">
            {{ submitting ? '正在保存...' : '确认修改' }}
          </Button>
        </DialogFooter>
      </form>
    </DialogContent>
  </Dialog>
</template>
