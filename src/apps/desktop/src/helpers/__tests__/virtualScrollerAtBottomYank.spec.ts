/** The reported bug: "if message is long and user reach bottom theres a glitch like blinking fast, and its hard to scroll to top". */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { mount } from '@vue/test-utils'
import { nextTick } from 'vue'

import VirtualScroller from '../VirtualScroller.vue'

const VIEWPORT = 800

interface Scroller {
  el: HTMLElement
  bottom: () => number
  remeasure: () => void
}

/** Mount a long list whose geometry behaves like a browser's: `scrollHeight` is the sizer's height and `scrollTop` clamps to `scrollHeight - clientHeight`. */
function mountLongList(count = 60): Scroller {
  const items = Array.from({ length: count }, (_, i) => ({ id: i }))
  const wrapper = mount(VirtualScroller, {
    props: { items, buffer: 5, defaultItemHeight: 64, totalCount: count, loadMoreAtTop: true },
  })
  const el = wrapper.element as HTMLElement
  const sizer = el.querySelector('.virtual-scroller-sizer') as HTMLElement
  const maxTop = (): number => Math.max(0, (parseFloat(sizer.style.height) || 0) - VIEWPORT)
  let top = 0
  Object.defineProperty(el, 'clientHeight', { value: VIEWPORT, configurable: true })
  Object.defineProperty(el, 'scrollHeight', {
    configurable: true,
    get: () => Math.max(0, parseFloat(sizer.style.height) || 0),
  })
  Object.defineProperty(el, 'scrollTop', {
    configurable: true,
    get: () => top,
    set: (value: number) => {
      top = Math.max(0, Math.min(value, maxTop()))
    },
  })
  const vm = wrapper.vm as {
    bottomScrollTop: () => number
    remeasure: () => void
  }
  return { el, bottom: () => vm.bottomScrollTop(), remeasure: () => vm.remeasure() }
}

/** Give every rendered row `heightFor(index)` px, the way real layout would. */
function paintRows(el: HTMLElement, heightFor: (index: number) => number): void {
  const content = el.querySelector('.virtual-scroller-content') as HTMLElement
  for (const child of Array.from(content.children) as HTMLElement[]) {
    const index = Number(child.getAttribute('data-vs-index'))
    Object.defineProperty(child, 'offsetHeight', { value: heightFor(index), configurable: true })
  }
}

const scrollTo = (el: HTMLElement, top: number): void => {
  el.scrollTop = top
  el.dispatchEvent(new Event('scroll'))
}

/** Let one full measure pass run: the scroll debounce plus the content observer. */
async function measurePass(): Promise<void> {
  vi.advanceTimersByTime(200)
  await nextTick()
}

describe('VirtualScroller at-bottom stick', () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  it('a pass that moves nothing leaves a reader who wheeled up a few px exactly there', async () => {
    // The yank: a 10px slack counted a 4px wheel-up as "at the bottom", so every sweep re-wrote it.
    const s = mountLongList()
    await nextTick()
    scrollTo(s.el, 0)
    await nextTick()
    paintRows(s.el, () => 120)
    await measurePass()
    s.el.scrollTop = s.el.scrollHeight
    await nextTick()
    await measurePass()
    expect(s.el.scrollTop).toBe(s.bottom())

    // One trackpad nudge up, then the sweep a scroll schedules.
    scrollTo(s.el, s.el.scrollTop - 4)
    await measurePass()
    expect(s.el.scrollTop).toBe(s.bottom() - 4)

    // And it survives a pass that measures nothing new.
    s.remeasure()
    await measurePass()
    expect(s.el.scrollTop).toBe(s.bottom() - 4)
  })

  it('still follows the bottom when the rendered rows grow', async () => {
    // The stick this must not break: a bottom reader follows the answer as it streams in.
    const s = mountLongList()
    await nextTick()
    scrollTo(s.el, 0)
    await nextTick()
    paintRows(s.el, () => 100)
    await measurePass()

    s.el.scrollTop = s.el.scrollHeight
    await nextTick()
    await measurePass()
    const parked = s.el.scrollTop
    expect(parked).toBe(s.bottom())

    // The rendered rows inflate under the reader.
    paintRows(s.el, () => 400)
    s.remeasure()
    await measurePass()
    expect(s.bottom()).toBeGreaterThan(parked)
    expect(s.el.scrollTop).toBe(s.bottom())
  })
})
