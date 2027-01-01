/*
 * RtlWaitOnAddress()/RtlWakeAddress*(): stale thread alert on a raced timeout.
 *
 * Models Wine bug 60523 and the pending ntdll patch
 *   ntdll-take-in-flight-alert-when-wait-on-address-times-out.patch
 * (patch 2; patch 1, the release-store ordering, is in Wine since 81e52628).
 *
 * A waker removes a waiter's stack entry under the queue spinlock, clears its
 * address, releases the lock, and only then calls NtAlertThreadByThreadId().
 * If the waiter's timed NtWaitForAlertByThreadId() expires in that window, the
 * alert arrives later and stays pending on the thread, making its next wait
 * on an unrelated object return early.
 *
 * Compile with -DNO_PATCH2 for the old behavior.  Without the patch, Spin
 * finds a run that ends with thread_alert[] still set after the waiter
 * returned STATUS_TIMEOUT.  With the patch, the waiter whose entry was
 * dequeued and whose wait timed out takes the in-flight alert with an untimed
 * NtWaitForAlertByThreadId() before returning, and no alert is left pending.
 *
 * Safety: at the end of every wait, thread_alert[me] is false.
 * Liveness: a wake of a single waiter makes that waiter return success.
 */

#define NW 2

inline acquire_lock()
{
    queue_lock ? 1
}

inline release_lock()
{
    queue_lock ! 1
}

chan queue_lock = [1] of { bit };
bool entry_present[NW + 1];
bool entry_addr[NW + 1];
bool thread_alert[NW + 1];
bool woken[NW + 1];
bool waiter_done[NW + 1];
int  waiter_result[NW + 1];   /* 0 = running, 1 = success, 2 = timeout, 3 = error */
bool waker_done;
bool waker_single;            /* which wake operation the waker calls */

/* Waiter's timed NtWaitForAlertByThreadId(address, timeout).  Returns through
 * the caller's local `ret`: 1 = STATUS_ALERTED, 2 = STATUS_TIMEOUT. */
inline timed_alert_wait(me, ret)
{
    ret = 0;
    if
    :: thread_alert[me] ->
       atomic { thread_alert[me] = false; ret = 1 }
    :: else ->
       /* The timeout races any future alert; the scheduler explores both. */
       atomic { ret = 2 }
    fi
}

inline untimed_alert_wait(me, ret)
{
    (thread_alert[me] == true);
    atomic { thread_alert[me] = false; ret = 1 }
}

proctype waiter(byte id)
{
    bool queued;
    int  ret;

    /* enqueue under the queue lock */
    acquire_lock();
    atomic {
        entry_present[id] = true;
        entry_addr[id] = true;
    }
    release_lock();

    timed_alert_wait(id, ret);

    /* RtlWaitOnAddress(): check the entry address outside the lock, then
     * unlink ourselves if still queued. */
    queued = false;
    if
    :: entry_addr[id] == true ->
       acquire_lock();
       if
       :: entry_addr[id] == true ->
          atomic { queued = true; entry_present[id] = false; entry_addr[id] = false }
       :: else -> skip
       fi;
       release_lock()
    :: else -> skip
    fi;

#ifndef NO_PATCH2
    /* A waker took us off the queue and is about to alert us.  If our wait
     * timed out first, take that alert before returning. */
    if
    :: !queued && ret == 2 -> untimed_alert_wait(id, ret)
    :: else -> skip
    fi;
#endif

    atomic {
        if
        :: ret == 1 -> waiter_result[id] = 1
        :: else -> waiter_result[id] = 2
        fi;
        waiter_done[id] = true
    }
}

proctype waker()
{
    int  tid;
    int  tid2;

    tid = 0;
    tid2 = 0;

    if
    :: waker_single = true
    :: waker_single = false
    fi;

    acquire_lock();
    if
    :: waker_single ->
       /* RtlWakeAddressSingle(): first matching entry in queue order */
       atomic {
           if
           :: entry_present[1] && entry_addr[1] ->
              entry_present[1] = false; entry_addr[1] = false; tid = 1
           :: entry_present[2] && entry_addr[2] ->
              entry_present[2] = false; entry_addr[2] = false; tid = 2
           :: else -> skip
           fi
       }
    :: else ->
       /* RtlWakeAddressAll(): all matching entries; unlink each and clear its
        * address before releasing the lock */
       atomic {
           if
           :: entry_present[1] && entry_addr[1] ->
              entry_present[1] = false; entry_addr[1] = false; tid = 1
           :: else -> skip
           fi;
           if
           :: entry_present[2] && entry_addr[2] ->
              entry_present[2] = false; entry_addr[2] = false;
              if :: tid == 0 -> tid = 2 :: else -> tid2 = 2 fi
           :: else -> skip
           fi
       }
    fi;
    release_lock();

    /* The alert is sent after the spinlock is released.  The scheduler can
     * run a waiter between the unlock and this system call. */
    skip;
    if
    :: tid == 1 -> atomic { thread_alert[1] = true; woken[1] = true }
    :: tid == 2 -> atomic { thread_alert[2] = true; woken[2] = true }
    :: else -> skip
    fi;
    if
    :: tid2 == 2 -> atomic { thread_alert[2] = true; woken[2] = true }
    :: else -> skip
    fi;

    waker_done = true
}

/* Safety: a waiter never returns leaving its own alert pending. */
ltl no_stale_alert {
    [] ((waiter_done[1] -> !thread_alert[1] && waiter_result[1] <= 2) &&
        (waiter_done[2] -> !thread_alert[2] && waiter_result[2] <= 2))
}

/* Liveness: every waiter the waker dequeued eventually completes (the fixed
 * waiter takes the in-flight alert and returns; it does not stay blocked). */
ltl wake_progress {
    [] (waker_done -> <> ((!woken[1] || waiter_result[1] == 1) &&
                          (!woken[2] || waiter_result[2] == 1)))
}

init
{
    queue_lock ! 1;   /* the queue spinlock token */
    run waiter(1);
    run waiter(2);
    run waker();
}