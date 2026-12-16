# macOS performance checks

See [Long sessions in the macOS app](Benchmarks/LongSessions.md) for the
latest 120 Hz scrolling, latency, CPU and memory comparisons. The results
below cover earlier revisions.

These measurements compare the native desktop app at `48dcdb117d` and
`b44d9585c1` on one Apple M4 Mac with 16 GiB, macOS 27.2.1 and Swift 6.4.
Both used the same benchmark code for each comparison, including the paced
reply test from `41147fd02a`. Later scroll and copy fixes were tested separately.
The tests use release code in fresh XCTest processes. UI tests host SwiftUI and
AppKit in offscreen windows. They measure local work, excluding network time,
model generation and the display compositor. A step over 16.7 ms can contribute
to a hitch. The counts below cannot establish an onscreen frame rate.

Values are medians of three trials unless otherwise noted. For repeated operations
the table gives the median of each run's p50 or p95. CPU seconds include the whole
test process, measured as user plus system time with `/usr/bin/time -l`. Memory
means physical footprint in MiB, either sampled inside the test or measured at
peak for that process. Each row has its own workload. Do not add the savings.

## When text appears

The paced reply test sends 12 isolated packets 100 ms apart, then 180 at 60 Hz.
It uses the app's normal scheduling and samples the native text view on an
8.33 ms clock. Timing starts at the desktop runtime callback and ends after
the expected word appears in the visible text view. Sub-frame differences
can reflect the sampling phase. The test checks the entire final reply.

| 600-turn chat | Before | After |
| --- | ---: | ---: |
| Update after a pause, p50 / p95 | 51.1 / 53.9 ms | 8.7 / 9.8 ms |
| Continuous updates, p50 / p95 | 29.7 / 50.3 ms | 19.4 / 40.7 ms |
| Test process CPU time | 1.74 s | 1.36 s |
| Peak footprint | 150.2 MiB | 120.9 MiB |
| Footprint after a second of settling | 96.0 MiB | 64.1 MiB |

## Working in a chat

| Workload | Before | After |
| --- | ---: | ---: |
| First workspace layout, empty chat | 174 ms | 159 ms |
| Workspace with 150 chats, from startup | 206 ms | 182 ms |
| Same with priority grouping | 229 ms | 172 ms |
| Reorder the priority sidebar, per update | 8.36 ms | 2.38 ms |
| Present a newly loaded 600-turn history | 70.3 ms | 53.1 ms |
| Present the same history with an overlapping first request ID | 6,898 ms | 57.5 ms |
| Handle one delta through workspace layout, p50 / p95 | 3.29 / 7.68 ms | 0.97 / 3.33 ms |
| Resume 5,400 items, largest gap in a 1 ms main-thread probe | 20.3 ms | 2.06 ms |
| Resume the same thread, total time | 40.8 ms | 40.4 ms |
| Process a burst of 30,000 ordered notifications | 573 ms | 87 ms |
| Burst CPU time / peak footprint | 0.82 s / 24.7 MiB | 0.20 s / 8.6 MiB |
| Type in a short draft, mean per update | 0.95 ms | 0.96 ms |

Startup runs from creating the in-memory workspace to its first display pass.
History presentation starts after decoding and constructing the messages.
Rebuilding the history from the decoded payload 60 times took 17.9 ms per
pass before and 18.0 ms after. A single cold pass varied from 19 to 36 ms.
The overlap case replaces a one-turn fixture whose first ID also occurs in the new
history. It previously laid out much of the conversation at once. This was a
specific stall, distinct from a typical chat switch.

The single-delta test forces 180 consecutive renders in a 600-turn chat. It
bypasses normal scheduling to compare equal work. The median worst step rose
from 13.6 to 22.5 ms even as the number above 8.3 ms fell from 9 to 1. Most of
the time saved comes from keeping completed turns unchanged. Memory sampled
immediately at the end of this tight loop was higher (125 vs 94 MiB). The
two builds finished at different times. The paced test above compares memory
with the same delivery and settling schedules.

The worst step was sensitive to timing. In seven additional alternating runs
with timing around the event loop, layout and display calls, the median
worst step was 33.6 ms before and 22.4 ms after. In 13 of the 14 runs,
the slowest step was the first one, with nearly all of its UI time inside
the first event-loop pass. There is no clear improvement in worst-case
latency across both samples.

### Scrolling

The paced test moves 52 points every 8 ms for 240 steps, gives the main queue
a turn and draws again to include deferred layout. The live variant appends
text every fourth step. The UI fixture has 600 turns and 150 sidebar chats.

| Workload | Before | After |
| --- | ---: | ---: |
| Scroll, p50 / p95 | 2.59 / 24.87 ms | 1.43 / 24.72 ms |
| Steps over 8.3 / 16.7 ms | 50 / 28 | 28 / 27 |
| CPU time | 2.00 s | 1.54 s |
| Settled before / after scroll | 75.2 / 87.0 MiB | 56.2 / 67.3 MiB |
| Scroll while streaming, p50 / p95 | 2.98 / 26.15 ms | 1.72 / 22.68 ms |
| Steps over 8.3 / 16.7 ms while streaming | 40 / 28 | 34 / 28 |
| CPU time while streaming | 2.25 s | 1.62 s |
| Peak footprint while scrolling and streaming | 154.6 MiB | 128.3 MiB |

Bringing another complex turn into view can still exceed one frame budget.
A tight, unpaced scroll loop measures less work because it excludes deferred
updates. Its up/down medians fell from 1.72/1.88 to 0.58/0.75 ms.

## Files, tools and images

| Workload | Before | After |
| --- | ---: | ---: |
| Build a 100,000-line CRLF preview index | 127.4 ms | 8.26 ms |
| Additional footprint for that preview | 106.7 MiB | 4.5 MiB |
| Search the preview, median of three queries | 79.1 ms | 2.36 ms |
| Build eight 300-line log previews | 9.28 s | 0.22 ms |
| Build eight 120-line Swift previews | 257 ms | 66 ms |
| First jump to the end of a 40,000-line command log | 641 ms | 0.87 ms |
| Append to the command log, mean of 20 edits | 4.63 ms | 0.10 ms |
| Peak footprint for the log test | 63.0 MiB | 38.9 MiB |
| Resize a 2,560 × 1,600 image 50 times, CPU time | 1.00 s | 0.25 s |
| Peak footprint during resize | 396.7 MiB | 65.8 MiB |
| Show an outgoing 7.87 MB PNG in the local model | 5.94 ms | 0.16 ms |

Plain text and logs skip automatic language detection. The preview index test
measures model creation before drawing. The command-log test includes bitmap
drawing. After the old renderer had laid out the entire log, a second jump
cost 0.37 ms compared with 0.80 ms now. Deep native selections can still
require full layout. Dense complex text falls back to native rendering.

## Additional comparisons

These tests compare the change in isolation, using a build immediately before
the relevant optimization. Each row is independent of the others.

| Workload | Before | After |
| --- | ---: | ---: |
| Arrow through 4,000 matching chats | 10.02 ms | 2.85 ms |
| Arrow through 150 matching chats | 4.07 ms | 2.88 ms |
| Append after 220 links at 32 ms intervals, p50 | 5.54 ms | 3.39 ms |
| Same with a linked PDF | 5.09 ms | 3.04 ms |
| Type after a 500-item list, p50 / p95 | 41.6 / 43.2 ms | 1.45 / 5.20 ms |
| Type after 500 paragraphs, p50 | 31.1 ms | 1.57 ms |
| Paste a TIFF, time until the UI returns / image is ready | 245 / 245 ms | 1.78 / 251 ms |
| Paste a PNG, time until the UI returns / image is ready | 21.2 / 21.2 ms | 1.77 / 23.3 ms |
| Jump across a single 50,000-entry line | 178 ms | 0.37 ms |
| Open an 800-item reply list, one trial | 869 ms, 800 text views | 208 ms, 68 text views |
| Open an 800-row reply table, one trial | 1,108 ms, 1,602 text views | 189 ms, 98 text views |

Pasting returns control while image conversion runs. Sending waits for the
converted attachments in the original order. The small increase in preparation
time buys a shorter pause in the editor.

Both link tests met all 100 deadlines at 32 ms. Forcing a new render every
8 ms with a PDF linked improved median step time from 2.19 to 1.36 ms but
increased missed deadlines from 1 to 3 and CPU time from 0.85 to 0.92 s.
That stress test bypasses the runtime's normal batching.

## Follow-up on the full workspace

Three more paired runs compared the starting revision with `88ecf4382e`.
Both builds used fresh processes, alternating which went first. These are
the results of that second comparison, kept separate from the first.

| Workload | Before | After |
| --- | ---: | ---: |
| Visible after a pause, p50 / p95 | 51.9 / 54.1 ms | 8.5 / 8.8 ms |
| Visible during streaming, p50 / p95 | 30.1 / 52.7 ms | 19.4 / 38.3 ms |
| Paced reply CPU time | 1.74 s | 1.55 s |
| Paced reply peak / settled footprint | 150.3 / 94.9 MiB | 120.9 / 64.1 MiB |
| Scroll, p50 / p95 | 2.60 / 24.69 ms | 1.26 / 23.45 ms |
| Scroll during streaming, p50 / p95 | 3.70 / 27.55 ms | 1.71 / 22.26 ms |
| CPU time scrolling during streaming | 2.27 s | 1.61 s |
| Steps over 16.7 ms scrolling during streaming | 28 / 240 | 28 / 240 |
| Process 30,000 notifications | 576 ms | 95 ms |

The same input driver timed five clicks per trial on a group of 150 tool
calls. Expanding the group after an idle period took 22.4 ms before and
29.5 ms after at the median. The p95 was 29.1 vs 29.9 ms. Opening one
command's output took 26.6 vs 26.1 ms at the median. The animation frames
after both kinds of clicks stayed under 6 ms at the median of the maxima.

## Reproducing a run

Run from `apps/macos` after the normal font setup. Use a fresh process for
each method, and repeat on the same Mac with the same display scaling and
power settings. The history generator uses synthetic requests, tool output
and formatted replies. No account or live model is needed.

```sh
python3 ../../scripts/macos/prepare_fonts.py
swift test -c release --filter TranscriptPlainTextTests
products=$(swift build -c release --show-bin-path)
bench=$(mktemp -d)
python3 Benchmarks/generate_history.py --turns 600 >"$bench/history.json"
python3 Benchmarks/generate_history.py --turns 600 --overlap >"$bench/overlap.json"
export AZEL_PERF=1 AZEL_PERF_HISTORY="$bench/history.json" AZEL_PERF_LIVE=1 AZEL_PERF_FRAMES=360
run_desktop_benchmark() {
    /usr/bin/time -l xcrun xctest -XCTest "AzelMacTests.$1" "$products/AzelMacTests.xctest"
}
run_desktop_benchmark StartupPerformanceTests/testNewChatStartup
run_desktop_benchmark WorkspacePerformanceTests/testScrollingALongHistory
AZEL_PERF_HISTORY="$bench/overlap.json" run_desktop_benchmark WorkspacePerformanceTests/testScrollingALongHistory
run_desktop_benchmark WorkspacePerformanceTests/testPacedReplyPresentation
run_desktop_benchmark WorkspacePerformanceTests/testRuntimeDeltasInLongChat
run_desktop_benchmark WorkspacePerformanceTests/testPacedScrollAndSettledFootprint
run_desktop_benchmark WorkspacePerformanceTests/testScrollingWhileAReplyStreams
run_desktop_benchmark WorkspacePerformanceTests/testRuntimeNotificationBurst
run_desktop_benchmark WorkspacePerformanceTests/testExpandingALongRunOfToolCalls
run_desktop_benchmark WorkspacePerformanceTests/testShowingOneCallsOutputInALongRunOfToolCalls
run_desktop_benchmark WorkspacePerformanceTests/testLargeFilePreview
run_desktop_benchmark FilePreviewTests/testResizingImagePreview
AZEL_PERF_DOCUMENT=file run_desktop_benchmark FilePreviewTests/testStreamingAfterManyLinks
AZEL_PERF_DOCUMENT=file AZEL_PERF_LINK_INTERVAL=8 run_desktop_benchmark FilePreviewTests/testStreamingAfterManyLinks
run_desktop_benchmark ToolOutputPerformanceTests/testDrawingAndAppendingToALargeLog
run_desktop_benchmark ResumePerformanceTests/testResumingLongChat
```

The original tree predates some tests. For a comparison, apply the matching
test harness to the old sources as well. Verify that each invocation executes
one test and emits `PERF` rows. A skipped method produces no measurement.
