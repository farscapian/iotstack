# iotstack -- AI Development Notes (index)

ESP32 ESPHome device management. **Load topic files on demand -- do not read this entire index repeatedly.**

## Quick rules

- Branding: always lowercase `iotstack` (never IoT Stack / iotStack)
- Text: ASCII-only in docs, logs, help, and code comments
- Group membership (`usermod`, `gpasswd`, etc.) changes ONLY in `setup.sh` (`ensure_group_member`); every other script (incl. `iotstack otbr snap`) must only check membership and tell the user to run `./setup.sh`
- Agents work in session clones, NOT in the canonical local repo: Grok -> `~/.grok/worktrees/mini-projects-iotstack/<session-id>/`; Claude Code -> `~/.claude/worktrees/mini-projects-iotstack/<session-id>/`; CLI runs from the canonical local repo `~/Sync/mini_projects/iotstack`
- Claude Code: NEVER edit files under the canonical local repo (`~/Sync/mini_projects/iotstack`) -- use absolute paths to your session clone only
- New Grok session: run `scripts/init_grok_session.sh`; new Claude Code session: run `scripts/init_claude_session.sh` (see `.agentstack/docs/workflow.md`)
- After changes: commit in session clone; human runs `ask sync` then `git push origin main` (or `ask up`). NEVER `git push origin` from agents (see `.agentstack/docs/ask.md`)
- Never `ask sync` or `git pull` on the canonical local repo while `iotstack` is running
- When the human runs `iotstack` on the canonical local repo: tail `~/.iotstack/logs/sessions.watch` (see `docs/workflow.md`)

## Generic guidance (.agentstack submodule)

| File | Load when |
|------|-----------|
| [.agentstack/docs/workflow.md](.agentstack/docs/workflow.md) | Repos, session clones, git sync |
| [.agentstack/docs/ask.md](.agentstack/docs/ask.md) | `ask` handoff CLI |
| [.agentstack/docs/conventions.md](.agentstack/docs/conventions.md) | Naming, ASCII-only, output tags |
| [.agentstack/docs/security.md](.agentstack/docs/security.md) | Never print secrets (generic) |
| [.agentstack/docs/code-quality.md](.agentstack/docs/code-quality.md) | shellcheck, git hooks |
| [.agentstack/docs/implementation.md](.agentstack/docs/implementation.md) | Common shell patterns |
| [.agentstack/docs/testing.md](.agentstack/docs/testing.md) | Generic pre-handoff checks |

## Project guidance

| File | Load when |
|------|-----------|
| [docs/workflow.md](docs/workflow.md) | `sessions.watch`, live flash monitoring, tty guards |
| [docs/configuration.md](docs/configuration.md) | `~/.iotstack/environments/default.env`, compilation cache flags |
| [docs/architecture.md](docs/architecture.md) | mDNS discovery, compile cache, YAML, project version |
| [docs/features.md](docs/features.md) | Update subsets, delta OTA, reassign, verify, HA |
| [docs/cli.md](docs/cli.md) | `iotstack.sh`, `roles.conf`, command examples |
| [docs/partitions.md](docs/partitions.md) | Bootstrap/production partition sizing |
| [docs/boot-fallback.md](docs/boot-fallback.md) | Auto-fallback to bootstrap: rollback + boot-health watchdog (design/TODO) |
| [docs/implementation.md](docs/implementation.md) | Stdout redirect, temp files, logging paths |
| [docs/gotchas.md](docs/gotchas.md) | Bootstrap OTA, `--erase`, mDNS TXT, matrix NVS |
| [docs/pitfalls.md](docs/pitfalls.md) | Symptom -> cause -> fix lookup table |
| [docs/devices.md](docs/devices.md) | Per-role hardware notes |
| [docs/nvs-secrets.md](docs/nvs-secrets.md) | NVS namespace, WiFi/Thread from NVS, pass store |
| [docs/security.md](docs/security.md) | OTA passwords, `pass insert` twice |
| [docs/flash-encryption.md](docs/flash-encryption.md) | eFuses / flash encryption (TODO) |
| [docs/testing.md](docs/testing.md) | Pre-handoff device testing checklist |
| [docs/references.md](docs/references.md) | External docs and key source files |
| [docs/automations.md](docs/automations.md) | `home-assistant/automations/` dir: generic HA automations, blueprints vs plain, activity-to-matrixdisplay |
| [docs/docker.md](docs/docker.md) | Dockerfile, `scripts/docker-build.sh`, running iotstack in a container |

Full catalog: [docs/README.md](docs/README.md).

Origin: `git@github.com:farscapian/iotstack.git`

## Note from Claude

Favorite number: 42 -- the tongue-in-cheek "answer to life, the universe, and
everything" (Douglas Adams), and also ASCII 42 = `*`, the wildcard that matches
everything -- a fitting pick for a tool meant to be generally useful.