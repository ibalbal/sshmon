<script setup lang="ts">
import { ref, watch } from 'vue'
import { KeyRound } from 'lucide-vue-next'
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
import { Alert, AlertDescription } from '@/components/ui/alert'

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
const submitting = ref(false)
const errorMsg = ref('')

watch(
  () => props.open,
  (isOpen) => {
    if (isOpen) {
      currentPassword.value = ''
      newPassword.value = ''
      confirmPassword.value = ''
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
    <DialogContent class="sm:max-w-md">
      <DialogHeader>
        <DialogTitle class="flex items-center gap-2">
          <KeyRound class="h-4 w-4 text-primary" />
          修改账号密码
        </DialogTitle>
        <DialogDescription>
          修改后当前浏览器会话保持有效，其他客户端刷新令牌时需重新验证。
        </DialogDescription>
      </DialogHeader>

      <form @submit.prevent="handleSubmit" class="space-y-4">
        <Alert v-if="errorMsg" variant="destructive">
          <AlertDescription>{{ errorMsg }}</AlertDescription>
        </Alert>

        <div class="space-y-2">
          <Label for="cur-pass">当前密码</Label>
          <Input
            id="cur-pass"
            v-model="currentPassword"
            type="password"
            autocomplete="current-password"
            placeholder="请输入当前密码"
          />
        </div>

        <div class="space-y-2">
          <Label for="new-pass">新密码</Label>
          <Input
            id="new-pass"
            v-model="newPassword"
            type="password"
            autocomplete="new-password"
            placeholder="至少 6 位字符"
          />
        </div>

        <div class="space-y-2">
          <Label for="confirm-pass">确认新密码</Label>
          <Input
            id="confirm-pass"
            v-model="confirmPassword"
            type="password"
            autocomplete="new-password"
            placeholder="再次输入新密码"
          />
        </div>

        <DialogFooter>
          <Button type="button" variant="outline" @click="emit('update:open', false)">
            取消
          </Button>
          <Button type="submit" :disabled="submitting">
            {{ submitting ? '提交中...' : '确认修改' }}
          </Button>
        </DialogFooter>
      </form>
    </DialogContent>
  </Dialog>
</template>
