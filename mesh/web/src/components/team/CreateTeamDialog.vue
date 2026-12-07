<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { AlertTriangle, Plus } from 'lucide-vue-next'
import { teamApi } from '@/lib/teamApi'
import type { TeamSummary } from '@/types/team'
import {
  TEAM_SLUG_PATTERN,
  formatErrorMessage,
  isLicenseUpgradeError,
  slugifyTeamName,
} from '@/components/team/teamFormat'
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'

const props = defineProps<{
  open: boolean
}>()

const emit = defineEmits<{
  (e: 'update:open', value: boolean): void
  (e: 'created', team: TeamSummary): void
  (e: 'open-license'): void
}>()

const name = ref('')
const slug = ref('')
const slugEdited = ref(false)
const submitting = ref(false)
const errorMsg = ref('')
const needsLicense = ref(false)
let submitGen = 0

watch(
  () => props.open,
  (isOpen) => {
    submitGen++
    submitting.value = false
    if (isOpen) {
      name.value = ''
      slug.value = ''
      slugEdited.value = false
      errorMsg.value = ''
      needsLicense.value = false
    }
  },
)

onBeforeUnmount(() => {
  submitGen++
})

watch(name, (next) => {
  if (!slugEdited.value) {
    slug.value = slugifyTeamName(next)
  }
})

const trimmedName = computed(() => name.value.trim())
const normalizedSlug = computed(() => slug.value.trim().toLowerCase())

const nameError = computed(() => {
  if (!name.value) return ''
  if (trimmedName.value.length === 0 || trimmedName.value.length > 80) {
    return '团队名称需为 1 至 80 个字符'
  }
  return ''
})

const slugError = computed(() => {
  if (!slug.value) return ''
  if (!TEAM_SLUG_PATTERN.test(normalizedSlug.value)) {
    return '标识需匹配 ^[a-z0-9][a-z0-9-]{1,47}$（2-48 位小写字母、数字或连字符）'
  }
  return ''
})

const canSubmit = computed(
  () =>
    !submitting.value &&
    trimmedName.value.length >= 1 &&
    trimmedName.value.length <= 80 &&
    TEAM_SLUG_PATTERN.test(normalizedSlug.value),
)

function onSlugInput(value: string | number) {
  slugEdited.value = true
  slug.value = String(value).toLowerCase()
}

function handleOpenChange(next: boolean) {
  if (!next && submitting.value) return
  emit('update:open', next)
}

async function handleSubmit() {
  if (!canSubmit.value) return
  const gen = ++submitGen
  submitting.value = true
  errorMsg.value = ''
  needsLicense.value = false
  try {
    const team = await teamApi.createTeam({
      name: trimmedName.value,
      slug: normalizedSlug.value,
    })
    if (gen !== submitGen) return
    emit('created', team)
    emit('update:open', false)
  } catch (err) {
    if (gen !== submitGen) return
    needsLicense.value = isLicenseUpgradeError(err)
    errorMsg.value = formatErrorMessage(err, '创建团队失败，请检查名称与唯一标识')
  } finally {
    if (gen === submitGen) submitting.value = false
  }
}

function goLicense() {
  emit('update:open', false)
  emit('open-license')
}
</script>

<template>
  <Dialog :open="open" @update:open="handleOpenChange">
    <DialogContent class="sm:max-w-[440px]">
      <DialogHeader>
        <DialogTitle>新建 AirTTY 团队</DialogTitle>
        <DialogDescription>
          创建后您将成为该团队的初始所有者 (owner)，并自动写入创世审计链条目 (#1)。
        </DialogDescription>
      </DialogHeader>

      <form class="space-y-4 py-1" @submit.prevent="handleSubmit">
        <div class="space-y-1.5">
          <Label for="airtty-team-name">团队名称</Label>
          <Input
            id="airtty-team-name"
            v-model="name"
            maxlength="80"
            placeholder="例如：Core Infrastructure"
            :aria-invalid="Boolean(nameError)"
            autocomplete="organization"
            :disabled="submitting"
          />
          <p v-if="nameError" class="text-xs text-destructive">{{ nameError }}</p>
        </div>

        <div class="space-y-1.5">
          <Label for="airtty-team-slug">团队标识 (slug)</Label>
          <Input
            id="airtty-team-slug"
            :model-value="slug"
            maxlength="48"
            class="mono"
            placeholder="例如：core-infra"
            :aria-invalid="Boolean(slugError)"
            autocomplete="off"
            :disabled="submitting"
            @update:model-value="onSlugInput"
          />
          <p v-if="slugError" class="text-xs text-destructive">{{ slugError }}</p>
          <p v-else class="text-xs text-muted-foreground">
            2 至 48 位小写字母、数字或连字符，须以字母或数字开头。
          </p>
        </div>

        <Alert
          v-if="errorMsg"
          :variant="needsLicense ? 'default' : 'destructive'"
          :class="
            needsLicense
              ? 'border-amber-500/35 bg-amber-500/10 text-amber-900 dark:text-amber-200'
              : ''
          "
        >
          <AlertTriangle v-if="needsLicense" class="size-4 text-amber-600 dark:text-amber-400" />
          <AlertTitle v-if="needsLicense">需要升级离线授权</AlertTitle>
          <AlertDescription class="flex flex-col gap-2">
            <span>{{ errorMsg }}</span>
            <Button
              v-if="needsLicense"
              type="button"
              variant="outline"
              size="xs"
              class="w-fit"
              @click="goLicense"
            >
              查看授权与配额
            </Button>
          </AlertDescription>
        </Alert>

        <DialogFooter class="gap-2 pt-1">
          <Button
            type="button"
            variant="outline"
            :disabled="submitting"
            @click="emit('update:open', false)"
          >
            取消
          </Button>
          <Button type="submit" :disabled="!canSubmit">
            <Plus class="size-4" />
            {{ submitting ? '创建中...' : '创建团队' }}
          </Button>
        </DialogFooter>
      </form>
    </DialogContent>
  </Dialog>
</template>
