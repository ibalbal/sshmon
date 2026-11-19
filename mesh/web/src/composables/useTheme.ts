import { ref } from 'vue'

export type ThemeMode = 'dark' | 'light'

const STORAGE_KEY = 'sshmon-theme'

const initialMode: ThemeMode = (() => {
  try {
    const saved = localStorage.getItem(STORAGE_KEY)
    return saved === 'dark' ? 'dark' : 'light'
  } catch {
    return 'light'
  }
})()

const theme = ref<ThemeMode>(initialMode)

function syncDomTheme(mode: ThemeMode) {
  if (typeof document !== 'undefined') {
    document.documentElement.classList.toggle('dark', mode === 'dark')
  }
}

function applyTheme(mode: ThemeMode) {
  theme.value = mode
  syncDomTheme(mode)
  try {
    localStorage.setItem(STORAGE_KEY, mode)
  } catch {
    // ignore storage errors
  }
}

syncDomTheme(initialMode)

export function useTheme() {
  function toggleTheme() {
    applyTheme(theme.value === 'dark' ? 'light' : 'dark')
  }

  return {
    theme,
    setTheme: applyTheme,
    toggleTheme,
  }
}
