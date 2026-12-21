#!/bin/sh
# extras-hook.sh — what the firmware offers an installed extras bundle (docs/OTA.md §5.1).
# Sourced by tc-api (the CGI) and tc-state (the engine); never run.
#
# A bundle lives under /usr/lib/travelcat/extras/<name>/ (with its own etc/ and www/ trees beside
# it) and counts as installed only when BOTH are true: the channel's record on flash lists it and
# that directory is there. What a bundle may hook into — all of it by the name, none of it by what
# the bundle is:
#   <name>.<op>                        a POST op, queued for tc-state like any other. The engine hands
#                                      the spool file to <id>_engine_action, defined by engine.sh:
#                                      <id>_engine_action <op> <spool-file>
#   extras/<name>/cgi/<script>[/path]  a request for the bundle's own CGI. The script is exec'd as
#                                      itself: PATH_INFO is /path, QUERY_STRING the whole query,
#                                      stdin the POST body, stdout the whole response. No headers
#                                      are added: the script speaks for itself.
#   engine.sh                          sourced by the engine at its start and again whenever the
#                                      channel client installs, removes or restores a bundle.
#                                      Definitions only — nothing in it may act while loading.
#   engine.sh quiesce | engine.sh resume
#                                      run as a command by tc-ota when an update is short of memory (docs/OTA.md
#                                      §3.2): the bundle stops its worker for the update and answers 0, and starts
#                                      it again on resume. Optional — anything else is skipped.
#   admin-ops                          optional: one op or CGI script name per line that needs the
#                                      60 s side-switch grant. Asked by tc-api, asked again by
#                                      the engine before the action runs.
# <id> is the name with every '-' as '_'. engine.sh runs inside tc-state's own shell, so it may
# change nothing of the engine's: shell options are put back after it, and a file that does not
# parse is skipped. No name of any extra is in the firmware.

EXTRAS_LIB=${TC_EXTRAS_LIB:-/usr/lib/travelcat/extras}
EXTRAS_STATE=${TC_EXTRAS_STATE:-/etc/travelcat/extras-state.json}

extras_name_ok() {   # a bundle's name: what a directory, a function name and a log line can carry
	case "$1" in ''|extras|[!a-z]*|*[!a-z0-9-]*) return 1 ;; esac   # 'extras' is the firmware's own op prefix
	[ ${#1} -le 32 ]
}
extras_word_ok() {   # a CGI script name or the part of an op behind the name
	case "$1" in ''|*[!a-z0-9._-]*) return 1 ;; esac
	[ ${#1} -le 64 ]
}
extra_installed() {   # $1 = name: on flash AND on disk
	extras_name_ok "$1" && [ -d "$EXTRAS_LIB/$1" ] &&
		jq -e --arg n "$1" '(.installed // {})[$n] != null' "$EXTRAS_STATE" >/dev/null 2>&1
}
extras_installed_names() {   # every installed bundle's name, sorted
	local n
	jq -r '(.installed // {}) | keys[]' "$EXTRAS_STATE" 2>/dev/null | while IFS= read -r n; do
		extra_installed "$n" && printf '%s\n' "$n"
	done | sort -u
}
extra_admin_op() {   # extra_admin_op <name> <op | cgi script>: the bundle asks the side switch for this one
	grep -qxF -- "$2" "$EXTRAS_LIB/$1/admin-ops" 2>/dev/null
}
extra_path_ok() {   # the path behind a CGI script: one clean relative path with a leading slash
	case "$1" in
	''|/*) ;;
	*) return 1 ;;
	esac
	[ ${#1} -le 512 ] || return 1
	case "$1" in *//*|..|../*|*/../*|*/..) return 1 ;; esac   # no empty segment, no climb
	if printf '%s' "$1" | grep -q "[^A-Za-z0-9._~/@%-]"; then return 1; fi   # URL path characters only
	return 0
}
