#!/usr/bin/env bash
# One gate at a time on this Mac. Each gate uses every core, and gates of parallel worktrees slow each other until
# timing tests fail and the runs are repeated. Source this file, then call nmh_enter_gate_slot before any work: it
# takes a lock all checkouts share, waiting while another gate holds it.

nmh_enter_gate_slot() {
  local lock="${NMH_GATE_LOCK:-}" status=0
  [[ "${NMH_GATE_SLOT:-}" != off && -x /usr/bin/lockf ]] || return 0
  # Not TMPDIR: a caller may change it, and then two gates would not share the lock.
  [[ -n "$lock" ]] || lock="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)niko-music-hub-gate.lock"
  # The lock belongs to descriptor 9 of this shell and the processes it starts: the kernel drops it when the last of
  # them ends, however they end. Work that outlives a killed gate still uses the cores, so it still holds the queue.
  exec 9>>"$lock"
  /usr/bin/lockf -s -t 0 9 || status=$?
  if [[ $status == 75 ]]; then
    echo "waiting for another gate on this Mac: $(cat "$lock.owner" 2>/dev/null || echo unknown) (NMH_GATE_SLOT=off skips the queue)" >&2
    # lockf itself waits for a descriptor in a busy loop, a quarter of a core: try once a second instead.
    local deadline=$((SECONDS + 5400))
    while [[ $status == 75 ]]; do
      (( SECONDS < deadline )) || { echo "gave up after 90 minutes in the gate queue" >&2; return 75; }
      sleep 1
      status=0
      /usr/bin/lockf -s -t 0 9 || status=$?
    done
  fi
  [[ $status == 0 ]] || echo "warning: no gate queue (lockf exit $status); running anyway" >&2
  printf 'pid %s in %s\n' "$$" "$PWD" >"$lock.owner"
}

# Refuses to start a gate that would fill the disk: a full one fails builds and tests in ways that look like bugs.
nmh_require_free_disk() {
  local free_gb
  free_gb="$(df -g "${TMPDIR:-/tmp}" | awk 'NR == 2 { print $4 }')"
  [[ "$free_gb" =~ ^[0-9]+$ ]] || return 0
  (( free_gb >= 5 )) || { echo "only $free_gb GB free on the build disk; a gate needs 5 GB. Remove old .build folders and worktrees first." >&2; return 1; }
}
