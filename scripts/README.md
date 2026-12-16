# Scripts

| Path | Status |
| --- | --- |
| `scripts/update.sh` | Supported cross-platform updater for Homebrew, APT, DNF, pacman, AUR, and Flatpak. |
| `scripts/legacy/` | Historical Fedora-only provisioning scripts. Unsupported; review before use. |

Neither `scripts/` nor `scripts/legacy/` is stowed or run by `setup.sh`.
Run the updater directly:

```sh
./scripts/update.sh
```

Usage, caveats, and test instructions are in [Updating packages](../docs/updating.md).
The legacy scripts have their own [note](legacy/README.md).
