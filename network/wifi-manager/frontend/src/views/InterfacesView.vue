<script setup>
import { computed, onMounted, reactive, ref } from 'vue'
import { useRouter } from 'vue-router'
import {
  mdiRefresh, mdiPlus, mdiPencil, mdiDelete, mdiPower, mdiAlertCircle,
} from '@mdi/js'
import LayoutAuthenticated from '@/layouts/LayoutAuthenticated.vue'
import SectionMain from '@/components/SectionMain.vue'
import SectionTitleLineWithButton from '@/components/SectionTitleLineWithButton.vue'
import CardBox from '@/components/CardBox.vue'
import BaseButton from '@/components/BaseButton.vue'
import BaseIcon from '@/components/BaseIcon.vue'
import FormField from '@/components/FormField.vue'
import { state, refresh, runMutation } from '@/state.js'

const router = useRouter()
const dialogOpen = ref(false)
const editingSection = ref(null)
const saving = ref(false)
const modalError = ref('')
const form = reactive({
  device: '',
  ssid: '',
  network: '',
  encryption: 'psk2',
  key: '',
  hidden: false,
  disabled: false,
})

onMounted(async () => {
  await refresh()
  if (!state.authenticated) router.replace('/login')
})

const eligibleNetworks = computed(() => state.networks.filter((n) => n.eligibility === 'allow'))
const deniedNetworks = computed(() => state.networks.filter((n) => n.eligibility !== 'allow'))

const radioLabel = (name) => {
  const r = state.radios.find((x) => x.name === name)
  if (!r) return name
  return `${name} · ${r.band === '2g' ? '2.4 GHz' : r.band === '5g' ? '5 GHz' : r.band || '未知'}`
}

const encLabel = (value) => ({
  psk2: 'WPA2-PSK',
  'psk-mixed': 'WPA/WPA2-PSK',
  'sae-mixed': 'WPA2/WPA3 兼容',
  sae: 'WPA3-SAE',
  none: '开放（无密码）',
}[value] || value || '未知')

function resetForm() {
  const radio = state.radios.find((r) => !r.disabled) || state.radios[0]
  form.device = radio?.name || ''
  form.ssid = ''
  form.network = eligibleNetworks.value.find((n) => n.name === 'lan')?.name || eligibleNetworks.value[0]?.name || ''
  form.encryption = 'psk2'
  form.key = ''
  form.hidden = false
  form.disabled = false
}

function openCreate() {
  editingSection.value = null
  modalError.value = ''
  resetForm()
  dialogOpen.value = true
}

function openEdit(it) {
  modalError.value = ''
  editingSection.value = it.section
  form.device = it.device || state.radios[0]?.name || ''
  form.ssid = it.ssid || ''
  form.network = Array.isArray(it.network) ? it.network[0] || '' : it.network || ''
  form.encryption = it.encryption || 'psk2'
  form.key = ''
  form.hidden = !!it.hidden
  form.disabled = !!it.disabled
  dialogOpen.value = true
}

function closeDialog() {
  if (!saving.value) dialogOpen.value = false
}

function validate() {
  const n = new TextEncoder().encode(form.ssid).length
  if (n < 1 || n > 32) return 'SSID 长度必须为 1–32 字节'
  for (let i = 0; i < form.ssid.length; i++) {
    const code = form.ssid.charCodeAt(i)
    if (code < 32 || code === 127) return 'SSID 不能包含控制字符'
  }
  if (!form.device) return '请选择 Radio'
  if (!form.network) return '请选择要关联的 Network'
  if (form.encryption !== 'none') {
    if (!editingSection.value && !form.key) return '请设置 Wi-Fi 密码'
    if (form.key && (form.key.length < 8 || form.key.length > 63 || !/^[ -~]+$/.test(form.key))) {
      return '密码须为 8–63 位可打印 ASCII 字符'
    }
  }
  return ''
}

async function save() {
  const invalid = validate()
  if (invalid) {
    modalError.value = invalid
    return
  }

  saving.value = true
  modalError.value = ''
  state.error = ''
  try {
    const params = {
      base_revision: state.status?.revision || '',
      device: form.device,
      ssid: form.ssid,
      network: form.network,
      encryption: form.encryption,
      key: form.key,
      hidden: !!form.hidden,
      disabled: !!form.disabled,
    }

    let result
    if (editingSection.value) {
      params.section = editingSection.value
      result = await runMutation('update_interface', params, 'Wi-Fi 接口已更新。')
    } else {
      result = await runMutation('create_interface', params, 'Wi-Fi 接口已创建。')
    }

    if (result) {
      form.key = ''
      dialogOpen.value = false
    } else {
      modalError.value = state.error || '操作失败，请检查输入'
    }
  } finally {
    saving.value = false
  }
}

async function toggle(it) {
  await runMutation(
    'set_interface_enabled',
    {
      section: it.section,
      base_revision: state.status?.revision || '',
      enabled: it.disabled,
    },
    it.disabled ? '接口已启用。' : '接口已禁用。',
  )
}

async function remove(it) {
  if (!window.confirm(`删除 Wi-Fi 接口“${it.ssid || it.section}”？该操作会立即应用，并需要确认保留。`)) return
  await runMutation(
    'delete_interface',
    { section: it.section, base_revision: state.status?.revision || '' },
    'Wi-Fi 接口已删除。',
  )
}
</script>

<template>
  <LayoutAuthenticated>
    <SectionMain>
      <SectionTitleLineWithButton :icon="mdiPlus" title="Wi-Fi 接口" main>
        <div class="flex gap-2">
          <BaseButton :icon="mdiRefresh" label="刷新" color="whiteDark" :disabled="state.loading" @click="refresh()" />
          <BaseButton :icon="mdiPlus" label="新建 Wi-Fi" color="info" :disabled="!!state.task" @click="openCreate" />
        </div>
      </SectionTitleLineWithButton>

      <div v-if="state.error" class="mb-5 rounded-lg border border-red-300 bg-red-50 p-4 text-red-800">{{ state.error }}</div>
      <div v-if="state.notice" class="mb-5 rounded-lg border border-emerald-300 bg-emerald-50 p-4 text-emerald-800">{{ state.notice }}</div>

      <CardBox has-table>
        <div class="overflow-x-auto">
          <table class="w-full text-left text-sm">
            <thead class="border-b border-gray-200 text-xs uppercase text-gray-500">
              <tr>
                <th class="px-4 py-3">SSID</th>
                <th class="px-4 py-3">Radio</th>
                <th class="px-4 py-3">Network</th>
                <th class="px-4 py-3">安全</th>
                <th class="px-4 py-3">运行状态</th>
                <th class="px-4 py-3">终端</th>
                <th class="px-4 py-3 text-right">操作</th>
              </tr>
            </thead>
            <tbody>
              <tr v-for="it in state.interfaces" :key="it.section" class="border-b border-gray-100 last:border-0">
                <td class="px-4 py-3">
                  <div class="font-semibold">{{ it.ssid || '（空）' }}</div>
                  <div class="mt-0.5 text-xs text-gray-400">{{ it.section }}<span v-if="it.hidden"> · 隐藏</span></div>
                </td>
                <td class="px-4 py-3">{{ radioLabel(it.device) }}</td>
                <td class="px-4 py-3">{{ (it.network || []).join(', ') || '未关联' }}</td>
                <td class="px-4 py-3">{{ encLabel(it.encryption) }}</td>
                <td class="px-4 py-3">
                  <span
                    class="rounded-full px-2 py-0.5 text-xs font-semibold"
                    :class="it.disabled ? 'bg-gray-200 text-gray-600' : it.runtime ? 'bg-emerald-100 text-emerald-800' : 'bg-red-100 text-red-800'"
                  >
                    {{ it.disabled ? '已禁用' : it.runtime ? '运行中' : '未运行' }}
                  </span>
                  <div v-if="it.runtime?.ifname" class="mt-1 font-mono text-xs text-gray-400">{{ it.runtime.ifname }}</div>
                </td>
                <td class="px-4 py-3">{{ it.runtime?.stations ?? '—' }}</td>
                <td class="px-4 py-3">
                  <div class="flex justify-end gap-1.5">
                    <BaseButton label="编辑" :icon="mdiPencil" small color="whiteDark" :disabled="!!state.task" @click="openEdit(it)" />
                    <BaseButton :label="it.disabled ? '启用' : '禁用'" :icon="mdiPower" small color="whiteDark" :disabled="!!state.task" @click="toggle(it)" />
                    <BaseButton label="删除" :icon="mdiDelete" small color="danger" outline :disabled="!!state.task" @click="remove(it)" />
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <div v-if="state.loaded && state.interfaces.length === 0" class="p-8 text-center text-gray-500">
          没有 Wi-Fi 接口。
        </div>
      </CardBox>

      <p class="mt-4 text-xs text-gray-500">
        仅可选择已经存在且判定为允许 AP 接入的 Network；本页面不会创建 Bridge、VLAN、DHCP 或防火墙规则。
        <span v-if="deniedNetworks.length">当前不能选择的网络：{{ deniedNetworks.map((n) => n.name).join('、') }}。</span>
      </p>

      <div v-if="dialogOpen" class="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4" @click.self="closeDialog">
        <form class="max-h-[92vh] w-full max-w-xl overflow-y-auto rounded-2xl bg-white p-6 shadow-2xl dark:bg-slate-900" @submit.prevent="save">
          <div class="mb-5 flex items-start justify-between">
            <div>
              <h2 class="text-xl font-bold">{{ editingSection ? '编辑 Wi-Fi 接口' : '新建 Wi-Fi 接口' }}</h2>
              <p class="mt-1 text-sm text-gray-500">应用后需在设备端倒计时内确认，否则自动回滚。</p>
            </div>
            <button class="text-2xl leading-none text-gray-400" :disabled="saving" @click="closeDialog">×</button>
          </div>

          <input type="text" name="username" autocomplete="username" :value="state.username" class="hidden" readonly tabindex="-1" aria-hidden="true" />

          <FormField label="所属 Radio">
            <select v-model="form.device" class="w-full rounded-sm border border-gray-300 bg-white px-3 py-2 dark:border-slate-600 dark:bg-slate-800">
              <option v-for="r in state.radios" :key="r.name" :value="r.name" :disabled="!editingSection && r.disabled">
                {{ radioLabel(r.name) }}{{ r.disabled ? '（已禁用，请先启用）' : '' }}
              </option>
            </select>
          </FormField>

          <FormField label="Wi-Fi 名称（SSID）" help="1–32 字节，支持中文">
            <input v-model="form.ssid" type="text" maxlength="32" autocomplete="off" class="w-full rounded-sm border border-gray-300 bg-white px-3 py-2 dark:border-slate-600 dark:bg-slate-800" />
          </FormField>

          <FormField label="关联 Network" help="仅显示允许挂接 AP 的现有 Network">
            <select v-model="form.network" class="w-full rounded-sm border border-gray-300 bg-white px-3 py-2 dark:border-slate-600 dark:bg-slate-800">
              <option value="" disabled>请选择 Network</option>
              <option v-for="n in eligibleNetworks" :key="n.name" :value="n.name">{{ n.name }}（{{ n.proto }} / {{ n.device || '无设备' }}）</option>
            </select>
          </FormField>

          <FormField label="加密方式">
            <select v-model="form.encryption" class="w-full rounded-sm border border-gray-300 bg-white px-3 py-2 dark:border-slate-600 dark:bg-slate-800">
              <option value="psk2">WPA2-PSK（兼容性优先）</option>
              <option value="sae-mixed">WPA2/WPA3 兼容</option>
              <option value="sae">WPA3-SAE</option>
              <option value="psk-mixed">WPA/WPA2-PSK</option>
              <option value="none">开放（无密码）</option>
            </select>
          </FormField>

          <FormField
            v-if="form.encryption !== 'none'"
            label="Wi-Fi 密码"
            :help="editingSection ? '留空表示保持原密码不变' : '8–63 位可打印 ASCII 字符'"
          >
            <input v-model="form.key" type="password" autocomplete="new-password" class="w-full rounded-sm border border-gray-300 bg-white px-3 py-2 dark:border-slate-600 dark:bg-slate-800" />
          </FormField>

          <div class="mb-5 flex flex-wrap gap-6">
            <label class="flex items-center gap-2 text-sm">
              <input v-model="form.hidden" type="checkbox" class="h-4 w-4 rounded border-gray-300" />
              隐藏 SSID
            </label>
            <label class="flex items-center gap-2 text-sm">
              <input v-model="form.disabled" type="checkbox" class="h-4 w-4 rounded border-gray-300" />
              暂不启用
            </label>
          </div>

          <div v-if="modalError" class="mb-4 rounded-sm bg-red-100 p-3 text-sm text-red-800 dark:bg-red-950/50 dark:text-red-200">
            {{ modalError }}
          </div>

          <div class="flex justify-end gap-2">
            <BaseButton label="取消" color="whiteDark" :disabled="saving" @click="closeDialog" />
            <BaseButton type="submit" label="应用并等待确认" color="info" :disabled="saving" />
          </div>
        </form>
      </div>
    </SectionMain>
  </LayoutAuthenticated>
</template>
