# Formal models of the unaccepted Wine patches

These are the SPIN/Promela models for the Wine patches that were not accepted
upstream, written after the reply from Zeb Figura on Wine bug
[60417](https://bugs.winehq.org/show_bug.cgi?id=60417#c2) (2026-12-12):

> The AI description is unfortunately not helpful, being way too verbose, and
> probably subtly wrong. [...] (Note that the proposed solution, as far as I
> can figure out, can't work due to racing with the client, and also we can't
> rely on the client to clean up after itself.)

SPIN/Promela is the better fit than TLA+ for these patches: each problem is a
small finite-state interleaving of C threads, an asynchronous kernel object
and the single-threaded wineserver. Promela models the interleavings directly
and SPIN explores the full state space, including liveness. TLA+ is better for
large protocol designs; here the interesting bugs are narrow races in
`ntdll`/`wineserver`/`inproc_sync.c`.

Run everything with:

```sh
./verification/run.sh
# or: SPIN=/path/to/spin ./verification/run.sh
```

The script copies every model to a scratch directory, compiles SPIN's `pan`
and runs both the fixed patch and the unfixed/buggy variant. It needs a C
compiler (`cc` by default) and SPIN 6.x.

## Models and results

| Model | Patches | Upstream ticket | Fixed | Unfixed / old |
|---|---|---|---|---|
| `stale_alert.pml` | 2 and 3: `ntdll-take-in-flight-alert-when-wait-on-address-times-out.patch`, test | Wine bug [60523](https://bugs.winehq.org/show_bug.cgi?id=60523) | 0 errors, safety (`no_stale_alert`) and progress (`wake_progress`) | fails `no_stale_alert`: a timed-out waiter leaves an alert pending |
| `ntsync_mutex.pml` | 4, 5 and 6: server orphan list, client keep of in-process mutexes, wait-all test | Wine bugs [60417](https://bugs.winehq.org/show_bug.cgi?id=60417) and [60524](https://bugs.winehq.org/show_bug.cgi?id=60524) | 0 errors in cached and uncached mode; safety and `eventual_handoff` | patch 4 alone fails wait-all; the old patch 5 (`-DOLD_CLOSE_KEEP`) fails when the handle uses an uncached stack sync (`-DUNCACHED`); stock fails |
| `ntsync_cleanup.pml` | 4 and 5: per-thread keep records released on thread death | Wine bug [60524](https://bugs.winehq.org/show_bug.cgi?id=60524) | 0 errors, `no_records_after_all_dead` and `no_dead_user_records` | old patch (`-DNO_TID_CLEANUP`): a thread killed with or before its release leaves a keep record forever |
| `killed_threads.pml` | 7, 8 and 11: free killed threads' TEB/stacks, don't queue twice | Wine bug [60712](https://bugs.winehq.org/show_bug.cgi?id=60712) | 0 errors, safety (`no_double_queue_or_free`) and `all_killed_freed` | patch 7 alone (`-DOLD_QUEUE`) double-queues a TEB |
| `request_status.pml` | 10: keep request status when `receive_fd()` drops a stale fd | Wine bug [60672](https://bugs.winehq.org/show_bug.cgi?id=60672) | 0 errors (`reply_is_success`) | fails: successful `new_thread` returns `STATUS_INVALID_CID` |
| `presenter.pml` | 12: winewayland promote a retired presenter when the owner goes idle | not upstream | 0 errors, one-owner safety and promotion liveness | fails: picture stays on the old owner's last frame |

## What the ntsync model found, and the patch fix

The ntsync model is the one that covers the patches under the bug 60417 reply.
It models the wait-all case of bug 60524 together with the owned-at-close
case: `A` owns the mutex, `B` and `D` wait-all with their own events, `C`
closes the last handle, `A` dies, `B` acquires and dies, and `D` must receive
the abandoned mutex. The property is:

> while the mutex is owned, abandoned, or has a client waiter holding its
> descriptor, the server must hold a descriptor for it (live inproc sync
> object or orphan-list entry).

The old patch 5 failed that property when the handle's per-handle inproc
cache entry was unavailable (`-DUNCACHED`): `get_inproc_sync()` falls back to a
stack sync (one allocation per handle that was reused while an old cache entry
was still draining, or very many handles), and `close_inproc_sync()` only looks
at the cache entry, so it never sent `keep_inproc_sync`. The server destroyed
the mutex and closed its ntsync descriptor while `B` and `D` still held copies
of that descriptor; when `B` died, `abandon_inproc_mutexes()` had no descriptor
to send `NTSYNC_IOC_MUTEX_KILL` to, and `D` blocked forever. Checking the cache
refcount from `close_inproc_sync()` also races with client refcount changes.

The fix in
`patches/wine-hotfixes/pending/server-keep-in-process-mutex-closed-while-in-use.patch`
keeps a mutex reachable for every descriptor that a client can hold. For an
uncached stack sync, `get_server_inproc_sync()` sends `keep_inproc_sync` before
returning, while `fd_cache_mutex` keeps the handle open; the serial is stored on
the stack sync. Cached mutex entries track their active users lock-free by
thread ID and count (cache-owned slot blocks). When the handle closes,
`close_inproc_sync()` sends one `keep_inproc_sync` per active user thread
before `close_handle`; each user releases its own serial with
`release_kept_inproc_sync()` when its last reference is done.

Each server keep record is tied to the user thread ID. When that thread dies,
`abandon_inproc_mutexes()` kills the mutexes it owned and then releases every
keep record belonging to it; a keep request for a thread that is already dead
is ignored. This removes the last dependence on a dying client sending its
release request, including the window between the last local reference drop and
`release_kept_inproc_sync()`. `ntsync_cleanup.pml` checks that a dead thread no
longer owns a record and that no record remains after all users are dead; the
old patch fails it. An older server without the request still works for stack
syncs (the failure is treated as “not kept”); a real allocation/protocol
failure closes the received fd and fails the wait instead of silently losing
the mutex.

The PR #1200 review found two bugs in the client-side bookkeeping, now fixed:
`add_inproc_sync_user()` kept an unused `count` (ntdll builds with
`-O2 -Wall -Werror`), and `remove_inproc_sync_user()` read and cleared the
serial before its compare-exchange, so a close racing with the last user
could lose the serial and never release the server record. The serial is read
only once the slot is `READY`, `add_inproc_sync_user()` resets it before
reusing the slot, and `claimed` is initialised for GCC's maybe-uninitialized
warning.

The patch was checked through GE's Wine patching on master `ccabbc89`
(Wine `1d4d61c6`): it applies with offsets only and `git apply -R --check`
passes. A full `make redist` build with `-O2 -Wall -Werror` succeeds and is
installed locally as `Proton-JE-GE Local`; `run-tests.sh` on that build
passes, 64- and 32-bit: `ntdll:sync` and `kernel32:sync` 0 failures,
`kernel32:thread` 0 failures, `mutex_abandon close` and `waitall` 0 failed
steps, `inproc_cache` OK, `raced_wake` 0 stale alerts and 0 early returns,
`cs_leave` all returned, `killed_thread_stacks` at most +1 allocation, and
`thread_init_kill` 4000 kills with 0 create errors, 0 hang and fds +0.

The model also shows why patch 4 alone is not sufficient: its
`prune_orphan_mutexes()` sees `EOWNERDEAD`/`owner=0` after `MUTEX_KILL` and drops
the orphan descriptor while wait-all waiters are still pending. Patch 5's kept
reference keeps the sync object alive in `inproc_mutexes` until the last client
user is done, so the combination is needed.

## Remaining caveats

* The model is an abstraction, not a proof of the C code; Wine's conformance
  tests and `thread_init_kill` still need to run on a rebuilt tree.
* The fsync fallback shares the in-process sync bookkeeping but is not covered
  by these ntsync patches (as documented on the patch pages).
* The server no longer depends on a dying client thread sending its release:
  keep records are tied to client thread IDs and cleaned on thread death.
  Process death still releases all records with `release_kept_inproc_syncs()`.
  A client cache entry and its duplicated client fd held by a thread killed
  while blocked inside an inproc wait can still linger in the client process
  until it exits; that is client-side cache bookkeeping, separate from the
  server's abandonment bookkeeping fixed here.
* `request_status.pml` checks patch 10, which was fixed upstream in a different
  way (`3d15b75cfa1`, Wine bug 60672); its usefulness is as a regression model
  of the bug, not as a pending upstream submission.