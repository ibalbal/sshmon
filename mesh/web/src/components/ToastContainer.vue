<script setup lang="ts">
import { AlertCircle, CheckCircle2, Info, X } from 'lucide-vue-next'
import { useToast } from '@/composables/useToast'
import { Button } from '@/components/ui/button'

const { toasts, dismiss } = useToast()
</script>

<template>
  <div
    class="pointer-events-none fixed right-4 bottom-4 z-[100] flex w-full max-w-[360px] flex-col gap-2 px-4 sm:px-0"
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
        role="status"
        class="bg-popover text-popover-foreground border-border pointer-events-auto flex items-start gap-2.5 rounded-lg border p-3.5 shadow-md"
      >
        <CheckCircle2
          v-if="item.variant === 'success'"
          class="mt-0.5 size-4 shrink-0 text-emerald-600 dark:text-emerald-400"
        />
        <AlertCircle
          v-else-if="item.variant === 'destructive'"
          class="text-destructive mt-0.5 size-4 shrink-0"
        />
        <Info v-else class="text-muted-foreground mt-0.5 size-4 shrink-0" />

        <div class="min-w-0 flex-1">
          <p class="text-popover-foreground text-sm font-medium leading-snug">
            {{ item.title }}
          </p>
          <p
            v-if="item.description"
            class="text-muted-foreground mt-0.5 break-words text-xs leading-relaxed"
          >
            {{ item.description }}
          </p>
        </div>

        <Button
          type="button"
          variant="ghost"
          size="icon-xs"
          class="text-muted-foreground hover:text-foreground -mt-0.5 -mr-1 shrink-0"
          aria-label="关闭通知"
          @click="dismiss(item.id)"
        >
          <X class="size-3.5" />
        </Button>
      </div>
    </TransitionGroup>
  </div>
</template>
