<script setup lang="ts">
// QR-Code als inline SVG (schwarz auf weiss, auch im dunklen Schema – Kameras erwarten dunkle Module auf hellem Grund).
import { computed } from 'vue'
import { qrSvg } from '../lib/qr'

const props = defineProps<{ text: string; label: string }>()
const qr = computed(() => qrSvg(props.text))
</script>

<template>
  <svg class="qr" :viewBox="`0 0 ${qr.size} ${qr.size}`" role="img" :aria-label="label" shape-rendering="crispEdges" data-testid="invite-qr">
    <rect :width="qr.size" :height="qr.size" fill="#ffffff" />
    <path :d="qr.path" fill="#000000" />
  </svg>
</template>
