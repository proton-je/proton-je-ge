/*
 * winewayland presenter promotion (Proton-JE-GE's patch 12).
 *
 * Models
 *   winewayland-promote-retired-presenter-when-owner-stops-presenting.patch
 *
 * GE-Proton's presenter coordination (em-fixups 0026, 0027, 0039) keeps the
 * newest active surface as presentation owner and discards frames from locally
 * retired presenters.  If the owner stops presenting while a retired presenter
 * keeps presenting, the window shows the owner's last frame forever.  The
 * patch reports retired presents to the driver and promotes a retired
 * presenter whose owner has not presented for 500 ms.
 *
 * Surface 0 is the older presenter that was retired when surface 1 (newer,
 * creation order) became owner.  Surface 1 presents once and stops; surface 0
 * keeps presenting.  Model checking covers both orders of presents within a
 * 100 ms tick and a nondeterministic stop time for surface 1.
 *
 * Properties:
 *  - exactly one presentation_owner flag, held by data->client_surface;
 *  - a retired presenter that keeps presenting while the owner is idle for
 *    500 ms becomes owner and its swapchain is invalidated;
 *  - frames from the promoted owner are presented again (no permanent freeze).
 */

#define OLD 0
#define NEW 1
#define NONE 2

bool listed[2];
bool is_active[2];
bool native_ref[2];
bool owner_flag[2];
bool has_presented[2];
int  rank[2];
int  last_present[2];
int  invalidations[2];
int  shown_frames[2];
int  owner = NONE;
int  now;
bool visible;
bool op_in_progress = true;
int  stop_time;
int  candidate;

inline register_latest(surface)
{
    /* wayland_client_surface_register_latest(): move to the tail of the list */
    listed[surface] = true;
    if
    :: rank[0] > rank[1] -> rank[surface] = rank[0] + 1
    :: else -> rank[surface] = rank[1] + 1
    fi
}

/* the newest active surface, or NONE */
inline find_newest_active()
{
    candidate = NONE;
    if
    :: is_active[OLD] -> candidate = OLD
    :: else -> skip
    fi;
    if
    :: is_active[NEW] && (candidate == NONE || rank[NEW] > rank[candidate]) -> candidate = NEW
    :: else -> skip
    fi
}

inline find_newest_any()
{
    candidate = NONE;
    if
    :: listed[OLD] -> candidate = OLD
    :: else -> skip
    fi;
    if
    :: listed[NEW] && (candidate == NONE || rank[NEW] > rank[candidate]) -> candidate = NEW
    :: else -> skip
    fi
}

/* wayland_client_surface_set_owner() */
inline set_owner(surface)
{
    int prev;
    atomic {
        prev = owner;
        if
        :: surface != prev ->
           if
           :: prev != NONE -> owner_flag[prev] = false
           :: else -> skip
           fi;
           owner = surface;
           if
           :: surface != NONE ->
              owner_flag[surface] = true;
              last_present[surface] = now;
              if
              :: is_active[surface] -> invalidations[surface]++
              :: else -> skip
              fi;
              /* invalidation also walks the remaining active client surfaces */
              if
              :: prev != NONE && is_active[prev] && prev != surface -> invalidations[prev]++
              :: else -> skip
              fi
           :: else -> skip
           fi
        :: else -> skip
        fi
    }
}

/* wayland_client_surface_update_owner() */
inline update_owner()
{
    find_newest_active();
    if
    :: candidate == NONE && owner != NONE && listed[owner] -> candidate = owner
    :: else -> skip
    fi;
    if
    :: candidate == NONE -> find_newest_any()
    :: else -> skip
    fi;
    set_owner(candidate)
}

/* wayland_client_surface_present_retired() */
inline present_retired(surface)
{
    if
    :: visible && owner != NONE && owner != surface && listed[surface] &&
       (now - last_present[owner]) >= 500 ->
       register_latest(surface);
       update_owner()
    :: else -> skip
    fi
}

/* wayland_client_surface_present() */
inline present(surface)
{
    if
    :: owner_flag[surface] ->
       last_present[surface] = now;
       has_presented[surface] = true;
       shown_frames[surface]++
    :: else ->
       if
       :: !native_ref[surface] ->
          /* locally retired presenter: discard the frame, maybe promote */
#ifndef NO_PATCH12
          present_retired(surface)
#else
          skip
#endif
       :: else ->
          /* other native presenter path, not the locally discarded one */
          has_presented[surface] = true;
          shown_frames[surface]++
       fi
    fi
}

proctype window()
{
    /* Surface OLD becomes active first, then the newer surface NEW. */
    now = 0;
    visible = true;
    listed[OLD] = false; listed[NEW] = false;
    is_active[OLD] = false; is_active[NEW] = false;
    native_ref[OLD] = false; native_ref[NEW] = false;
    owner_flag[OLD] = false; owner_flag[NEW] = false;
    has_presented[OLD] = false; has_presented[NEW] = false;
    rank[OLD] = 0; rank[NEW] = 0;
    last_present[OLD] = 0; last_present[NEW] = 0;
    invalidations[OLD] = 0; invalidations[NEW] = 0;
    shown_frames[OLD] = 0; shown_frames[NEW] = 0;
    owner = NONE;

    /* activate OLD */
    is_active[OLD] = true;
    register_latest(OLD);
    native_ref[OLD] = true;
    update_owner();
    /* activate NEW, replacing OLD as owner */
    is_active[NEW] = true;
    register_latest(NEW);
    native_ref[NEW] = true;
    native_ref[OLD] = false;
    update_owner();

    /* NEW presents once at 100 ms, then stops presenting. */
    now = 100;
    present(NEW);

    /* Every 100 ms OLD presents and NEW presents until its stop time.  The
     * two presents of a tick can happen in either order. */
    op_in_progress = false;

    do
    :: now < 1200 ->
       if
       :: atomic {
          op_in_progress = true;
          present(OLD);
          if :: now <= stop_time -> present(NEW) :: now > stop_time -> skip fi;
          op_in_progress = false
       }
       :: atomic {
          op_in_progress = true;
          if :: now <= stop_time -> present(NEW) :: now > stop_time -> skip fi;
          present(OLD);
          op_in_progress = false
       }
       fi;
       atomic { now = now + 100 }
    :: else -> break
    od;
    op_in_progress = false;

    /* If NEW kept presenting throughout, creation order keeps NEW owner.
     * If NEW stopped, OLD must own the window again, its swapchain must have
     * been invalidated, and its frames must reach the window again. */
    if
    :: stop_time >= 1200 ->
       assert(owner == NEW);
       assert(owner_flag[NEW] && !owner_flag[OLD])
    :: else ->
       assert(owner == OLD);
       assert(owner_flag[OLD] && !owner_flag[NEW]);
       assert(invalidations[OLD] > 0);
       assert(shown_frames[OLD] > 0)
    fi
}

/* Safety: at most one surface holds the presentation_owner flag, and it is
 * the data->client_surface; if there is an active surface the window has an
 * owner. */
ltl one_owner {
    [] (op_in_progress ||
        ((owner_flag[OLD] -> owner == OLD && !owner_flag[NEW]) &&
         (owner_flag[NEW] -> owner == NEW && !owner_flag[OLD]) &&
         (owner != NONE -> owner_flag[owner]) &&
         (is_active[OLD] || is_active[NEW] -> owner != NONE)))
}

init
{
    /* NEW's last present is at 100 ms; it may also present once at 200 ms,
     * or keep presenting for the whole run. */
    if
    :: stop_time = 100
    :: stop_time = 200
    :: stop_time = 9999
    fi;
    run window();
}