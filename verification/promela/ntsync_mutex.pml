/*
 * ntsync in-process mutexes across NtClose() and TerminateThread().
 *
 * Models Wine bugs 60417 and 60524 and the pending Wine patches:
 *
 *   server-keep-owned-ntsync-mutex-until-owner-releases-or-dies.patch  (patch 4)
 *   server-keep-in-process-mutex-closed-while-in-use.patch              (patch 5)
 *
 * Scenario (the wait-all case of bug 60524 plus the owned-at-close case of
 * bug 60417):
 *
 *   A owns the mutex (initially created owned);
 *   B and D both block in WaitForMultipleObjects(mutex, own event, WaitAll);
 *   C closes the last handle;
 *   A is terminated while owning the mutex;
 *   B's event is set, B acquires the mutex and is terminated while owning it;
 *   D's event is set, and D must acquire the abandoned mutex.
 *
 * A server needs a descriptor for the mutex for as long as the mutex is owned
 * or can still be acquired by a client waiter: NTSYNC_IOC_MUTEX_KILL is the
 * only way the kernel abandons a mutex, and it works only on a descriptor of
 * that mutex.  The LTL property below states that invariant.
 *
 * Compile-time switches:
 *
 *   -DUNCACHED        the handle cannot use the per-handle inproc cache
 *                     (cache full, or handle number reused while its old
 *                     cache entry is still in use)
 *   -DNO_PATCH5       only patch 4 (the server orphan list), no client keep
 *   -DNO_PATCH4       only patch 5, no server orphan list
 *   -DOLD_CLOSE_KEEP  the old patch 5: close_inproc_sync() checks the cache
 *                     refcount and sends keep_inproc_sync only then, which
 *                     cannot see uncached stack syncs (the default is the
 *                     fixed patch 5 that keeps the object as soon as a client
 *                     receives an fd, cached or uncached, until its last
 *                     user releases it)
 *
 * Stock Wine (neither patch), the old patch 5 with -DUNCACHED, and patch 4
 * alone with wait-all all fail the property.  Patch 4 + the fixed patch 5
 * satisfies it in both cache modes.
 */

#define A 1
#define B 2
#define C 3
#define D 4

/* ---- server object and handle table ---- */
bool handle_open = true;
int  obj_refs = 1;          /* one for the open handle */
bool obj_alive = true;      /* inproc_sync object exists */
bool fd_open = true;        /* the server's ntsync descriptor is open */
bool orphan = false;        /* descriptor is on orphan_mutexes */
int  kept_serial[2] = { 0, 0 };

/* ---- ntsync kernel mutex ---- */
int  owner = A;
bool ownerdead = false;
bool ev_b = false;
bool ev_d = false;

/* ---- client threads ---- */
bool b_ready = false, d_ready = false;
bool b_waiting = false, d_waiting = false;
bool b_acquired = false, d_acquired = false;
bool b_abandoned = false, d_abandoned = false;
bool b_dead = false, d_dead = false;
bool a_dead = false;
bool b_stack = false, d_stack = false;
int  b_serial = 0, d_serial = 0;

/* ---- per-handle client cache (one handle) ---- */
bool cache_present = false;
bool cache_closed = false;
int  cache_ref = 0;         /* 1 for the handle + active users */
int  cache_serial = 0;
int  next_serial = 1;

inline bump_serial(out)
{
    out = next_serial;
    next_serial++;
}

/* Server: create a kept record holding a reference to the object. */
inline server_keep(s)
{
    atomic {
        if
        :: kept_serial[0] == 0 -> kept_serial[0] = s
        :: kept_serial[1] == 0 -> kept_serial[1] = s
        :: else -> skip
        fi;
        obj_refs++
    }
}

inline server_destroy()
{
    atomic {
        obj_alive = false;
        /* The object leaves inproc_mutexes.  Patch 4 keeps its fd if owned. */
#ifndef NO_PATCH4
        if
        :: owner != 0 -> orphan = true; fd_open = true
        :: else -> fd_open = false
        fi
#else
        fd_open = false
#endif
    }
}

inline server_close_handle()
{
    atomic {
        handle_open = false;
        obj_refs--;
        if
        :: obj_refs == 0 -> server_destroy()
        :: else -> skip
        fi
    }
}

inline server_release_kept(s)
{
    atomic {
        if
        :: s != 0 && kept_serial[0] == s -> kept_serial[0] = 0; obj_refs--
        :: s != 0 && kept_serial[1] == s -> kept_serial[1] = 0; obj_refs--
        :: else -> skip
        fi;
        if
        :: obj_refs == 0 && obj_alive -> server_destroy()
        :: else -> skip
        fi
    }
}

/* Server: prune_orphan_mutexes() with inproc_mutex_owned(): READ fails with
 * EOWNERDEAD while ownerdead is set, so it reports "not owned". */
inline prune_orphans()
{
    if
    :: orphan && owner == 0 -> orphan = false; fd_open = false
    :: else -> skip
    fi
}

/* Kernel: wake a wait-all waiter whose event is set once the mutex is free. */
inline try_wake()
{
    if
    :: owner != 0 -> skip
    :: b_waiting && ev_b && d_waiting && ev_d ->
       if
       :: atomic { d_acquired = true; d_waiting = false; owner = D;
                   if :: ownerdead -> d_abandoned = true; ownerdead = false :: else -> skip fi }
       :: atomic { b_acquired = true; b_waiting = false; owner = B;
                   if :: ownerdead -> b_abandoned = true; ownerdead = false :: else -> skip fi }
       fi
    :: b_waiting && ev_b ->
       atomic { b_acquired = true; b_waiting = false; owner = B;
                if :: ownerdead -> b_abandoned = true; ownerdead = false :: else -> skip fi }
    :: d_waiting && ev_d ->
       atomic { d_acquired = true; d_waiting = false; owner = D;
                if :: ownerdead -> d_abandoned = true; ownerdead = false :: else -> skip fi }
    :: else -> skip
    fi
}

/* Server/kernel: abandon the mutexes of a dying thread. */
inline abandon(tid)
{
    atomic {
        if
        :: fd_open && owner == tid ->
           owner = 0;
           ownerdead = true;
           try_wake()
        :: else -> skip
        fi;
        prune_orphans();
    }
}

/* Client release of a reference to a cache entry. */
inline release_cache_ref()
{
    int rel_s;
    rel_s = cache_serial;
    cache_ref--;
    if
    :: cache_ref == 0 ->
#ifndef NO_PATCH5
       if
       :: rel_s != 0 -> server_release_kept(rel_s)
       :: else -> skip
       fi;
#endif
       cache_present = false;
       cache_serial = 0;
       cache_closed = false
    :: else -> skip
    fi
}

inline release_stack(serial)
{
#ifndef NO_PATCH5
    if
    :: serial != 0 -> server_release_kept(serial)
    :: else -> skip
    fi;
#endif
    skip;
}

/* Client: get the sync fd for the handle. */
inline client_get(who)
{
    int get_s;

#ifdef UNCACHED
    /* cache_inproc_sync() could not cache: get_server_inproc_sync() gives
     * a stack sync whose only owner is this operation.  The descriptor and
     * the keep request come before the wait starts. */
    atomic {
        bump_serial(get_s);
#ifndef OLD_CLOSE_KEEP
#ifndef NO_PATCH5
        server_keep(get_s);
#endif
#endif
        if
        :: who == B -> b_serial = get_s; b_ready = true; b_stack = true
        :: who == D -> d_serial = get_s; d_ready = true; d_stack = true
        fi
    }
#else
    /* The slow path holds fd_cache_mutex; the cache refcount is published
     * last by cache_inproc_sync(), so a concurrent fast-path lookup either
     * increments the completed entry or falls back to the serialized slow
     * path and finds it there. */
    atomic {
        if
        :: !cache_present ->
           /* get_server_inproc_sync() obtained the fd; cache_inproc_sync()
            * populates the handle's cache entry with refcount 2. */
           bump_serial(get_s);
           cache_closed = false;
           cache_serial = get_s;
           cache_ref = 2;          /* handle + this caller */
#ifndef OLD_CLOSE_KEEP
#ifndef NO_PATCH5
           server_keep(get_s);
#endif
#endif
           cache_present = true
        :: cache_present && !cache_closed ->
           cache_ref++              /* get_cached_inproc_sync() */
        :: cache_present && cache_closed ->
           skip                     /* old closed entry is still draining */
        fi
    };
    if
    :: who == B -> b_ready = true
    :: who == D -> d_ready = true
    fi;
#endif

    if
    :: who == B -> b_waiting = true
    :: who == D -> d_waiting = true
    fi;
    /* entering the kernel wait is atomic with checking whether it is already
     * satisfiable (the event may have been set before this wait started) */
    atomic { try_wake() }
}

/* Client: close_inproc_sync() then close_handle(), under fd_cache_mutex. */
inline client_close()
{
    int close_s;
    if
    :: cache_present && !cache_closed ->
       cache_ref++;             /* get_cached_inproc_sync() in close_inproc_sync */
       cache_closed = true;
#ifndef OLD_CLOSE_KEEP
       skip;
#else
#ifndef NO_PATCH5
       /* Old patch 5: keep only if another user of this handle's cache entry
        * is active.  This cannot see users of an uncached stack entry. */
       if
       :: cache_ref > 2 ->
          close_s = cache_serial;
          server_keep(close_s)
       :: else -> cache_serial = 0
       fi;
#else
       skip;
#endif
#endif
       release_cache_ref();
       release_cache_ref()
    :: else -> skip
    fi;
    server_close_handle();
}

proctype thread_A()
{
    skip;
    atomic { a_dead = true; abandon(A) }
}

proctype thread_B()
{
    client_get(B);
    (b_acquired == true) ->
    if
    :: b_stack -> release_stack(b_serial); b_serial = 0
    :: else -> release_cache_ref()
    fi;
    skip;
    atomic { b_dead = true; abandon(B) }
}

proctype thread_D()
{
    client_get(D);
    (d_acquired == true) ->
    if
    :: d_stack -> release_stack(d_serial); d_serial = 0
    :: else -> release_cache_ref()
    fi;
    skip;
    atomic { d_dead = true; abandon(D) }
}

proctype closer()
{
    (b_ready && d_ready) ->
    client_close()
}

proctype env()
{
    /* B's and D's events are set, in either order, once A is dead and the
     * handle is closed. */
    (a_dead && !handle_open) ->
    if
    :: atomic { ev_b = true; try_wake() };
       atomic { ev_d = true; try_wake() }
    :: atomic { ev_d = true; try_wake() };
       atomic { ev_b = true; try_wake() }
    fi
}

/* While a mutex is owned, abandoned, or has a client waiter holding its fd,
 * the server must hold a descriptor for it (live object or orphan entry). */
ltl safety {
    [] !((owner != 0 || b_waiting || d_waiting) && !(obj_alive || orphan))
}

/* Once B has been terminated and both events are set, D must acquire the
 * mutex (abandoned when B held it) rather than wait forever. */
ltl eventual_handoff {
    [] ((b_dead && ev_b && ev_d) -> <> d_acquired)
}

init
{
    run thread_A();
    run closer();
    run thread_B();
    run thread_D();
    run env();
}