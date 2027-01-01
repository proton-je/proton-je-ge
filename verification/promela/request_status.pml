/*
 * wineserver receive_fd(): a stale fd from a terminated thread must not set
 * the status of the request handling it.
 *
 * Models Wine bug 60672 and the pending patch
 *   server-keep-request-status-when-dropping-stale-fd.patch (patch 10).
 *
 * While new_thread (or alloc_file_handle, new_process, d3dkmt_object_create)
 * waits for the fd it needs, receive_fd() drains an earlier fd sent by a
 * thread that is already gone.  get_thread_from_id() fails for that thread
 * and sets STATUS_INVALID_CID, which becomes the status of the request even
 * though the request itself succeeds and creates its thread/handle.  The
 * patch saves the request's status around the lookup and restores it.
 *
 * Compile with -DNO_PATCH10 for the old behavior: the assertion fails.
 */

#define SUCCESS 0
#define INVALID_CID 11

int  request_status;
int  reply_status;
int  saved_status;
bool request_has_object;
bool stale_fd_pending;
bool handler_done;

inline receive_fd()
{
    if
    :: stale_fd_pending ->
       atomic { stale_fd_pending = false }
#ifndef NO_PATCH10
       atomic {
           saved_status = request_status;
           /* get_thread_from_id() fails for the dead sender */
           request_status = INVALID_CID;
           /* patch restores the request's status */
           request_status = saved_status
       }
#else
       atomic { request_status = INVALID_CID }
#endif
    :: else -> skip
    fi
}

proctype dead_sender()
{
    /* the thread sent its reply and wait fds, then was terminated before the
     * server read them */
    stale_fd_pending = true
}

proctype request_handler()
{
    request_status = SUCCESS;
    request_has_object = false;

    receive_fd();

    /* new_thread()/alloc_file_handle() creates the thread/handle without
     * touching the status on its success path */
    request_has_object = true;

    atomic {
        reply_status = request_status;
        handler_done = true
    }
}

/* The successful request must not report the stale fd's error. */
ltl reply_is_success {
    [] (handler_done -> reply_status == SUCCESS && request_has_object)
}

init
{
    stale_fd_pending = false;
    handler_done = false;
    request_status = SUCCESS;
    reply_status = SUCCESS;
    run dead_sender();
    run request_handler();
}