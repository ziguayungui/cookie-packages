<script setup>
import { computed, onMounted, reactive, ref, watch } from 'vue'
import { useRouter } from 'vue-router'
import { mdiRefresh, mdiPencil, mdiAlertCircle } from '@mdi/js'
import LayoutAuthenticated from '@/layouts/LayoutAuthenticated.vue'
import SectionMain from '@/components/SectionMain.vue'
import SectionTitleLineWithButton from '@/components/SectionTitleLineWithButton.vue'
import CardBox from '@/components/CardBox.vue'
import BaseButton from '@/components/BaseButton.vue'
import BaseIcon from '@/components/BaseIcon.vue'
import FormField from '@/components/FormField.vue'
import { state, refresh, runMutation } from '@/state.js'

const router = useRouter()
const editing = ref(null)
const saving = ref(false)
const modalError = ref('')
const form = reactive({ channel: '', htmode: '', disabled: false })

onMounted(async () => {
  await refresh()
  if (!state.authenticated) router.replace('/login')
})

const caps = computed(() => (editing.value ? state.capabilities[editing.value.name] : null) || null)

function openEdit(radio) {
  const c = state.capabilities[radio.name] || null
  modalError.value = ''
  editing.value = radio
  form.channel = String(radio.channel || c?.info?.channel || '')
  form.htmode = radio.htmode || c?.info?.htmode || ''
  form.disabled = !!radio.disabled
}

function closeEdit() {
  if (!saving.value) editing.value = null
}

async function save() {
  if (!editing.value) return
  saving.value = true
  modalError.value = ''
  try {
    const result = await runMutation(
      'set_radio',
      {
        name: editing.value.name,
        base_revision: state.status?.revision || '',
        channel: form.channel === '' ? undefined : Number(form.channel),
        htmode: form.htmode || undefined,
        disabled: !!form.disabled,
      },
      'Radio 配置已更新。',
    )
    if (result) editing.value = null
    else modalError.value = state.error || '修改失败，请检查选项'
  } finally {
    saving.value = false
  }
}

function channelOptions(radio) {
  const c = state.capabilities[radio.name]
  const list = (c?.channels || [])
    .filter((ch) => !ch.restricted && !ch.dfs)
    .map((ch) => ({ value: String(ch.channel), label: `${ch.channel}（${ch.mhz} MHz）` }))
  if (radio.channel && !list.some((o) => o.value === String(radio.channel))) {
    list.unshift({ value: String(radio.channel), label: `${radio.channel}（当前${c?.channels?.find((x) => x.channel === Number(radio.channel))?.dfs ? '，DFS' : ''}）` })
  }
  if (!list.length) list.push({ value: '', label: '驱动未提供信道列表' })
  return list
}

function modeWidth(mode) {
  if (mode.includes('160')) return 160
  if (mode.includes('80')) return 80
  if (mode.includes('40')) return 40
  return 20
}

function channelSupportsMode(ch, mode) {
  const flags = ch?.flags || []
  const width = modeWidth(mode)
  if (width === 40) return !(flags.includes('no_ht40+') && flags.includes('no_ht40-'))
  if (width === 80) return !flags.includes('no_80mhz')
  if (width === 160) return !flags.includes('no_160mhz')
  return true
}

function htmodeOptions(radio) {
  const c = state.capabilities[radio.name]
  const ch = c?.channels?.find((x) => String(x.channel) === String(form.channel))
  const list = (c?.htmodes || []).filter((m) => !ch || channelSupportsMode(ch, m))
  if (radio.htmode && !list.includes(radio.htmode)) list.unshift(radio.htmode)
  return list
}

watch(
  () => form.channel,
  () => {
    if (!editing.value) return
    const opts = htmodeOptions(editing.value)
    if (!opts.includes(form.htmode)) form.htmode = opts[0] || ''
  },
)
</script>

<template>
  <LayoutAuthenticated>
    <SectionMain>
      <SectionTitleLineWithButton :icon="mdiPencil" title="Radio 配置" main>
        <BaseButton :icon="mdiRefresh" :label="state.loading ? '刷新中…' : '刷新'" color="whiteDark" @click="refresh()" />
      </SectionTitleLineWithButton>

      <div v-if="state.error" class="mb-5 rounded-lg border border-red-300 bg-red-50 p-4 text-red-800">
        {{ state.error }}
      </div>

      <div class="grid grid-cols-1 gap-6">
        <CardBox v-for="radio in state.radios" :key="radio.name">
          <div class="flex flex-col gap-5 lg:flex-row lg:items-start lg:justify-between">
            <div class="flex-1">
              <div class="mb-3 flex flex-wrap items-center gap-2">
                <h2 class="text-xl font-bold">{{ radio.name }}</h2>
                <span class="rounded-full bg-gray-100 px-2 py-0.5 text-xs">
                  {{ radio.band === '2g' ? '2.4 GHz' : radio.band === '5g' ? '5 GHz' : radio.band || '未知频段' }}
                </span>
                <span
                  class="rounded-full px-2 py-0.5 text-xs font-semibold"
                  :class="radio.runtime?.up && !radio.runtime?.pending ? 'bg-emerald-100 text-emerald-800' : 'bg-red-100 text-red-800'"
                >
                  {{ radio.disabled ? '已禁用' : radio.runtime?.up ? '运行中' : '未运行' }}
                </span>
              </div>

              <div class="grid grid-cols-2 gap-3 text-sm md:grid-cols-4">
                <div class="rounded-lg bg-gray-50 p-3">
                  <div class="text-gray-500">配置信道</div>
                  <div class="mt-1 font-semibold">{{ radio.channel || '自动' }}</div>
                </div>
                <div class="rounded-lg bg-gray-50 p-3">
                  <div class="text-gray-500">配置带宽</div>
                  <div class="mt-1 font-semibold">{{ radio.htmode || '—' }}</div>
                </div>
                <div class="rounded-lg bg-gray-50 p-3">
                  <div class="text-gray-500">运行时信道</div>
                  <div class="mt-1 font-semibold">{{ radio.runtime?.channel || '—' }}</div>
                </div>
                <div class="rounded-lg bg-gray-50 p-3">
                  <div class="text-gray-500">运行时带宽</div>
                  <div class="mt-1 font-semibold">{{ radio.runtime?.htmode || '—' }}</div>
                </div>
              </div>

              <div class="mt-3 text-sm text-gray-600">
                <template v-if="state.capabilities[radio.name]?.ok">
                  硬件：{{ state.capabilities[radio.name].info?.hardware?.name || '未知' }}
                  · 当前功率：{{ state.capabilities[radio.name].info?.txpower ?? '未知' }} dBm
                  · 当前地区码：{{ state.capabilities[radio.name].info?.country || '未知' }}
                  · 可选带宽：{{ (state.capabilities[radio.name].htmodes || []).join(' / ') || '未知' }}
                </template>
                <span v-else class="text-amber-700">
                  驱动能力不可用：{{ state.capabilities[radio.name]?.error || '尚未读取' }}
                </span>
              </div>
            </div>

            <BaseButton label="修改配置" :icon="mdiPencil" color="info" :disabled="!!state.task" @click="openEdit(radio)" />
          </div>
        </CardBox>
      </div>

      <div v-if="editing" class="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4" @click.self="closeEdit">
        <form class="max-h-[90vh] w-full max-w-xl overflow-y-auto rounded-2xl bg-white p-6 shadow-2xl dark:bg-slate-900" @submit.prevent="save">
          <div class="mb-5 flex items-start justify-between">
            <div>
              <h2 class="text-xl font-bold">修改 {{ editing.name }}</h2>
              <p class="mt-1 text-sm text-gray-500">修改会短暂重载无线服务；应用后需在倒计时内确认。</p>
            </div>
            <button class="text-2xl leading-none text-gray-400" :disabled="saving" @click="closeEdit">×</button>
          </div>

          <div v-if="!caps?.ok" class="mb-4 rounded-lg bg-amber-50 p-3 text-sm text-amber-800">
            驱动能力不可用，仅显示当前配置。{{ caps?.error || '' }}
          </div>

          <FormField label="信道">
            <select v-model="form.channel" class="w-full rounded-sm border border-gray-300 bg-white px-3 py-2 dark:border-slate-600 dark:bg-slate-800">
              <option v-for="o in channelOptions(editing)" :key="o.value" :value="o.value">{{ o.label }}</option>
            </select>
          </FormField>

          <FormField label="带宽 / 调制模式">
            <select v-model="form.htmode" class="w-full rounded-sm border border-gray-300 bg-white px-3 py-2 dark:border-slate-600 dark:bg-slate-800">
              <option v-for="m in htmodeOptions(editing)" :key="m" :value="m">{{ m }}</option>
            </select>
          </FormField>

          <label class="mb-5 flex items-center gap-2 text-sm">
            <input v-model="form.disabled" type="checkbox" class="h-4 w-4 rounded border-gray-300" />
            禁用此 Radio
          </label>

          <div v-if="modalError" class="mb-4 rounded-sm bg-red-100 p-3 text-sm text-red-800 dark:bg-red-950/50 dark:text-red-200">
            {{ modalError }}
          </div>

          <div class="flex justify-end gap-2">
            <BaseButton label="取消" color="whiteDark" :disabled="saving" @click="closeEdit" />
            <BaseButton type="submit" label="应用并等待确认" color="info" :disabled="saving" />
          </div>
        </form>
      </div>
    </SectionMain>
  </LayoutAuthenticated>
</template>
