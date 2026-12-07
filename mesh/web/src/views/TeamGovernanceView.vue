<script setup lang="ts">
import { ref } from 'vue'
import { Plus, RefreshCw } from 'lucide-vue-next'
import { useTeamGovernance } from '@/components/team/useTeamGovernance'
import CreateTeamDialog from '@/components/team/CreateTeamDialog.vue'
import TeamAuditTab from '@/components/team/TeamAuditTab.vue'
import TeamConnectorsSection from '@/components/team/TeamConnectorsSection.vue'
import TeamLicenseTab from '@/components/team/TeamLicenseTab.vue'
import TeamMembersTab from '@/components/team/TeamMembersTab.vue'
import TeamRelaysSection from '@/components/team/TeamRelaysSection.vue'
import TeamSummaryStrip, { type GovernanceTab } from '@/components/team/TeamSummaryStrip.vue'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'
import { Separator } from '@/components/ui/separator'
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs'

const activeTab = ref<GovernanceTab>('members')
const createDialogOpen = ref(false)

const {
  auth,
  teams,
  selectedTeamId,
  activeTeam,
  teamsLoading,
  teamsError,
  members,
  membersLoading,
  membersError,
  auditEntries,
  auditNextBeforeSeq,
  auditLoading,
  auditLoadingMore,
  auditError,
  auditVerification,
  auditVerifying,
  connectors,
  connectorsLoading,
  connectorsError,
  relays,
  relaysLoading,
  relaysError,
  license,
  licenseUnavailable,
  licenseLoading,
  licenseError,
  anyRefreshing,
  loadAuditPage,
  loadTeamScoped,
  handleVerifyAudit,
  loadRelays,
  refreshAll,
  refreshAfterTeamMutation,
  handleTeamCreated,
  handleAuditFilter,
} = useTeamGovernance()

function handleTeamSwitch(value: unknown) {
  if (typeof value === 'string' && value !== selectedTeamId.value) {
    selectedTeamId.value = value
  }
}

function handleTabChange(value: unknown) {
  if (value === 'members' || value === 'audit' || value === 'relays' || value === 'license') {
    activeTab.value = value
  }
}
</script>

<template>
  <div class="space-y-6">
    <!-- Page Header -->
    <div class="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between">
      <div class="space-y-1">
        <h1 class="text-2xl font-semibold tracking-tight text-foreground">团队治理</h1>
        <p class="text-sm text-muted-foreground">
          AirTTY 多租户 RBAC 成员权限、SHA-256 防篡改审计链、多区域中继调度与离线授权配额控制台。
        </p>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <Select
          v-if="teams.length > 0"
          :model-value="selectedTeamId"
          :disabled="teamsLoading"
          @update:model-value="handleTeamSwitch"
        >
          <SelectTrigger class="h-8 w-52 text-xs" aria-label="切换当前团队">
            <SelectValue placeholder="选择团队" />
          </SelectTrigger>
          <SelectContent>
            <SelectItem v-for="t in teams" :key="t.id" :value="t.id">
              {{ t.name }} ({{ t.slug }})
            </SelectItem>
          </SelectContent>
        </Select>

        <Button type="button" size="sm" @click="createDialogOpen = true">
          <Plus class="size-3.5" />
          新建团队
        </Button>

        <Button type="button" variant="outline" size="sm" :disabled="anyRefreshing" @click="refreshAll">
          <RefreshCw
            class="size-3.5"
            :class="anyRefreshing ? 'animate-spin motion-reduce:animate-none' : ''"
          />
          刷新
        </Button>
      </div>
    </div>

    <Alert v-if="teamsError" variant="destructive">
      <AlertDescription>{{ teamsError }}</AlertDescription>
    </Alert>

    <TeamSummaryStrip
      :active-team="activeTeam"
      :team-count="teams.length"
      :member-count="members.length"
      :audit-count="auditEntries.length"
      :audit-verification="auditVerification"
      :relays="relays"
      :connectors="connectors"
      :is-admin="auth.isAdmin"
      :license="license"
      :license-unavailable="licenseUnavailable"
      @select-tab="activeTab = $event"
    />

    <!-- Unified Tabbed Console -->
    <Card class="gap-0 overflow-hidden py-0">
      <Tabs :model-value="activeTab" class="gap-0" @update:model-value="handleTabChange">
        <div class="overflow-x-auto border-b px-6 py-3.5">
          <TabsList class="h-9">
            <TabsTrigger value="members" class="gap-1.5 text-xs">
              团队与成员
              <span class="mono text-[11px] text-muted-foreground tabular-nums">
                {{ activeTeam ? members.length : 0 }}
              </span>
            </TabsTrigger>
            <TabsTrigger value="audit" class="gap-1.5 text-xs">
              防篡改审计链
              <span class="mono text-[11px] text-muted-foreground tabular-nums">
                {{ auditEntries.length }}
              </span>
            </TabsTrigger>
            <TabsTrigger value="relays" class="gap-1.5 text-xs">
              中继与连接器
              <span class="mono text-[11px] text-muted-foreground tabular-nums">
                {{ relays.length }}
              </span>
            </TabsTrigger>
            <TabsTrigger value="license" class="text-xs">授权与配额</TabsTrigger>
          </TabsList>
        </div>

        <TabsContent value="members" class="m-0">
          <TeamMembersTab
            :team="activeTeam"
            :members="members"
            :loading="membersLoading || teamsLoading"
            :error-msg="membersError"
            :current-user-id="auth.user?.id"
            @refresh="refreshAfterTeamMutation"
            @create-team="createDialogOpen = true"
            @open-license="activeTab = 'license'"
          />
        </TabsContent>

        <TabsContent value="audit" class="m-0">
          <TeamAuditTab
            :team="activeTeam"
            :entries="auditEntries"
            :next-before-seq="auditNextBeforeSeq"
            :loading="auditLoading || teamsLoading"
            :loading-more="auditLoadingMore"
            :error-msg="auditError"
            :verification="auditVerification"
            :verifying="auditVerifying"
            @filter="handleAuditFilter"
            @load-more="selectedTeamId && loadAuditPage(selectedTeamId, false)"
            @verify="handleVerifyAudit"
            @create-team="createDialogOpen = true"
          />
        </TabsContent>

        <TabsContent value="relays" class="m-0">
          <div class="space-y-6 p-6">
            <TeamRelaysSection
              :relays="relays"
              :loading="relaysLoading"
              :error-msg="relaysError"
              :is-admin="auth.isAdmin"
              @refresh="loadRelays"
              @open-license="activeTab = 'license'"
            />
            <Separator />
            <TeamConnectorsSection
              :team="activeTeam"
              :connectors="connectors"
              :loading="connectorsLoading || teamsLoading"
              :error-msg="connectorsError"
              @refresh="selectedTeamId && loadTeamScoped(selectedTeamId, { preserveFilters: true })"
              @create-team="createDialogOpen = true"
            />
          </div>
        </TabsContent>

        <TabsContent value="license" class="m-0">
          <TeamLicenseTab
            :is-admin="auth.isAdmin"
            :license="license"
            :unavailable="licenseUnavailable"
            :loading="licenseLoading"
            :error-msg="licenseError"
          />
        </TabsContent>
      </Tabs>
    </Card>

    <CreateTeamDialog
      v-model:open="createDialogOpen"
      @created="handleTeamCreated"
      @open-license="activeTab = 'license'"
    />
  </div>
</template>
