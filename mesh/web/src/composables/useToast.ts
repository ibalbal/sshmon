import { ref } from 'vue'

export interface ToastItem {
  id: number
  title: string
  description?: string
  variant?: 'default' | 'success' | 'destructive'
}

const toasts = ref<ToastItem[]>([])
let nextId = 1

export function useToast() {
  function dismiss(id: number) {
    toasts.value = toasts.value.filter((item) => item.id !== id)
  }

  function toast(payload: Omit<ToastItem, 'id'>, durationMs = 3600) {
    const id = nextId++
    toasts.value = [...toasts.value.slice(-4), { id, ...payload }]
    if (durationMs > 0) {
      window.setTimeout(() => dismiss(id), durationMs)
    }
    return id
  }

  return {
    toasts,
    toast,
    dismiss,
  }
}
