#!/usr/bin/env bash
#
# Cross-platform update helper for macOS and Linux.
# Updates only the package managers that are actually installed.
#
# Compatible with macOS Bash 3.2: no associative arrays, mapfile, ${var,,},
# flock, or GNU-only tools.

set -u -o pipefail

SCRIPT_VERSION="1.0.0"

CHECK_ONLY=false
DRY_RUN=false
PLAN_ONLY=false
ASSUME_YES=false
QUIET=false
LOG_ENABLED=true
LOG_FILE=""
ONLY_RAW=""
SKIP_RAW=""

OS_KERNEL=""
DISTRO_ID=""
DISTRO_LIKE=""
OS_RELEASE_FILE="/etc/os-release"
BREW_CMD=""
AUR_CMD=""
MANAGERS=()
RESULT_NAMES=()
RESULT_STATUS=()
FAILED=0
NEEDS_SUDO=false
LOCK_FILE=""
LOCK_HELD=false
SUDO_KEEPALIVE_PID=""
LOG_DIR=""

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'
  C_DIM=$'\033[2m'
  C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
else
  C_RESET=""
  C_DIM=""
  C_BOLD=""
  C_RED=""
  C_GREEN=""
  C_YELLOW=""
  C_BLUE=""
fi

usage() {
  cat <<'EOF'
Usage: scripts/update.sh [options]

Update the package managers installed on this machine.
By default the script detects managers, prints the commands, and asks for confirmation.

Modes:
  --check            List pending updates using read-only queries. No changes.
  --dry-run, -n      Print the commands that would run. No changes.
  --yes, -y          Run unattended with noninteractive flags.

Update options:
  --only LIST        Only use the listed managers (comma-separated).
  --skip LIST        Skip the listed managers (comma-separated).

Output options:
  --log FILE         Write the session log to FILE.
  --no-log           Disable logging.
  --quiet, -q        Only print errors and the final summary.
  --no-color         Disable colored output.

Other:
  --help, -h         Show this help and exit.
  --version          Show the script version and exit.

Managers:
  brew, apt, dnf, pacman, aur, flatpak

Examples:
  scripts/update.sh
  scripts/update.sh --check
  scripts/update.sh --dry-run --only brew,flatpak
  scripts/update.sh --yes
  scripts/update.sh --skip aur
EOF
}

info() {
  if [ "$QUIET" = false ]; then
    printf '%s\n' "$*"
  fi
}

warn() {
  printf '%sWarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
}

error() {
  printf '%sError:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
}

die() {
  error "$*"
  exit 2
}

section() {
  if [ "$QUIET" = false ]; then
    printf '\n%s== %s ==%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"
  fi
}

log_msg() {
  if [ -n "$LOG_FILE" ]; then
    printf '%s\n' "$*" >>"$LOG_FILE"
  fi
}

log_init() {
  local explicit=false

  if [ "$LOG_ENABLED" = false ]; then
    return 0
  fi

  if [ -n "$LOG_FILE" ]; then
    explicit=true
  else
    if [ "$CHECK_ONLY" = true ] || [ "$DRY_RUN" = true ]; then
      return 0
    fi
    LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles"
    LOG_FILE="$LOG_DIR/update-$(date +%Y%m%d-%H%M%S).log"
  fi

  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || {
    warn "Could not create log directory; logging disabled."
    LOG_FILE=""
    LOG_ENABLED=false
    return 0
  }

  touch "$LOG_FILE" 2>/dev/null || {
    warn "Could not create log file $LOG_FILE; logging disabled."
    LOG_FILE=""
    LOG_ENABLED=false
    return 0
  }

  if [ "$explicit" = false ] && [ -n "$LOG_DIR" ]; then
    rotate_logs
  fi

  log_msg "== dotfiles update =="
  log_msg "started: $(date)"
  log_msg "version: $SCRIPT_VERSION"
  log_msg "platform: $OS_KERNEL $DISTRO_ID"
}

rotate_logs() {
  local count=0 file
  for file in "$LOG_DIR"/update-*.log; do
    [ -e "$file" ] || continue
    count=$((count + 1))
  done
  if [ "$count" -le 10 ]; then
    return 0
  fi
  ls -1t "$LOG_DIR"/update-*.log 2>/dev/null | tail -n +11 | while IFS= read -r file; do
    rm -f "$file"
  done
}

trim_commas() {
  local value="$1"
  value="${value#,}"
  value="${value%,}"
  printf '%s' "$value"
}

normalize_list() {
  # Lowercase, strip spaces, and collapse repeated commas.
  local value="$1"
  value="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  while [ "${value#,,}" != "$value" ]; do
    value="${value#,,}"
  done
  value="${value#,}"
  value="${value%,}"
  printf '%s' "$value"
}

list_contains() {
  local list="$1" needle="$2"
  case ",$list," in
    *",$needle,"*) return 0 ;;
  esac
  return 1
}

valid_manager() {
  case "$1" in
    brew|apt|dnf|pacman|aur|flatpak) return 0 ;;
  esac
  return 1
}

validate_manager_list() {
  local list="$1" flag="$2" old_ifs id
  old_ifs="$IFS"
  IFS=','
  for id in $list; do
    [ -n "$id" ] || continue
    valid_manager "$id" || {
      IFS="$old_ifs"
      die "Unknown manager '$id' in $flag."
    }
  done
  IFS="$old_ifs"
}

add_manager() {
  MANAGERS[${#MANAGERS[@]}]="$1"
}

manager_allowed() {
  local id="$1"
  if [ -n "$ONLY_RAW" ] && ! list_contains "$ONLY_RAW" "$id"; then
    return 1
  fi
  if [ -n "$SKIP_RAW" ] && list_contains "$SKIP_RAW" "$id"; then
    return 1
  fi
  return 0
}

manager_name() {
  case "$1" in
    brew) printf 'Homebrew' ;;
    apt) printf 'APT' ;;
    dnf) printf 'DNF' ;;
    pacman) printf 'pacman' ;;
    aur) printf 'AUR' ;;
    flatpak) printf 'Flatpak' ;;
    *) printf '%s' "$1" ;;
  esac
}

manager_requires_sudo() {
  case "$1" in
    apt|dnf|pacman) return 0 ;;
  esac
  return 1
}

detect_platform() {
  OS_KERNEL="$(uname -s)"
  if [ "${DOTFILES_UPDATE_TEST:-0}" = "1" ] && [ -n "${DOTFILES_UPDATE_TEST_OS:-}" ]; then
    OS_KERNEL="$DOTFILES_UPDATE_TEST_OS"
  fi
  if [ "${DOTFILES_UPDATE_TEST:-0}" = "1" ] && [ -n "${DOTFILES_UPDATE_TEST_OS_RELEASE:-}" ]; then
    OS_RELEASE_FILE="$DOTFILES_UPDATE_TEST_OS_RELEASE"
  fi

  case "$OS_KERNEL" in
    Darwin|Linux) ;;
    *) die "Unsupported operating system: $OS_KERNEL" ;;
  esac

  if [ "$OS_KERNEL" = "Linux" ] && [ -r "$OS_RELEASE_FILE" ]; then
    DISTRO_ID="$(awk -F= '/^ID=/{gsub(/\"/, "", $2); print $2; exit}' "$OS_RELEASE_FILE" | tr '[:upper:]' '[:lower:]')"
    DISTRO_LIKE="$(awk -F= '/^ID_LIKE=/{gsub(/\"/, "", $2); print $2; exit}' "$OS_RELEASE_FILE" | tr '[:upper:]' '[:lower:]')"
  fi
}

find_brew() {
  if command -v brew >/dev/null 2>&1; then
    BREW_CMD="brew"
  elif [ "${DOTFILES_UPDATE_TEST:-0}" = "1" ]; then
    # Never fall back to a real Homebrew install during tests.
    BREW_CMD=""
  elif [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
    BREW_CMD="/home/linuxbrew/.linuxbrew/bin/brew"
  elif [ -x /opt/homebrew/bin/brew ]; then
    BREW_CMD="/opt/homebrew/bin/brew"
  elif [ -x /usr/local/bin/brew ]; then
    BREW_CMD="/usr/local/bin/brew"
  else
    BREW_CMD=""
  fi
}

detect_native_manager() {
  case " $DISTRO_ID $DISTRO_LIKE " in
    *debian*|*ubuntu*|*mint*|*pop*)
      if command -v apt-get >/dev/null 2>&1; then printf 'apt'; return 0; fi
      ;;
    *fedora*|*rhel*|*centos*|*rocky*|*almalinux*)
      if command -v dnf >/dev/null 2>&1; then printf 'dnf'; return 0; fi
      ;;
    *arch*|*manjaro*|*endeavouros*)
      if command -v pacman >/dev/null 2>&1; then printf 'pacman'; return 0; fi
      ;;
  esac

  if command -v apt-get >/dev/null 2>&1; then printf 'apt'; return 0; fi
  if command -v dnf >/dev/null 2>&1; then printf 'dnf'; return 0; fi
  if command -v pacman >/dev/null 2>&1; then printf 'pacman'; return 0; fi
  return 1
}

detect_managers() {
  local native m found id old_ifs
  local filtered=()

  find_brew

  case "$OS_KERNEL" in
    Darwin)
      [ -n "$BREW_CMD" ] && add_manager brew
      ;;
    Linux)
      native="$(detect_native_manager || true)"
      [ -n "$native" ] && add_manager "$native"

      if command -v yay >/dev/null 2>&1; then
        AUR_CMD="yay"
      elif command -v paru >/dev/null 2>&1; then
        AUR_CMD="paru"
      fi
      if [ -n "$AUR_CMD" ] && [ "$native" = "pacman" ]; then
        add_manager aur
      fi

      [ -n "$BREW_CMD" ] && add_manager brew
      ;;
  esac

  if command -v flatpak >/dev/null 2>&1; then
    add_manager flatpak
  fi

  if [ "${#MANAGERS[@]}" -eq 0 ]; then
    die "No supported package manager was detected."
  fi

  if [ -n "$ONLY_RAW" ]; then
    old_ifs="$IFS"
    IFS=','
    for id in $ONLY_RAW; do
      [ -n "$id" ] || continue
      found=false
      for m in "${MANAGERS[@]}"; do
        if [ "$m" = "$id" ]; then
          found=true
          break
        fi
      done
      if [ "$found" = false ]; then
        IFS="$old_ifs"
        die "Manager '$id' was requested with --only but is not installed."
      fi
    done
    IFS="$old_ifs"
  fi

  for m in "${MANAGERS[@]}"; do
    if manager_allowed "$m"; then
      filtered[${#filtered[@]}]="$m"
    fi
  done
  if [ "${#filtered[@]}" -eq 0 ]; then
    die "No managers remain after applying --only/--skip."
  fi
  MANAGERS=("${filtered[@]}")

  for m in "${MANAGERS[@]}"; do
    if manager_requires_sudo "$m"; then
      NEEDS_SUDO=true
    fi
  done
}

check_header() {
  section "$(manager_name "$1")"
}

print_check_output() {
  local output="$1"
  if [ -z "$output" ]; then
    info "  No updates found."
    log_msg "  No updates found."
    return 0
  fi
  printf '%s\n' "$output"
  log_msg "$output"
}

check_brew() {
  local output
  check_header brew
  output="$(LC_ALL=C env HOMEBREW_NO_AUTO_UPDATE=1 "$BREW_CMD" outdated 2>&1 || true)"
  print_check_output "$output"
}

check_apt() {
  local output names
  check_header apt
  output="$(LC_ALL=C apt-get -s upgrade 2>&1 || true)"
  names="$(printf '%s\n' "$output" | awk '/^Inst /{print $2}')"
  print_check_output "$names"
}

check_dnf() {
  local output
  check_header dnf
  output="$(LC_ALL=C dnf -q check-update 2>&1 || true)"
  output="$(printf '%s\n' "$output" | grep -vE '^(Last metadata|Obsoleting|Security:|$)' || true)"
  print_check_output "$output"
}

check_pacman() {
  local output
  check_header pacman
  if command -v checkupdates >/dev/null 2>&1; then
    output="$(LC_ALL=C checkupdates 2>&1 || true)"
  else
    output="$(LC_ALL=C pacman -Qu 2>&1 || true)"
  fi
  print_check_output "$output"
}

check_flatpak() {
  local output
  check_header flatpak
  output="$(LC_ALL=C flatpak remote-ls --updates 2>&1 || true)"
  print_check_output "$output"
}

check_aur() {
  local output
  check_header aur
  output="$(LC_ALL=C "$AUR_CMD" -Qua 2>&1 || true)"
  print_check_output "$output"
}

run_checks() {
  local m
  for m in "${MANAGERS[@]}"; do
    case "$m" in
      brew) check_brew ;;
      apt) check_apt ;;
      dnf) check_dnf ;;
      pacman) check_pacman ;;
      aur) check_aur ;;
      flatpak) check_flatpak ;;
    esac
  done
}

run_cmd() {
  local label="$1"
  shift

  printf '%s  $ %s%s\n' "$C_DIM" "$*" "$C_RESET"
  log_msg "  \$ $*"

  if [ "$PLAN_ONLY" = true ] || [ "$DRY_RUN" = true ]; then
    return 0
  fi

  local rc=0
  if [ "$QUIET" = true ]; then
    if [ -n "$LOG_FILE" ]; then
      "$@" >>"$LOG_FILE" 2>&1 || rc=$?
    else
      "$@" >/dev/null 2>&1 || rc=$?
    fi
  elif [ -n "$LOG_FILE" ]; then
    "$@" 2>&1 | tee -a "$LOG_FILE"
    rc=${PIPESTATUS[0]}
  else
    "$@" || rc=$?
  fi

  if [ "$rc" -ne 0 ] && [ "$QUIET" = true ]; then
    error "$label failed (exit $rc)."
  fi
  return "$rc"
}

run_sudo_cmd() {
  local label="$1"
  shift
  if [ "$(id -u)" -eq 0 ]; then
    run_cmd "$label" "$@"
  else
    run_cmd "$label" sudo "$@"
  fi
}

update_brew() {
  local rc=0
  section "Homebrew"
  run_cmd "Homebrew update" env HOMEBREW_NO_AUTO_UPDATE=1 "$BREW_CMD" update || rc=$?
  run_cmd "Homebrew upgrade" env HOMEBREW_NO_AUTO_UPDATE=1 "$BREW_CMD" upgrade || rc=$?
  return "$rc"
}

update_apt() {
  local rc=0
  section "APT"
  run_sudo_cmd "APT update" env DEBIAN_FRONTEND=noninteractive apt-get update || rc=$?
  run_sudo_cmd "APT upgrade" env DEBIAN_FRONTEND=noninteractive apt-get -y \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold upgrade || rc=$?
  return "$rc"
}

update_dnf() {
  local rc=0
  section "DNF"
  run_sudo_cmd "DNF upgrade" dnf upgrade --refresh -y || rc=$?
  return "$rc"
}

update_pacman() {
  local rc=0
  section "pacman"
  run_sudo_cmd "pacman upgrade" pacman -Syu --noconfirm || rc=$?
  return "$rc"
}

update_aur() {
  local rc=0
  section "AUR ($AUR_CMD)"
  run_cmd "AUR upgrade" "$AUR_CMD" -Sua --noconfirm || rc=$?
  return "$rc"
}

update_flatpak() {
  local rc=0
  section "Flatpak"
  run_cmd "Flatpak update" flatpak update -y || rc=$?
  return "$rc"
}

add_result() {
  RESULT_NAMES[${#RESULT_NAMES[@]}]="$1"
  RESULT_STATUS[${#RESULT_STATUS[@]}]="$2"
}

reset_results() {
  RESULT_NAMES=()
  RESULT_STATUS=()
  FAILED=0
}

run_manager() {
  local id="$1" rc=0
  case "$id" in
    brew) update_brew || rc=$? ;;
    apt) update_apt || rc=$? ;;
    dnf) update_dnf || rc=$? ;;
    pacman) update_pacman || rc=$? ;;
    aur) update_aur || rc=$? ;;
    flatpak) update_flatpak || rc=$? ;;
  esac

  if [ "$PLAN_ONLY" = true ] || [ "$DRY_RUN" = true ]; then
    add_result "$id" "planned"
    return 0
  fi

  if [ "$rc" -eq 0 ]; then
    add_result "$id" "ok"
  else
    add_result "$id" "failed:$rc"
    FAILED=1
  fi
  return 0
}

stop_sudo_keepalive() {
  if [ -n "$SUDO_KEEPALIVE_PID" ]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    SUDO_KEEPALIVE_PID=""
  fi
}

acquire_lock() {
  local state_dir pid
  state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles"
  mkdir -p "$state_dir" 2>/dev/null || {
    warn "Could not create state directory; continuing without a lock."
    return 0
  }
  LOCK_FILE="$state_dir/update.lock"

  if ! (set -o noclobber; printf '%s\n' "$$" >"$LOCK_FILE") 2>/dev/null; then
    pid="$(cat "$LOCK_FILE" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      die "Another update is already running (PID $pid)."
    fi
    rm -f "$LOCK_FILE"
    if ! (set -o noclobber; printf '%s\n' "$$" >"$LOCK_FILE") 2>/dev/null; then
      die "Could not acquire lock $LOCK_FILE."
    fi
  fi
  LOCK_HELD=true
}

release_lock() {
  if [ "$LOCK_HELD" = true ] && [ -n "$LOCK_FILE" ]; then
    rm -f "$LOCK_FILE"
    LOCK_HELD=false
  fi
}

cleanup() {
  stop_sudo_keepalive
  release_lock
}

trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

preflight_sudo() {
  if [ "$NEEDS_SUDO" = false ]; then
    return 0
  fi

  if [ "$ASSUME_YES" = true ]; then
    if ! sudo -n true >/dev/null 2>&1; then
      die "sudo requires a password in unattended mode. Run 'sudo -v' first or omit --yes."
    fi
  else
    info "Requesting sudo access..."
    sudo -v || die "Could not obtain sudo access."
  fi

  (
    while kill -0 "$$" 2>/dev/null; do
      sudo -n true >/dev/null 2>&1 || exit 0
      sleep 50
    done
    exit 0
  ) &
  SUDO_KEEPALIVE_PID=$!
}

show_plan() {
  local m
  PLAN_ONLY=true
  for m in "${MANAGERS[@]}"; do
    run_manager "$m"
  done
  PLAN_ONLY=false
}

confirm_run() {
  local reply
  if [ "$ASSUME_YES" = true ]; then
    return 0
  fi
  if [ ! -t 0 ]; then
    die "No terminal is available for confirmation. Rerun with --yes for unattended mode."
  fi
  printf '\nProceed with updates? [y/N] '
  read -r reply
  case "$reply" in
    y|Y|yes|YES) return 0 ;;
    *) info "Aborted."; return 1 ;;
  esac
}

show_summary() {
  local i name status
  section "Summary"
  if [ "${#RESULT_NAMES[@]}" -eq 0 ]; then
    info "  Nothing to do."
  else
    i=0
    while [ "$i" -lt "${#RESULT_NAMES[@]}" ]; do
      name="$(manager_name "${RESULT_NAMES[$i]}")"
      status="${RESULT_STATUS[$i]}"
      case "$status" in
        ok)
          printf '  %-18s %s%s%s\n' "$name" "$C_GREEN" "ok" "$C_RESET"
          ;;
        planned)
          printf '  %-18s %s%s%s\n' "$name" "$C_DIM" "planned" "$C_RESET"
          ;;
        failed:*)
          printf '  %-18s %s%s (exit %s)%s\n' "$name" "$C_RED" "failed" "${status#failed:}" "$C_RESET"
          ;;
      esac
      i=$((i + 1))
    done
  fi
  if [ -n "$LOG_FILE" ]; then
    info "  Log: $LOG_FILE"
  fi
}

show_detected() {
  local names="" m
  section "Detected"
  info "  Platform: $OS_KERNEL${DISTRO_ID:+ ($DISTRO_ID)}"
  for m in "${MANAGERS[@]}"; do
    if [ -n "$names" ]; then
      names="$names, "
    fi
    names="$names$(manager_name "$m")"
  done
  info "  Managers: $names"
  log_msg "managers: $names"
}

main() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --check)
        CHECK_ONLY=true
        shift
        ;;
      --dry-run|-n)
        DRY_RUN=true
        shift
        ;;
      --yes|-y)
        ASSUME_YES=true
        shift
        ;;
      --only)
        [ "$#" -ge 2 ] || die "--only requires a value."
        ONLY_RAW="${ONLY_RAW},${2}"
        shift 2
        ;;
      --only=*)
        ONLY_RAW="${ONLY_RAW},${1#*=}"
        shift
        ;;
      --skip)
        [ "$#" -ge 2 ] || die "--skip requires a value."
        SKIP_RAW="${SKIP_RAW},${2}"
        shift 2
        ;;
      --skip=*)
        SKIP_RAW="${SKIP_RAW},${1#*=}"
        shift
        ;;
      --quiet|-q)
        QUIET=true
        shift
        ;;
      --log)
        [ "$#" -ge 2 ] || die "--log requires a path."
        LOG_FILE="$2"
        LOG_ENABLED=true
        shift 2
        ;;
      --log=*)
        LOG_FILE="${1#*=}"
        LOG_ENABLED=true
        shift
        ;;
      --no-log)
        LOG_ENABLED=false
        LOG_FILE=""
        shift
        ;;
      --no-color)
        C_RESET=""
        C_DIM=""
        C_BOLD=""
        C_RED=""
        C_GREEN=""
        C_YELLOW=""
        C_BLUE=""
        shift
        ;;
      --help|-h)
        usage
        exit 0
        ;;
      --version)
        printf '%s\n' "$SCRIPT_VERSION"
        exit 0
        ;;
      --)
        shift
        break
        ;;
      -*)
        die "Unknown option: $1"
        ;;
      *)
        die "Unexpected argument: $1"
        ;;
    esac
  done

  [ "$#" -eq 0 ] || die "Unexpected argument: $1"

  ONLY_RAW="$(normalize_list "$(trim_commas "$ONLY_RAW")")"
  SKIP_RAW="$(normalize_list "$(trim_commas "$SKIP_RAW")")"
  validate_manager_list "$ONLY_RAW" "--only"
  validate_manager_list "$SKIP_RAW" "--skip"

  if [ -n "$ONLY_RAW" ] && [ -n "$SKIP_RAW" ]; then
    local old_ifs id
    old_ifs="$IFS"
    IFS=','
    for id in $ONLY_RAW; do
      if [ -n "$id" ] && list_contains "$SKIP_RAW" "$id"; then
        IFS="$old_ifs"
        die "Manager '$id' cannot be in both --only and --skip."
      fi
    done
    IFS="$old_ifs"
  fi

  if [ "$CHECK_ONLY" = true ] && [ "$DRY_RUN" = true ]; then
    die "--check and --dry-run cannot be used together."
  fi
  if [ "$CHECK_ONLY" = true ] && [ "$ASSUME_YES" = true ]; then
    die "--check does not combine with --yes."
  fi
  if [ "$DRY_RUN" = true ] && [ "$ASSUME_YES" = true ]; then
    die "--dry-run does not combine with --yes."
  fi

  if [ "$(id -u)" -eq 0 ]; then
    die "Run this script as a normal user; it will call sudo when needed."
  fi

  detect_platform
  detect_managers
  log_init
  show_detected

  if [ "$CHECK_ONLY" = true ]; then
    run_checks
    exit 0
  fi

  if [ "$DRY_RUN" = true ]; then
    section "Plan"
    show_plan
    show_summary
    exit 0
  fi

  if [ "$QUIET" = false ] && [ "$ASSUME_YES" = false ]; then
    section "Plan"
    show_plan
    reset_results
  fi

  confirm_run || exit 0

  acquire_lock
  preflight_sudo

  local m
  for m in "${MANAGERS[@]}"; do
    run_manager "$m"
  done

  show_summary
  log_msg "finished: $(date)"

  if [ "$FAILED" -ne 0 ]; then
    exit 1
  fi
  exit 0
}

main "$@"
