<script setup lang="ts">
import type { HTMLAttributes } from 'vue'
import { TabsContent as RekaTabsContent } from 'reka-ui'
import { cn } from '@/lib/utils'

const props = defineProps<{
  value: string
  class?: HTMLAttributes['class']
}>()
</script>

<template>
  <RekaTabsContent
    :value="value"
    :class="cn('mt-4 focus-visible:outline-none', props.class)"
  >
    <slot />
  </RekaTabsContent>
</template>
