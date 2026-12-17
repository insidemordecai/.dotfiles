# Updating packages

`scripts/update.sh` updates the package managers installed on the machine.
It detects macOS or Linux, reads `/etc/os-release` on Linux to identify the distribution, works out which managers are present, prints a plan, and asks for confirmation before changing anything.
The `upall` alias points at the same script, so `upall`, `upall --check`, and `upall --yes` behave exactly like the script with those flags.

## Quick start

```sh
cd ~/.dotfiles
./scripts/update.sh
```

Useful first runs:

```sh
./scripts/update.sh --check          # list pending updates, read-only
./scripts/update.sh --dry-run        # print the exact commands
./scripts/update.sh --yes            # unattended
./scripts/update.sh --yes --clean    # unattended plus cleanup
```

## Reading the plan

Before changing anything, the script prints the exact commands under one `Plan` heading.
Manager headings are nested under it:

```text
== Plan ==
  -- Homebrew --
    $ env HOMEBREW_NO_AUTO_UPDATE=1 brew update
    $ env HOMEBREW_NO_AUTO_UPDATE=1 brew upgrade

  -- APT --
    $ sudo apt-get update
    $ sudo apt-get -y ... upgrade

== Summary ==
  Homebrew           planned
  APT                planned
```

`--dry-run` prints the same nested plan and exits without running it.
During an interactive run the plan is followed by a confirmation prompt; after confirmation the real run prints top-level manager headings (`== Homebrew ==`, `== APT ==`) alongside live command output.
`--check` and `--yes` do not print a plan.

## Modes

| Mode | Changes the system | Prompts | Typical use |
| --- | --- | --- | --- |
| default | yes, after confirmation | yes | normal interactive run |
| `--check` | no | no | see what is outdated |
| `--dry-run` | no | no | review the exact commands |
| `--yes` | yes | no, with caveats | cron, scripts, remote sessions |

The modes are mutually exclusive.
Combining `--check` with `--dry-run`, `--yes`, or `--clean` exits `2` with an explanation.
`--check` and `--dry-run` never request sudo.

## Distro detection

On Linux the script reads `ID` and `ID_LIKE` from `/etc/os-release` directly in Bash, with no `awk`.
Quoted values, CRLF line endings, and a missing final newline are handled without warnings.

Recognized families:

| Family | `ID` / `ID_LIKE` examples | Native manager |
| --- | --- | --- |
| Debian | `debian`, `ubuntu`, `linuxmint`, `pop`, `raspbian`, `kali` | `apt-get` |
| Fedora/RHEL | `fedora`, `rhel`, `centos`, `rocky`, `almalinux` | `dnf` |
| Arch | `arch`, `manjaro`, `endeavouros` | `pacman` |

If the distribution is unrecognized, or its expected native manager is not installed, the script falls back to whichever native manager is available, checking `apt-get`, then `dnf`, then `pacman`.
Homebrew and Flatpak are detected by looking for their commands, regardless of distribution.

## Managers

| Manager | Detected when | Check | Update | `--clean` |
| --- | --- | --- | --- | --- |
| Homebrew | `brew` is on `PATH` or in a standard Linuxbrew location | `brew outdated` | `brew update` then `brew upgrade` | `brew cleanup`, `brew autoremove` when supported |
| APT | Debian-family distro or `apt-get` present | `apt-get -s upgrade` | `apt-get update` then a noninteractive upgrade | `apt-get autoremove`, `apt-get autoclean` |
| DNF | Fedora-family distro or `dnf` present | `dnf -q check-update` | `dnf upgrade --refresh -y` | `dnf autoremove -y`, `dnf clean all` |
| pacman | Arch-family distro or `pacman` present | `checkupdates` or `pacman -Qu` | `pacman -Syu --noconfirm` | `pacman -Sc --noconfirm` |
| AUR | pacman plus `yay` or `paru` | `yay -Qua` / `paru -Qua` | `yay -Sua --noconfirm` / `paru -Sua --noconfirm` | `yay -Sc --noconfirm` / `paru -Sc --noconfirm` |
| Flatpak | `flatpak` present | `flatpak remote-ls --updates` | `flatpak update -y` | `flatpak uninstall --unused -y` |

Notes:

- AUR is only used on Arch-family systems, and only when `yay` or `paru` is installed.
- Homebrew is used on macOS, and on Linux when Linuxbrew is installed.
- The script never adds, removes, or switches package repositories.
- Kernel, firmware, and other updates that need a restart are installed but not acted on; reboot at your discretion.
- Cleanup commands only run when `--clean` is passed.

## Options

| Option | Effect |
| --- | --- |
| `--check` | Read-only pending-update report. |
| `--dry-run`, `-n` | Print commands without running them. |
| `--yes`, `-y` | Run without asking, using noninteractive flags. |
| `--clean` | Remove unused packages and cached files after updating. |
| `--only LIST` | Use only the listed managers. |
| `--skip LIST` | Skip the listed managers. |
| `--log FILE` | Write the session log to `FILE`. |
| `--no-log` | Disable logging. |
| `--quiet`, `-q` | Print only errors and the final summary. |
| `--no-color` | Disable colored output. |
| `--allow-root` | Permit running as root; AUR is skipped. |
| `--help`, `-h` | Show usage. |
| `--version` | Print the script version. |

`LIST` is comma-separated.
Names are lowercased and surrounding spaces are ignored, so `--only 'Brew, Flatpak'` works.
`--only` fails with exit `2` if a requested manager is not installed.
The same manager cannot appear in both `--only` and `--skip`.

## Unattended and scheduled runs

The intended unattended flow is:

1. `--check` to see whether anything is pending.
2. `--dry-run` to review the commands.
3. `--yes` to apply them.

`--yes` preflights `sudo -n`.
If a password is required, the script exits `2` and tells you to run `sudo -v` first instead of hanging.
A run without a terminal and without `--yes` also exits `2`.

Example weekly cron entry:

```cron
PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin
30 4 * * 1 $HOME/.dotfiles/scripts/update.sh --yes --no-color --log $HOME/.local/state/dotfiles/cron.log
```

Adjust `PATH` for the machine; the example covers Homebrew on Apple Silicon plus standard Linux locations.

On Debian, the user running the job needs passwordless sudo for `apt-get`, or a still-valid sudo timestamp.
Scheduled runs fail immediately rather than prompting when neither is available.
Use `--allow-root` only for a deliberately root-run system job; AUR updates are skipped as root because AUR helpers should not run as root.

Zero-touch is not guaranteed in two places:

- Homebrew casks can still trigger a macOS password prompt.
- AUR helpers can still show PKGBUILD review prompts depending on their configuration.
  Configure `yay`/`paru` for noninteractive use, or pass `--skip aur`.
- `brew update` fails if another Homebrew process already holds its lock.
  Wait for it to finish and rerun.

Everything else runs with noninteractive flags.

## Logging, locking, and summary

By default each real update writes a log to `${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/update-YYYYmmdd-HHMMSS.log`.
The ten newest logs are kept.
`--log FILE` chooses a path, and `--no-log` disables logging.
`--check` and `--dry-run` do not create logs unless `--log` is explicit.

A lock file in the same state directory prevents two runs from overlapping.
A second invocation exits `2` and names the PID that owns the lock.

The final summary lists every manager as `ok`, `planned`, or `failed (exit N)`.
The script keeps going after a failure, then exits `1` if any manager failed.

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | Every selected manager succeeded, or a read-only/dry run completed. |
| `1` | At least one manager failed. The summary names it. |
| `2` | Usage error, unsupported platform, no managers found, no terminal for confirmation, or sudo unavailable in unattended mode. |

## Safety and limits

- The script updates existing managers only; it does not install software or change repositories.
- It refuses to run as root unless `--allow-root` is passed.
- Interactive confirmation is the default, and a missing terminal never hangs the script.
- It does not run macOS `softwareupdate`, Snap, Nix, pipx, npm, Cargo, Rustup, `gh` extensions, Neovim plugins, or tmux plugins.
- It does not run `git pull` or restow the dotfiles.
- It does not retry failed downloads; package managers keep their own error output in the log.
- Distribution-specific output is not parsed beyond the check commands listed above.

## Testing the updater

The smoke tests are black-box CLI tests.
They run the real script, but isolate it from the host by building a temporary sandbox with fake package managers and a restricted `PATH`.
No real package manager or sudo command runs during the suite.

Run everything with:

```sh
./tests/update-smoke.sh
```

That command also runs shellcheck on `scripts/update.sh` and the test harness when shellcheck is installed, and prints a `skip` line when it is not.
To run shellcheck directly:

```sh
shellcheck -x scripts/update.sh tests/update-smoke.sh
```

### How the tests work

For each case the harness:

1. Creates a temporary directory with `bin/`, `sys/`, a fake `HOME`, and a fake `XDG_STATE_HOME`.
2. Symlinks only the system utilities the script needs into `sys/`, so host package managers cannot leak into detection.
3. Writes fake executables into `bin/` for the managers under test.
4. Runs `scripts/update.sh` with `DOTFILES_UPDATE_TEST=1` and explicit platform overrides.
5. Asserts on exit codes, output, and a `$CALL_LOG` written by every fake command.

Because detection is based on `command -v` and `/etc/os-release`, adding `bin/apt-get` makes the script see APT, and omitting `bin/brew` makes it see no Homebrew.
The fakes can also fail on demand: the failure-isolation test makes the APT upgrade exit `7` and checks that Flatpak still runs and the final exit code is `1`.

The suite covers:

- `--help`, `--version`, unknown options, conflicting modes, and `--check` with `--clean`.
- Unsupported OS, no detected managers, missing `--only` manager.
- macOS Homebrew, Debian APT, Arch pacman plus yay, and Flatpak detection.
- Quoted, CRLF, and newline-less `os-release` files, plus nested plan output.
- `--check` using only read-only queries and never sudo.
- `--dry-run` and `--dry-run --clean` executing zero commands.
- `--only` and `--skip` filtering.
- `--yes` execution, sudo preflight, failure isolation, and exit codes.
- No-TTY refusal, lock contention, `--log`, and `--no-log`.

### Test caveats

- The harness assumes a non-root user, because the script refuses root without `--allow-root`.
- It needs the usual POSIX tools, including `mktemp`, `find`, and symlink support.
  It is intended for macOS and normal Linux developer machines, not minimal containers.
- It does not test real package-manager behavior, network failures, real sudo prompts, or distro-specific output.
- Test-only variables (`DOTFILES_UPDATE_TEST`, `DOTFILES_UPDATE_TEST_OS`, `DOTFILES_UPDATE_TEST_OS_RELEASE`) exist for the harness.
  Do not set them for normal use.

Before trusting a change on a new machine, still run `--check` and `--dry-run` there, then do the first real update interactively.
The tests prove the control flow and command construction, not that a particular distro's package manager will succeed.
