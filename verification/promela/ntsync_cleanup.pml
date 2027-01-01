/*
 * ntsync mutex keep records when a client thread dies.
 *
 * Models the user-space fix for the remaining limit of bug 60524: the
 * server kept_sync record used to depend on the client sending
 * release_kept_inproc_sync() after its last local reference, so a thread
 * killed in the window between the local reference drop and the server
 * request leaked the record/descriptor until process exit.
 *
 * With the fix, each keep record belongs to a client thread id.  A cached
 * mutex keeps one record per active user thread when the handle closes (the
 * client tracks active user tids in cache-owned slots), and an uncached
 * stack sync keeps one tied to the requesting thread.  When a thread dies,
 * the server releases all keep records belonging to it after killing the
 * mutexes it owned; a keep request for a thread that is already gone is
 * ignored.
 *
 * Compile with -DNO_TID_CLEANUP for the old behaviour: keep records have no
 * thread owner and are removed only by a client release request, so a lost
 * release (or a dead user at close) leaves keep_serial[] set forever.
 *
 * Safety property: once a user thread is dead, none of its keep records
 * remain.  Liveness property: once every user thread is dead (and the handle
 * is closed), the server holds no keep record for the mutex.
 */

#define B 1
#define D 2
#define NONE 0

bool alive_b, alive_d;
bool b_ready, d_ready;
bool close_done;
bool b_local_ref, d_local_ref;
bool handle_open = true;

/* server kept records: two slots, each has a serial and an owning tid */
int  kept_serial[2];
int  kept_tid[2];
int  next_serial = 1;
int  b_serial, d_serial;

/* kernel mutex state (only owner matters for cleanup) */
int  owner;

inline serial_next()
{
    next_serial = next_serial + 1
}

/* Server keep_inproc_sync(handle, serial, tid) */
inline server_keep(tid, s)
{
#ifndef NO_TID_CLEANUP
    /* a dead thread cannot use the reference; do not create a record */
    if
    :: tid == B && !alive_b -> skip
    :: tid == D && !alive_d -> skip
    :: else ->
       if
       :: kept_serial[0] == 0 -> kept_serial[0] = s; kept_tid[0] = tid
       :: kept_serial[1] == 0 -> kept_serial[1] = s; kept_tid[1] = tid
       :: else -> skip
       fi
    fi
#else
    if
    :: kept_serial[0] == 0 -> kept_serial[0] = s; kept_tid[0] = 0
    :: kept_serial[1] == 0 -> kept_serial[1] = s; kept_tid[1] = 0
    :: else -> skip
    fi
#endif
}

/* Client release_kept_inproc_sync(serial); lost if the thread was killed
 * before sending it. */
inline client_release_serial(s)
{
    if
    :: s != 0 && kept_serial[0] == s -> kept_serial[0] = 0; kept_tid[0] = 0
    :: s != 0 && kept_serial[1] == s -> kept_serial[1] = 0; kept_tid[1] = 0
    :: else -> skip
    fi
}

/* Server abandon_inproc_mutexes(tid) / thread death */
inline abandon(tid)
{
    if
    :: owner == tid ->
       owner = NONE
    :: else -> skip
    fi
#ifndef NO_TID_CLEANUP
    if
    :: kept_serial[0] != 0 && kept_tid[0] == tid -> kept_serial[0] = 0; kept_tid[0] = 0
    :: else -> skip
    fi;
    if
    :: kept_serial[1] != 0 && kept_tid[1] == tid -> kept_serial[1] = 0; kept_tid[1] = 0
    :: else -> skip
    fi
#else
    skip
#endif
}

/* Client thread B: active user of the closed mutex, with a keep record */
proctype thread_B()
{
    alive_b = true;
    b_local_ref = true;
    b_ready = true;

    if
    :: /* killed while active, before the handle closes */
       atomic { alive_b = false; b_local_ref = false; abandon(B) };
       (close_done == true) -> skip
    :: /* wait for the close, then die with its local reference dropped but
          before sending release_kept (the tiny window of bug 60524) */
       (close_done == true) ->
       atomic { b_local_ref = false; alive_b = false; abandon(B) }
    :: /* wait for the close, send release, then die */
       (close_done == true) ->
       atomic { b_local_ref = false; client_release_serial(b_serial); alive_b = false; abandon(B) }
    :: /* keep running normally after release */
       (close_done == true) ->
       atomic { b_local_ref = false; client_release_serial(b_serial); alive_b = false; abandon(B) }
    fi
}

proctype thread_D()
{
    alive_d = true;
    d_local_ref = true;
    d_ready = true;

    if
    :: /* killed before close */
       atomic { alive_d = false; d_local_ref = false; abandon(D) };
       (close_done == true) -> skip
    :: (close_done == true) ->
       atomic { d_local_ref = false; alive_d = false; abandon(D) }
    :: (close_done == true) ->
       atomic { d_local_ref = false; client_release_serial(d_serial); alive_d = false; abandon(D) }
    :: (close_done == true) ->
       atomic { d_local_ref = false; client_release_serial(d_serial); alive_d = false; abandon(D) }
    fi
}

/* close_inproc_sync() sends keep requests for every active cached user tid
 * before closing the handle, then close_handle drops the server object ref. */
proctype closer()
{
    (b_ready && d_ready) ->
    skip; /* let either thread die before close */
    atomic {
        b_serial = next_serial; serial_next();
        server_keep(B, b_serial);
        d_serial = next_serial; serial_next();
        server_keep(D, d_serial);
        handle_open = false;
        close_done = true
    }
}

/* Once a thread is dead, it must not still own a keep record. */
ltl no_dead_user_records {
    [] ((!alive_b -> (kept_tid[0] != B && kept_tid[1] != B)) &&
        (!alive_d -> (kept_tid[0] != D && kept_tid[1] != D)))
}

/* Once both user threads and the handle are gone, no kept record remains. */
ltl no_records_after_all_dead {
    [] ((close_done && !alive_b && !alive_d) -> (kept_serial[0] == 0 && kept_serial[1] == 0))
}

init
{
    kept_serial[0] = 0; kept_serial[1] = 0;
    kept_tid[0] = 0; kept_tid[1] = 0;
    b_serial = 0; d_serial = 0;
    alive_b = false; alive_d = false;
    b_ready = false; d_ready = false;
    close_done = false;
    b_local_ref = false; d_local_ref = false;
    owner = B;
    run thread_B();
    run thread_D();
    run closer();
}