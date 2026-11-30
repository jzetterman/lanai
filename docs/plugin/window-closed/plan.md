# Say why the window closed, and warn about a start with little memory

Small tier: one combined spec and plan. John's calls (2026-11-30, EST): build
both parts in one PR, and make the memory check a warning, not a refusal.

## Problem

On Allen Fox's host (PR 28 and PR 29), the Windows window closed about one second
after it opened, and nothing said why. The cause was in `client.log`: the graphics
driver could not give the Looking Glass client a working context, or a buffer swap
failed. Both happened with video memory nearly full (11.1 to 11.2 of 12.3 GB in
use on a 12 GB card). Allen lost about an hour before he read the log.

Lanai has a second gap of the same kind. QEMU takes the VM's memory only as
Windows touches it (`memory-backend-memfd`, no preallocation). So Windows starts
when Linux has less memory available than the VM's setting, and the host runs
short later, with swapping or a killed app. No report of this exists yet: this
part is hardening, not a fix for a seen failure.

## Requirements

### Part 1: why the window closed

1. When the client's unit stops, Lanai reads `client.log`. Two lines of the
   pinned client mean that the graphics driver failed:
   - `EGL render failed to start` (the renderer could not start), or
   - `Failed to swap EGL buffers (...)` (a buffer swap failed and the client
     ended). A line that ends with `trying again` does not count: that is the
     client of PR 29, which tries the swap again.
2. For such a window, Lanai sends one desktop notification, titled "The Windows
   window closed", and shows the same words as a warning in `lanai status` and in
   the panel. The panel uses its failed layout, as it does for a window that did
   not open in time.
3. The words: "The Windows window closed because the graphics driver reported an
   error. This can happen when video memory is nearly full. Close apps that use the
   graphics card, then open the Windows window again."
4. On a host with `nvidia-smi`, the words also give the video memory in use when
   the window closed, for the card with the least free memory: "Video memory in
   use: 11.2 of 12.0 GiB." Lanai gives the reading as a fact. The log does not
   prove that video memory was the cause, so the words never say that it was.
5. The warning stays until the next window opens or Windows starts again. A
   window that is opening hides it.
6. A window that the user closed, or that a shutdown stopped, gets no
   notification and no warning.
7. Nothing in this part can stop the window from opening or change the result
   of the client's unit.

**Why no refusal before the window opens.** A check needs a limit, and none is
known. Allen's window failed about half the time with 1.4 GB of video memory
free and every time with 1.1 GB free: one host, one driver, one window size. The
need grows with the window. No common way reads video memory on every maker's
cards. A guessed limit would refuse windows that would have opened. The client
already refuses by itself, within about one second, and its log says how.

### Part 2: a start with little memory

8. When Windows starts while Linux has less memory available than the VM's
   memory setting, Lanai starts it and warns. Available memory is `MemAvailable`
   in `/proc/meminfo`, the kernel's estimate of what new programs can use
   without swapping.
9. The warning names both amounts. In the reply of `lanai start` and of each
   setup boot: "Linux has only 9.2 GiB of memory available, and Windows is set
   to use 16 GiB, so Windows or Linux apps may slow down or close." In the
   panel, after Start Windows: "Windows started with less memory available than
   its setting: Linux has only 9.2 GiB available, and Windows is set to use 16
   GiB. Windows or Linux apps may slow down or close. Close some apps, or lower
   Memory in Settings before the next start." The amount is rounded down, so it
   never reads as the setting.
10. When `/proc/meminfo` has no usable `MemAvailable` line, there is no warning.

**Why a warning and not a refusal** (John's call). A start with too little
memory succeeds, and the trouble comes later, when Windows has touched its
memory. A refusal would stop starts that work today, for example when Windows
never uses all of its setting. The warning shows where the no-network warning
shows: in the panel only after Start Windows, not during setup's boots.

## Design

- **The hook.** `client_start` adds `ExecStopPost=-<bin>/lanai-client-end` to the
  client's transient unit. systemd runs it each time the unit stops, also after a
  failed start. `client_ended` (`lib/client.sh`) classifies the log
  (`client_end_reason`), reads the video memory (`video_memory`), writes the
  record `$RUN/client-end` (`graphics` or `graphics <used MiB> <total MiB>`) and
  calls `notify-send`. Each step is best effort and the hook always succeeds.
- **The hook reads only its own run's log.** Under systemd, `client_exec` writes
  the unit's `$INVOCATION_ID` as the log's ID line (a random ID elsewhere, as
  before). The hook stops unless the log's second line names its own
  `$INVOCATION_ID`. A start that fails before it writes a log (no client build, an
  unsound `$RUN`) leaves the last window's log, and without this check the hook
  would report that window's failure again.
- **Opening again at once.** The unit is `deactivating` while the hook runs:
  the time to read the log, and at most 5 s for the two tools (`nvidia-smi` and
  `notify-send` are each ended at 2 s and killed 0.5 s later). Usually that is
  far under a second. The hook as a whole has no time limit. A new unit of the
  same name cannot start in that time, so `lanai open` first waits while the
  unit is stopping, for 7 to 8 s by the clock (`client_settle`,
  `LANAI_CLIENT_SETTLE`). A unit that is still stopping after that gets no
  start: `lanai open` says "The last Windows window is still closing."
- **The record, not the log, feeds the status.** `status_facts` reads the record
  (`client_end_get`) and prints `LanaiClient=graphics`, with
  `LanaiVideoMemory=<used> <total>` when the record has a reading. So the log is
  read once, when the unit stops, and each status poll reads one short file.
  `client_exec` removes the record when it writes a new log (the timeout's log
  too), only in a checked `$RUN`, and a record that cannot be removed never
  stops the window; `vm_exec` removes it at each start of Windows.
- **One set of words.** `client_graphics_words` gives the words to `status_map`,
  the panel view and the notification.
- **The memory check** is `memory_short` in `lib/lanai.sh`. `boot_vm` calls it
  after `vm_plan`, adds the warning to its message, and puts `memory_low`
  (`need_gib`, `available_gib`) in its reply. `panel_words` builds the panel's
  words from those two fields, after it checks their form.

## Guest-controlled text

The guest can write whole lines into `client.log` through its version string
(`version_check` notes this). A forged failure line makes Lanai show its own
fixed words, once, the next time the window closes. Nothing from the guest is
shown: the record holds one fixed word and two numbers that Lanai read from
`nvidia-smi`, and `client_end_get` accepts only that form.

## Known limits

- Only the two lines in requirement 1 count. The client can also end on a
  graphics failure with other lines, such as a forced renderer that cannot
  start. No report of those exists, so they get no words yet.
- The stop hook as a whole has no time limit. If it runs past the 7 to 8 s that
  `lanai open` waits, `lanai open` says that the last window is still closing,
  and a second try works (review round 3, finding 1).
- A window that was open before this change keeps its old unit, so it gets no
  hook until it is opened again.
- A plugin path with a space, or another character a unit cannot hold as one
  word, gets no hook. The window still opens.
- The reading is for the NVIDIA card with the least free memory. On a host with
  two cards, that may not be the card that draws the window.
- AMD and Intel cards give no reading. The words are the same without it.
- Setup's step 6 keeps its own words for a window that did not stay open. The
  notification still appears there.

## Acceptance

1. On a host where the failure occurs (Allen's, with video memory full): the
   window closes, one notification appears with the reading, and the panel shows
   the same words until the next open.
2. On John's desktop: closing the window by hand, and shutting Windows down,
   give no notification and no warning.
3. A start with less memory available than the setting goes on, and warns with
   both amounts, in the CLI and in the panel.

## Proof

| Check | Result |
| --- | --- |
| The full bats suite, with new tests for the classifier, the reading, the hook script, the record, the status, the panel words, the wait in `lanai open` and the memory warning | Passed, 1106 of 1106, 80 skipped (2026-11-30, EST) |
| `bin/check` | Exit 0 |
| The hook under a real systemd unit: that a transient unit accepts `ExecStopPost=`, and that the hook gets the same `$INVOCATION_ID` as the start | Not run: the bats tests fake `systemd-run`. systemd 262.2's documentation says both |
| A real notification on a desktop | Not run: the tests fake `notify-send` |
| Acceptance 1 to 3 on a host | Not run |

## Review log

**Round 1 (2026-11-30, EST).** `gpt-6.1-sol` (Codex), reasoning high, blind, on a
hashed snapshot of the uncommitted change (manifest `68129892...`). Verdict: not
clean. Three findings, all P2, all confirmed and fixed:

1. The hook could report the last window's failure again after a start that
   wrote no log. Fixed: the hook reads only the log of its own run of the unit
   (the `$INVOCATION_ID` tie). Test added.
2. `client_exec` removed the record before it checked `$RUN`, under `set -e`: a
   record that could not be removed stopped the window, and a linked `$RUN` lost
   a file outside it. Fixed: the removal is best effort and runs only in a
   checked `$RUN`. Tests added.
3. `lanai open` could fail while the stop hook still ran. Fixed: the time limits
   went from 3 s to 2 s each, and `lanai open` waits while the unit is stopping.
   Test added.

The reviewer also confirmed that both log lines end the pinned client, that the
memory units are right, and that systemd 262.2 documents the hook after normal
exits, failures, propagated stops and failed starts. It noted that other
graphics failures end the client with other lines (now in Known limits).

**Round 2 (2026-11-30, EST).** `gpt-6.1-sol`, reasoning high, follow-up on the
three findings (manifest `56348228...`). Findings 1 and 2: fixed. Finding 3: not
fixed for a slow hook. Two new P2 findings, both confirmed and fixed:

1. `timeout 2` only asks a tool to end, so a tool that ignored the request ran
   past the wait in `lanai open` (the reviewer measured 6.0 s), and after the
   wait `lanai open` still tried the start. Fixed: `timeout -k 0.5 2` kills the
   tool, the wait runs by the clock for about 6 s, and a unit that is still
   stopping gets a clear refusal and no start. Tests added.
2. The test of the wait passed without the wait. Fixed: its fake `systemd-run`
   now refuses a unit while the old one stops, and the timing assertion is gone.

**After round 2.** John changed the memory check from a refusal to a warning.

**Round 3 (2026-11-30, EST).** `gpt-6.1-sol`, reasoning high, follow-up on round
2 and on the memory warning (manifest `945ece24...`). The memory warning: correct,
no finding. The test of the wait: fixed, and both of the reviewer's mutations
make it fail. Verdict: not clean, with two findings. This was the third and
last cycle, so no further round ran.

1. P2: the hook can run longer than the wait in `lanai open`. With a 61 MiB log
   and two tools that both ignored the request to end, the reviewer measured a
   5.3 s hook against a wait that gave up after 5.1 s; a `systemctl` read had no
   time limit. Narrowed, not closed: the wait is now 7 to 8 s, each read ends
   at 2 s, and the docs no longer claim a limit for the whole hook. Declined
   beyond that as rare: it needs `nvidia-smi` and `notify-send` to hang and
   also to ignore the request to end (neither does in normal use), and the user
   to click Open in the same seconds. My estimate is far under 1 in 100 window
   failures. The cost is one message and a second click. A time limit for the
   whole hook would need a change to how the unit stops, which is not trivial.
2. P3: the test that a stuck tool is killed had a 4 s limit that load could
   break. Fixed: the limit is 20 s, and the failed, empty result proves the kill.

Checks after these last edits: the full bats suite and `bin/check`, by the
author. No reviewer saw the last edits.

On 2026-11-30 John accepted finding 1 as it is: no time limit for the whole
hook, and no fourth review round.
