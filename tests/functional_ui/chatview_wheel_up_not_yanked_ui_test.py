"""Functional UI test: a small wheel-up at the bottom must not be yanked back.

The report, verbatim:

    "if message is long and user reach bottom theres a glitch like blinking
     fast, and its hard to scroll to top"

What was wrong
    `VirtualScroller`'s measure pass decides whether to re-stick the reader to
    the bottom with `wasAtBottom = scrollTop >= bottomScrollTop() - 10`. Ten
    pixels is a LAYOUT slack, not a GESTURE: a trackpad nudge moves 1-10px, a
    wheel notch 40-120px. So a reader who had just scrolled up a few pixels was
    still judged "at the bottom", and the pass re-wrote `scrollTop` back down to
    the bottom. Every scroll schedules such a pass (50ms debounce), and the
    content observer and `onUpdated` fire more of them, so each small upward
    gesture was pulled back: the position snapped between two values (the fast
    blink) and the reader could not leave the bottom (hard to scroll to top).

The fix
    The at-bottom re-stick now only fires when the bottom actually MOVED since
    the last pass (`settledBottom`). A pass that measures nothing new leaves
    the reader exactly where they are, while a growing answer still carries
    a bottom reader along.

Why a real browser
    The defect is a fight between a native scroll position and a programmatic
    write on real measured geometry. jsdom does not clamp `scrollTop` and has
    no layout, so the write is invisible there; the unit spec
    (`virtualScrollerAtBottomYank.spec.ts`) models it, and this test proves it
    on the app.

Run (the frontend is served from THIS worktree, which is the code under test):
    PABRIK_BIN=./zig-out/bin/pabrikcore-macos-aarch64 \\
        python3 -m pytest tests/functional_ui/chatview_wheel_up_not_yanked_ui_test.py -v
"""

from __future__ import annotations

from chatview_boot import bind_session_workspace, create_workspace, open_chatview
from db_seed import DbSeed
from ui_harness import UIHarness

#: A long chat, so the transcript is many viewports tall and the bottom is a
#: real number rather than "the whole content fits".
TURN_COUNT = 120

BODY = (
    "Turn {i} paragraph one.\n\n"
    "Turn {i} paragraph two with enough text to give the bubble real height. "
    "Lorem ipsum dolor sit amet, consectetur adipiscing elit.\n\n"
    "Turn {i} paragraph three with even more filler so each bubble measures a "
    "few hundred pixels tall in real layout."
)

#: One trackpad nudge. Small enough to sit inside the old 10px slack, which is
#: exactly why it used to be pulled back.
NUDGE_PX = 4
#: How many nudges in a row must all survive.
NUDGES = 8

_READ = r"""
() => {
  const el = (() => {
    const wrap = document.querySelector('.messages-scroll-hide-native');
    const e = wrap ? wrap.querySelector('.virtual-scroller') : null;
    if (e) return e;
    return [...document.querySelectorAll('.virtual-scroller')]
      .filter((x) => x.offsetParent !== null)
      .sort((a, b) => b.clientHeight - a.clientHeight)[0] || null;
  })();
  if (!el) return null;
  return {top: Math.round(el.scrollTop), max: Math.round(el.scrollHeight - el.clientHeight)};
}
"""

_NUDGE_UP = (
    "() => { const wrap = document.querySelector('.messages-scroll-hide-native');"
    " const el = wrap && wrap.querySelector('.virtual-scroller');"
    f" if (el) el.scrollTop -= {NUDGE_PX}; }}"
)


def _seed(h: UIHarness, workspace_id: str, session_id: str) -> None:
    seed = DbSeed(h.temp_dir / ".config" / "pabrik" / "agent.db")
    with seed.connect() as conn:
        seed.seed_session(conn, session_id, f"Wheel up {TURN_COUNT}")
        bind_session_workspace(conn, workspace_id, session_id)
        stamps = DbSeed.baseline_timestamps(count=TURN_COUNT, interval_seconds=30)
        for i in range(TURN_COUNT):
            if i % 2 == 0:
                seed.seed_user_message(conn, session_id, f"question {i}", created_at=stamps[i])
            else:
                seed.seed_assistant_message(
                    conn, session_id, BODY.format(i=i), created_at=stamps[i]
                )


def test_small_wheel_ups_at_the_bottom_are_not_yanked_back(
    ui_harness: UIHarness, page
) -> None:
    h = ui_harness
    session_id = "sess-wheel-up-not-yanked"
    workspace_id = create_workspace(h)
    _seed(h, workspace_id, session_id)
    open_chatview(page, h, workspace_id, session_id)
    page.wait_for_function(
        "() => { const w = document.querySelector('.messages-scroll-hide-native');"
        " return !!(w && w.querySelector('.virtual-scroller')); }",
        timeout=30000,
    )
    # The mount + measurement passes have to settle before "the bottom" means anything.
    page.wait_for_timeout(2500)

    page.evaluate(
        "() => { const wrap = document.querySelector('.messages-scroll-hide-native');"
        " const el = wrap && wrap.querySelector('.virtual-scroller');"
        " if (el) el.scrollTop = 1e9; }"
    )
    page.wait_for_timeout(1200)
    parked = page.evaluate(_READ)
    assert parked is not None, "chat message scroller not found"
    assert parked["top"] == parked["max"], f"could not reach the bottom: {parked}"

    yanked = 0
    for step in range(1, NUDGES + 1):
        page.evaluate(_NUDGE_UP)
        # Long enough for the scroll debounce (50ms) and the content observer (150ms) to run.
        page.wait_for_timeout(350)
        now = page.evaluate(_READ)
        expected = max(0, now["max"] - NUDGE_PX * step)
        back = now["top"] > expected + 1
        yanked += 1 if back else 0
        print(
            f"[wheel-up] nudge {step}: expected top={expected} got top={now['top']}"
            f" max={now['max']} {'YANKED BACK' if back else 'ok'}"
        )

    assert yanked == 0, (
        f"{yanked} of {NUDGES} small wheel-ups were yanked back to the bottom — "
        "the reader cannot leave the bottom"
    )
