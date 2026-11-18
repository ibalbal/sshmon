<script setup lang="ts">
import { DialogClose as RekaDialogClose } from 'reka-ui'

defineProps<{ asChild?: boolean }>()
</script>

<template>
  <RekaDialogClose :as-child="asChild">
    <slot />
  </RekaDialogClose>
</template>
