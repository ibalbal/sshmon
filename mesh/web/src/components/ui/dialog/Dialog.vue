<script setup lang="ts">
import { DialogRoot } from 'reka-ui'

defineProps<{
  open?: boolean
  defaultOpen?: boolean
}>()

const emit = defineEmits<{
  'update:open': [value: boolean]
}>()
</script>

<template>
  <DialogRoot
    :open="open"
    :default-open="defaultOpen"
    @update:open="(val: boolean) => emit('update:open', val)"
  >
    <slot />
  </DialogRoot>
</template>
