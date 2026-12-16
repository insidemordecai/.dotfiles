#!/usr/bin/env bash
#
# Cross-platform update helper for macOS and Linux.
#
# This first stage detects the platform and installed package managers, then
# reports pending updates using read-only queries.
#
# Compatible with macOS Bash 3.2: no associative arrays, mapfile, ${var,,},
# flock, or GNU-only tools.

set -u -o pipefail

SCRIPT_VERSION="1.0.0"

QUIET=false
ONLY_RAW=""
SKIP_RAW=""

OS_KERNEL=""
DISTRO_ID=""
DISTRO_LIKE=""
OS_RELEASE_FILE="/etc/os-release"
BREW_CMD=""
AUR_CMD=""
MANAGERS=()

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

Inspect pending package updates for the package managers installed on this machine.

Options:
  --check            List pending updates using read-only queries.
  --only LIST        Only inspect the listed managers (comma-separated).
  --skip LIST        Skip the listed managers (comma-separated).
  --quiet, -q        Only print package manager output.
  --no-color         Disable colored output.
  --help, -h         Show this help and exit.
  --version          Show the script version and exit.

Managers:
  brew, apt, dnf, pacman, aur, flatpak

Examples:
  scripts/update.sh
  scripts/update.sh --check
  scripts/update.sh --only brew,flatpak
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
}

check_header() {
  section "$(manager_name "$1")"
}

print_check_output() {
  local output="$1"
  if [ -z "$output" ]; then
    info "  No updates found."
    return 0
  fi
  printf '%s\n' "$output"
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
}

main() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --check)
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

  detect_platform
  detect_managers
  show_detected
  run_checks
  exit 0
}

main "$@"
