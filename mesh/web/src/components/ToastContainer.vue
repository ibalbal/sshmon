<script setup lang="ts">
import { CheckCircle2, AlertCircle, Info, X } from 'lucide-vue-next'
import { useToast } from '@/composables/useToast'

const { toasts, dismiss } = useToast()
</script>

<template>
  <div
    class="pointer-events-none fixed bottom-4 right-4 z-[100] flex w-full max-w-sm flex-col gap-2.5 px-4 sm:px-0"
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
        class="pointer-events-auto flex items-start gap-3 rounded-xl border border-border bg-popover/95 p-3.5 text-popover-foreground shadow-xl backdrop-blur-md"
      >
        <CheckCircle2
          v-if="item.variant === 'success'"
          class="mt-0.5 h-4 w-4 shrink-0 text-emerald-500"
        />
        <AlertCircle
          v-else-if="item.variant === 'destructive'"
          class="mt-0.5 h-4 w-4 shrink-0 text-rose-500"
        />
        <Info v-else class="mt-0.5 h-4 w-4 shrink-0 text-primary" />

        <div class="min-w-0 flex-1">
          <p class="text-sm font-medium leading-tight">{{ item.title }}</p>
          <p v-if="item.description" class="mt-1 text-xs text-muted-foreground break-words">
            {{ item.description }}
          </p>
        </div>

        <button
          type="button"
          @click="dismiss(item.id)"
          class="rounded-md p-1 text-muted-foreground hover:bg-secondary hover:text-foreground"
        >
          <X class="h-3.5 w-3.5" />
        </button>
      </div>
    </TransitionGroup>
  </div>
</template>
