# SRS Edge Push Container (`srs-push-srt`)

Edge-device container: ingests RTSP camera streams, serves them locally over
RTMP / HTTP-FLV / WebRTC, and pushes them to a central SRS server over encrypted SRT.

Streams are named after the device, so many edge devices can push into one server
without colliding:

| Source  | Local stream                      | Stream on server                  |
|---------|-----------------------------------|-----------------------------------|
| visual  | `stream/${DEVICE_NAME}_visual`    | `stream/${DEVICE_NAME}_visual`    |
| thermal | `stream/${DEVICE_NAME}_thermal`   | `stream/${DEVICE_NAME}_thermal`   |

## Files

| File                  | Purpose                                                              |
|-----------------------|----------------------------------------------------------------------|
| `Dockerfile.push.srt` | Runtime image: Ubuntu 22.04 + FFmpeg 7.x + prebuilt SRS binary        |
| `push.srt.conf`       | SRS config template (`$SRS_SERVER` / `$DEVICE_NAME` placeholders)     |
| `entrypoint.sh`       | Validates env, runs `envsubst`, starts SRS, restarts it if it exits   |
| `objs/srs`            | Prebuilt SRS binary (must be Linux x86-64, built on the host)         |
| `objs/nginx/html`     | Web player assets (`whep.html`, etc.)                                 |

The image does **not** compile SRS — `objs/srs` must already exist in this directory.
FFmpeg is installed from the `ubuntuhandbook1/ffmpeg7` PPA rather than copied from the
host, because the host `objs/ffmpeg` binary drags in host `.so` dependencies.

## Build

Run from this directory (`custom_srs_build/`) — it is the build context:

```bash
cd custom_srs_build
podman build -f Dockerfile.push.srt -t srs-push-srt:latest .
```

Docker works identically — substitute `docker` for `podman` throughout.

Sanity-check the build context first if `objs/srs` may be stale:

```bash
ls -la objs/srs objs/nginx/html
file objs/srs        # expect: ELF 64-bit LSB ... x86-64
```

## Run

Two environment variables are **required**; the container exits immediately with an
error message if either is missing.

| Variable      | Meaning                                                              |
|---------------|----------------------------------------------------------------------|
| `SRS_SERVER`  | IP/hostname of the central SRS server receiving the SRT push         |
| `DEVICE_NAME` | Unique name for this device. Allowed chars: `A-Z a-z 0-9 _ -`        |

```bash
podman run --rm -it \
  --name srs-push \
  -e SRS_SERVER=192.168.1.250 \
  -e DEVICE_NAME=edge01 \
  -p 1935:1935 \
  -p 1985:1985 \
  -p 8080:8080 \
  -p 8000:8000/udp \
  -p 9972:9972 \
  srs-push-srt:latest
```

Ports:

| Port       | Protocol | Purpose                    |
|------------|----------|----------------------------|
| 1935/tcp   | RTMP     | Local publish/play         |
| 1985/tcp   | HTTP     | SRS HTTP API               |
| 8080/tcp   | HTTP     | Web player + HTTP-FLV      |
| 8000/udp   | WebRTC   | Media (must be UDP)        |
| 9972/tcp   | HTTP     | Prometheus exporter        |

Outbound: the container connects to `${SRS_SERVER}:10080/udp` for the SRT push.

Run detached with automatic restart on host reboot:

```bash
podman run -d --restart=always --name srs-push \
  -e SRS_SERVER=192.168.1.250 -e DEVICE_NAME=edge01 \
  -p 1935:1935 -p 1985:1985 -p 8080:8080 -p 8000:8000/udp -p 9972:9972 \
  srs-push-srt:latest
```

## Verify

On startup the entrypoint prints the resolved configuration:

```
entrypoint: SRS_SERVER=192.168.1.250
entrypoint: DEVICE_NAME=edge01
entrypoint: streams=stream/edge01_visual, stream/edge01_thermal
entrypoint: template=push.srt.conf -> /tmp/push.srt.run.conf
```

Check locally on the edge device:

```bash
curl -s http://localhost:1985/api/v1/streams | head -40      # active streams
curl -sI http://localhost:8080/stream/edge01_visual.flv      # HTTP-FLV
```

Play locally in a browser on the LAN:

```
http://<edge-ip>:8080/players/whep.html?app=stream&stream=edge01_visual
http://<edge-ip>:8080/players/whep.html?app=stream&stream=edge01_thermal
```

Play from the central server (after the SRT push connects):

```
http://<server-ip>:8080/players/whep.html?app=stream&stream=edge01_visual
```

Do not add `&codec=hevc` unless the camera actually publishes H.265.

## Copy the image to another device

The target device does not need this repo or a build toolchain — only the image.
Pick whichever transfer method fits your network.

**Option A — save to a file, copy, load** (works fully offline, e.g. USB stick)

On the build machine:

```bash
podman save -o srs-push-srt.tar srs-push-srt:latest
gzip srs-push-srt.tar                      # ~40M image compresses well
scp srs-push-srt.tar.gz user@<target-ip>:/tmp/
```

On the target device:

```bash
gunzip /tmp/srs-push-srt.tar.gz
podman load -i /tmp/srs-push-srt.tar
podman images | grep srs-push-srt          # confirm it loaded
rm /tmp/srs-push-srt.tar
```

Docker equivalent: `docker save` / `docker load` with the same flags.

**Option B — pipe directly over SSH** (no intermediate file)

```bash
podman save srs-push-srt:latest | gzip | \
  ssh user@<target-ip> 'gunzip | podman load'
```

**Option C — via a registry** (best when you have many devices)

```bash
podman tag srs-push-srt:latest registry.example.com/srs-push-srt:latest
podman push registry.example.com/srs-push-srt:latest
# on each device:
podman pull registry.example.com/srs-push-srt:latest
```

After loading, run it exactly as in [Run](#run) — give **each device its own
`DEVICE_NAME`** (`edge01`, `edge02`, …). The image is identical everywhere; only the
env vars differ.

Note: `podman save`/`docker save` preserve the image architecture. This image is
x86-64; it will not run on an ARM device (Raspberry Pi, Jetson) without rebuilding
`objs/srs` and the image for ARM.

## Configuration you may need to edit

These are hardcoded in `push.srt.conf` and are **not** environment variables. Edit the
file and rebuild the image to change them.

- **Camera RTSP URLs** — both ingests currently point at
  `rtsp://192.168.100.54/live1.sdp`. Set the thermal camera to its own URL.
- **WebRTC candidate** — `candidate 192.168.100.10;` must be the IP browsers use to
  reach *this* edge device, otherwise local WHEP playback fails.
- **SRT passphrase** — `passphrase=ChangeMeSRT1&pbkeylen=16` must match
  `passphrase` / `pbkeylen` in the server's `server.srt.conf`. Change it from the
  default. Passphrase length must be 10–79 chars; `pbkeylen` 16/24/32 = AES-128/192/256.

## Logging

Logging is **disabled** in `push.srt.conf`. Three separate mechanisms are involved —
turning one off does not touch the others.

| Log source            | Directive                            | Where it went before          |
|-----------------------|--------------------------------------|-------------------------------|
| SRS server log        | `srs_log_tank` / `srs_log_file`      | stdout (`podman logs`)        |
| FFmpeg *ingest* log   | `ff_log_dir` / `ff_log_level`        | `objs/ffmpeg-ingest-*.log`    |
| FFmpeg *exec* (SRT)   | redirect tokens on the `publish` line| stdout (`podman logs`)        |

**SRS server log.** `srs_log_tank` accepts only `console` or a filename-based mode —
there is no `disable` value. In `srs_app_config.cpp`, `get_log_tank_file()` returns
`arg0() != "console"`, so writing `srs_log_tank disable;` silently switches SRS to
*file* logging (`./objs/srs.log`) — the opposite of what it looks like. To actually
drop the logs, send the file to `/dev/null`:

```
srs_log_tank        file;
srs_log_file        /dev/null;
srs_log_level       error;
```

**FFmpeg ingest log** (the `ffmpeg-ingest-stream-stream-edge01_thermal.log` files).
`get_ff_log_enabled()` is defined as `get_ff_log_dir() != "/dev/null"`, so pointing the
directory at `/dev/null` is the intended off switch — SRS then stops building the log
filename and redirects the ingest FFmpeg's stdout/stderr to `/dev/null` instead:

```
ff_log_dir          /dev/null;
ff_log_level        quiet;
```

**FFmpeg exec log** (the SRT push processes). These are *not* covered by `ff_log_dir` —
they inherit SRS's stdout/stderr and land in the container log. They are left visible
on purpose, since they are the only signal that the SRT push is working. To silence
them too, append redirect tokens to each `publish` line:

```
publish  /usr/local/bin/ffmpeg ... &pbkeylen=16 1 > /dev/null 2 > /dev/null;
```

Changes to `push.srt.conf` require a rebuild (or a bind-mount, see
[Optional entrypoint overrides](#optional-entrypoint-overrides)).

**Re-enabling logs for debugging.** Rather than editing the file, both settings have
env-var overrides that the SRS binary reads directly — no rebuild needed:

```bash
podman run --rm -it \
  -e SRS_SERVER=192.168.1.250 -e DEVICE_NAME=edge01 \
  -e SRS_SRS_LOG_TANK=console -e SRS_SRS_LOG_LEVEL=trace \
  -e SRS_FF_LOG_DIR=./objs -e SRS_FF_LOG_LEVEL=info \
  ... srs-push-srt:latest
```

## Troubleshooting

**Container exits instantly with `ERROR: DEVICE_NAME is not set`**
Pass `-e DEVICE_NAME=...`. Both `SRS_SERVER` and `DEVICE_NAME` are mandatory.

**`ERROR: DEVICE_NAME must contain only [A-Za-z0-9_-]`**
The name becomes part of an RTMP path and an SRT streamid. Drop spaces, dots and
slashes — use `edge-01` or `edge_01`.

**Stream appears locally but not on the server**
Check the SRT leg: passphrase/pbkeylen mismatch, or UDP 10080 blocked to the server.
`podman logs srs-push` shows the FFmpeg exec output.

**No local WebRTC playback**
Almost always the `candidate` value or UDP 8000 not being published (`-p 8000:8000/udp`).

**Inspect the substituted config inside a running container**

```bash
podman exec srs-push cat /tmp/push.srt.run.conf
```

**SRS keeps restarting**
The entrypoint restarts SRS every 2s if it exits. Tune with
`-e SRS_RESTART_DELAY=10`. Read `podman logs srs-push` for the underlying error —
a config syntax error will loop forever.

## Optional entrypoint overrides

| Variable             | Default                  | Purpose                          |
|----------------------|--------------------------|----------------------------------|
| `SRS_CONF_TEMPLATE`  | `push.srt.conf`          | Config template path             |
| `SRS_CONF_RUNTIME`   | `/tmp/push.srt.run.conf` | Where the substituted config goes|
| `SRS_BIN`            | `./objs/srs`             | SRS binary path                  |
| `SRS_RESTART_DELAY`  | `2`                      | Seconds to wait before restart   |

Mounting a modified config without rebuilding:

```bash
podman run --rm -it \
  --name srs \
  -e SRS_SERVER=192.168.1.250 -e DEVICE_NAME=edge01 \
  -v ./push.srt.conf:/usr/local/srs/push.srt.conf:ro \
  -p 1935:1935  -p 1985:1985 -p 8080:8080 -p 8000:8000/udp \
  srs-push-srt:latest
```
