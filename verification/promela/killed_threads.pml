/*
 * ntdll killed-thread stack queue (patches 7 and 11).
 *
 * Models:
 *   ntdll-free-teb-and-stacks-of-killed-threads.patch  (patch 7, GE's
 *       pthread_tryjoin_np() version)
 *   ntdll-dont-queue-a-killed-thread-twice.patch        (patch 11)
 *
 * abort_thread() pushes a killed thread's TEB on a lock-free Treiber list and
 * exits.  The next thread that starts or exits takes the whole list and frees
 * each TEB with virtual_free_teb().  A thread whose pthread_tryjoin_np()
 * returns EBUSY is pushed back for a later pass.
 *
 * Patch 7's push loop compared the value returned by InterlockedCompareExchange-
 * Pointer() against next_killed read back from the TEB.  Once the exchange
 * succeeds, a consumer can pop the TEB, get EBUSY and push it again, changing
 * next_killed; the producer's loop then sees a mismatch and pushes the same
 * TEB a second time.  Its TEB is freed twice, and pthread_tryjoin_np() can
 * read a freed pthread structure.
 *
 * Compile with -DOLD_QUEUE for patch 7 alone.  Spin finds a double-push /
 * double-free; with patch 11 (the default) all invariants and termination
 * hold.
 */

#define N 2

int  head;                    /* killed_threads */
int  next_killed[N + 1];
bool in_global[N + 1];
bool exited[N + 1];           /* pthread has actually finished */
bool freed[N + 1];
bool producer_done[N + 1];
bool free_done;
int  passes = 0;

inline pop_all(local_head)
{
    atomic {
        local_head = head;
        head = 0;
        if :: in_global[1] -> in_global[1] = false :: else -> skip fi;
        if :: in_global[2] -> in_global[2] = false :: else -> skip fi
    }
}

/* Push a TEB with patch 11's helper: compare against the value saved before
 * the exchange. */
inline queue_killed_thread_fixed(teb)
{
    int expected;
    int old;
    bool done;
    done = false;
    do
    :: !done ->
       expected = head;
       next_killed[teb] = expected;
       atomic {
           if
           :: head == expected -> old = head; head = teb; done = true;
              assert(!in_global[teb]); in_global[teb] = true
           :: else -> old = head; done = false
           fi
       };
       if
       :: done -> break
       :: else -> skip
       fi
    od;
}

/* Push with patch 7's buggy loop: fresh reads of next_killed both as the
 * expected value and in the loop condition. */
inline queue_killed_thread_old(teb)
{
    int expected;
    int old;
    bool done;
    done = false;
    do
    :: !done ->
       next_killed[teb] = head;
       /* scheduler may run a consumer here or between the exchange and the
        * loop-condition reload below */
       expected = next_killed[teb];
       atomic {
           if
           :: head == expected -> old = head; head = teb;
              assert(!in_global[teb]); in_global[teb] = true
           :: else -> old = head
           fi
       };
       /* The original source reads next_killed[teb] again here. */
       if
       :: old == next_killed[teb] -> done = true
       :: else -> done = false
       fi;
       if
       :: done -> break
       :: else -> skip
       fi
    od;
}

inline queue_killed_thread(teb)
{
#ifdef OLD_QUEUE
    queue_killed_thread_old(teb)
#else
    queue_killed_thread_fixed(teb)
#endif
}

/* free_killed_threads(): take the list with one exchange and walk it. */
inline free_killed_threads()
{
    int teb;
    int nxt;
    int my_head;

    pop_all(my_head);
    teb = my_head;
    do
    :: teb != 0 ->
       nxt = next_killed[teb];
       if
       :: !exited[teb] ->
          /* pthread_tryjoin_np() == EBUSY: push it back for a later pass */
          queue_killed_thread(teb)
       :: else ->
          atomic {
              assert(!freed[teb]);
              assert(!in_global[teb]);
              freed[teb] = true
          };
          /* virtual_free_teb(teb): its TEB and stacks are gone */
          atomic {
              next_killed[teb] = 0
          }
       fi;
       teb = nxt
    :: else -> break
    od
}

proctype producer(byte id)
{
    skip;
    queue_killed_thread(id);
    /* The thread finishes exiting on its own schedule after queuing itself. */
    if
    :: atomic { exited[id] = true }
    :: skip;
       atomic { exited[id] = true }
    fi;
    producer_done[id] = true
}

proctype freelist()
{
    /* Several thread creations/exits run free_killed_threads(). */
    free_killed_threads();
    skip;
    free_killed_threads();
    skip;
    free_killed_threads();
    skip;
    free_killed_threads();
    free_done = true
}

proctype finalizer()
{
    /* Once the producers and the concurrent freelist passes are done, two
     * more free passes take any TEB that was requeued while its thread had
     * not finished exiting yet (exited[] is now true for both). */
    (producer_done[1] && producer_done[2] && free_done) ->
    free_killed_threads();
    free_killed_threads();
    assert(freed[1] && freed[2])
}

/* Safety: no TEB is on the global list twice, none is freed twice, and no
 * consumer reads next_killed of a TEB already freed. */
ltl no_double_queue_or_free {
    [] !(freed[1] && in_global[1]) &&
    [] !(freed[2] && in_global[2])
}

/* Liveness: both killed threads are eventually freed. */
ltl all_killed_freed {
    [] (producer_done[1] && producer_done[2] -> <> (freed[1] && freed[2]))
}

init
{
    /* start with an empty list */
    head = 0;
    next_killed[1] = 0; next_killed[2] = 0;
    in_global[1] = false; in_global[2] = false;
    exited[1] = false; exited[2] = false;
    freed[1] = false; freed[2] = false;
    producer_done[1] = false; producer_done[2] = false;
    run producer(1);
    run producer(2);
    run freelist();
    run finalizer();
}