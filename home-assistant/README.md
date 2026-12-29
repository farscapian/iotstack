# home-assistant

Everything in iotstack that talks to Home Assistant.

| File | Purpose |
|------|---------|
| `ha.sh` | CLI integration, sourced by `iotstack.sh`: `ha_preflight`, area lookups, device registration, `iotstack query` |
| `credentials.sh` | `ha_url`/`ha_token` in pass: prompt, validate, test, load. Builds on the generic helpers in `scripts/ensure-integration-secrets.sh` |
| `entities.sh` | Registry check and entity ID steps for `scripts/update_devices.sh` |
| `otbr-dataset-check.sh` | Thread dataset comparison, sourced by `otbr/otbr.sh` only when provisioning |
| `ha_websocket.py` | WebSocket API client used by all of the above |
| `ha-websocket-query.sh`, `query-entities.sh`, `thread-stats.sh` | Query tools |
| `ensure-websocat.sh` | websocat installer, used by `setup.sh` |
| `automations/` | Generic HA automations, see `docs/automations.md` |

`iotstack otbr` is not part of this integration: it never runs `ha_preflight`,
so it never prompts for or tests Home Assistant credentials.
