#!/usr/bin/env bash
# exec.sh — run one command (the arguments), or a script on stdin ("sh -s"), on the simulated
# cat: the shipped baseline image's own binaries under qemu-user, in a bubblewrap sandbox with
# the image's rootfs as / and a persistent /tmp. Called by the stand-in ssh only.
#
# There is no procd here: the real `sysupgrade` reaches its hand-off, finds no ubus, and nothing
# will ever exec /sbin/upgraded — so the updater's wait for the upgrade to start is cut to 2 s.
set -uo pipefail
g=$(mktemp)
{
  echo 'umask 022; mkdir -p /tmp/sysinfo /tmp/.uci /var/run /var/lock /var/log /var/tmp 2>/dev/null; chmod 0700 /tmp/.uci'
  echo 'echo cudy,tr1200-v1 > /tmp/sysinfo/board_name'
  if [[ ${1:-} == sh && ${2:-} == -s && $# -eq 2 ]]; then cat; else printf '%s\n' "$*"; fi
} > "$g"
rc=0
bwrap --die-with-parent --new-session \
  --bind "$SIMCAT_ROOT" / --proc /proc --dev /dev --bind "$SIMCAT_TMP" /tmp \
  --ro-bind "$SIMCAT_QEMU" /qemu --ro-bind "$SIMCAT_FAKE_SYS" /sys --ro-bind "$SIMCAT_SHIMS" /tc-sim/shims --ro-bind "$g" /guest.sh \
  --setenv PATH /tc-sim/shims:/usr/sbin:/usr/bin:/sbin:/bin --setenv LC_ALL C --chdir / \
  --setenv TC_OTA_HANDOFF_WAIT 2 \
  /qemu -L / /bin/busybox sh /guest.sh &
bp=$!
# The stand-in's `-O exit` ends this session with a signal. Killed outright, this shell would leave
# the sandbox's qemu running (a `tail -f` follower never ends by itself): hand the signal to bwrap,
# which takes the whole sandbox with it.
trap 'kill -TERM "$bp" 2>/dev/null; signalled=1' TERM INT HUP
signalled=0
wait "$bp"; rc=$?
((signalled)) && { wait "$bp" 2>/dev/null; rc=$?; }
rm -f "$g"
rm -f "${SIMCAT_STATE:-/nonexistent}/sess/$$"
exit "$rc"
