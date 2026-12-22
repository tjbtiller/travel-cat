# job.sh — the one reader of a job's "running" flag, shared by tc-state's gate and tc-api's answer,
# so the engine and the API never disagree about whether a job is in the way.
# A flag holds the uptime (seconds) the job started at; it is in the way until the window has passed
# (a crashed job's flag goes stale by itself).
#   TC_SIM_UPTIME_OFFSET  (set only by tools/simulate-tcstate.sh) seconds subtracted from the real
#                         uptime: stages a boot-fresh unit on a host that has been up for days

# tc_uptime -> up = seconds since boot, the one reading of it in the engine and the API
tc_uptime() {
  read -r up _ < /proc/uptime; up=${up%%.*}
  [ -z "${TC_SIM_UPTIME_OFFSET:-}" ] || up=$((up - TC_SIM_UPTIME_OFFSET))
}

# tc_job_busy <flag> <window seconds> -> 0 = busy, JOB_LEFT = seconds to give it; 1 = not busy.
# The caller names the job in its own refusal.
tc_job_busy() {
  local t
  JOB_LEFT=
  [ -f "$1" ] || return 1   # no flag: no job ever wrote one (the engine drops it at every start)
  tc_uptime
  read -r t _ < "$1" 2>/dev/null
  # Present but empty, or not a plain number: read as busy. A flag exists only because a job is
  # writing it, so this is a job starting (or one that died mid-write) — refusing is the safe side;
  # the window still lets it go stale.
  case $t in ''|*[!0-9]*) JOB_LEFT=$2; return 0 ;; esac
  JOB_LEFT=$(($2 - (up - t)))
  [ "$JOB_LEFT" -gt 0 ]
}
