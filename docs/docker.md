# Running iotstack in a container

The root `Dockerfile` packages every iotstack script plus its dependencies
(esphome venv, avahi-utils, pass/gnupg, jq, websocat) so `iotstack` runs
without a native install.

## Build

```bash
scripts/docker-build.sh        # -> iotstack:<latest git tag> and iotstack:latest
```

The tag comes from `iotstack_git_tag` (`git describe --tags --abbrev=0`, or
`untagged`). The commit SHA is baked in via `IOTSTACK_GIT_COMMIT`, since
`.git` is not copied into the image.

## Run

```bash
docker run --rm -it --network host \
  -v ~/.iotstack:/root/.iotstack \
  -v /run/dbus:/run/dbus -v /run/avahi-daemon:/run/avahi-daemon \
  --device /dev/ttyACM0 \
  iotstack:latest update bleproxy
```

- `~/.iotstack` holds env files, the GPG key, pass store, build cache, logs.
  The image sets `GNUPGHOME`/`PASSWORD_STORE_DIR` to the same paths
  `setup.sh` uses.
- `--network host` plus the dbus/avahi socket mounts let `avahi-browse` reach
  the host's avahi-daemon for mDNS discovery and OTA.
- `--device` is only needed for USB flashing/serial commands.
- The container runs as root, so no `dialout` membership is needed; host group
  changes still happen only in `setup.sh`.
- Commands that manage host services (`iotstack otbr snap`, docker/incus
  provisioning) are not supported inside the container.
