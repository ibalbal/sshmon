<script setup lang="ts">
import { CheckCircle2, AlertCircle, Info, X } from 'lucide-vue-next'
import { useToast } from '@/composables/useToast'

const { toasts, dismiss } = useToast()
</script>

<template>
  <div
    class="pointer-events-none fixed bottom-4 right-4 z-[100] flex w-full max-w-[360px] flex-col gap-2 px-4 sm:px-0"
  >
    <TransitionGroup
      enter-active-class="transition duration-200 ease-out"
      enter-from-class="translate-y-2 opacity-0 scale-95"
      enter-to-class="translate-y-0 opacity-100 scale-100"
      leave-active-class="transition duration-150 ease-in"
      leave-from-class="opacity-100 scale-100"
      leave-to-class="opacity-0 scale-95"
    >
      <div
        v-for="item in toasts"
        :key="item.id"
        class="pointer-events-auto flex items-start gap-2.5 rounded-[10px] border border-[var(--border-hairline)] bg-[var(--card-bg)] p-3.5 text-[var(--ink-primary)] shadow-[0_4px_16px_rgba(15,23,42,0.08)] dark:shadow-[0_8px_24px_rgba(0,0,0,0.45)]"
      >
        <CheckCircle2
          v-if="item.variant === 'success'"
          class="mt-0.5 h-4 w-4 shrink-0 text-[var(--emerald)]"
        />
        <AlertCircle
          v-else-if="item.variant === 'destructive'"
          class="mt-0.5 h-4 w-4 shrink-0 text-[var(--rose)]"
        />
        <Info v-else class="mt-0.5 h-4 w-4 shrink-0 text-[var(--ink-secondary)]" />

        <div class="min-w-0 flex-1">
          <p class="text-[13px] font-semibold leading-snug text-[var(--ink-primary)]">
            {{ item.title }}
          </p>
          <p
            v-if="item.description"
            class="mt-0.5 break-words text-[12px] leading-relaxed text-[var(--ink-secondary)]"
          >
            {{ item.description }}
          </p>
        </div>

        <button
          type="button"
          class="rounded-[5px] p-1 text-[var(--ink-tertiary)] transition-colors hover:bg-[var(--surface-muted)] hover:text-[var(--ink-primary)]"
          aria-label="关闭通知"
          @click="dismiss(item.id)"
        >
          <X class="h-3.5 w-3.5" />
        </button>
      </div>
    </TransitionGroup>
  </div>
</template>
