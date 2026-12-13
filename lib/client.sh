# The Looking Glass client and host setup (plan phase 5): version checks on
# the client's log, the choice of client build, the wait before the client
# starts, the client build itself, and the host packages. lib/lanai.sh
# sources this file; it defines functions and constants only.
# shellcheck shell=bash

# shellcheck source-path=SCRIPTDIR source=pins.sh
source "$LANAI_LIB/pins.sh"

# The client's unit, started by lanai open with systemd-run.
LANAI_CLIENT_UNIT=lanai-client.service

# Seconds lanai-client-exec waits for QEMU to answer on qmp-cli.sock (tests
# shorten it), and seconds of "transport source is not available" that
# mean the IDD is missing.
LANAI_CLIENT_WAIT=${LANAI_CLIENT_WAIT:-60}
LANAI_IDD_WAIT=30
# Seconds lanai open waits while the last window's unit is still stopping
# (tests shorten it). The unit's stop hook, client_ended, runs its two tools
# for at most 5 s together (each ended at 2 s and killed 0.5 s later), plus
# the time to read the log. The clock counts whole seconds, so the wait is
# between 7 and 8 s.
LANAI_CLIENT_SETTLE=${LANAI_CLIENT_SETTLE:-8}
# Bytes kept from the end of each old client log (16 MiB; tests shrink it).
LANAI_CLIENT_LOG_KEEP=16777216

# The Looking Glass client patches (patches/looking-glass/NNNN-*.patch, GPL;
# COPYING beside them) are kept with the plugin. Tests may point this at a
# fixture folder.
LANAI_PATCHES=${LANAI_PATCHES:-$LANAI_LIB/../patches/looking-glass}

# The first line lanai-client-exec writes to client.log, before the client's
# own output: the client's start time, which version_check needs to time
# the IDD wait. The second: a new ID for each start, so the scale feed's
# display recovery tells one client's log from the next (lib/vm.sh). And
# the line it writes instead when QEMU never answered.
LANAI_CLIENT_START="lanai: client started at"
LANAI_CLIENT_ID="lanai: client id"
LANAI_CLIENT_TIMEOUT="lanai: QEMU did not answer on qmp-cli.sock within"

# The host packages Lanai needs (spec 7): QEMU and its modules, the helpers,
# and the client's build dependencies. System packages come from the signed
# Arch repositories (spec 26).
LANAI_HOST_PACKAGES=(qemu-system-x86 qemu-img virtiofsd python qemu-ui-spice-core
  qemu-chardev-spice qemu-hw-usb-redirect qemu-ui-gtk qemu-hw-display-virtio-vga
  qemu-hw-display-virtio-gpu passt socat jq diffutils base-devel cmake spice-protocol
  libdecor usbredir fontconfig fuse3 libunwind libelf wayland libxkbcommon libglvnd
  nettle libpipewire libpulse libsamplerate)

# --- client flags ---

# Print the Looking Glass client's arguments for runtime folder <run>, one
# per line. The one place the flags live. wayland:warpSupport=no stops the
# client moving the host pointer: without it, after each resize the client
# moves the pointer to the Windows cursor, and Hyprland sizes the window from
# that pointer, so a drag outruns or lags the mouse
# (docs/plugin/client-warp/plan.md). The command line overrides the client's
# ini files, so a warpSupport line in one cannot undo it (an app:configFile set
# in any of them could; Lanai sets none).
client_args() {
  printf '%s\n' -f "$1/ivshmem" "spice:host=$1/spice.sock" spice:port=0 win:setGuestRes=yes \
    wayland:warpSupport=no
}

# --- versions (spec 8) ---

# Print a Looking Glass version as "tag count hash": B7-826-236efcb1 (the
# client's build name) and B7-826-g236efcb155 (git describe, as the IDD
# reports it) both give "B7 826 <hash>", hash lower-cased without git's g.
# Fails on anything else, such as "unknown" or a bare tag.
lg_version_key() {
  [[ $1 =~ ^([A-Za-z0-9][A-Za-z0-9._-]*)-([0-9]+)-g?([0-9A-Fa-f]{7,40})$ ]] || return 1
  printf '%s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3],,}"
}

# Return 0 when versions <a> and <b> name the same build: the same tag and
# count, and one hash a prefix of the other (the names abbreviate it to
# different lengths).
lg_same_build() {
  local a b ta ca ha tb cb hb
  a=$(lg_version_key "$1") && b=$(lg_version_key "$2") || return 1
  read -r ta ca ha <<<"$a"
  read -r tb cb hb <<<"$b"
  [[ $ta == "$tb" && $ca == "$cb" ]] || return 1
  [[ $ha == "$hb"* || $hb == "$ha"* ]]
}

# version_check <client-log> [<now>]: read a Looking Glass client log and
# print one verdict, then the guest's version when the log names one:
#   match <v>     the IDD's version is the client's build
#   mismatch [v]  another build, a version the client cannot tell, or an
#                 "Incompatible" line (a hard mismatch)
#   idd-missing   "transport source is not available" for 30 s, with no
#                 guest session since: the IDD is not running
#   waiting       that wait is shorter, or cannot be timed (no start line)
#   unknown       no log, or nothing about the guest yet
# The latest event wins, so a guest that comes back after a mismatch or a
# wait counts. The client's own times count from its start, which
# lanai-client-exec writes as the first line. <now> defaults to the clock.
version_check() {
  local log=$1 now=${2:-$EPOCHSECONDS} client="" event="" at="" guest="" start=""
  [[ -r $log ]] || {
    echo unknown
    return 0
  }
  {
    IFS= read -r client
    IFS= read -r event
    IFS= read -r at
    IFS= read -r guest
    IFS= read -r start
  } < <(awk -v prefix="$LANAI_CLIENT_START " '
    function secs(t, p) { split(t, p, ":"); return p[1] * 3600 + p[2] * 60 + p[3] }
    # Only the first line: the guest can put text at the start of a later
    # line through its version string.
    NR == 1 && index($0, prefix) == 1 { start = substr($0, length(prefix) + 1); next }
    {
      # <time> [L] <file>:<line> | <function> | <message>
      i = index($0, " | "); if (!i) next
      rest = substr($0, i + 3); j = index(rest, " | "); if (!j) next
      msg = substr(rest, j + 3)
    }
    client == "" && msg ~ /^Looking Glass \(.*\)$/ { client = substr(msg, 16, length(msg) - 16); next }
    msg ~ /^The transport source is not available/ { event = "unavailable"; at = secs($1); ginfo = 0; next }
    msg ~ /^Incompatible .* version$/ || msg ~ /^The transport is not compatible with this client/ {
      event = "incompatible"; ginfo = 0; next
    }
    msg == "Guest Information:" { ginfo = 1; next }
    ginfo && index(msg, "Version  : ") == 1 { event = "guest"; guest = substr(msg, 12); ginfo = 0; next }
    END { print client; print event; print at; print guest; print start }' "$log")
  case $event in
    guest)
      if lg_same_build "$client" "$guest"; then
        echo "match $guest"
      else
        echo "mismatch $guest"
      fi
      ;;
    incompatible) echo mismatch ;;
    unavailable)
      if [[ $start =~ ^[0-9]+$ ]] &&
        awk -v n="$now" -v s="$start" -v a="$at" -v w="$LANAI_IDD_WAIT" 'BEGIN { exit !(n - s - a >= w) }'; then
        echo idd-missing
      else
        echo waiting
      fi
      ;;
    *) echo unknown ;;
  esac
}

# Record <version> as the guest's IDD version in <state>/guest-version, so
# lanai open picks the matching client build (plan phase 5). lanai status
# and lanai open record it from the client log; setup step 6 records the
# pin from its own matching client log. Refuses anything lg_version_key cannot
# read, such as "unknown". It always rewrites the file: its time is when the
# record was made, which guest_version_note compares with a client's start.
guest_version_set() {
  local s
  lg_version_key "$1" >/dev/null || return 1
  s=$(state_dir)
  mkdir -p -- "$s" && printf '%s\n' "$1" >"$s/guest-version.tmp" &&
    mv -f -- "$s/guest-version.tmp" "$s/guest-version"
}

# Print the recorded guest version, or nothing when there is none.
guest_version_get() {
  local f
  f=$(state_dir)/guest-version
  [[ ! -r $f ]] || printf '%s\n' "$(<"$f")"
}

# Print when the client of log <log> started (lanai-client-exec's first
# line), or 0 when the log has no such line.
log_client_start() {
  local first="" start
  IFS= read -r first <"$1" 2>/dev/null || true
  start=${first#"$LANAI_CLIENT_START "}
  [[ $first == "$LANAI_CLIENT_START "* && $start =~ ^[0-9]+$ ]] || start=0
  printf '%s\n' "$start"
}

# Record the guest version that client log <log> names, if any, but only
# when the log's client started after the record was written: a record from
# setup step 6 (phase 6) is newer than what this run's client saw
# before the update. A log without Lanai's start line records nothing.
guest_version_note() {
  local log=$1 guest="" start f
  read -r _ guest < <(version_check "$log") || return 0
  [[ -n $guest ]] || return 0
  start=$(log_client_start "$log")
  ((start > 0)) || return 0
  f=$(state_dir)/guest-version
  if [[ -f $f ]] && ((start < $(stat -c %Y -- "$f"))); then return 0; fi
  guest_version_set "$guest" || true
}

# Print the recorded guest version when it is not the pinned build: the old
# client build keeps the window working, but the guest needs the new IDD
# (req 8). Prints nothing otherwise.
guest_version_behind() {
  local g
  g=$(guest_version_get)
  [[ -z $g ]] || lg_same_build "$LG_BUILD" "$g" || printf '%s\n' "$g"
}

# Return 0 while lanai-client.service runs or is starting.
client_active() {
  local st
  st=$(systemctl --user show -p ActiveState --value "$LANAI_CLIENT_UNIT" 2>/dev/null) || return 1
  [[ $st == active || $st == activating || $st == reloading ]]
}

# client_settle: wait while lanai-client.service is stopping, for about
# LANAI_CLIENT_SETTLE seconds by the clock. Its stop hook (client_ended)
# keeps the unit loaded for a moment after the window closes, and a new unit
# of the same name cannot start until then. Fails when the unit is still
# stopping after the wait. Any other state costs one read and no wait; a
# read that fails or takes over 2 s ends the wait, and lanai open goes on.
client_settle() {
  local st deadline=$((SECONDS + LANAI_CLIENT_SETTLE))
  while :; do
    st=$(timeout 2 systemctl --user show -p ActiveState --value "$LANAI_CLIENT_UNIT" 2>/dev/null) || return 0
    [[ $st == deactivating ]] || return 0
    ((SECONDS < deadline)) || return 1
    sleep 0.1
  done
}

# Print the main pid of lanai-client.service, or nothing.
client_main_pid() {
  systemctl --user show -p MainPID --value "$LANAI_CLIENT_UNIT" 2>/dev/null || true
}

# client_exe <pid>: print "<dev>:<inode> <link text>" for the binary that
# process <pid> runs. The kernel adds " (deleted)" to the link text when the
# file is gone. LANAI_PROC swaps /proc.
client_exe() {
  local id link exe=${LANAI_PROC:-/proc}/$1/exe
  id=$(stat -L -c %d:%i -- "$exe" 2>/dev/null) || return 1
  link=$(readlink -- "$exe" 2>/dev/null) || return 1
  printf '%s %s\n' "$id" "$link"
}

# Succeed when the open Windows window runs a client binary that is not the
# installed pinned build: a window that opened before an update installed
# the new client (docs/plugin/client-auto-update/spec.md, req 7). Before
# the client starts, the unit's main process is lanai-client-exec (bash),
# so a window that is still opening never counts. Closing the window, or
# shutting Windows down, stops the unit, so the answer goes by itself.
client_window_stale() {
  local pid exe link installed
  client_active || return 1
  pid=$(client_main_pid)
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  exe=$(client_exe "$pid") || return 1
  link=${exe#* }
  [[ ${link% (deleted)} == */bin/looking-glass-client ]] || return 1
  [[ $link != *" (deleted)" ]] || return 0
  installed=$(stat -c %d:%i -- "$(client_builds)/$LG_BUILD/bin/looking-glass-client" 2>/dev/null) || return 1
  [[ ${exe%% *} != "$installed" ]]
}

# Print the folder that holds Lanai's client builds, one folder per build.
client_builds() {
  printf '%s\n' "$(data_dir)/looking-glass"
}

# Print the client binary lanai open runs (req 8): the installed build that
# matches the recorded guest version, else the pinned build. Fails when
# neither is installed.
build_select() {
  local root g d name
  root=$(client_builds)
  g=$(guest_version_get)
  if [[ -n $g ]] && ! lg_same_build "$LG_BUILD" "$g"; then
    for d in "$root"/*/; do
      name=${d%/}
      name=${name##*/}
      if lg_same_build "$name" "$g" && [[ -x $d/bin/looking-glass-client ]]; then
        printf '%s\n' "${d}bin/looking-glass-client"
        return 0
      fi
    done
  fi
  [[ -x $root/$LG_BUILD/bin/looking-glass-client ]] || return 1
  printf '%s\n' "$root/$LG_BUILD/bin/looking-glass-client"
}

# Print the first "Looking Glass (<build>)" build from a log (- for stdin),
# or nothing when it has no build line.
log_client_build() {
  sed -n 's/^.* | Looking Glass (\([^)]*\))$/\1/p' "$1" 2>/dev/null | head -n 1
}

# The verified build stamp lives with the binary; polling never runs the client.
build_stamp_current() {
  local d
  d=$(client_builds)/$LG_BUILD
  [[ -x $d/bin/looking-glass-client && -f $d/build-stamp && $(<"$d/build-stamp") == "$LG_BUILD" ]]
}

# Print the ordered patch basenames. A missing or empty folder prints an
# empty list without failing; build_client treats that list as an error.
patches_list() {
  local dir=$LANAI_PATCHES
  local nullglob_was_set=false
  local -a files=()
  [[ -d $dir ]] || return 0
  shopt -q nullglob && nullglob_was_set=true
  shopt -s nullglob
  files=("$dir"/[0-9][0-9][0-9][0-9]-*.patch)
  [[ $nullglob_was_set == true ]] || shopt -u nullglob
  ((${#files[@]})) || return 0
  printf '%s\n' "${files[@]##*/}" | LC_ALL=C sort
}

# Hash each ordered name and its contents; COPYING and other files are not
# part of the client identity.
patches_id() {
  local -a list=()
  mapfile -t list < <(patches_list)
  if ((${#list[@]} == 0)); then
    printf '' | sha256sum | cut -d' ' -f1
  else
    (cd "$LANAI_PATCHES" && sha256sum -- "${list[@]}") | sha256sum | cut -d' ' -f1
  fi
}

# Apply each patch exactly. GNU patch can succeed with an offset, so its
# Hunk diagnostics are treated as failure as well as a nonzero status. It
# also succeeds on an empty file, so a patch must patch at least one file.
patches_apply() {
  local src=$1 log=$2 patch_file output rc patch_dir
  local -a list=()
  patch_dir=$(cd "$LANAI_PATCHES" 2>/dev/null && pwd -P) || patch_dir=""
  mapfile -t list < <(patches_list)
  for patch_file in "${list[@]}"; do
    if output=$(LC_ALL=C patch -d "$src" -p1 --forward --batch --fuzz=0 \
      --no-backup-if-mismatch --reject-file=- -i "$patch_dir/$patch_file" 2>&1); then
      rc=0
    else
      rc=$?
    fi
    printf '%s\n' "$output" >>"$log"
    if ((rc != 0)) || grep -q '^Hunk ' <<<"$output" || ! grep -q '^patching file ' <<<"$output"; then
      build_fail "$log" "the Lanai patch $patch_file does not apply exactly to Looking Glass $LG_BUILD; see $log"
      return 1
    fi
  done
}

# build_fail <log> <message>: print why the build failed and append it to
# the build log that the panel and the CLI name.
build_fail() {
  printf '%s\n' "$2" | tee -a "$1"
}

# build_patches_current [<id>]: true only for an installed binary carrying
# the current patch identity. build_client passes the id it computed.
build_patches_current() {
  local d id=${1:-}
  d=$(client_builds)/$LG_BUILD
  [[ -x $d/bin/looking-glass-client && -f $d/build-patches ]] || return 1
  [[ -n $id ]] || id=$(patches_id) || return 1
  [[ $(<"$d/build-patches") == "$id" ]]
}

# Print the build a client binary reports: the "Looking Glass (<build>)"
# line it logs first, also for --help. Fails when it prints none.
client_version() {
  local v
  [[ -x $1 ]] || return 1
  v=$(timeout 10 "$1" --help </dev/null 2>&1 | log_client_build -) || true
  [[ -n $v ]] || return 1
  printf '%s\n' "$v"
}

# --- the client's start (lanai-client-exec) ---

# client_wait <socket> <seconds>: wait until QEMU answers a command on the
# QMP <socket> (plan phase 5, proofs.md's extra check). Each try connects,
# reads the greeting, sends qmp_capabilities, then query-status, and counts
# only a reply whose return holds a status; the greeting alone does not.
# Each try has 2 s and closes its connection, since QEMU serves one client
# per socket and a status poll may hold it. A missing socket, a refused
# connect or a timeout means try again, until <seconds> have passed.
client_wait() {
  local sock=$1 end=$((EPOCHSECONDS + $2)) reply
  while :; do
    if reply=$(LANAI_QMP_BUDGET=2 qmp_call "$sock" '{"execute":"query-status"}') &&
      jq -e '.return.status | type == "string"' <<<"$reply" >/dev/null 2>&1; then
      return 0
    fi
    ((EPOCHSECONDS < end)) || return 1
    sleep 0.5
  done
}

# client_log_keep <run>: keep the end of <run>/client.log as client.log.1,
# shifting .1 to .2 and .2 to .3 (the old .3 drops). Skips a symlink, a
# non-file, an empty log and a timeout-only log. Always returns 0, since the
# callers run under errexit: a failed step prints one lanai: line and stops.
client_log_keep() {
  local run=$1 log=$1/client.log first=""
  [[ ! -L $log && -f $log && -s $log ]] || return 0
  IFS= read -r first <"$log" || true
  [[ $first != "$LANAI_CLIENT_TIMEOUT"* ]] || return 0
  if [[ -e $run/client.log.2 || -L $run/client.log.2 ]]; then
    mv -fT -- "$run/client.log.2" "$run/client.log.3" || {
      echo "lanai: could not keep the old Windows window log in $run" >&2
      return 0
    }
  fi
  if [[ -e $run/client.log.1 || -L $run/client.log.1 ]]; then
    mv -fT -- "$run/client.log.1" "$run/client.log.2" || {
      echo "lanai: could not keep the old Windows window log in $run" >&2
      return 0
    }
  fi
  tail -c "$LANAI_CLIENT_LOG_KEEP" -- "$log" >"$run/client.log.1" || {
    echo "lanai: could not keep the old Windows window log in $run" >&2
    return 0
  }
  touch -r "$log" -- "$run/client.log.1" || {
    echo "lanai: could not keep the old Windows window log in $run" >&2
    return 0
  }
}

# lanai-client-exec <client>, the ExecStart of lanai-client.service: wait
# for QEMU (client_wait on qmp-cli.sock, up to LANAI_CLIENT_WAIT seconds),
# check $RUN, keep the old log, then start client.log afresh with the start
# line and the ID line, and exec the client, its output appended to the log. QEMU creates the
# shared memory before it answers any command, so the client never opens a
# stale ivshmem. On a timeout the message goes to the journal and, as the
# log's only line, to client.log, where lanai status reads it.
client_exec() {
  local client=$1 run log problem msg id
  local -a args
  run=$(run_dir) || return 1
  log=$run/client.log
  [[ -x $client ]] || {
    echo "lanai: no Looking Glass client at $client" >&2
    return 1
  }
  if ! client_wait "$run/qmp-cli.sock" "$LANAI_CLIENT_WAIT"; then
    msg="$LANAI_CLIENT_TIMEOUT $LANAI_CLIENT_WAIT s; the Windows window did not open"
    echo "$msg" >&2
    # -d first: run_dir_check would create a missing $RUN, and a timeout
    # never creates it (the VM does); ! -L, so the log is never written
    # through a symlink.
    if [[ -d $run && ! -L $run ]] && run_dir_check >/dev/null; then
      rm -f -- "$run/client-end" 2>/dev/null || true
      client_log_keep "$run"
      printf '%s\n' "$msg" >"$log"
    fi
    return 1
  fi
  problem=$(run_dir_check) || {
    echo "lanai: $problem" >&2
    return 1
  }
  # Why the last window closed is old news once this one has a log. Only in
  # a checked $RUN, and a record that cannot go never stops the window.
  rm -f -- "$run/client-end" 2>/dev/null || true
  mapfile -t args < <(client_args "$run")
  client_log_keep "$run"
  # Under systemd the ID is this run of the unit, so that the stop hook
  # (client_ended) knows its own log from one an earlier run left.
  id=${INVOCATION_ID:-}
  [[ $id =~ ^[0-9a-f]{32}$ ]] || id=$(</proc/sys/kernel/random/uuid)
  printf '%s %s\n%s %s\n' "$LANAI_CLIENT_START" "$EPOCHSECONDS" "$LANAI_CLIENT_ID" "$id" >"$log"
  # Appending puts the client's writes at the new end after lanai-vm-exec
  # keeps a copy and empties client.log at the next VM start.
  exec "$client" "${args[@]}" >>"$log" 2>&1
}

# --- why the window closed (docs/plugin/window-closed/plan.md) ---

# client_end_reason <client-log>: print "graphics" when the log shows that
# the client ended because the graphics driver failed, else nothing. Two
# lines of the pinned client say so: its renderer could not start, or a
# buffer swap failed and the client did not try again (a client that tries
# again ends that line with "trying again"). The guest can forge either
# line through its version string, so the result only ever chooses between
# Lanai's own fixed words and none.
client_end_reason() {
  [[ -r $1 ]] || return 0
  awk '{
      # <time> [L] <file>:<line> | <function> | <message>, as version_check reads it.
      i = index($0, " | "); if (!i) next
      rest = substr($0, i + 3); j = index(rest, " | "); if (!j) next
      msg = substr(rest, j + 3)
    }
    msg == "EGL render failed to start" { found = 1 }
    index(msg, "Failed to swap EGL buffers (") == 1 && msg !~ /trying again$/ { found = 1 }
    END { if (found) print "graphics" }' "$1"
}

# video_memory: print "<used> <total>" in MiB for the NVIDIA card with the
# least free video memory. Fails when nvidia-smi is missing, gives no
# usable line, or takes over 2 s (it is then ended, and killed 0.5 s later).
# Cards of other makers give no reading.
video_memory() {
  command -v nvidia-smi >/dev/null || return 1
  timeout -k 0.5 2 nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits 2>/dev/null |
    awk -F ', *' '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && length($1) < 9 && length($2) < 9 && $2 + 0 > 0 {
        free = $2 - $1
        if (!n++ || free < least) { least = free; used = $1; total = $2 }
      }
      END { if (!n) exit 1; print used, total }'
}

# client_graphics_words [<used MiB> <total MiB>]: the words for a window
# that closed on a graphics driver error, for lanai status, the panel and
# the desktop notification. The reading is given as a fact: the log does not
# prove that video memory was the cause.
client_graphics_words() {
  local w="The Windows window closed because the graphics driver reported an error. This can happen when video memory is nearly full."
  if [[ ${1:-} =~ ^[0-9]{1,8}$ && ${2:-} =~ ^[0-9]{1,8}$ ]]; then
    w+=" Video memory in use: $(awk -v u="$1" -v t="$2" 'BEGIN { printf "%.1f of %.1f GiB", u / 1024, t / 1024 }')."
  fi
  printf '%s Close apps that use the graphics card, then open the Windows window again.\n' "$w"
}

# client_end_get: print the record client_ended left in $RUN/client-end,
# "graphics" or "graphics <used MiB> <total MiB>". Prints nothing when
# there is none, or when it is not in that form.
client_end_get() {
  local f line=""
  f=$(run_dir 2>/dev/null)/client-end
  [[ -f $f && ! -L $f ]] || return 0
  IFS= read -r line <"$f" || true
  [[ ! $line =~ ^graphics(\ [0-9]{1,8}\ [0-9]{1,8})?$ ]] || printf '%s\n' "$line"
}

# client_ended: the ExecStopPost of lanai-client.service (bin/lanai-client-end),
# run each time the client's unit stops. When client.log gives a reason
# (client_end_reason), it reads the video memory, records both in
# $RUN/client-end for lanai status and the panel, and sends one desktop
# notification. client_exec removes the record when the next window opens,
# and lanai-vm-exec at the next start of Windows. A window that the user
# closed, or that a shutdown stopped, leaves no record. It never fails, so
# it never changes the unit's result. The unit is "deactivating" while it
# runs: the time to read the log, and at most 5 s for the two tools (each
# is ended at 2 s and killed 0.5 s later). The hook as a whole has no time
# limit. lanai open waits 7 to 8 s for it (client_settle).
client_ended() {
  local run log reason vram second=""
  run=$(run_dir 2>/dev/null) || return 0
  log=$run/client.log
  [[ -d $run && ! -L $run && -f $log && ! -L $log ]] || return 0
  # Only the log that this run of the unit wrote (client_exec's ID line). A
  # start that failed before it wrote one leaves the last window's log.
  [[ ${INVOCATION_ID:-} =~ ^[0-9a-f]{32}$ ]] || return 0
  {
    IFS= read -r _
    IFS= read -r second
  } <"$log" || true
  [[ $second == "$LANAI_CLIENT_ID $INVOCATION_ID" ]] || return 0
  reason=$(client_end_reason "$log" 2>/dev/null) || return 0
  [[ -n $reason ]] || return 0
  vram=$(video_memory) || vram=""
  # noclobber: never write through a link left at the temporary name.
  rm -f -- "$run/client-end.tmp"
  if ! (set -o noclobber && printf '%s\n' "$reason${vram:+ $vram}" >"$run/client-end.tmp") 2>/dev/null ||
    ! mv -fT -- "$run/client-end.tmp" "$run/client-end"; then
    echo "lanai: cannot record why the Windows window closed in $run" >&2
  fi
  command -v notify-send >/dev/null || return 0
  # shellcheck disable=SC2086  # vram is two numbers or empty
  timeout -k 0.5 2 notify-send --app-name=Lanai --icon=dialog-warning "The Windows window closed" \
    "$(client_graphics_words $vram)" >/dev/null 2>&1 || true
}

# Start lanai-client.service running lanai-client-exec <client>, outside
# Hyprland's cgroup, and return at once. The user manager's environment
# may lack the session's, so the display and XDG paths go along, taken
# literally (no $ expansion). PartOf= makes every stop of the VM unit stop
# the client too (even when ExecStop is killed at TimeoutStopSec), and
# unlike Requires= or BindsTo= it never starts the VM. session.slice, like
# the VM's: Omarchy has oomd kill in app.slice under memory pressure.
# ExecStopPost= runs lanai-client-end (client_ended) each time the unit
# stops; "-" keeps its result out of the unit's. systemd splits that value
# into words and can expand "$" in it, so only a path of plain characters
# gets the hook. With any other path the window still opens, and only the
# reason for a closed window is lost.
client_start() {
  local v
  local -a env=() hook=()
  for v in WAYLAND_DISPLAY XDG_RUNTIME_DIR XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_CACHE_HOME; do
    [[ -z ${!v:-} ]] || env+=("--setenv=$v=${!v}")
  done
  if [[ $LANAI_BIN =~ ^/[A-Za-z0-9._/@+:,~=-]*$ ]]; then
    hook=("--property=ExecStopPost=-$LANAI_BIN/lanai-client-end")
  else
    echo "lanai: $LANAI_BIN cannot go in a unit, so a closed Windows window gets no reason" >&2
  fi
  systemd-run --user --collect --quiet --unit="${LANAI_CLIENT_UNIT%.service}" \
    --description="Lanai Windows window" --property="PartOf=$LANAI_UNIT" "${hook[@]}" --slice=session.slice \
    --expand-environment=no "${env[@]}" -- "$LANAI_BIN/lanai-client-exec" "$1"
}

# --- the client build (spec 7, 26) ---

# fetch_verified <url> <dst> <sha256>: download <url> to <dst> over HTTPS
# only, unless a copy that matches the pin is already there. A mismatch
# deletes the file and fails. A stalled download (under 1 KiB/s for 60 s)
# fails, so it cannot hold build.lock forever.
fetch_verified() {
  local url=$1 dst=$2 sum=$3
  if [[ -f $dst ]] && verify_sha256 "$dst" "$sum" 2>/dev/null; then return 0; fi
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 20 --speed-limit 1024 --speed-time 60 \
    -o "$dst.part" "$url" || {
    rm -f -- "$dst.part"
    echo "lanai: could not download $url" >&2
    return 1
  }
  mv -f -- "$dst.part" "$dst" || return 1
  verify_sha256 "$dst" "$sum"
}

# Print each submodule folder (LG_SUBMODULES) of source tree <src> that is
# missing or holds no file. Prints nothing when all are populated. A
# symlink counts as missing: find does not follow a symlinked start.
submodules_missing() {
  local d
  for d in "${LG_SUBMODULES[@]}"; do
    [[ -d $1/$d && -n $(find "$1/$d" -type f -print -quit 2>/dev/null) ]] ||
      printf '%s\n' "$d"
  done
}

# Return 0 when cmake's configure output <log> lists USB audio among the
# enabled features (task 7 of the spike needs it).
usb_audio_enabled() {
  awk '/features have been enabled:/ { on = 1; next }
    /features have been disabled:/ { on = 0 }
    on && /^ \* ENABLE_USB_AUDIO,/ { found = 1 }
    END { exit !found }' "$1"
}

# Remove every client build but the pin's, once the guest's IDD is the
# pinned build (req 8: until then the old build keeps the window working).
builds_prune() {
  local d
  lg_same_build "$LG_BUILD" "$(guest_version_get)" || return 0
  for d in "$(client_builds)"/*; do
    [[ ! -e $d || ${d##*/} == "$LG_BUILD" ]] || rm -rf -- "$d"
  done
}

# build_step <name>: a no-op seam that build_client calls between its
# install steps (installing, installed, stamped, synced, swapped, committed,
# cleaned). Tests override it to stop the build there.
build_step() { :; }

# Build and install the pinned client (plan phase 5): fetch the source
# tarball into <cache>/lanai/downloads, verify its SHA-256 (which covers
# every submodule, spec 26), unpack it, check the submodule folders, apply
# Lanai's patches exactly (none is an error), build the client with
# -DENABLE_X11=no, fail if USB audio is off, and install
# into <data>/looking-glass/<build>/ through a .partial folder that holds
# the binary and both stamps, all synced to disk, before one atomic rename
# swaps it with the old build (spec requirement 4 of
# docs/plugin/client-auto-update/spec.md): a stop at any moment leaves the
# old build or the new one, complete. The installed binary must report the
# pinned build. The quick path removes a .partial left by a stop after the
# swap. Keeps other builds until the guest's IDD matches the pin. Build
# output goes to <state>/build-client.log, which each build starts empty.
# Every failure prints one line that says why and adds it to that log, so
# the log never shows an older build's output and always ends with the
# reason. Only when the log itself cannot be written does the reason go to
# stdout alone.
# Prints the client binary; on failure prints why. Does nothing when the
# pinned build is already installed with the current patches.
build_client() {
  local cache dl dest work src log part out patch_id
  dest=$(client_builds)/$LG_BUILD
  log=$(state_dir)/build-client.log
  mkdir -p -- "${log%/*}" 2>/dev/null || {
    echo "cannot create ${log%/*} for the build log"
    return 1
  }
  # No patches means a broken install: never stamp an unpatched client.
  if [[ -z $(patches_list) ]]; then
    : >"$log"
    build_fail "$log" "Lanai's Looking Glass patches are missing from $LANAI_PATCHES; reinstall Lanai"
    return 1
  fi
  patch_id=$(patches_id) || {
    : >"$log"
    build_fail "$log" "cannot read Lanai's Looking Glass patches in $LANAI_PATCHES"
    return 1
  }
  # The quick path: the installed binary has the current patches and
  # reports the pinned build.
  if build_patches_current "$patch_id" &&
    [[ $(client_version "$dest/bin/looking-glass-client" 2>/dev/null) == "$LG_BUILD" ]]; then
    printf '%s\n' "$LG_BUILD" >"$dest/build-stamp" || {
      : >"$log"
      build_fail "$log" "cannot write $dest/build-stamp"
      return 1
    }
    # A stop after the swap leaves the old build in .partial.
    rm -rf -- "$dest.partial"
    builds_prune
    printf '%s\n' "$dest/bin/looking-glass-client"
    return 0
  fi
  cache=${XDG_CACHE_HOME:-$HOME/.cache}/lanai
  dl=$cache/downloads/looking-glass-$LG_BUILD-source.tar.gz
  work=$cache/build-$LG_BUILD
  { : >"$log"; } 2>/dev/null || {
    echo "cannot write the build log $log"
    return 1
  }
  mkdir -p -- "${dl%/*}" 2>>"$log" || {
    build_fail "$log" "cannot create the download folder ${dl%/*}"
    return 1
  }
  if ! out=$(fetch_verified "$LG_SOURCE_URL" "$dl" "$LG_SOURCE_SHA" 2>&1); then
    build_fail "$log" "${out:-could not download the Looking Glass source}"
    return 1
  fi
  { rm -rf -- "$work" && mkdir -p -- "$work"; } 2>>"$log" || {
    build_fail "$log" "cannot create the work folder $work"
    return 1
  }
  # From here every failure removes the work folder.
  (
    trap 'rm -rf -- "$work"' EXIT
    tar -xzf "$dl" -C "$work" --no-same-owner 2>>"$log" || {
      build_fail "$log" "cannot unpack $dl"
      exit 1
    }
    src=$work/looking-glass-$LG_BUILD
    [[ -f $src/client/CMakeLists.txt ]] || {
      build_fail "$log" "the source tarball has no looking-glass-$LG_BUILD/client folder"
      exit 1
    }
    out=$(submodules_missing "$src")
    [[ -z $out ]] || {
      build_fail "$log" "the source tarball is missing submodule folders: ${out//$'\n'/, }"
      exit 1
    }
    patches_apply "$src" "$log" || exit 1
    cmake -S "$src/client" -B "$work/build" -DENABLE_X11=no >>"$log" 2>&1 || {
      build_fail "$log" "cmake could not configure the client; see $log"
      exit 1
    }
    usb_audio_enabled "$log" || {
      build_fail "$log" "cmake turned USB audio off (a build dependency is missing); see $log"
      exit 1
    }
    cmake --build "$work/build" -j "$(nproc)" >>"$log" 2>&1 || {
      build_fail "$log" "the client did not build; see $log"
      exit 1
    }
    part=$dest.partial
    rm -rf -- "$part"
    build_step installing
    cmake --install "$work/build" --prefix "$part" >>"$log" 2>&1 || {
      rm -rf -- "$part"
      build_fail "$log" "the client did not install; see $log"
      exit 1
    }
    out=$(client_version "$part/bin/looking-glass-client") || out="nothing"
    [[ $out == "$LG_BUILD" ]] || {
      rm -rf -- "$part"
      build_fail "$log" "the built client reports $out, not $LG_BUILD"
      exit 1
    }
    build_step installed
    # The stamps go in before the swap, so a reader never sees the new
    # binary without them.
    { printf '%s\n' "$LG_BUILD" >"$part/build-stamp" &&
      printf '%s\n' "$patch_id" >"$part/build-patches"; } 2>>"$log" || {
      rm -rf -- "$part"
      build_fail "$log" "cannot write the build stamps in $part"
      exit 1
    }
    build_step stamped
    # Every new file and folder is on disk before the swap.
    find "$part" -exec sync -- {} + 2>>"$log" || {
      rm -rf -- "$part"
      build_fail "$log" "cannot write the new client to disk in $part"
      exit 1
    }
    build_step synced
    # One rename swaps the old and new trees (renameat2 RENAME_EXCHANGE), so
    # the path names a complete build at every moment. A filesystem without
    # the exchange fails here and keeps the old client: no fallback.
    if [[ -e $dest ]]; then
      mv --exchange -T -- "$part" "$dest" 2>>"$log"
    else
      mv -T -- "$part" "$dest" 2>>"$log"
    fi || {
      rm -rf -- "$part"
      build_fail "$log" "cannot install into $dest"
      exit 1
    }
    build_step swapped
    # The swap is on disk only after this sync. Until then the old build in
    # .partial is the fallback, so a failed sync keeps it and fails.
    sync -- "${dest%/*}" 2>>"$log" || {
      build_fail "$log" "cannot write the swap to disk in ${dest%/*}"
      exit 1
    }
    build_step committed
    # After the exchange, .partial holds the old build.
    rm -rf -- "$part"
    build_step cleaned
  ) || return 1
  builds_prune
  printf '%s\n' "$dest/bin/looking-glass-client"
}

# --- host packages (spec 7) ---

# Print each package of LANAI_HOST_PACKAGES that is not installed, one per
# line. pacman -T (deptest) honours provides, so jq-git counts for jq and is
# never offered for replacement. When pacman fails otherwise, or exits 127
# with no output (bash's "command not found"), every package counts as
# missing.
host_packages_missing() {
  local out rc=0
  out=$(pacman -T -- "${LANAI_HOST_PACKAGES[@]}" 2>/dev/null) || rc=$?
  if ((rc == 0)); then
    return 0
  elif ((rc == 127)) && [[ -n $out ]]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' "${LANAI_HOST_PACKAGES[@]}"
  fi
}

# Print the one command that installs packages <pkg>..., exactly as
# lanai-setup-host runs it.
host_install_command() {
  printf '%s\n' "sudo pacman -S --needed $*"
}

# lanai-setup-host: in the terminal the panel opened, print the exact
# command for the missing packages, run it (sudo asks for the password
# there), and wait for Enter so the result stays readable. The one place
# Lanai runs sudo (CLAUDE.md); it refuses outside a terminal.
host_install() {
  local rc=0
  local -a pkgs
  if [[ ! -t 0 || ! -t 1 ]]; then
    echo "lanai-setup-host: runs only in a terminal; use setup in the Lanai panel" >&2
    return 1
  fi
  mapfile -t pkgs < <(host_packages_missing)
  if ((${#pkgs[@]} == 0)); then
    echo "The host packages Lanai needs are already installed."
    read -r -p "Press Enter to close this window. " _ || true
    return 0
  fi
  printf 'Lanai needs these host packages from the Arch repositories. It runs:\n\n  %s\n\n' \
    "$(host_install_command "${pkgs[@]}")"
  sudo pacman -S --needed "${pkgs[@]}" || rc=$?
  echo
  if ((rc == 0)); then
    echo "Done. Go back to the Lanai panel to continue setup."
  else
    echo "The install did not finish (exit $rc). Close this window and try again from the Lanai panel."
  fi
  read -r -p "Press Enter to close this window. " _ || true
  return "$rc"
}
