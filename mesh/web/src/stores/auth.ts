import { computed, ref } from 'vue'
import { defineStore } from 'pinia'
import {
  api,
  loadStoredSession,
  onSessionChanged,
  saveStoredSession,
  type StoredAuthSession,
} from '@/lib/api'
import { getPasskeyAssertion } from '@/lib/webauthn'
import type { AuthRequest, AuthResponse, ChangePasswordRequest } from '@/types/api'

export const useAuthStore = defineStore('auth', () => {
  const session = ref<StoredAuthSession | null>(loadStoredSession())
  const initialized = ref(false)

  onSessionChanged((next) => {
    session.value = next
  })

  const user = computed(() => session.value?.user ?? null)
  const isAuthenticated = computed(() => Boolean(session.value?.accessToken && session.value?.user))
  const isAdmin = computed(() => session.value?.user?.role === 'admin')

  function applyAuthResponse(res: AuthResponse) {
    saveStoredSession({
      accessToken: res.accessToken,
      refreshToken: res.refreshToken,
      expiresAt: res.expiresAt,
      serverPublicKey: res.serverPublicKey,
      user: res.user,
    })
  }

  async function login(payload: AuthRequest) {
    const res = await api.auth.login(payload)
    applyAuthResponse(res)
    return res
  }

  async function loginWithPasskey(
    username?: string,
    mediation: 'optional' | 'conditional' = 'optional',
    signal?: AbortSignal,
  ) {
    const trimmed = username?.trim()
    const begin = await api.auth.beginPasskeyLogin(trimmed || undefined)
    const credential = await getPasskeyAssertion(begin.publicKey, {
      mediation,
      signal,
    })
    const res = await api.auth.finishPasskeyLogin({
      challengeId: begin.challengeId,
      credential,
    })
    applyAuthResponse(res)
    return res
  }

  async function register(payload: AuthRequest) {
    const res = await api.auth.register(payload)
    applyAuthResponse(res)
    return res
  }

  async function refreshProfile() {
    if (!session.value?.accessToken) {
      initialized.value = true
      return null
    }
    try {
      const me = await api.auth.me()
      if (session.value) {
        saveStoredSession({
          ...session.value,
          user: me,
        })
      }
      return me
    } catch {
      return null
    } finally {
      initialized.value = true
    }
  }

  async function changePassword(payload: ChangePasswordRequest) {
    const res = await api.auth.changePassword(payload)
    if (res.accessToken && res.refreshToken && res.user) {
      saveStoredSession({
        accessToken: res.accessToken,
        refreshToken: res.refreshToken,
        expiresAt: res.expiresAt ?? session.value?.expiresAt ?? 0,
        serverPublicKey: res.serverPublicKey ?? session.value?.serverPublicKey ?? '',
        user: res.user,
      })
    }
    return res
  }

  function logout() {
    const prevRefresh = session.value?.refreshToken
    saveStoredSession(null)
    if (prevRefresh) {
      void api.auth.logout(prevRefresh).catch(() => {})
    }
  }

  return {
    session,
    user,
    initialized,
    isAuthenticated,
    isAdmin,
    login,
    loginWithPasskey,
    register,
    refreshProfile,
    changePassword,
    logout,
  }
})
