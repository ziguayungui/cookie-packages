<script setup>
import { computed, onMounted, onBeforeUnmount, ref } from 'vue'
import { mdiCheck, mdiUndo, mdiAlertCircle, mdiClockOutline } from '@mdi/js'
import BaseButton from '@/components/BaseButton.vue'
import BaseIcon from '@/components/BaseIcon.vue'
import { state, confirmPending, rollbackPending } from '@/state.js'

const now = ref(Math.floor(Date.now() / 1000))
let timer = null

onMounted(() => {
  timer = setInterval(() => {
    now.value = Math.floor(Date.now() / 1000)
  }, 1000)
})

onBeforeUnmount(() => {
  if (timer) clearInterval(timer)
})

const remaining = computed(() => {
  if (!state.task?.deadline) return 0
  return Math.max(0, state.task.deadline - now.value)
})

const busy = ref(false)

const confirm = async () => {
  busy.value = true
  try {
    await confirmPending()
  } finally {
    busy.value = false
  }
}

const rollback = async () => {
  busy.value = true
  try {
    await rollbackPending()
  } finally {
    busy.value = false
  }
}
</script>

<template>
  <div
    v-if="state.task"
    class="mx-4 mb-4 rounded-xl border border-amber-300 bg-amber-50 p-4 text-amber-950 shadow-sm md:mx-6 dark:border-amber-700 dark:bg-amber-950/40 dark:text-amber-100"
  >
    <div class="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between">
      <div class="flex items-start gap-3">
        <BaseIcon :path="mdiAlertCircle" class="mt-0.5 flex-none" size="22" />
        <div>
          <div class="font-semibold">配置等待确认</div>
          <div class="text-sm">
            新配置已应用到无线服务。请在
            <span class="inline-flex items-center gap-1 font-mono font-bold">
              <BaseIcon :path="mdiClockOutline" size="16" /> {{ remaining }}s
            </span>
            内确认；超时或点击回滚会恢复修改前的配置。
          </div>
          <div v-if="state.task.error" class="mt-1 text-sm text-red-700 dark:text-red-300">
            恢复异常：{{ state.task.error }}
          </div>
        </div>
      </div>
      <div class="flex flex-none flex-wrap gap-2">
        <BaseButton
          label="确认保留"
          :icon="mdiCheck"
          color="success"
          :disabled="busy || remaining <= 0"
          @click="confirm"
        />
        <BaseButton
          label="立即回滚"
          :icon="mdiUndo"
          color="danger"
          outline
          :disabled="busy"
          @click="rollback"
        />
      </div>
    </div>
  </div>
</template>
