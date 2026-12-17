#!/usr/bin/env bash
#
# Black-box smoke tests for scripts/update.sh.
#
# Each test builds a throwaway sandbox with fake package managers and a
# restricted PATH, so the real system is never touched. The fake commands
# append to $CALL_LOG, and assertions inspect that log plus the script output.

set -u

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UPDATE="$REPO_ROOT/scripts/update.sh"

TEST_COUNT=0
FAIL_COUNT=0
SANDBOX=""

ok() {
  TEST_COUNT=$((TEST_COUNT + 1))
  printf 'ok %d - %s\n' "$TEST_COUNT" "$1"
}

not_ok() {
  TEST_COUNT=$((TEST_COUNT + 1))
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'not ok %d - %s\n' "$TEST_COUNT" "$1"
  if [ -n "${2:-}" ]; then
    printf '# %s\n' "$2"
  fi
}

assert_equal() {
  # expected actual name
  if [ "$1" = "$2" ]; then
    ok "$3"
  else
    not_ok "$3" "expected [$1], got [$2]"
  fi
}

assert_contains() {
  # haystack needle name
  case "$1" in
    *"$2"*) ok "$3" ;;
    *) not_ok "$3" "missing [$2] in: $1" ;;
  esac
}

assert_not_contains() {
  # haystack needle name
  case "$1" in
    *"$2"*) not_ok "$3" "unexpected [$2] in: $1" ;;
    *) ok "$3" ;;
  esac
}

assert_file_empty() {
  # path name
  if [ -s "$1" ]; then
    not_ok "$2" "expected no calls, found: $(cat "$1")"
  else
    ok "$2"
  fi
}

make_system_bin() {
  local name src
  for name in bash sh uname awk tr id date dirname mkdir touch ls tail rm kill sleep cat env tee grep; do
    src="$(command -v "$name" 2>/dev/null || true)"
    if [ -n "$src" ]; then
      ln -s "$src" "$SYS_BIN/$name"
    fi
  done
}

make_sudo() {
  cat >"$FAKE_BIN/sudo" <<'STUB'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$CALL_LOG"
case "$1" in
  -n|-v) exit 0 ;;
esac
exec "$@"
STUB
  chmod +x "$FAKE_BIN/sudo"
}

make_fake() {
  local name
  for name in "$@"; do
    cat >"$FAKE_BIN/$name" <<'STUB'
#!/bin/sh
printf '%s %s\n' "${0##*/}" "$*" >> "$CALL_LOG"

name="${0##*/}"
if [ -n "${FAIL_CMD:-}" ] && [ "$name" = "$FAIL_CMD" ] && [ -n "${FAIL_MATCH:-}" ]; then
  case " $* " in
    *"$FAIL_MATCH"*) exit "${FAIL_RC:-1}" ;;
  esac
fi

case "$name" in
  brew)
    if [ "$1" = "outdated" ]; then
      printf 'git 1.0 -> 2.0\n'
    fi
    ;;
  apt-get)
    case " $* " in
      *" -s "*) printf 'Inst libc6 [1] (2 Debian:stable [arm64])\n' ;;
    esac
    ;;
  flatpak)
    case " $* " in
      *" remote-ls "*) printf 'org.example.App\n' ;;
    esac
    ;;
  pacman)
    case " $* " in
      *" -Qu "*) printf 'linux 6.0 -> 6.1\n' ;;
    esac
    ;;
  yay|paru)
    case " $* " in
      *" -Qua "*) printf 'aur-pkg 1 -> 2\n' ;;
    esac
    ;;
esac
exit 0
STUB
    chmod +x "$FAKE_BIN/$name"
  done
}

new_sandbox() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/update-smoke.XXXXXX")" || exit 1
  FAKE_BIN="$SANDBOX/bin"
  SYS_BIN="$SANDBOX/sys"
  HOME_DIR="$SANDBOX/home"
  STATE_DIR="$SANDBOX/state"
  CALL_LOG="$SANDBOX/calls"
  OS_RELEASE="$SANDBOX/os-release"

  mkdir -p "$FAKE_BIN" "$SYS_BIN" "$HOME_DIR" "$STATE_DIR"
  : >"$CALL_LOG"
  printf 'ID=debian\nID_LIKE=debian\n' >"$OS_RELEASE"

  TEST_OS="Linux"
  TEST_OS_RELEASE="$OS_RELEASE"

  make_system_bin
  make_sudo
}

end_sandbox() {
  if [ -n "$SANDBOX" ]; then
    rm -rf "$SANDBOX"
    SANDBOX=""
  fi
}

trap end_sandbox EXIT
trap 'end_sandbox; exit 130' INT TERM

run_update() {
  DOTFILES_UPDATE_TEST=1 \
  DOTFILES_UPDATE_TEST_OS="$TEST_OS" \
  DOTFILES_UPDATE_TEST_OS_RELEASE="$TEST_OS_RELEASE" \
  PATH="$FAKE_BIN:$SYS_BIN" \
  HOME="$HOME_DIR" \
  XDG_STATE_HOME="$STATE_DIR" \
  CALL_LOG="$CALL_LOG" \
  FAIL_CMD="${FAIL_CMD:-}" \
  FAIL_MATCH="${FAIL_MATCH:-}" \
  FAIL_RC="${FAIL_RC:-1}" \
  "$UPDATE" "$@"
}

# --- CLI basics ---------------------------------------------------------------

new_sandbox
out="$(run_update --help 2>&1)"
rc=$?
assert_equal 0 "$rc" "--help exits 0"
assert_contains "$out" "Usage:" "--help prints usage"
assert_contains "$out" "--dry-run" "--help documents --dry-run"
end_sandbox

new_sandbox
out="$(run_update --version 2>&1)"
rc=$?
assert_equal 0 "$rc" "--version exits 0"
assert_contains "$out" "1.0.0" "--version prints a version"
end_sandbox

new_sandbox
out="$(run_update --bogus 2>&1)"
rc=$?
assert_equal 2 "$rc" "unknown option exits 2"
assert_contains "$out" "Unknown option" "unknown option reports the flag"
end_sandbox

new_sandbox
out="$(run_update --check --dry-run 2>&1)"
rc=$?
assert_equal 2 "$rc" "conflicting modes exit 2"
assert_contains "$out" "cannot be used together" "conflicting modes explain the conflict"
end_sandbox

new_sandbox
out="$(run_update --check --clean 2>&1)"
rc=$?
assert_equal 2 "$rc" "--check with --clean exits 2"
assert_contains "$out" "does not combine with --clean" "--check/--clean reports the conflict"
end_sandbox

# --- detection ----------------------------------------------------------------

new_sandbox
TEST_OS="FreeBSD"
out="$(run_update --dry-run 2>&1)"
rc=$?
assert_equal 2 "$rc" "unsupported OS exits 2"
assert_contains "$out" "Unsupported operating system" "unsupported OS is named"
end_sandbox

new_sandbox
TEST_OS="Darwin"
out="$(run_update --dry-run 2>&1)"
rc=$?
assert_equal 2 "$rc" "no managers exits 2"
assert_contains "$out" "No supported package manager" "missing managers are reported"
end_sandbox

new_sandbox
TEST_OS="Darwin"
make_fake brew
out="$(run_update --check 2>&1)"
rc=$?
assert_equal 0 "$rc" "macOS --check exits 0"
assert_contains "$out" "Homebrew" "macOS detects Homebrew"
assert_contains "$out" "== Homebrew ==" "--check keeps top-level manager headings"
assert_contains "$out" "git 1.0 -> 2.0" "Homebrew check lists updates"
assert_contains "$(cat "$CALL_LOG")" "brew outdated" "--check runs brew outdated"
assert_not_contains "$(cat "$CALL_LOG")" "sudo" "--check does not use sudo"
end_sandbox

new_sandbox
make_fake apt-get
out="$(run_update --check 2>&1)"
rc=$?
assert_equal 0 "$rc" "Debian --check exits 0"
assert_contains "$out" "APT" "Debian detects APT"
assert_contains "$out" "libc6" "APT check lists package names"
assert_contains "$(cat "$CALL_LOG")" "apt-get -s upgrade" "--check uses apt-get simulate"
assert_not_contains "$(cat "$CALL_LOG")" "sudo" "--check does not use sudo"
end_sandbox

new_sandbox
printf 'ID="debian"\nID_LIKE="ubuntu debian"\n' >"$OS_RELEASE"
make_fake apt-get
out="$(run_update --check 2>&1)"
rc=$?
assert_equal 0 "$rc" "quoted Debian os-release exits 0"
assert_contains "$out" "APT" "quoted os-release detects APT"
assert_contains "$out" "libc6" "quoted os-release runs the APT check"
end_sandbox

new_sandbox
printf 'ID=debian\r\nID_LIKE=debian\r\n' >"$OS_RELEASE"
make_fake apt-get
out="$(run_update --check 2>&1)"
rc=$?
assert_equal 0 "$rc" "CRLF Debian os-release exits 0"
assert_contains "$out" "APT" "CRLF os-release detects APT"
end_sandbox

new_sandbox
printf 'ID=debian' >"$OS_RELEASE"
make_fake apt-get
out="$(run_update --check 2>&1)"
rc=$?
assert_equal 0 "$rc" "os-release without trailing newline exits 0"
assert_contains "$out" "APT" "os-release without trailing newline detects APT"
end_sandbox

new_sandbox
printf 'ID=arch\nID_LIKE=arch\n' >"$OS_RELEASE"
make_fake pacman yay flatpak
out="$(run_update --yes --clean 2>&1)"
rc=$?
calls="$(cat "$CALL_LOG")"
assert_equal 0 "$rc" "Arch --yes --clean exits 0"
assert_contains "$out" "AUR (yay)" "Arch detects AUR via yay"
assert_contains "$calls" "pacman -Syu --noconfirm" "pacman upgrades"
assert_contains "$calls" "pacman -Sc --noconfirm" "--clean cleans pacman cache"
assert_contains "$calls" "yay -Sua --noconfirm" "AUR upgrades via yay"
assert_contains "$calls" "yay -Sc --noconfirm" "--clean cleans AUR cache"
assert_contains "$calls" "flatpak update -y" "Flatpak updates"
assert_not_contains "$calls" "apt-get" "Arch does not call APT"
end_sandbox

# --- dry-run and filtering ----------------------------------------------------

new_sandbox
TEST_OS="Darwin"
make_fake brew
out="$(run_update --dry-run 2>&1)"
rc=$?
assert_equal 0 "$rc" "--dry-run exits 0"
assert_contains "$out" "== Plan ==" "--dry-run prints the Plan heading"
assert_contains "$out" "  -- Homebrew --" "--dry-run nests manager headings"
assert_contains "$out" '    $ env HOMEBREW_NO_AUTO_UPDATE=1 brew update' "--dry-run indents planned commands"
assert_contains "$out" "brew update" "--dry-run prints commands"
assert_contains "$out" "planned" "--dry-run summary says planned"
assert_file_empty "$CALL_LOG" "--dry-run executes nothing"
end_sandbox

new_sandbox
TEST_OS="Darwin"
make_fake brew
out="$(run_update --dry-run --clean 2>&1)"
rc=$?
assert_equal 0 "$rc" "dry-run --clean exits 0"
assert_contains "$out" "brew cleanup" "dry-run --clean plans cleanup"
assert_contains "$out" "brew autoremove" "dry-run --clean plans autoremove"
assert_file_empty "$CALL_LOG" "dry-run --clean executes nothing"
end_sandbox

new_sandbox
make_fake apt-get flatpak
out="$(run_update --yes --only flatpak 2>&1)"
rc=$?
calls="$(cat "$CALL_LOG")"
assert_equal 0 "$rc" "--only flatpak exits 0"
assert_contains "$calls" "flatpak update -y" "--only runs the requested manager"
assert_not_contains "$calls" "apt-get" "--only skips other managers"
end_sandbox

new_sandbox
make_fake apt-get flatpak
out="$(run_update --yes --skip flatpak 2>&1)"
rc=$?
calls="$(cat "$CALL_LOG")"
assert_equal 0 "$rc" "--skip flatpak exits 0"
assert_contains "$calls" "apt-get update" "--skip keeps other managers"
assert_not_contains "$calls" "flatpak" "--skip omits the manager"
end_sandbox

new_sandbox
TEST_OS="Darwin"
make_fake brew
out="$(run_update --dry-run --only apt 2>&1)"
rc=$?
assert_equal 2 "$rc" "--only with a missing manager exits 2"
assert_contains "$out" "not installed" "--only reports the missing manager"
end_sandbox

# --- execution and failure handling ------------------------------------------

new_sandbox
TEST_OS="Darwin"
make_fake brew
out="$(run_update --yes 2>&1)"
rc=$?
calls="$(cat "$CALL_LOG")"
assert_equal 0 "$rc" "macOS --yes exits 0"
assert_contains "$calls" "brew update" "--yes runs brew update"
assert_contains "$calls" "brew upgrade" "--yes runs brew upgrade"
assert_contains "$out" "== Homebrew ==" "--yes keeps top-level manager headings"
assert_not_contains "$out" "  -- Homebrew --" "--yes does not nest manager headings"
assert_contains "$out" "ok" "--yes summary reports success"
end_sandbox

new_sandbox
make_fake apt-get flatpak
out="$(run_update --yes 2>&1)"
rc=$?
calls="$(cat "$CALL_LOG")"
assert_equal 0 "$rc" "Debian --yes exits 0"
assert_contains "$calls" "sudo -n true" "--yes preflights sudo noninteractively"
assert_contains "$calls" "apt-get update" "--yes runs apt-get update"
assert_contains "$calls" "--force-confold upgrade" "--yes runs a noninteractive upgrade"
assert_contains "$calls" "flatpak update -y" "--yes also updates Flatpak"
end_sandbox

new_sandbox
make_fake apt-get flatpak
out="$(FAIL_CMD=apt-get FAIL_MATCH="--force-confold upgrade" FAIL_RC=7 run_update --yes 2>&1)"
rc=$?
calls="$(cat "$CALL_LOG")"
assert_equal 1 "$rc" "a failed manager makes the run exit 1"
assert_contains "$out" "failed (exit 7)" "failure summary includes the exit code"
assert_contains "$calls" "flatpak update -y" "later managers still run after a failure"
end_sandbox

new_sandbox
TEST_OS="Darwin"
make_fake brew
out="$(run_update </dev/null 2>&1)"
rc=$?
assert_equal 2 "$rc" "no TTY without --yes exits 2"
assert_contains "$out" "No terminal is available" "no-TTY error explains --yes"
end_sandbox

new_sandbox
TEST_OS="Darwin"
make_fake brew
mkdir -p "$STATE_DIR/dotfiles"
sleep 30 &
sleeper=$!
printf '%s\n' "$sleeper" >"$STATE_DIR/dotfiles/update.lock"
out="$(run_update --yes 2>&1)"
rc=$?
kill "$sleeper" 2>/dev/null || true
wait "$sleeper" 2>/dev/null || true
assert_equal 2 "$rc" "lock contention exits 2"
assert_contains "$out" "Another update is already running" "lock error names the running PID"
end_sandbox

# --- logging ------------------------------------------------------------------

new_sandbox
TEST_OS="Darwin"
make_fake brew
logfile="$SANDBOX/session.log"
run_update --yes --log "$logfile" >/dev/null 2>&1
rc=$?
assert_equal 0 "$rc" "--log run exits 0"
if [ -s "$logfile" ]; then
  ok "--log writes a session log"
  assert_contains "$(cat "$logfile")" "brew update" "--log records commands"
else
  not_ok "--log writes a session log"
fi
end_sandbox

new_sandbox
TEST_OS="Darwin"
make_fake brew
run_update --yes --no-log >/dev/null 2>&1
rc=$?
assert_equal 0 "$rc" "--no-log run exits 0"
log_count="$(find "$STATE_DIR" -name '*.log' 2>/dev/null | wc -l | tr -d ' ')"
assert_equal 0 "$log_count" "--no-log writes no log file"
end_sandbox

# --- static analysis ----------------------------------------------------------

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck_output="$(shellcheck -x "$UPDATE" "$0" 2>&1)"; then
    ok "shellcheck passes"
  else
    not_ok "shellcheck passes" "$shellcheck_output"
  fi
else
  printf '# skip - shellcheck is not installed\n'
fi

# --- result -------------------------------------------------------------------

printf '\n%d tests, %d failures\n' "$TEST_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi
exit 0
