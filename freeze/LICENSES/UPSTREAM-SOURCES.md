# Upstream Sources & License Notices

The plugin archives under `plugins/` and `canary/plugins/` (and the AutoDuty path snapshots under `freeze/`) are **frozen, unmodified upstream release builds** redistributed strictly for version-locked personal/multi-client stability across Windows PC and macOS (XIV on Mac) installations.

- **Non-endorsement:** This repository is not affiliated with, endorsed by, or supported by any of the upstream authors below.
- **No upstream support burden:** Every frozen entry in `repo.json` and `canary-repo.json` sets `"AcceptsFeedback": false`. Do **not** report issues with frozen builds to upstream Discord servers or GitHub issue trackers unless reproduced on the current official upstream release.
- **Takedown contact:** If any upstream author objects to hosting a frozen copy of their compiled release here, open an issue or contact the repository owner and it will be removed immediately.

## Archived Plugins

| `InternalName` | Display Name | Upstream Repository | Upstream Dalamud Feed | License | Archived License File(s) |
|---|---|---|---|---|---|
| `AutoDuty` | AutoDuty | https://github.com/erdelf/AutoDuty | https://puni.sh/api/repository/erdelf | None (`All Rights Reserved` — default copyright) | — |
| `RotationSolver` | Rotation Solver Reborn | https://github.com/FFXIV-CombatReborn/RotationSolverReborn | https://raw.githubusercontent.com/FFXIV-CombatReborn/CombatRebornRepo/main/pluginmaster.json | `LGPL-3.0` | `RotationSolverReborn-COPYING.txt`, `RotationSolverReborn-COPYING.LESSER.txt` |
| `BossMod` | Boss Mod | https://github.com/awgil/ffxiv_bossmod | https://puni.sh/api/repository/veyn | `BSD-3-Clause` | `BossMod-BSD-3-Clause.txt` |
| `vnavmesh` | vnavmesh | https://github.com/awgil/ffxiv_navmesh | https://puni.sh/api/repository/veyn | None (`All Rights Reserved` — default copyright) | — |

Exact version numbers, SHA-256 hashes, upstream release tags, capture timestamps, and best-effort upstream commit SHAs for each published snapshot are recorded in `freeze/lockfile.json` (stable) and `freeze/canary-lockfile.json` (canary).
