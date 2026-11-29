# Keep the mouse after the window stalls

Small tier: one combined spec and plan for a new Looking Glass client patch,
`patches/looking-glass/0006-client-rejoin-input.patch`. It fixes the dead mouse that
follows a stall. It does not fix the stall itself, whose trigger is still unknown
(see "Open: the stall's cause").

## Problem

Twice in daily use the Windows window froze while it sat on a workspace John was not
looking at: on 2026-11-23 at 18:17 (EST) after he switched from workspace 1 to 3, and
on 2026-11-24 at 17:02 with the window on workspace 2 and John on 3. Windows was fine:
QEMU ran, the guest agent answered, the display driver's heartbeat ticked, and no
resize happened. On 11-23 the client's render thread sat in the kernel's
`drm_syncobj_array_wait_timeout`, its frame and cursor threads used a full core each,
every LGMP queue showed the client as bad, and the client logged
`LGMP_ERR_QUEUE_TIMEOUT` for input and clipboard and fell back to SPICE. About 10 s
after John looked at the window again, the picture and keyboard came back. The mouse
did not: the SPICE mouse does not work in Lanai's VM. Only a restart of the client
(`systemctl --user restart lanai-client.service`) brought it back.

The cause of the dead mouse is in the pinned client (B7-826-236efcb1):

- The host drops a client from every queue when it misses one queue's deadline.
  `lgmpHostProcess` marks a subscriber bad when a message waits past the queue's
  `subTimeout` (1000 ms on every IDD queue), then `invalidateClient` marks the same
  client bad on all queues (`repos/LGMP/lgmp/src/host.c`).
- With DMA frames the renderer holds each frame's lease until its copy is done, and
  a frame thread waiting on a render that cannot finish releases none. So a render
  thread blocked for over a second trips the frame queue's deadline, and the client
  loses input and clipboard too.
- Frames and the pointer subscribe again by themselves (`lgmp_nextPointer` and the
  frame path call `lgmp_subscribe` when their queue is gone). Input and clipboard
  connect only when a session starts (`main.c`, `getInputOps` and `getClipboardOps`
  before `Starting session`). On the failure their workers stop
  (`connectionFailed` sets `stop`), and nothing connects them again until the next
  session. Input stays on SPICE.

## Evidence (2026-11-28, EST)

On the resize-hang copy VM (`~/lanai-proofs/resize-hang-copy`, never the live install),
with the daily client build (patches 0001-0005) and its window hidden on workspace 9:

- Stopping the whole client for 3 s (`kill -STOP`, then `-CONT`) reproduces the daily
  symptom exactly. The client logs `LGMP input transport failed:
  LGMP_ERR_QUEUE_TIMEOUT` and the same for clipboard, `Using Input: SPICE`, then a
  new `Format:` line as the picture rejoins. Twenty seconds later the input and
  clipboard queues still show the client bad (`subs=0x10001`) and input is still on
  SPICE. John checked: the mouse over the window was dead while the picture was live.
- With patch 0006, the same test logs `The host dropped LGMP input and clipboard;
  reconnecting`, and `Using Input: LGMP` and `Using Clipboard: LGMP` follow 10 ms
  later (41 ms for the clipboard with the first build). Every queue is clean after it.
- Stopping only the frame thread for 12 s (a ptrace attach stops one thread, the
  closest stand-in for the real stall): the host dropped the client about 1 s in,
  the patched client reconnected input and clipboard 28 ms later, and they stayed up
  for the rest of the stall. The picture rejoined when the thread went on. The old
  subscription keeps its bad bit until a later subscribe reaps it, which is how LGMP
  frees slots; it is not a leak.

Evidence and the proof kit: `~/lanai-proofs/client-stall/`.

## Requirements

1. While a session is valid, when the host drops the client from the input or
   clipboard queue, the client connects that channel again, the way session start
   connects it, and input goes back to LGMP. No new session, client restart or user
   action is needed.
2. The first try comes on the session loop's next pass (it runs every 100 ms). While
   losses continue, each try waits twice as long as the last, from 1 s up to 64 s,
   and stays at 64 s, so a stall that lasts minutes or hours costs one try and a few
   log lines a minute. Only 64 s with nothing lost or pending starts the waits over.
   A channel whose try fails (its operations come back NULL, for example because the
   queue is full) stays due until a try succeeds or the session ends. A new session
   starts with nothing pending and no wait.
3. Nothing else changes: a session start, a host restart, the SPICE fallback, and the
   resize and scale patches work as today. The patch adds two log lines (a try, and a
   try that failed) and no message.
4. Spec requirement 12 allows the patch.

The panel's words for an old client stay as they are. Lanai rebuilds an old client
by itself (`client-auto-update`), and those words show only when its tries fail. The
follow-on "Make install and update plain for users" is cutting that text, so adding a
fourth fix to it now would be wasted.

## Design

- `transport.h`: an optional `lostChannels` operation, called on the main thread while
  the session is valid. It returns `LG_TRANSPORT_LOST_INPUT` and
  `LG_TRANSPORT_LOST_CLIPBOARD` for channels that failed on their own.
- LGMP `input.c` and `clipboard.c`: `lgmpInput_failed` and `lgmpClipboard_failed` are
  true when the channel's worker exists but the channel is no longer connected: it
  failed and was not disconnected since.
- `lgmp.c`: `lgmp_lostChannels` reports those while the transport is connected.
  `getInputOps` and `getClipboardOps` disconnect a failed channel (joining its stopped
  worker) before they connect it, since connect refuses while the worker remains.
- `rejoin.c`, `rejoin.h` (new): the schedule of requirement 2, pure, with the time
  passed in, so `rejoin-tests` covers it without a host. `rejoin_due` takes the lost
  channels and returns those to try now; `rejoin_done` takes those whose try failed
  and keeps them pending.
- `main.c`: `rejoinLostChannels` runs in the session loop. For each channel
  `rejoin_due` names it drops the binding, queries the operations again and sets the
  binding, exactly as session start does, on the same (main) thread that starts and
  ends sessions, then tells `rejoin_done` which came back NULL. The core input and
  clipboard modules then see the channel available and switch back to LGMP.

Connect, disconnect and the session loop all run on the main thread, so a rejoin
cannot race a session start or end. The core binding is dropped before the
disconnect, so the core modules make no calls into the channel while its worker is
joined and its event freed, as at session end.

## Acceptance

- `rejoin-tests` covers the schedule: a try at once, waits of 1, 2, 4 ... 64 s that
  stay at 64 s, a reset only after 64 s healthy, a failed try that stays due though
  the transport no longer reports it, and a new session. (Checked 2026-11-28: a
  schedule that drops failed tries, or that resets at 64 s, fails `failed-try` or
  `backoff`.)
- `lgmp-input-tests rejoin` covers the transport side: the host times the client out
  through a second queue it never drains, the input channel reports failed and
  refuses a key, and after a disconnect and connect a key press reaches the host on
  the same session. (Checked: with the disconnect left out, the connect fails.)
- No unit test links `main.c` and `lgmp.c` together; the copy-VM tests below prove
  that wiring end to end.
- Every patch applies exactly to the pinned source, the client builds, and the client
  tests that cover the patches pass (`test/client-patches.bats` with
  `LANAI_TEST_LG_TARBALL`, now including `lgmp-input-` and `rejoin-`). `bin/check`
  passes.
- On the copy VM, the pause and frame-thread tests above end with input on LGMP, and
  John's mouse works over the window afterwards. (Passed 2026-11-28 with the reviewed
  build, after a 3 s pause test.)
- John's check after release: when a freeze like the ones above happens again, the
  mouse works once the picture is back, and `client.log` shows the `reconnecting` line.

## Open: the stall's cause

The trigger is not reproduced. On the copy, 96 minutes hidden with a changing picture
(a console printing nonstop) and 10 switches to and from the window's workspace
stalled nothing. The likely mechanism: the client draws on a timer, not on the
compositor's frame callbacks, with vsync off, so it keeps swapping while hidden, and
NVIDIA's EGL blocks in a swap when the compositor holds every buffer. The client's
`win:jitRender=yes` draws only on frame callbacks and might avoid it, but that is
unproven and changes pacing for everyone, so it waits for a caught stall. The next
step: a read-only watcher on the daily client records the next stall (John's go,
2026-11-28). It is the user unit `lanai-stall-watch.service`, running
`~/lanai-proofs/client-stall/daily-watch`: every 2 s it reads the render thread's
kernel wait, the queues' bad bits and the client log, and on a stall it saves the
threads, queues, client log, Hyprland's window and monitor state and the user journal
to `~/lanai-proofs/client-stall/daily/`. It changes nothing and is removed once a
stall is caught.

## Review log

| Doc | Reviewer | Date | Result |
|---|---|---|---|
| patch 0006, plan, spec, proofs | gpt-6.1-sol (Codex), blind | 2026-11-28 | 3 findings, all fixed. (1) A reconnect whose connect failed left the channel neither failed nor connected, so no retry came: failed tries now stay pending in `rejoin.c`. (2) The backoff reset exactly when it reached 64 s, so a lasting failure went back to 1 s tries: only 64 s healthy resets it. (3) The test exercised only the transport primitives: the schedule moved into the pure `rejoin.c` with its own tests, each fix checked by putting the bug back; the main-loop wiring stays proven on the copy VM. Also corrected: the design's claim that failed-channel operations never touch the worker's event (LED resets can); the dropped binding is what protects the disconnect. |
| patch 0006, plan | gpt-6.1-sol (Codex), follow-up with the findings | 2026-11-28 | The fixes hold; no new defect. It confirmed that failed tries stay pending, a lasting failure stays at 64 s, unsupported channels never enter the schedule (the support flags hold for a session), and that putting either bug back fails `failed-try` or `backoff`. |
