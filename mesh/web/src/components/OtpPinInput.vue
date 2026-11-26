<script setup lang="ts">
import { computed, nextTick, onMounted, ref, watch } from 'vue'

const props = withDefaults(
  defineProps<{
    modelValue: string
    length?: number
    disabled?: boolean
    autofocus?: boolean
    invalid?: boolean
  }>(),
  {
    length: 6,
    disabled: false,
    autofocus: false,
    invalid: false,
  },
)

const emit = defineEmits<{
  'update:modelValue': [value: string]
  complete: [code: string]
}>()

const inputRefs = ref<Array<HTMLInputElement | null>>([])

function setInputRef(el: unknown, index: number) {
  inputRefs.value[index] = el instanceof HTMLInputElement ? el : null
}

const digits = computed<string[]>(() => {
  const clean = (props.modelValue ?? '').replace(/\D/g, '').slice(0, props.length)
  return Array.from({ length: props.length }, (_, idx) => clean[idx] ?? '')
})

function focusBox(index: number) {
  const clamped = Math.max(0, Math.min(props.length - 1, index))
  const el = inputRefs.value[clamped]
  if (el) {
    el.focus()
    el.select()
  }
}

function focus() {
  const firstEmpty = digits.value.findIndex((d) => !d)
  focusBox(firstEmpty === -1 ? props.length - 1 : firstEmpty)
}

defineExpose({ focus })

function commitDigits(nextArr: string[], focusTarget?: number) {
  const joined = nextArr.join('').replace(/\D/g, '').slice(0, props.length)
  emit('update:modelValue', joined)
  if (typeof focusTarget === 'number') {
    void nextTick(() => focusBox(focusTarget))
  }
  if (joined.length === props.length && nextArr.every((ch) => /^\d$/.test(ch))) {
    emit('complete', joined)
  }
}

function handleInput(index: number, event: Event) {
  const target = event.target as HTMLInputElement
  const rawDigits = (target.value ?? '').replace(/\D/g, '')
  const next = digits.value.slice()

  if (!rawDigits) {
    next[index] = ''
    commitDigits(next)
    return
  }

  // Handle multi-digit autofill (e.g., iOS / macOS Apple Passwords one-time-code fill)
  if (rawDigits.length > 1) {
    const startIdx = rawDigits.length >= props.length ? 0 : index
    for (let i = 0; i < rawDigits.length && startIdx + i < props.length; i++) {
      next[startIdx + i] = rawDigits[i]
    }
    target.value = next[index] ?? ''
    const nextFocus = Math.min(props.length - 1, startIdx + rawDigits.length)
    commitDigits(next, nextFocus)
    return
  }

  next[index] = rawDigits[0]
  target.value = rawDigits[0]
  const nextFocus = index < props.length - 1 ? index + 1 : index
  commitDigits(next, nextFocus)
}

function handleKeydown(index: number, event: KeyboardEvent) {
  if (props.disabled) return

  if (event.key === 'Backspace') {
    event.preventDefault()
    const next = digits.value.slice()
    if (next[index]) {
      next[index] = ''
      commitDigits(next, index)
    } else if (index > 0) {
      next[index - 1] = ''
      commitDigits(next, index - 1)
    }
    return
  }

  if (event.key === 'ArrowLeft' && index > 0) {
    event.preventDefault()
    focusBox(index - 1)
    return
  }

  if (event.key === 'ArrowRight' && index < props.length - 1) {
    event.preventDefault()
    focusBox(index + 1)
    return
  }

  if (/^\d$/.test(event.key)) {
    event.preventDefault()
    const next = digits.value.slice()
    next[index] = event.key
    const nextFocus = index < props.length - 1 ? index + 1 : index
    commitDigits(next, nextFocus)
  }
}

function handlePaste(index: number, event: ClipboardEvent) {
  if (props.disabled) return
  event.preventDefault()
  const pasted = (event.clipboardData?.getData('text') ?? '').replace(/\D/g, '')
  if (!pasted) return

  const next = digits.value.slice()
  const startIdx = pasted.length >= props.length ? 0 : index
  for (let i = 0; i < pasted.length && startIdx + i < props.length; i++) {
    next[startIdx + i] = pasted[i]
  }
  const nextFocus = Math.min(props.length - 1, startIdx + pasted.length - 1)
  commitDigits(next, nextFocus)
}

watch(
  () => props.autofocus,
  (val) => {
    if (val) {
      void nextTick(() => focus())
    }
  },
)

onMounted(() => {
  if (props.autofocus) {
    void nextTick(() => focus())
  }
})
</script>

<template>
  <div
    class="flex items-center justify-center gap-1.5 sm:gap-2"
    role="group"
    aria-label="6 位动态验证码输入"
  >
    <template v-for="(digit, idx) in digits" :key="idx">
      <input
        :ref="(el) => setInputRef(el, idx)"
        :value="digit"
        type="text"
        inputmode="numeric"
        pattern="[0-9]*"
        :autocomplete="idx === 0 ? 'one-time-code' : 'off'"
        :disabled="disabled"
        :aria-label="`验证码第 ${idx + 1} 位`"
        :aria-invalid="invalid ? 'true' : undefined"
        :class="[
          'h-11 w-10 rounded-lg border bg-background text-center font-mono text-base font-semibold text-foreground shadow-xs transition-all outline-none tabular-nums sm:h-12 sm:w-11 sm:text-lg',
          'focus:border-emerald-500 focus:ring-3 focus:ring-emerald-500/20 dark:bg-input/30 dark:focus:border-emerald-400 dark:focus:ring-emerald-400/20',
          'disabled:cursor-not-allowed disabled:opacity-50',
          invalid
            ? 'border-destructive ring-destructive/20'
            : digit
              ? 'border-foreground/30 dark:border-foreground/35'
              : 'border-input',
        ]"
        @input="handleInput(idx, $event)"
        @keydown="handleKeydown(idx, $event)"
        @paste="handlePaste(idx, $event)"
        @focus="($event.target as HTMLInputElement).select()"
      />
      <span
        v-if="length === 6 && idx === 2"
        aria-hidden="true"
        class="px-0.5 font-mono text-xs text-muted-foreground/60 select-none"
      >
        —
      </span>
    </template>
  </div>
</template>
