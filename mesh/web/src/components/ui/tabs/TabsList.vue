<script setup lang="ts">
import type { HTMLAttributes } from 'vue'
import { TabsList as RekaTabsList } from 'reka-ui'
import { cn } from '@/lib/utils'

const props = defineProps<{ class?: HTMLAttributes['class'] }>()
</script>

<template>
  <RekaTabsList
    :class="
      cn(
        'inline-flex h-10 items-center justify-center rounded-lg border border-border bg-muted/60 p-1 text-muted-foreground',
        props.class,
      )
    "
  >
    <slot />
  </RekaTabsList>
</template>
