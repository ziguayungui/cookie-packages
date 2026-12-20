<script setup>
import { computed, onMounted } from 'vue'
import { useRouter } from 'vue-router'
import { mdiRefresh, mdiWifi, mdiAccessPoint, mdiAlertCircle, mdiCheckCircle } from '@mdi/js'
import LayoutAuthenticated from '@/layouts/LayoutAuthenticated.vue'
import SectionMain from '@/components/SectionMain.vue'
import SectionTitleLineWithButton from '@/components/SectionTitleLineWithButton.vue'
import CardBox from '@/components/CardBox.vue'
import BaseButton from '@/components/BaseButton.vue'
import { state, refresh } from '@/state.js'

const router = useRouter()

onMounted(async () => {
  await refresh()
  if (!state.authenticated) router.replace('/login')
})

const statusOk = computed(() => state.status?.ok === true)
const activeInterfaces = computed(() => state.interfaces.filter((i) => !i.disabled).length)
const totalStations = computed(() => {
  let n = 0
  for (const radio of state.radios) {
    for (const it of radio.interfaces || []) {
      if (it.disabled) continue
    }
  }
  for (const it of state.interfaces) n += it.runtime?.stations || 0
  return n
})

const capFor = (name) => state.capabilities[name] || null

const ifnamesFor = (radio) =>
  state.interfaces
    .filter((it) => it.device === radio.name && it.runtime?.ifname)
    .map((it) => it.runtime.ifname)
    .join(', ') || '—'
</script>

<template>
  <LayoutAuthenticated>
    <SectionMain>
      <SectionTitleLineWithButton :icon="mdiWifi" title="无线概览" main>
        <BaseButton
          :icon="mdiRefresh"
          :label="state.loading ? '刷新中…' : '刷新'"
          color="whiteDark"
          :disabled="state.loading"
          @click="refresh()"
        />
      </SectionTitleLineWithButton>

      <div v-if="state.error" class="mb-5 rounded-lg border border-red-300 bg-red-50 p-4 text-red-800">
        {{ state.error }}
      </div>
      <div v-if="state.notice" class="mb-5 rounded-lg border border-emerald-300 bg-emerald-50 p-4 text-emerald-800">
        {{ state.notice }}
      </div>

      <div class="mb-6 grid grid-cols-1 gap-6 md:grid-cols-3">
        <CardBox>
          <div class="flex items-center gap-3">
            <span class="flex h-11 w-11 items-center justify-center rounded-full bg-blue-100 text-blue-700">
              <svg viewBox="0 0 24 24" class="h-6 w-6"><path :d="mdiWifi" fill="currentColor" /></svg>
            </span>
            <div>
              <div class="text-2xl font-bold">{{ state.radios.length }}</div>
              <div class="text-sm text-gray-500">物理 Radio</div>
            </div>
          </div>
        </CardBox>
        <CardBox>
          <div class="flex items-center gap-3">
            <span class="flex h-11 w-11 items-center justify-center rounded-full bg-emerald-100 text-emerald-700">
              <svg viewBox="0 0 24 24" class="h-6 w-6"><path :d="mdiAccessPoint" fill="currentColor" /></svg>
            </span>
            <div>
              <div class="text-2xl font-bold">{{ activeInterfaces }} / {{ state.interfaces.length }}</div>
              <div class="text-sm text-gray-500">已启用接口</div>
            </div>
          </div>
        </CardBox>
        <CardBox>
          <div class="flex items-center gap-3">
            <span class="flex h-11 w-11 items-center justify-center rounded-full bg-violet-100 text-violet-700">
              <svg viewBox="0 0 24 24" class="h-6 w-6"><path :d="mdiCheckCircle" fill="currentColor" /></svg>
            </span>
            <div>
              <div class="text-2xl font-bold">{{ totalStations }}</div>
              <div class="text-sm text-gray-500">已连接终端</div>
            </div>
          </div>
        </CardBox>
      </div>

      <div v-if="state.loaded && !statusOk" class="mb-6 rounded-lg border border-amber-300 bg-amber-50 p-4 text-amber-900">
        <div class="flex items-start gap-2">
          <svg viewBox="0 0 24 24" class="mt-0.5 h-5 w-5 flex-none"><path :d="mdiAlertCircle" fill="currentColor" /></svg>
          <div>
            <div class="font-semibold">无线运行状态不可用</div>
            <div class="text-sm">{{ state.status?.error || 'network.wireless status 未返回数据' }}</div>
          </div>
        </div>
      </div>

      <div class="grid grid-cols-1 gap-6 xl:grid-cols-2">
        <CardBox v-for="radio in state.radios" :key="radio.name">
          <div class="mb-4 flex items-start justify-between gap-3">
            <div>
              <div class="text-lg font-bold">{{ radio.name }}</div>
              <div class="text-sm text-gray-500">
                {{ radio.band === '2g' ? '2.4 GHz' : radio.band === '5g' ? '5 GHz' : radio.band || '未知频段' }}
                · {{ radio.channel || '自动' }} 信道 · {{ radio.htmode || '未配置' }}
              </div>
            </div>
            <span
              class="rounded-full px-3 py-1 text-xs font-semibold"
              :class="radio.runtime?.up && !radio.runtime?.pending
                ? 'bg-emerald-100 text-emerald-800'
                : radio.disabled
                  ? 'bg-gray-200 text-gray-600'
                  : 'bg-red-100 text-red-800'"
            >
              {{ radio.disabled ? '已禁用' : radio.runtime?.up ? '运行中' : '未运行' }}
            </span>
          </div>

          <dl class="grid grid-cols-2 gap-3 text-sm">
            <div class="rounded-lg bg-gray-50 p-3">
              <dt class="text-gray-500">硬件</dt>
              <dd class="mt-1 font-medium">{{ capFor(radio.name)?.info?.hardware?.name || '未知' }}</dd>
            </div>
            <div class="rounded-lg bg-gray-50 p-3">
              <dt class="text-gray-500">当前信道 / 模式</dt>
              <dd class="mt-1 font-medium">
                {{ radio.runtime?.channel || radio.channel || '—' }} / {{ radio.runtime?.htmode || radio.htmode || '—' }}
              </dd>
            </div>
            <div class="rounded-lg bg-gray-50 p-3">
              <dt class="text-gray-500">SSID 数量</dt>
              <dd class="mt-1 font-medium">{{ (radio.interfaces || []).length }}</dd>
            </div>
            <div class="rounded-lg bg-gray-50 p-3">
              <dt class="text-gray-500">运行接口</dt>
              <dd class="mt-1 truncate font-medium">
                {{ ifnamesFor(radio) }}
              </dd>
            </div>
          </dl>

          <div class="mt-4 flex flex-wrap gap-2">
            <span
              v-for="it in radio.interfaces || []"
              :key="it.section"
              class="rounded-md border border-gray-200 bg-white px-2 py-1 text-xs"
            >
              {{ it.ssid || '（隐藏或空）' }}
            </span>
          </div>

          <template #footer>
            <div class="flex flex-wrap gap-2">
              <BaseButton label="编辑 Radio" color="info" outline small @click="router.push('/radios')" />
              <BaseButton label="管理接口" color="whiteDark" small @click="router.push('/interfaces')" />
            </div>
          </template>
        </CardBox>
      </div>

      <div v-if="state.loaded && state.radios.length === 0" class="rounded-xl bg-white p-8 text-center text-gray-500">
        未发现可管理的无线 Radio。
      </div>
    </SectionMain>
  </LayoutAuthenticated>
</template>
