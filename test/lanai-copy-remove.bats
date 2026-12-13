#!/usr/bin/env bats
# Tests for bin/lanai-copy-remove: the stepwise removal of a test copy, its
# refusals and its wait for a busy disk. The lock test runs QEMU under TCG
# with -S, so it needs no KVM.

load helpers

setup() {
  isolate_home
  T=$BATS_TEST_TMPDIR
  # No pause: the tests cover the steps, not the pace.
  export LANAI_REMOVE_STEP_MIB=1 LANAI_REMOVE_PAUSE=0
}

teardown() {
  qemu_release
  stop_bg
}

# Build a test copy at <dir>: a 5 MiB data.img with data in its first and
# last MiB and a hole between, and the state files.
make_copy() {
  mkdir -p "$1"
  dd if=/dev/urandom of="$1/data.img" bs=1M count=1 status=none
  dd if=/dev/urandom of="$1/data.img" bs=1M count=1 seek=4 conv=notrunc status=none
  echo rom >"$1/windows.rom"
  echo vars >"$1/windows.vars"
  echo 02:4B:81:73:3C:96 >"$1/windows.mac"
  echo win11x64.iso >"$1/windows.base"
  echo 6.05 >"$1/windows.ver"
  : >"$1/windows.boot"
}

@test "lanai-copy-remove: wrong argument count prints usage" {
  run "$REPO/bin/lanai-copy-remove"
  assert_failure 2
  assert_output --partial "usage: lanai-copy-remove <dir>"
}

@test "lanai-copy-remove: removes a test copy and nothing beside it" {
  make_copy "$T/copy"
  make_copy "$T/copy2"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_success
  assert_output --partial "removed $T/copy"
  assert [ ! -e "$T/copy" ]
  assert [ -s "$T/copy2/data.img" ]
}

@test "lanai-copy-remove: finishes a run that stopped partway" {
  make_copy "$T/copy"
  truncate -s 2M "$T/copy/data.img"
  rm "$T/copy/windows.rom"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_success
  assert [ ! -e "$T/copy" ]
}

@test "lanai-copy-remove: refuses Lanai's storage location" {
  make_copy "$T/live"
  mkdir -p "$XDG_CONFIG_HOME/lanai"
  jq -n --arg d "$T/live" '{storage: $d}' >"$XDG_CONFIG_HOME/lanai/settings.json"
  run "$REPO/bin/lanai-copy-remove" "$T/live"
  assert_failure
  assert_output --partial "is Lanai's storage location"
  assert_equal "$(stat -c %s "$T/live/data.img")" 5242880
}

@test "lanai-copy-remove: refuses ~/.windows when storage points elsewhere" {
  make_copy "$HOME/.windows"
  make_copy "$T/live"
  mkdir -p "$XDG_CONFIG_HOME/lanai"
  jq -n --arg d "$T/live" '{storage: $d}' >"$XDG_CONFIG_HOME/lanai/settings.json"
  run "$REPO/bin/lanai-copy-remove" "$HOME/.windows"
  assert_failure
  assert_output --partial "is ~/.windows"
  assert_equal "$(stat -c %s "$HOME/.windows/data.img")" 5242880
}

@test "lanai-copy-remove: refuses when it cannot read the storage location" {
  make_copy "$T/copy"
  mkdir -p "$XDG_CONFIG_HOME/lanai"
  echo '{"storage": 7}' >"$XDG_CONFIG_HOME/lanai/settings.json"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_failure
  assert_output --partial "cannot read Lanai's storage location"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
}

@test "lanai-copy-remove: refuses a folder that holds another file, and keeps it all" {
  make_copy "$T/copy"
  echo mine >"$T/copy/.notes"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_failure
  assert_output --partial "holds '.notes'"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
  assert [ -e "$T/copy/.notes" ]
}

@test "lanai-copy-remove: refuses a symlink to a copy" {
  make_copy "$T/copy"
  ln -s "$T/copy" "$T/link"
  run "$REPO/bin/lanai-copy-remove" "$T/link"
  assert_failure
  assert_output --partial "a symlink is refused"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
}

@test "lanai-copy-remove: refuses while a VM holds the disk" {
  make_copy "$T/copy"
  qemu_hold "$T/copy/data.img"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_failure
  assert_output --partial 'Failed to get "write" lock'
  assert_output --partial "stop the VM that uses $T/copy, then try again"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
}

@test "lanai-copy-remove: removes the empty folder an interrupted run left" {
  mkdir "$T/copy"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_success
  assert [ ! -e "$T/copy" ]
}

@test "lanai-copy-remove: refuses an image that has a second name, and keeps both" {
  make_copy "$T/keep"
  make_copy "$T/copy"
  ln -f "$T/keep/data.img" "$T/copy/data.img"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_failure
  assert_output --partial "has a second name"
  assert_equal "$(stat -c %s "$T/keep/data.img")" 5242880
  assert [ -e "$T/copy/windows.rom" ]
}

@test "lanai-copy-remove: refuses a symlink given with trailing slashes" {
  make_copy "$T/copy"
  ln -s "$T/copy" "$T/link"
  run "$REPO/bin/lanai-copy-remove" "$T/link//"
  assert_failure
  assert_output --partial "a symlink is refused"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
}

@test "lanai-copy-remove: refuses a name that ends in a newline, and keeps its neighbour" {
  make_copy "$T/copy"
  make_copy "$T/copy"$'\n'
  run "$REPO/bin/lanai-copy-remove" "$T/copy"$'\n'
  assert_failure
  assert_output --partial "must not contain a newline"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
  assert_equal "$(stat -c %s "$T/copy"$'\n'/data.img)" 5242880
}

@test "lanai-copy-remove: refuses a file named like two known names, and keeps it all" {
  make_copy "$T/copy"
  echo mine >"$T/copy/data.img windows.base"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_failure
  assert_output --partial "nothing was removed"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
}

# Start a removal of $T/copy that the fake I/O pressure <avg10> holds after
# its first step, and wait until it says so. Sets RM_PID.
start_held() {
  mkdir -p "$LANAI_PROC/pressure"
  printf 'some avg10=%s avg60=1.00 avg300=1.00 total=1\nfull avg10=0.00 avg60=1.00 avg300=1.00 total=1\n' "$1" \
    >"$LANAI_PROC/pressure/io"
  "$REPO/bin/lanai-copy-remove" "$T/copy" >"$T/out" 2>&1 3>&- &
  RM_PID=$!
  BG_PIDS+=("$RM_PID")
  local i
  for ((i = 0; i < 100; i++)); do
    ! grep -q "the disk is busy; waiting" "$T/out" || return 0
    sleep 0.05
  done
  fail "the removal never waited: $(<"$T/out")"
}

# Let a held removal go on.
release_held() {
  printf 'some avg10=0.00 avg60=1.00 avg300=1.00 total=1\n' >"$LANAI_PROC/pressure/io"
}

@test "lanai-copy-remove: waits after a step while the disk is busy, then goes on" {
  make_copy "$T/copy"
  # Just above the limit, and a limit with a leading zero.
  export LANAI_REMOVE_PRESSURE=08
  start_held 8.50
  # The first step freed the last MiB; the busy disk holds the run there.
  assert_equal "$(stat -c %s "$T/copy/data.img")" 4194304
  sleep 0.3
  assert_equal "$(stat -c %s "$T/copy/data.img")" 4194304
  release_held
  wait "$RM_PID"
  assert [ ! -e "$T/copy" ]
}

@test "lanai-copy-remove: pressure at the limit does not hold the run" {
  make_copy "$T/copy"
  mkdir -p "$LANAI_PROC/pressure"
  printf 'some avg10=5.00 avg60=1.00 avg300=1.00 total=1\n' >"$LANAI_PROC/pressure/io"
  run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_success
  refute_output --partial "the disk is busy"
}

@test "lanai-copy-remove: refuses when the lock landed on another image" {
  make_copy "$T/copy"
  make_copy "$T/keep"
  # A qemu-io that opens another image, as a rename during the lock would cause.
  shim qemu-io "exec 9<>'$T/keep/data.img'; printf 'qemu-io> '; exec cat >/dev/null"
  PATH=$T/shims:$PATH run "$REPO/bin/lanai-copy-remove" "$T/copy"
  assert_failure
  assert_output --partial "changed while it was locked"
  assert_equal "$(stat -c %s "$T/copy/data.img")" 5242880
  assert_equal "$(stat -c %s "$T/keep/data.img")" 5242880
}

@test "lanai-copy-remove: a second name made during the run stops it at the next step" {
  make_copy "$T/copy"
  start_held 40.00
  ln "$T/copy/data.img" "$T/backup.img"
  release_held
  local rc=0
  wait "$RM_PID" || rc=$?
  assert_equal "$rc" 1
  assert grep -q "got a second name during the run" "$T/out"
  # Only the step before the link was taken.
  assert_equal "$(stat -c %s "$T/backup.img")" 4194304
  assert [ -e "$T/copy/windows.rom" ]
}

@test "lanai-copy-remove: a folder swapped for a symlink during the run does not redirect it" {
  make_copy "$T/copy"
  make_copy "$T/keep"
  start_held 40.00
  mv "$T/copy" "$T/moved"
  ln -s "$T/keep" "$T/copy"
  release_held
  local rc=0
  wait "$RM_PID" || rc=$?
  assert_equal "$rc" 1
  assert grep -q "was moved during the run" "$T/out"
  # The other install is whole; the copy that was named lost its files.
  assert_equal "$(stat -c %s "$T/keep/data.img")" 5242880
  assert [ -e "$T/keep/windows.rom" ]
  assert [ ! -e "$T/moved/data.img" ]
}
