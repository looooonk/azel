# Long sessions in the macOS app

Switching back to a loaded conversation now puts the latest answer in
view during the first layout. In a chat with 5,600 tool calls, the main
thread delivered 119.8 display callbacks per second while scrolling and
streaming. The same Mac still missed refreshes in conversations with
dense formatting. These are offscreen measurements at 120 Hz. In
each pair of values, the baseline is on the left and the optimized build
on the right.

## Opening and returning to a conversation

| Local operation | Before | After |
| --- | ---: | ---: |
| Switch to a loaded chat and see its last answer, p50 | 72.2 ms | 42.7 ms |
| Latest answer already visible in the first layout | 0 of 24 | 24 of 24 |
| Open 600 saved turns from JSON through first layout | 92 ms | 64 ms |
| Apply 600 decoded turns, p50 | 20.2 ms | 10.2 ms |
| Apply the same history with 3,600 structured file reads, p50 | 60.9 ms | 31.8 ms |
| Resume that file-heavy history through a local test server | 88.1 ms | 59.3 ms |
| Resize the window while viewing 600 turns, p50 / p95 | 15.1 / 17.0 ms | 8.4 / 10.3 ms |

The switch test checks that the last paragraph intersects the visible scroll
area. The saved-history timer starts after reading the file into memory and
sums decoding, applying the response, updating the workspace and first
layout within each trial. The apply test repeats just the conversion from
decoded input into chat state 60 times. The resume test uses a local Python
peer and checks for a populated thread. These timings overlap.

Opening an empty workspace showed no clear speedup. Across 36 fresh
processes per build, the median first layout was 166.5 ms before and
170.5 ms after. Within individual pairs the median difference was 1.1 ms
slower, with the updated build faster in 17 of 36 pairs. CPU time was
0.33 s and peak memory 103 MiB in both builds. This measures local setup
through the first empty workspace, including AppKit initialization.

### Histories with different structures

The history generator also produces a large code block and long requests
that alternate between paragraphs and nested lists. A 12,000-line code
reply opened in 191 ms, down from 228 ms. A 100-turn chat with nested
requests opened in 96 ms, down from 153 ms. A fast 240-step scroll through
that chat rose from 71.9 to 96.3 callbacks/s. This was still one of the
hardest cases to scroll.

Two more workloads used the sequence of user messages, assistant messages
and tool outputs from past sessions. Synthetic text matched the byte count
and number of line breaks in each item. We grouped the items into a single
running turn to keep progress visible. The 6,089-item Codex workload opened
in 118 ms, down from 128 ms. The 1,591-item Claude Code workload opened in
66 ms, down from 73 ms. These timings cover the desktop app's local work.
The original transcripts are not part of the test suite.

## Reading and typing during a reply

The paced test measures from the desktop runtime callback until the
expected word appears in a visible native text view. It sends 12 packets
100 ms apart, then 180 at 60 Hz. Visibility is sampled every 8.33 ms, so
small differences can reflect the sampling phase.

| Metric | Before | After |
| --- | ---: | ---: |
| Packet after a pause, p50 / p95 | 7.3 / 9.2 ms | 7.3 / 8.6 ms |
| Packet during streaming, p50 / p95 | 23.6 / 38.1 ms | 15.0 / 30.6 ms |
| Paced test CPU time | 1.42 s | 1.47 s |
| Paced test peak memory | 121.8 MiB | 121.7 MiB |
| Composer update in a separate typing test | 1.01 ms | 0.89 ms |

These are medians of nine runs. Short replies can update every 24 ms,
with the first packet after a pause published immediately. Longer Markdown
and tool output still use 32 ms batching. Across 12 trials of typing while
streaming, the callback rate changed little, from 117.0 to 117.8 per
second. The p95 interval was 12.9 ms before and 13.3 ms after.

The editor test pastes a formatted draft, types 35 characters, checks the
result and deletes the addition. Across six trials with a 2,500-item list,
typing p95 fell from 18.6 to 4.4 ms and the slowest edit from 36.6 to
6.2 ms. After 5,000 lines of fenced code the tradeoff was different. The
slowest keystroke fell from 56.6 to 6.3 ms and total typing time from 109
to 66 ms, but p95 rose from 2.2 to 4.2 ms. A short paste was about the same
at 38 and 39 ms.

An additional six trials sent 100 updates spaced 32 ms apart after 120 file
citations. Reusing completed paragraphs brought median update time from
7.4 to 6.0 ms and CPU time from 1.56 to 1.26 s. The optimized build met
all 600 deadlines. This test forces a render for every packet.

## Scrolling through a long conversation

Each run covered 4,800 steps. In chat the driver scrolled up for 2,400
steps, reversed, and added a word to the active reply every fourth step.
It checked the distance travelled in each direction and the final word.
The 600-turn chat has a formatted answer and six tool calls per turn.
The tool-heavy chat has 5,600 calls and 400 progress notes across four
turns, with the last turn still running. The replays use the synthetic
histories described above. The file test starts in the middle of a
100,000-line text file and scrolls in one direction.

| Scenario | Callbacks/s | Missed targets | p95 interval |
| --- | ---: | ---: | ---: |
| 600 turns, 52 pt/step | 107.8 → 117.3 | 543 → 109 | 17.34 → 15.01 ms |
| 600 turns, 12 pt/step | 115.6 → 116.1 | 183 → 159 | 9.55 → 10.73 ms |
| 5,600 tool calls, 12 pt/step | 116.6 → 119.8 | 141 → 9 | 10.79 → 9.31 ms |
| Codex replay, 12 pt/step | 114.2 → 119.5 | 243 → 22 | 12.15 → 12.54 ms |
| Claude Code replay, 12 pt/step | 113.1 → 119.1 | 294 → 36 | 13.27 → 12.77 ms |
| 100 turns with nested requests, 12 pt/step | 106.2 → 112.3 | 626 → 330 | 12.66 → 8.52 ms |
| 100,000-line file, 52 pt/step, six trials | 119.9 → 120.0 | 4.5 → 0 | 8.48 → 8.36 ms |

The long task now reuses progress notes and tool groups as the reader
scrolls. The mixed chat missed 80% fewer targets at the faster speed. At
12 pt/step its callback rate changed little and the p95 interval was
slightly longer.

The Codex replay missed 91% fewer targets, but the number of intervals
over 12.5 ms rose from 220 to 252. Two callbacks can arrive more than
12.5 ms apart while their target timestamps are still 8.33 ms apart.
The nested requests still caused occasional hitches. The median of the
longest intervals in those runs fell from 89 to 48 ms.

Shorter runs started in fresh windows. Across six 240-step trials per
build, fast scrolling during streaming rose from 97.0 to 114.3 callbacks/s.
The same scroll without streaming went from 98.3 to 105.7. A fast scroll
can still hitch when previously hidden formatted turns first enter the
window. The three long fast-scroll runs ranged from 111.1 to 119.3
callbacks/s after the changes. Their longest intervals were 25 to 34 ms.

### Six passes without reopening the window

Each build ran one longer session per chat at 12 pt/step. The same reply
grew throughout all six round trips. Each session covered 28,800 scrolling
steps and 7,200 updates. The overall callback rate is estimated from
the duration of each pass using its reported rate. Memory is the sample
after the last pass.

| Chat | Callbacks/s | Missed targets | CPU time | Memory after scrolling |
| --- | ---: | ---: | ---: | ---: |
| 600 turns | 113.3 → 114.5 | 1,715 → 1,374 | 108.7 → 99.3 s | 92.7 → 72.5 MiB |
| 5,600 calls | 113.6 → 119.1 | 1,632 → 218 | 111.7 → 96.5 s | 91.3 → 73.2 MiB |

The updated tool-heavy chat went from 119.7 callbacks/s in its first pass
to 118.1 in its sixth. The mixed chat went from 114.8 to 113.6. Its worst
single interval reached 91 ms, versus 70 ms in the baseline run. One long
run per build is useful for spotting sustained slowdowns but gives limited
evidence about rare stalls.

### A single long reply

A 240-step scroll through each 4,000-row reply moved 52 pt at a time.
The opening test timed the initial render of the reply in isolation.
The scrolling test used a full workspace. Grouping distant rows and
reusing nearby native views helped the most in lists and tables.

| Body | Opening | Callbacks/s | Missed targets | Scroll CPU time |
| --- | ---: | ---: | ---: | ---: |
| List | 262 → 215 ms | 80.5 → 116.6 | 117 → 7 | 2.76 → 1.68 s |
| Paragraphs | 160 → 148 ms | 105.0 → 118.8 | 34 → 2 | 1.68 → 1.32 s |
| Table | 399 → 331 ms | 70.3 → 119.0 | 170 → 2 | 3.72 → 1.88 s |

## Files and changes

| Local operation | Before | After |
| --- | ---: | ---: |
| Search 300 source files, no match | 114.5 ms | 18.7 ms |
| Search the same files, mixed case, 100 hits | 91.9 ms | 23.1 ms |
| Show a 4,000-item list from a Markdown file | 490 ms | 288 ms |
| Show 4,000 paragraphs and a reference link | 455 ms | 267 ms |
| Show 4,000 paragraphs with a formula every 90 rows | 425 ms | 284 ms |
| Show a 5,000-line split diff, readable / colored | 227 / 780 ms | 188 / 614 ms |
| Show the same diff in unified mode, readable / colored | 187 / 762 ms | 157 / 601 ms |
| Parse a 100,000-line patch for split view | 76.0 ms | 16.8 ms |

Markdown files can show formatted text while the app prepares the source
view. Both diff times start with the same opening action. The second ends
when the test sees the syntax color on a Swift keyword.

## CPU time and memory

The same 4,800-step runs produced these process measurements. The test
samples memory about 500 ms after scrolling a chat and 200 ms after
scrolling a file.

| Workload | CPU time | Peak memory | Memory after scrolling |
| --- | ---: | ---: | ---: |
| 600 turns, fast | 18.9 → 15.7 s | 122 → 120 MiB | 73 → 66 MiB |
| 600 turns, reading pace | 14.8 → 13.9 s | 122 → 119 MiB | 73 → 65 MiB |
| 5,600 calls, reading pace | 15.1 → 12.6 s | 131 → 118 MiB | 91 → 61 MiB |
| Codex replay, reading pace | 17.8 → 16.1 s | 176 → 162 MiB | 176 → 157 MiB |
| Claude Code replay, reading pace | 18.9 → 16.0 s | 136 → 127 MiB | 134 → 123 MiB |
| Nested requests, reading pace | 22.4 → 17.3 s | 147 → 127 MiB | 89 → 127 MiB |
| 100,000-line file | 23.3 → 22.5 s | 80 → 80 MiB | 67 → 69 MiB |

With nested requests, the last sample was sensitive to timing. The
optimized runs ended at 126.5, 126.5 and 68.3 MiB. During scrolling the
median fell from 84.0 to 65.7 MiB, sampling every 600 steps from step
600 through 4,200. Sampling the process about every 100 ms around the
return to the newest reply showed a temporary increase of about 60 MiB
lasting just over a second in both builds. In a follow-up run with the
window left open, the optimized build returned to 68 MiB before the next
pass.

With the animated effort menu open and untouched for three seconds, app
CPU time went from 3,425 to 4 ms. Core Animation now animates the gradient
without asking SwiftUI to update the menu every frame. This is process CPU
time measured with `getrusage` during the three seconds. It excludes work in
the system renderer.

## How to read the numbers

The first pass compared `72b2cf7563` with `f47a5c0ab0` in 300 paired
runs across 94 workloads. Follow-up trials used `9a72c081fb`, which also
reuses completed paragraphs in replies with file citations. The citation
results, six-pass runs and 4,800-step tests of imported histories use this
last build. For unchanged workloads the tables include both rounds.

We tested each pair with the same benchmark code in release mode on an
M4 Mac with 16 GiB, macOS 27.2.1 and Swift 6.4. Each run used a fresh XCTest
process. We varied which build ran first. Unless noted, results are medians
of three trials per build. For p95 we took the median of each trial's p95.
CPU is user plus system time for the test process. Peak memory is the
process's physical footprint from `/usr/bin/time -l`.

The display-linked chat tests host a transparent 1,180 × 775 pt workspace
with 150 sidebar entries. The file test uses a 540 × 625 pt preview. A
main-thread display link requests 120 Hz, checks 60 idle intervals, then
drives scrolling or typing, layout and display. We reran batches interrupted
by a disconnected display. Missed targets count refresh periods missing
between consecutive target timestamps.

These offscreen tests exclude network time, model generation and display
presentation. Even at 120 callbacks/s, they cannot establish how many
frames the compositor presented.

## Repeating the tests

From `apps/macos`, use the [release setup and shell function](../PERFORMANCE.md#reproducing-a-run).
Keep both builds on the same screen, power setting and scaling. Each command
below runs one trial. For the baseline, copy the updated
`*PerformanceTests.swift` files and history generator before building.
For the menu measurement, also copy the `testRestingAnimatedEffortMenu`
method from `EffortMotionTests.swift` into `FilePreviewTests`. Check for one
executed test and the corresponding `PERF` lines in each result.

```sh
export AZEL_PERF_FRAMES=120
run_desktop_benchmark StartupPerformanceTests/testNewChatStartup
run_desktop_benchmark WorkspacePerformanceTests/testOpeningASavedHistory
AZEL_PERF_MODE=resize run_desktop_benchmark WorkspacePerformanceTests/testScrollingALongHistory
run_desktop_benchmark WorkspacePerformanceTests/testTypingInTheComposer
run_desktop_benchmark WorkspacePerformanceTests/testPacedReplyPresentation
run_desktop_benchmark WorkspacePerformanceTests/testSwitchingBackToLongChat
run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedTypingWhileStreaming
run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedLongTaskRoundTrip
run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedRoundTripAtReadingSpeed
run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedRoundTrip
AZEL_PERF_ROUND_TRIPS=6 run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedRoundTripAtReadingSpeed
AZEL_PERF_ROUND_TRIPS=6 run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedLongTaskRoundTrip
AZEL_PERF_FILE_STEPS=4800 run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedFileReading
AZEL_PERF_DRAFT_ROWS=2500 run_desktop_benchmark WorkspacePerformanceTests/testEditingPastedDrafts
run_desktop_benchmark FilePreviewTests/testRestingAnimatedEffortMenu
AZEL_PERF_DOCUMENT=file run_desktop_benchmark FilePreviewTests/testStreamingAfterFileCitations
run_desktop_benchmark FilePerformanceTests/testWorkspaceContentSearch
run_desktop_benchmark FilePerformanceTests/testParsingLargePatch
run_desktop_benchmark FilePreviewTests/testOpeningLongDiff
AZEL_PERF_SPLIT=0 run_desktop_benchmark FilePreviewTests/testOpeningLongDiff

python3 Benchmarks/generate_history.py --turns 600 --file-reads >"$bench/reads.json"
python3 Benchmarks/generate_history.py --turns 100 --nested-requests >"$bench/nested.json"
python3 Benchmarks/generate_history.py --turns 1 --code-lines 12000 >"$bench/code.json"
AZEL_PERF_HISTORY="$bench/reads.json" run_desktop_benchmark ResumePerformanceTests/testResumingLongChat
AZEL_PERF_HISTORY="$bench/nested.json" run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedSavedHistory
AZEL_PERF_HISTORY="$bench/nested.json" run_desktop_benchmark WorkspacePerformanceTests/testDisplayLinkedSavedHistoryRoundTrip
AZEL_PERF_HISTORY="$bench/code.json" run_desktop_benchmark WorkspacePerformanceTests/testOpeningASavedHistory
```

For the same round trip through another history, point `AZEL_PERF_HISTORY`
at a local `thread/read` result. It needs at least 28,800 pt of scrollable
content. Setting `AZEL_PERF_ROUND_TRIPS=6` keeps the window open and the
reply growing through all six passes.

To exercise the larger documents, set `AZEL_PERF_ROWS=4000` and use
`AZEL_PERF_BODY=list`, `paragraphs` or `table` for
`FilePreviewTests/testOpeningLongMarkdown` and
`WorkspacePerformanceTests/testDisplayLinkedArticle`. For a file preview
use `AZEL_PERF_DOCUMENT=file` with `list`, `formulas` or `references`.
For repeated history application use `AZEL_PERF_MODE=apply` with
`WorkspacePerformanceTests/testScrollingALongHistory`.
