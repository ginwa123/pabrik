<script setup lang="ts" generic="T">
import { computed, onMounted, onUnmounted, onUpdated, nextTick, ref } from 'vue'
import { useVirtualizer, type Rect, type Virtualizer } from '@tanstack/vue-virtual'

import { computeLoadMoreThreshold } from './virtualScrollerThreshold'
import { computeAnchorCompensation } from './virtualScrollerScrollAnchor'
import { quantizePx, AdaptiveItemHeightEstimator } from './virtualScrollerPerf'
import { createScrollLogger } from './scrollLogger'

const props = withDefaults(
  defineProps<{
    /** The full list of items to virtualize. */
    items: T[]
    /** Total number of items that exist on the server / in the source of truth, if known. */
    totalCount?: number
    /** Number of extra items to render **on each side** (above AND below) the visible viewport. */
    buffer?: number
    /** Estimated height in pixels for an item whose real height hasn't been measured yet. */
    defaultItemHeight?: number
    /** Distance in pixels from the load edge at which the scroller emits `loadMore`. */
    loadMoreThreshold?: number
    /** Proportion of the container's visible height (`clientHeight`) that the effective threshold should track. */
    loadMoreThresholdRatio?: number
    /** If `true`, the scroller emits `loadMore` when the user scrolls within `loadMoreThreshold` of the **top** (prepends older items). */
    loadMoreAtTop?: boolean
    /** Stable identity function for items. */
    itemKey?: (item: T, index: number) => string
    /** Hard cap, in pixels, on the blank region the user can scroll into BELOW the last rendered row. */
    maxTailGap?: number
    /** Debug chat id for VirtualScroller internal logging. */
    debugChatId?: string
  }>(),
  {
    totalCount: 0,
    buffer: 5,
    defaultItemHeight: 100,
    loadMoreThreshold: 200,
    loadMoreThresholdRatio: 0.5,
    loadMoreAtTop: false,
    itemKey: undefined,
    maxTailGap: 100,
    debugChatId: undefined,
  },
)

const emit = defineEmits<{
  loadMore: []
  /** Fired when one of the scroller's internal guards prevented `loadMore` from being emitted. */
  loadMoreSuppressed: [guard: string]
  /** Fired on every scroll event. */
  scroll: [
    scrollTop: number,
    direction: 'up' | 'down',
    target: HTMLElement,
    isProgrammatic: boolean,
  ]
  /** Fired whenever the scroller's `isScrollable` computed value CHANGES. */
  scrollabilityChange: [scrollable: boolean]
  /** Fired whenever the content positioning values change (`topSpacer`, `bottomSpacer`, total). */
  contentShift: [shift: { topSpacer: number; bottomSpacer: number; total: number }]
}>()

const HYSTERESIS_PX = 50
const AT_BOTTOM_SLACK_PX = 10
const ESTIMATE_MIN_PX = 32
const ESTIMATE_MAX_PX = 1600
const ESTIMATOR_FREEZE_SAMPLES = 64
const CONTENT_RO_DEBOUNCE_MS = 150
const CONTENT_RO_MIN_DELTA_PX = 2

const containerRef = ref<HTMLElement | null>(null)
const viewportHeight = ref(0)
const lastScrollTop = ref(0)
const isPreservingScroll = ref(false)
const hasMeasuredItems = ref(false)

/** Stable identity for the item at `index`. */
const keyOf = (index: number): string => {
  const item = props.items[index]
  if (item === undefined) return `#${index}`
  return props.itemKey ? props.itemKey(item, index) : `#${index}`
}

const heightEstimator = new AdaptiveItemHeightEstimator({
  seed: props.defaultItemHeight,
  maxSamples: 64,
})
let lastEstimate = 0
const clampEstimate = (px: number): number =>
  Math.min(ESTIMATE_MAX_PX, Math.max(ESTIMATE_MIN_PX, px))
const vsLogger = computed(() => (props.debugChatId ? createScrollLogger(props.debugChatId) : null))

/** The height the model currently holds for `index`: its measurement, else the adaptive estimate. */
const heightOf = (index: number): number =>
  virtualizer.value.itemSizeCache.get(keyOf(index)) ?? clampEstimate(heightEstimator.estimate())

/** Model-space top edge of `index` over the live height model. */
const prefixOf = (index: number): number => {
  let sum = 0
  for (let i = 0; i < index; i++) sum += heightOf(i)
  return sum
}

let rectListener: ((rect: Rect) => void) | null = null
const readRect = (): Rect => {
  const el = containerRef.value
  const width = el?.clientWidth ?? 0
  const height = el?.clientHeight ?? 0
  viewportHeight.value = height
  return { width, height }
}
const refreshRect = (): void => {
  if (!rectListener) return
  rectListener(readRect())
}
const observeRect = (
  _instance: Virtualizer<HTMLElement, Element>,
  cb: (rect: Rect) => void,
): (() => void) => {
  rectListener = cb
  cb(readRect())
  return () => {
    rectListener = null
  }
}

const virtualizerOptions = computed(() => ({
  count: props.items.length,
  getScrollElement: () => containerRef.value,
  initialOffset: () => containerRef.value?.scrollTop ?? 0,
  estimateSize: (): number => clampEstimate(heightEstimator.estimate()),
  getItemKey: (index: number): string => keyOf(index),
  overscan: props.buffer,
  indexAttribute: 'data-vs-index',
  observeElementRect: observeRect,
  shouldAdjustScrollPositionOnItemSizeChange: () => false,
  scrollToFn: () => {},
}))

const virtualizer = useVirtualizer(virtualizerOptions)

const windowRows = computed(() => {
  const rows = virtualizer.value.getVirtualItems()
  if (rows.length > 0) {
    return rows.flatMap((row) => {
      const item = props.items[row.index]
      return item === undefined ? [] : [{ item, index: row.index, key: String(row.key), row }]
    })
  }
  const head: Array<{ item: T; index: number; key: string; row: { start: number; end: number } }> =
    []
  const count = Math.min(props.items.length, props.buffer)
  for (let i = 0; i < count; i++) {
    const item = props.items[i]
    if (item === undefined) continue
    const start = prefixOf(i)
    head.push({ item, index: i, key: keyOf(i), row: { start, end: start + heightOf(i) } })
  }
  return head
})

const topSpacer = computed(() => windowRows.value[0]?.row.start ?? 0)
const bottomSpacer = computed(() => {
  const last = windowRows.value[windowRows.value.length - 1]
  if (!last) return virtualizer.value.getTotalSize()
  return Math.max(0, virtualizer.value.getTotalSize() - last.row.end)
})
const modelTotal = computed(() => virtualizer.value.getTotalSize())
const effectiveRange = computed(() => {
  const rows = windowRows.value
  if (rows.length === 0) return { start: 0, end: 0 }
  return { start: rows[0]!.index, end: rows[rows.length - 1]!.index + 1 }
})
const renderedCount = computed(() => windowRows.value.length)
const scrollInfo = computed(() => ({
  scrollTop: containerRef.value?.scrollTop ?? 0,
  visibleStart: effectiveRange.value.start,
  visibleEnd: effectiveRange.value.end,
  totalItems: props.items.length,
  direction:
    (containerRef.value?.scrollTop ?? 0) > lastScrollTop.value
      ? ('down' as const)
      : ('up' as const),
}))
const isScrollable = computed(() => {
  if (viewportHeight.value <= 0) return false
  const el = containerRef.value
  if (el && el.scrollHeight > 0) return el.scrollHeight > el.clientHeight
  return modelTotal.value > viewportHeight.value
})
const effectiveLoadMoreThreshold = computed(() =>
  computeLoadMoreThreshold(
    props.loadMoreThreshold,
    props.loadMoreThresholdRatio,
    viewportHeight.value,
  ),
)

const tailContentBottom = ref(0)
const tailCapLatched = ref(false)
const sizerHeight = computed(() => {
  const total = modelTotal.value
  const gap = props.maxTailGap
  if (gap <= 0 || !tailCapLatched.value || tailContentBottom.value <= 0) return total
  return Math.min(total, tailContentBottom.value + gap)
})

const applyTailCap = (): void => {
  const rows = windowRows.value
  const last = rows[rows.length - 1]
  if (!last) {
    tailCapLatched.value = false
    return
  }
  if (last.index >= props.items.length - 1) tailCapLatched.value = true
  else if (last.index < props.items.length - 1 - props.buffer) tailCapLatched.value = false
}

let prevScrollable: boolean | null = null
let prevShiftTop = -1
let prevShiftBottom = -1
let prevShiftTotal = -1
let publishReady = false
const publish = (): void => {
  if (!publishReady) return
  const scrollable = isScrollable.value
  if (scrollable !== prevScrollable) {
    prevScrollable = scrollable
    emit('scrollabilityChange', scrollable)
  }
  const top = topSpacer.value
  const bottom = bottomSpacer.value
  const total = modelTotal.value
  if (top === prevShiftTop && bottom === prevShiftBottom && total === prevShiftTotal) return
  prevShiftTop = top
  prevShiftBottom = bottom
  prevShiftTotal = total
  emit('contentShift', { topSpacer: top, bottomSpacer: bottom, total })
}

let pendingProgrammaticScrolls = 0
let programmaticResetTimer: ReturnType<typeof setTimeout> | null = null
const markProgrammaticScroll = (): void => {
  pendingProgrammaticScrolls += 1
  if (programmaticResetTimer) clearTimeout(programmaticResetTimer)
  programmaticResetTimer = setTimeout(() => {
    pendingProgrammaticScrolls = 0
  }, 100)
}
const consumeProgrammaticScroll = (): boolean => {
  if (pendingProgrammaticScrolls > 0) {
    pendingProgrammaticScrolls -= 1
    return true
  }
  return false
}

const reachableScrollTop = (): number => {
  const el = containerRef.value
  if (!el) return 0
  return Math.max(0, el.scrollHeight - el.clientHeight)
}

/** Write the model's sizer height to the DOM NOW, so a geometry read in this same pass sees it instead of last render's value. */
const syncSizerToDom = (): void => {
  const sizer = containerRef.value?.querySelector('.virtual-scroller-sizer') as HTMLElement | null
  if (!sizer) return
  const px = `${sizerHeight.value}px`
  if (sizer.style.height !== px) sizer.style.height = px
}

let inScrollHandler = false
/** Let the virtualizer read a programmatic write in the same tick: the event dispatched here is the one the write would have produced, and `markProgrammaticScroll` already labelled it. */
const syncWindowToScrollTop = (): void => {
  const el = containerRef.value
  if (!el || inScrollHandler) return
  el.dispatchEvent(new Event('scroll'))
}

/** Sync the window, then keep the requested position: a stale model must not clamp an explicit scroll command back. */
const holdScrollTop = (target: number): void => {
  const el = containerRef.value
  if (!el) return
  syncWindowToScrollTop()
  if (el.scrollTop !== target) el.scrollTop = target
}

const writeScrollTop = (target: number, behavior: ScrollBehavior): void => {
  const el = containerRef.value
  if (!el) return
  const clamped = Math.max(0, Math.min(target, reachableScrollTop()))
  markProgrammaticScroll()
  el.scrollTo({ top: clamped, behavior })
  lastScrollTop.value = clamped
  if (behavior === 'auto') holdScrollTop(clamped)
}

const offsetOfIndex = (index: number): number => {
  const bounded = Math.max(0, Math.min(index, props.items.length - 1))
  const offset = virtualizer.value.getOffsetForIndex(bounded, 'start')
  return offset ? offset[0] : prefixOf(bounded)
}

const scrollToIndex = (index: number, behavior: ScrollBehavior = 'auto'): void =>
  writeScrollTop(offsetOfIndex(index), behavior)
const scrollToTop = (behavior: ScrollBehavior = 'auto'): void => writeScrollTop(0, behavior)
const scrollToItem = (index: number, behavior: ScrollBehavior = 'auto'): void =>
  scrollToIndex(index, behavior)

/** THE bottom, as a scrollTop — the single ruler for "is the reader at the end". */
const bottomScrollTop = (): number => {
  const el = containerRef.value
  if (!el) return 0
  const clientHeight = el.clientHeight
  const domEdge = Math.max(0, el.scrollHeight - clientHeight)
  const content = el.querySelector('.virtual-scroller-content') as HTMLElement | null
  const contentH = content ? content.offsetHeight : 0
  if (effectiveRange.value.end >= props.items.length && contentH > 0) {
    const realBottom = topSpacer.value + contentH
    const target = Math.max(0, realBottom - clientHeight)
    if (domEdge - target > HYSTERESIS_PX) return target
  }
  return domEdge
}

let settledBottom: number | null = null
const scrollToBottom = (behavior: ScrollBehavior = 'auto') => {
  const el = containerRef.value
  if (!el) return
  const target = bottomScrollTop()
  markProgrammaticScroll()
  el.scrollTo({ top: target, behavior })
  settledBottom = target
  if (behavior === 'auto') holdScrollTop(target)
}

const scrollToPosition = (position: number, behavior: ScrollBehavior = 'auto'): void => {
  const el = containerRef.value
  if (!el) return
  const max = el.scrollHeight - el.clientHeight
  if (max <= 0) return
  settledBottom = null
  writeScrollTop(position, behavior)
}

const rekeyHeight = (oldKey: string, newKey: string): boolean => {
  if (!oldKey || !newKey || oldKey === newKey) return false
  const cache = virtualizer.value.itemSizeCache
  const h = cache.get(oldKey)
  if (h === undefined) return false
  if (!cache.has(newKey)) cache.set(newKey, h)
  cache.delete(oldKey)
  virtualizer.value.measure({ keepMeasured: true })
  return true
}

let layoutReportsGeometry: boolean | null = null
const hasRealLayout = (): boolean => {
  if (typeof document === 'undefined') return false
  if (layoutReportsGeometry !== null) return layoutReportsGeometry
  const probe = document.createElement('div')
  probe.style.cssText = 'position:absolute;left:-9999px;top:0;width:1px;height:1px'
  document.body.appendChild(probe)
  layoutReportsGeometry = probe.offsetHeight > 0
  probe.remove()
  return layoutReportsGeometry
}

const recordTailContentBottom = (
  childrenSum: number,
  firstIndex: number,
  lastIndex: number,
): void => {
  if (props.maxTailGap <= 0) return
  if (firstIndex < 0 || lastIndex < props.items.length - 1) {
    tailContentBottom.value = 0
    return
  }
  if (childrenSum <= 0) return
  const first = windowRows.value.find((row) => row.index === firstIndex)
  const bottom = (first?.row.start ?? 0) + childrenSum
  if (bottom <= 0) return
  if (Math.abs(bottom - tailContentBottom.value) >= 1) tailContentBottom.value = bottom
}

const measureRenderedRows = (): void => {
  const el = containerRef.value
  const content = el?.querySelector('.virtual-scroller-content')
  if (!el || !content) return
  const zeroIsMeasured = hasRealLayout()
  const preserving = isPreservingScroll.value
  const anchorIndex = virtualizer.value.range?.startIndex ?? 0
  const prevScrollTop = el.scrollTop
  const wasAtBottom = prevScrollTop >= bottomScrollTop() - AT_BOTTOM_SLACK_PX
  const oldAnchorTop = prefixOf(anchorIndex)
  const cache = virtualizer.value.itemSizeCache
  let firstIndex = -1
  let lastIndex = -1
  let childrenSum = 0
  let changed = false
  for (const child of Array.from(content.children) as HTMLElement[]) {
    const stamped = Number(child.getAttribute('data-vs-index'))
    if (!Number.isInteger(stamped) || stamped < 0 || stamped >= props.items.length) continue
    if (firstIndex < 0) firstIndex = stamped
    lastIndex = stamped
    const h = child.offsetHeight
    if (h > 0) childrenSum += quantizePx(h)
    if (h <= 0 && !zeroIsMeasured) continue
    const size = quantizePx(h)
    const key = keyOf(stamped)
    const prev = cache.get(key)
    const aboveAnchor = stamped < anchorIndex
    const admitted =
      prev === undefined || (aboveAnchor ? Math.abs(size - prev) > HYSTERESIS_PX : size !== prev)
    if (!admitted) continue
    changed = true
    cache.set(key, size)
    if (size > 0) heightEstimator.observe(size)
  }

  recordTailContentBottom(childrenSum, firstIndex, lastIndex)

  if (!heightEstimator.isFrozen && heightEstimator.sampleCount >= ESTIMATOR_FREEZE_SAMPLES) {
    heightEstimator.freeze()
  }
  const estimate = heightEstimator.estimate()
  if (changed || estimate !== lastEstimate) {
    lastEstimate = estimate
    virtualizer.value.measure({ keepMeasured: true })
  }
  if (changed) hasMeasuredItems.value = true

  const newAnchorTop = prefixOf(anchorIndex)
  syncSizerToDom()
  if (preserving) {
    settledBottom = bottomScrollTop()
    return
  }
  // Re-stick only when the bottom MOVED: re-writing the same one yanked back small wheel-ups.
  const bottomNow = bottomScrollTop()
  const bottomMoved = settledBottom === null || Math.abs(bottomNow - settledBottom) >= 1
  const atBottomTarget = wasAtBottom && bottomMoved ? bottomNow : undefined
  const result = computeAnchorCompensation({
    anchorIndex,
    prevScrollTop,
    oldAnchorTop,
    newAnchorTop,
    atBottomTarget,
    maxScrollTop: reachableScrollTop(),
  })
  const target = atBottomTarget !== undefined ? Math.max(result.newScrollTop, atBottomTarget) : result.newScrollTop
  if (import.meta.env.DEV && vsLogger.value) {
    const scrollHeight = el.scrollHeight
    const clientHeight = el.clientHeight
    vsLogger.value.info({
      messages: props.items.length,
      isAtBottom: atBottomTarget !== undefined,
      scrollTop: prevScrollTop,
      scrollHeight,
      clientHeight,
      distanceFromTop: prevScrollTop,
      distanceFromBottom: Math.max(0, scrollHeight - clientHeight - prevScrollTop),
      scrollPercent: scrollHeight > clientHeight ? prevScrollTop / (scrollHeight - clientHeight) : -1,
      containerInfo: { null: false, tag: el.tagName, className: el.className, offsetHeight: el.offsetHeight, offsetParent: null },
      origin: 'programmatic',
      reason: 'spacer-resize-stick',
      caller: 'VirtualScroller.measureRenderedRows',
      extra: { anchorIndex, oldAnchorTop, newAnchorTop, target, clampedToMax: result.clampedToMax },
    })
  }
  if (target === prevScrollTop) {
    settledBottom = bottomScrollTop()
    return
  }
  markProgrammaticScroll()
  el.scrollTop = target
  lastScrollTop.value = target
  settledBottom = bottomScrollTop()
}

const remeasure = (): void => {
  measureRenderedRows()
  virtualizer.value.measure({ keepMeasured: true })
}

let loadMoreDebounce: ReturnType<typeof setTimeout> | null = null
let measureDebounce: ReturnType<typeof setTimeout> | null = null
let lastScrollEventAt = 0

const onScroll = (e: Event): void => {
  const target = e.target as HTMLElement
  lastScrollEventAt = Date.now()
  const st = target.scrollTop
  const dir = st > lastScrollTop.value ? 'down' : 'up'
  lastScrollTop.value = st
  const isProgrammatic = consumeProgrammaticScroll()
  inScrollHandler = true
  try {
    emit('scroll', st, dir as 'up' | 'down', target, isProgrammatic)
  } finally {
    inScrollHandler = false
  }

  if (loadMoreDebounce) clearTimeout(loadMoreDebounce)
  loadMoreDebounce = setTimeout(() => {
    if (isPreservingScroll.value) return
    const hasMore = props.totalCount === 0 || props.items.length < props.totalCount
    if (!hasMore) {
      emit('loadMoreSuppressed', 'no-more-items')
      return
    }
    const scrollable = target.scrollHeight > target.clientHeight
    if (!scrollable) {
      emit('loadMoreSuppressed', 'not-scrollable')
      return
    }
    const threshold = effectiveLoadMoreThreshold.value
    if (props.loadMoreAtTop) {
      if (st < threshold && props.items.length > 0) emit('loadMore')
      else if (st < threshold && props.items.length === 0) emit('loadMoreSuppressed', 'no-items')
    } else {
      const bottom = target.scrollHeight - st - target.clientHeight
      if (bottom < threshold && props.items.length > 0) emit('loadMore')
      else if (bottom < threshold && props.items.length === 0)
        emit('loadMoreSuppressed', 'no-items')
    }
  }, 200)

  if (!measureDebounce) {
    measureDebounce = setTimeout(() => {
      measureDebounce = null
      measureRenderedRows()
    }, 50)
  }
}

let preserveAnchorKey: string | null = null
let preserveAnchorIndex = -1
let preserveAnchorOffset = 0
let preserveNewItemsCount = 0

/** PHASE 1 — call BEFORE mutating the items array. */
const beginPreserve = (newItemsCount: number): void => {
  const el = containerRef.value
  if (!el || newItemsCount <= 0) return
  isPreservingScroll.value = true
  preserveNewItemsCount = newItemsCount
  const scrollTop = el.scrollTop
  const first = windowRows.value.find((row) => row.row.end > scrollTop)
  if (first) {
    preserveAnchorIndex = first.index
    preserveAnchorKey = first.key
    preserveAnchorOffset = first.row.start - scrollTop
  } else {
    preserveAnchorIndex = -1
    preserveAnchorKey = null
    preserveAnchorOffset = 0
  }
}

const nextFrame = (): Promise<void> =>
  new Promise<void>((resolve) => requestAnimationFrame(() => resolve()))

/** PHASE 2 — call AFTER the items array has been mutated. */
const endPreserve = async (): Promise<void> => {
  const el = containerRef.value
  const n = preserveNewItemsCount
  if (!el || n <= 0 || preserveAnchorKey === null) {
    isPreservingScroll.value = false
    preserveNewItemsCount = 0
    return
  }
  await nextTick()
  const key = preserveAnchorKey
  const index = props.items.findIndex((_item, i) => keyOf(i) === key)
  const landed = index >= 0 ? index : preserveAnchorIndex + n
  markProgrammaticScroll()
  el.scrollTop = Math.max(0, prefixOf(landed) - preserveAnchorOffset)
  lastScrollTop.value = el.scrollTop
  syncWindowToScrollTop()
  await nextTick()
  measureRenderedRows()
  await nextFrame()
  const row = windowRows.value.find((entry) => entry.key === key)
  if (row) {
    const target = Math.max(0, row.row.start - preserveAnchorOffset)
    markProgrammaticScroll()
    el.scrollTop = target
    lastScrollTop.value = target
    syncWindowToScrollTop()
  }
  preserveAnchorKey = null
  preserveAnchorIndex = -1
  preserveNewItemsCount = 0
  isPreservingScroll.value = false
}
const preserveScrollPosition = endPreserve

let containerRO: ResizeObserver | null = null
let contentRO: ResizeObserver | null = null
let contentROTimer: ReturnType<typeof setTimeout> | null = null
let lastContentH = -1

onMounted(() => {
  publishReady = true
  applyTailCap()
  publish()
  if (containerRef.value && typeof ResizeObserver !== 'undefined') {
    containerRO = new ResizeObserver(() => refreshRect())
    containerRO.observe(containerRef.value)
  }
  const contentEl = containerRef.value?.querySelector(
    '.virtual-scroller-content',
  ) as HTMLElement | null
  if (contentEl && typeof ResizeObserver !== 'undefined') {
    lastContentH = contentEl.offsetHeight
    contentRO = new ResizeObserver(() => {
      const content = containerRef.value?.querySelector(
        '.virtual-scroller-content',
      ) as HTMLElement | null
      if (!content) return
      const h = content.offsetHeight
      if (Math.abs(h - lastContentH) < CONTENT_RO_MIN_DELTA_PX) {
        lastContentH = h
        return
      }
      lastContentH = h
      if (isPreservingScroll.value) return
      if (Date.now() - lastScrollEventAt < CONTENT_RO_DEBOUNCE_MS) return
      if (contentROTimer) clearTimeout(contentROTimer)
      contentROTimer = setTimeout(() => {
        if (!isPreservingScroll.value) measureRenderedRows()
      }, CONTENT_RO_DEBOUNCE_MS)
    })
    contentRO.observe(contentEl)
  }
  nextTick(measureRenderedRows)
})

onUpdated(() => {
  applyTailCap()
  measureRenderedRows()
  publish()
})

onUnmounted(() => {
  containerRO?.disconnect()
  contentRO?.disconnect()
  if (contentROTimer) clearTimeout(contentROTimer)
  if (loadMoreDebounce) clearTimeout(loadMoreDebounce)
  if (measureDebounce) clearTimeout(measureDebounce)
  if (programmaticResetTimer) clearTimeout(programmaticResetTimer)
})

defineExpose({
  scrollToIndex,
  scrollToTop,
  scrollToBottom,
  bottomScrollTop,
  get settledBottom() {
    return settledBottom
  },
  get hasMeasuredItems() {
    return hasMeasuredItems.value
  },
  scrollToPosition,
  scrollToItem,
  remeasure,
  rekeyHeight,
  beginPreserve,
  endPreserve,
  preserveScrollPosition,
  scrollInfo,
  containerRef,
  isPreservingScroll,
  isScrollable,
  effectiveLoadMoreThreshold,
  renderedCount,
  effectiveRange,
  sizerHeight,
  modelTotal,
  tailContentBottom,
})
</script>

<template>
  <div ref="containerRef" class="virtual-scroller" @scroll="onScroll">
    <div class="virtual-scroller-sizer" :style="{ height: sizerHeight + 'px' }">
      <div
        class="virtual-scroller-content"
        :style="{
          transform: `translate3d(0px, ${topSpacer}px, 0px)`,
          minHeight: viewportHeight > 0 ? `${viewportHeight}px` : undefined,
        }"
      >
        <div v-for="entry in windowRows" :key="entry.key" :data-vs-index="entry.index">
          <slot :item="entry.item" :index="entry.index" />
        </div>
      </div>
    </div>
  </div>
</template>

<style scoped>
.virtual-scroller {
  overflow-y: auto;
  overflow-anchor: none;
  flex: 1 1 0;
  min-height: 0;
}
.virtual-scroller-content {
  display: flex;
  flex-direction: column;
  position: absolute;
  left: 0;
  right: 0;
  top: 0;
  will-change: transform;
}
.virtual-scroller-sizer {
  position: relative;
}
.virtual-scroller-content > [data-vs-index] {
  contain: layout style;
}
</style>
