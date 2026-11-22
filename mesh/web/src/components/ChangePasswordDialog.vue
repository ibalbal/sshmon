<script setup lang="ts">
import { ref, watch } from 'vue'
import { AlertCircle, Eye, EyeOff, KeyRound } from 'lucide-vue-next'
import { useAuthStore } from '@/stores/auth'
import { useToast } from '@/composables/useToast'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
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
  if (newPassword.value.length < 8) {
    errorMsg.value = '安全策略要求新密码长度至少为 8 位字符'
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
    <DialogContent class="sm:max-w-[425px]">
      <DialogHeader>
        <DialogTitle class="flex items-center gap-2 text-base font-semibold">
          <KeyRound class="text-muted-foreground size-4" />
          <span>修改账号登录密码</span>
        </DialogTitle>
        <DialogDescription>
          修改后所有其他设备的访问令牌与刷新凭证将立即作废并断开连接，当前浏览器自动切换为新凭证。
        </DialogDescription>
      </DialogHeader>

      <form class="space-y-4" @submit.prevent="handleSubmit">
        <Alert
          v-if="errorMsg"
          variant="destructive"
          class="border-destructive/30 bg-destructive/5 py-2.5"
        >
          <AlertCircle />
          <AlertDescription>{{ errorMsg }}</AlertDescription>
        </Alert>

        <div class="space-y-2">
          <div class="flex items-center justify-between">
            <Label for="cur-pass">当前密码</Label>
            <Button
              type="button"
              variant="ghost"
              size="xs"
              class="text-muted-foreground hover:text-foreground h-6 px-1.5 text-xs font-normal"
              @click="showPasswords = !showPasswords"
            >
              <EyeOff v-if="showPasswords" class="size-3" />
              <Eye v-else class="size-3" />
              <span>{{ showPasswords ? '隐藏明文' : '显示明文' }}</span>
            </Button>
          </div>
          <Input
            id="cur-pass"
            v-model="currentPassword"
            :type="showPasswords ? 'text' : 'password'"
            autocomplete="current-password"
            placeholder="输入当前登录密码"
          />
        </div>

        <div class="space-y-2">
          <Label for="new-pass">新密码</Label>
          <Input
            id="new-pass"
            v-model="newPassword"
            :type="showPasswords ? 'text' : 'password'"
            autocomplete="new-password"
            placeholder="至少 8 位字符"
          />
        </div>

        <div class="space-y-2">
          <Label for="confirm-pass">确认新密码</Label>
          <Input
            id="confirm-pass"
            v-model="confirmPassword"
            :type="showPasswords ? 'text' : 'password'"
            autocomplete="new-password"
            placeholder="再次输入新密码"
          />
        </div>

        <DialogFooter class="pt-2">
          <Button
            type="button"
            variant="outline"
            size="sm"
            @click="emit('update:open', false)"
          >
            取消
          </Button>
          <Button type="submit" size="sm" :disabled="submitting">
            {{ submitting ? '正在保存...' : '确认修改' }}
          </Button>
        </DialogFooter>
      </form>
    </DialogContent>
  </Dialog>
</template>
