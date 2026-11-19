<script setup lang="ts">
import { ref } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { AlertCircle, Eye, EyeOff, Moon, Sun } from 'lucide-vue-next'
import { useAuthStore } from '@/stores/auth'
import { useTheme } from '@/composables/useTheme'
import { useToast } from '@/composables/useToast'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Button } from '@/components/ui/button'

const auth = useAuthStore()
const router = useRouter()
const route = useRoute()
const { theme, toggleTheme } = useTheme()
const { toast } = useToast()

const activeTab = ref<'login' | 'register'>('login')

const loginUsername = ref('')
const loginPassword = ref('')
const showLoginPassword = ref(false)

const regUsername = ref('')
const regPassword = ref('')
const regConfirm = ref('')
const showRegPassword = ref(false)

const loading = ref(false)
const errorMsg = ref('')

function switchTab(tab: 'login' | 'register') {
  activeTab.value = tab
  errorMsg.value = ''
}

function navigateAfterAuth() {
  const redirect = typeof route.query.redirect === 'string' ? route.query.redirect : ''
  if (redirect && redirect.startsWith('/')) {
    router.replace(redirect)
  } else {
    router.replace('/my-nodes')
  }
}

async function handleLogin() {
  errorMsg.value = ''
  if (!loginUsername.value.trim() || !loginPassword.value) {
    errorMsg.value = '请输入用户名与登录密码'
    return
  }

  loading.value = true
  try {
    const res = await auth.login({
      username: loginUsername.value.trim(),
      password: loginPassword.value,
    })
    toast({
      title: `欢迎回来，@${res.user.username}`,
      description:
        res.user.role === 'admin'
          ? '已登录平台治理与个人云监控工作台'
          : '已进入个人异地组网与云监控工作台',
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '登录失败，请检查账号或密码'
  } finally {
    loading.value = false
  }
}

async function handleRegister() {
  errorMsg.value = ''
  const username = regUsername.value.trim()
  if (!username || !regPassword.value) {
    errorMsg.value = '请填写新账号用户名与登录密码'
    return
  }
  if (regPassword.value.length < 6) {
    errorMsg.value = '密码长度至少为 6 位字符'
    return
  }
  if (regPassword.value !== regConfirm.value) {
    errorMsg.value = '两次输入的密码不一致'
    return
  }

  loading.value = true
  try {
    const res = await auth.register({
      username,
      password: regPassword.value,
    })
    toast({
      title: '账号注册成功',
      description:
        res.user.role === 'admin'
          ? '系统首个账号已自动授予平台管理员权限'
          : `欢迎加入 SSH Mon，@${res.user.username}`,
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '注册失败，当前可能未开启开放注册'
  } finally {
    loading.value = false
  }
}
</script>

<template>
  <div
    class="mesh-grid-bg relative flex min-h-screen flex-col items-center justify-center px-4 py-10 text-[var(--ink-primary)]"
  >
    <!-- Top-Right Theme Toggle -->
    <div class="fixed right-5 top-5 z-20">
      <button
        type="button"
        class="inline-flex h-8 w-8 items-center justify-center rounded-[8px] border border-[var(--border-hairline)] bg-[var(--card-bg)] text-[var(--ink-secondary)] shadow-[0_1px_2px_rgba(15,23,42,0.04)] dark:shadow-none transition-colors hover:border-[var(--border-strong)] hover:text-[var(--ink-primary)]"
        :title="theme === 'dark' ? '切换浅色纸感模式' : '切换 Obsidian 深色模式'"
        :aria-label="theme === 'dark' ? '切换浅色纸感模式' : '切换 Obsidian 深色模式'"
        @click="toggleTheme"
      >
        <Sun v-if="theme === 'dark'" class="h-4 w-4 text-amber-400" />
        <Moon v-else class="h-4 w-4" />
      </button>
    </div>

    <!-- Centered 400px Clerk / Vercel Style Auth Card -->
    <div class="w-full max-w-[400px]">
      <!-- Brand Header -->
      <div class="mb-6 flex flex-col items-center text-center">
        <div class="mb-3.5 flex items-center gap-2.5">
          <span
            class="inline-flex h-7 w-7 items-center justify-center rounded-[8px] bg-[#0F172A] dark:bg-[#161B24] dark:border dark:border-[var(--border-strong)] shadow-[0_1px_2px_rgba(15,23,42,0.18)] dark:shadow-none"
          >
            <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <path
                d="M3.2 13L6.4 3M7.2 13L10.4 3M11.2 13L14.4 3"
                class="stroke-emerald-500 dark:stroke-emerald-400"
                stroke-width="1.9"
                stroke-linecap="round"
              />
            </svg>
          </span>
          <span class="text-[16px] font-bold tracking-[-0.025em] text-[var(--ink-primary)]">
            SSH Mon
          </span>
          <span
            class="mono rounded-[5px] border border-[var(--border-hairline)] bg-[var(--card-bg)] px-1.5 py-0.5 text-[10.5px] font-medium text-[var(--ink-tertiary)]"
          >
            v0.7
          </span>
        </div>

        <h1 class="text-[20px] font-bold tracking-[-0.025em] text-[var(--ink-primary)]">
          {{ activeTab === 'login' ? '登录云端控制台' : '注册租户工作台账号' }}
        </h1>
        <p class="mt-1 text-[12.5px] text-[var(--ink-tertiary)]">
          零信任异地组网、跨号共享票据与 7×24 实时监控中心
        </p>
      </div>

      <!-- Main 1px Hairline Auth Card -->
      <div class="v4-card p-6">
        <!-- Concentric Segmented Mode Switcher -->
        <div class="v4-seg-tabs mb-5 grid w-full grid-cols-2" role="tablist">
          <button
            type="button"
            role="tab"
            :aria-selected="activeTab === 'login'"
            class="v4-seg-tab"
            :class="{ active: activeTab === 'login' }"
            @click="switchTab('login')"
          >
            账号登录
          </button>
          <button
            type="button"
            role="tab"
            :aria-selected="activeTab === 'register'"
            class="v4-seg-tab"
            :class="{ active: activeTab === 'register' }"
            @click="switchTab('register')"
          >
            注册新账号
          </button>
        </div>

        <!-- Crisp Error Alert -->
        <div
          v-if="errorMsg"
          role="alert"
          class="mb-4 flex items-start gap-2 rounded-[8px] border border-[var(--rose-border)] bg-[var(--rose-soft)] px-3 py-2.5 text-[12.5px] text-[var(--rose)]"
        >
          <AlertCircle class="mt-0.5 h-4 w-4 shrink-0" />
          <span class="leading-snug">{{ errorMsg }}</span>
        </div>

        <!-- Login Form -->
        <form v-if="activeTab === 'login'" class="space-y-4" @submit.prevent="handleLogin">
          <div class="space-y-1.5">
            <Label for="login-username" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
              用户名
            </Label>
            <Input
              id="login-username"
              v-model="loginUsername"
              autocomplete="username"
              placeholder="输入账号名，例如 admin"
              class="h-9 bg-[var(--control-bg)] text-[13px]"
            />
          </div>

          <div class="space-y-1.5">
            <Label for="login-password" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
              登录密码
            </Label>
            <div class="relative">
              <Input
                id="login-password"
                v-model="loginPassword"
                :type="showLoginPassword ? 'text' : 'password'"
                autocomplete="current-password"
                placeholder="输入登录密码"
                class="h-9 bg-[var(--control-bg)] pr-9 text-[13px]"
              />
              <button
                type="button"
                class="absolute inset-y-0 right-0 flex w-9 items-center justify-center text-[var(--ink-tertiary)] hover:text-[var(--ink-primary)]"
                :aria-label="showLoginPassword ? '隐藏密码' : '显示密码'"
                @click="showLoginPassword = !showLoginPassword"
              >
                <EyeOff v-if="showLoginPassword" class="h-3.5 w-3.5" />
                <Eye v-else class="h-3.5 w-3.5" />
              </button>
            </div>
          </div>

          <Button type="submit" class="mt-1 h-9 w-full text-[13px] font-semibold" :disabled="loading">
            {{ loading ? '正在验证身份...' : '登录控制台' }}
          </Button>
        </form>

        <!-- Register Form -->
        <form v-else class="space-y-4" @submit.prevent="handleRegister">
          <div class="space-y-1.5">
            <Label for="reg-username" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
              新用户名
            </Label>
            <Input
              id="reg-username"
              v-model="regUsername"
              autocomplete="username"
              placeholder="字母、数字或下划线"
              class="h-9 bg-[var(--control-bg)] text-[13px]"
            />
          </div>

          <div class="space-y-1.5">
            <Label for="reg-password" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
              设置密码
            </Label>
            <div class="relative">
              <Input
                id="reg-password"
                v-model="regPassword"
                :type="showRegPassword ? 'text' : 'password'"
                autocomplete="new-password"
                placeholder="至少 6 位字符"
                class="h-9 bg-[var(--control-bg)] pr-9 text-[13px]"
              />
              <button
                type="button"
                class="absolute inset-y-0 right-0 flex w-9 items-center justify-center text-[var(--ink-tertiary)] hover:text-[var(--ink-primary)]"
                :aria-label="showRegPassword ? '隐藏密码' : '显示密码'"
                @click="showRegPassword = !showRegPassword"
              >
                <EyeOff v-if="showRegPassword" class="h-3.5 w-3.5" />
                <Eye v-else class="h-3.5 w-3.5" />
              </button>
            </div>
          </div>

          <div class="space-y-1.5">
            <Label for="reg-confirm" class="text-[12.5px] font-medium text-[var(--ink-secondary)]">
              确认密码
            </Label>
            <Input
              id="reg-confirm"
              v-model="regConfirm"
              :type="showRegPassword ? 'text' : 'password'"
              autocomplete="new-password"
              placeholder="再次输入登录密码"
              class="h-9 bg-[var(--control-bg)] text-[13px]"
            />
          </div>

          <Button type="submit" class="mt-1 h-9 w-full text-[13px] font-semibold" :disabled="loading">
            {{ loading ? '正在创建账号...' : '注册并进入工作台' }}
          </Button>

          <p class="text-center text-[11.5px] text-[var(--ink-tertiary)]">
            若平台管理员已关闭自助注册，请联系管理员开通租户配额。
          </p>
        </form>
      </div>

      <!-- Crisp Security Footnote -->
      <div
        class="mt-5 flex items-center justify-center gap-2 text-[11.5px] text-[var(--ink-tertiary)]"
      >
        <span>QUIC + Ed25519 票据验签</span>
        <span>·</span>
        <span>双端口 STUN 穿透</span>
        <span>·</span>
        <span>零落盘快照池</span>
      </div>
    </div>
  </div>
</template>
