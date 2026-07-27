# SRS SRT Container (`srs-push-srt`)

**One image, two roles.** `SRS_ROLE` picks which config the entrypoint runs:

| `SRS_ROLE` | Config            | What it does                                              |
|------------|-------------------|-----------------------------------------------------------|
| `edge` (default) | `push.srt.conf`   | RTSP camera ingest → local RTMP/HTTP-FLV/WebRTC, plus encrypted SRT push to the server |
| `server`   | `server.srt.conf` | Receives SRT from every edge → RTMP/WebRTC/DASH/HTTP-FLV  |

Build once, ship the same image everywhere, and let env vars decide the role.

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
| `push.srt.conf`       | Edge config template (`$SRS_SERVER` / `$DEVICE_NAME` / `$CANDIDATE`)  |
| `server.srt.conf`     | Server config template (`$CANDIDATE`)                                 |
| `entrypoint.sh`       | Picks the role's template, validates env, runs `envsubst`, starts SRS, restarts it if it exits |
| `objs/srs`            | Prebuilt SRS binary (must be Linux x86-64, built on the host)         |
| `objs/nginx/html`     | Web player assets (`whep.html`, etc.)                                 |

Both configs ship inside the image; only one is used per container.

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

## Environment variables

The entrypoint validates these and exits immediately with a usage message if a
required one is missing.

| Variable      | Role   | Required | Meaning                                                     |
|---------------|--------|----------|-------------------------------------------------------------|
| `SRS_ROLE`    | both   | no       | `edge` (default) or `server`                                 |
| `CANDIDATE`   | both   | server only | IP browsers use to reach **this** container. Edge defaults to `192.168.100.10` |
| `SRS_SERVER`  | edge   | yes      | IP/hostname of the SRS server receiving the SRT push         |
| `DEVICE_NAME` | edge   | yes      | Unique name for this device. Allowed chars: `A-Z a-z 0-9 _ -`|

`CANDIDATE` is the single most common cause of "WebRTC connects but shows nothing" —
if it isn't an address the browser can route back to, the SDP exchange succeeds and
media never arrives.

## Run as edge

```bash
podman run -d --restart=always --name srs-edge \
  -e SRS_ROLE=edge \
  -e SRS_SERVER=192.168.1.250 \
  -e DEVICE_NAME=edge01 \
  -e CANDIDATE=192.168.100.10 \
  --network host \
  srs-push-srt:latest
```

Outbound: connects to `${SRS_SERVER}:10080/udp` for the SRT push.

## Run as server

```bash
podman run -d --restart=always --name srs-server \
  -e SRS_ROLE=server \
  -e CANDIDATE=192.168.1.250 \
  -p 1935:1935 \
  -p 1985:1985 \
  -p 8080:8080 \
  -p 8000:8000/udp \
  -p 10080:10080/udp \
  -p 9972:9972 \
  srs-push-srt:latest
```

The server role adds **10080/udp** for SRT ingest — without it no edge can publish.

## Ports

| Port       | Protocol | Role   | Purpose                          |
|------------|----------|--------|----------------------------------|
| 1935/tcp   | RTMP     | both   | Publish / play                   |
| 1985/tcp   | HTTP     | both   | SRS HTTP API **and WHIP/WHEP signalling** |
| 8080/tcp   | HTTP     | both   | Web player + HTTP-FLV + DASH     |
| 8000/udp   | WebRTC   | both   | Media (must be UDP)              |
| 10080/udp  | SRT      | server | SRT ingest from edges            |
| 9972/tcp   | HTTP     | both   | Prometheus exporter              |

Publish **1985 and 8000/udp together** — WebRTC needs both. Signalling goes over TCP
1985 (`/rtc/v1/whep/` is served by the HTTP API), media over UDP 8000. Omitting 1985
makes WHEP fail with a connection refused that looks like a codec or player problem.

## Verify

On startup the entrypoint prints the resolved configuration. Edge:

```
entrypoint: SRS_ROLE=edge
entrypoint: CANDIDATE=192.168.100.10
entrypoint: SRS_SERVER=192.168.1.250
entrypoint: DEVICE_NAME=edge01
entrypoint: streams=stream/edge01_visual, stream/edge01_thermal
entrypoint: template=push.srt.conf -> /tmp/srs.run.conf
```

Server:

```
entrypoint: SRS_ROLE=server
entrypoint: CANDIDATE=192.168.1.250
entrypoint: template=server.srt.conf -> /tmp/srs.run.conf
```

Confirm the ports really got published, then that the stream exists:

```bash
podman port srs-edge                                         # 1985/tcp must be listed
curl -s http://localhost:1985/api/v1/streams | python3 -m json.tool
curl -sI http://localhost:8080/stream/edge01_visual.flv      # HTTP-FLV
```

Play on the edge itself:

```
http://<edge-ip>:8080/players/whep.html?app=stream&stream=edge01_visual
http://<edge-ip>:8080/players/whep.html?app=stream&stream=edge01_thermal
```

Play from the server (after the SRT push connects):

```
http://<server-ip>:8080/players/whep.html?app=stream&stream=edge01_visual
```

Add `&codec=hevc` when the camera publishes H.265 — SRS advertises both H264 and H265
tracks for RTMP-sourced streams (`srs_app_rtc_source.cpp:527-543`), so this works
identically in both roles. Requesting a codec the stream doesn't carry fails the SDP
exchange outright.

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

The same image serves both roles — load it on the central server and every edge, then
run it as in [Run as edge](#run-as-edge) / [Run as server](#run-as-server). Give each
edge its own `DEVICE_NAME` (`edge01`, `edge02`, …) and its own `CANDIDATE`. Only the
env vars and published ports differ.

Note: `podman save`/`docker save` preserve the image architecture. This image is
x86-64; it will not run on an ARM device (Raspberry Pi, Jetson) without rebuilding
`objs/srs` and the image for ARM.

## Configuration you may need to edit

These are **not** environment variables. Edit the config and rebuild the image (or
bind-mount it, see [Optional entrypoint overrides](#optional-entrypoint-overrides)).

- **Camera RTSP URLs** (`push.srt.conf`) — both ingests currently point at the same
  source, `rtsp://192.168.100.54/live1.sdp`. Give the thermal camera its own URL;
  two FFmpeg processes pulling one RTSP source can exceed the camera's session limit.
- **SRT passphrase** — `passphrase=ChangeMeSRT1&pbkeylen=16` in `push.srt.conf` must
  match `passphrase` / `pbkeylen` in `server.srt.conf`. Change it from the default.
  Passphrase length must be 10–79 chars; `pbkeylen` 16/24/32 = AES-128/192/256.
  **Both files are in this directory — change them together or the push is rejected.**

## Logging

Logging is **disabled** in both `push.srt.conf` and `server.srt.conf`. Three separate
mechanisms are involved — turning one off does not touch the others.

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

**Container exits instantly with `ERROR: SRS_ROLE must be 'edge' or 'server'`**
Typo in `SRS_ROLE`. Only those two values are accepted; unset means `edge`.

**`ERROR: DEVICE_NAME is not set` / `ERROR: SRS_SERVER is not set`**
Edge role only — both are mandatory there. If you meant to run the receiver, pass
`-e SRS_ROLE=server` instead.

**`ERROR: CANDIDATE is not set`**
Server role requires it. Set it to the IP browsers use to reach the server.

**`ERROR: DEVICE_NAME must contain only [A-Za-z0-9_-]`**
The name becomes part of an RTMP path and an SRT streamid. Drop spaces, dots and
slashes — use `edge-01` or `edge_01`.

**WHEP returns nothing / connection refused**
Check `podman port <name>` for **1985/tcp**. WebRTC signalling lives on the HTTP API
port, not 8080. A missing `-p 1985:1985` looks exactly like a codec or player fault.

**Stream appears locally but not on the server**
Check the SRT leg: passphrase/pbkeylen mismatch, or UDP 10080 not published on the
**server** container (`-p 10080:10080/udp`) / blocked by a firewall.

**WebRTC connects but the video stays black**
`CANDIDATE` doesn't match an address the browser can route back to, or 8000/udp isn't
published. Confirm with `podman exec <name> grep candidate /tmp/srs.run.conf`.

**Inspect the substituted config inside a running container**

```bash
podman exec <name> cat /tmp/srs.run.conf
```

**SRS keeps restarting**
The entrypoint restarts SRS every 2s if it exits. Tune with
`-e SRS_RESTART_DELAY=10`. Read `podman logs <name>` for the underlying error —
a config syntax error will loop forever. Logs are off by default; re-enable them with
the env vars in [Logging](#logging).

## Optional entrypoint overrides

| Variable             | Default                             | Purpose                          |
|----------------------|-------------------------------------|----------------------------------|
| `SRS_CONF_TEMPLATE`  | per role: `push.srt.conf` / `server.srt.conf` | Config template path   |
| `SRS_CONF_RUNTIME`   | `/tmp/srs.run.conf`                 | Where the substituted config goes|
| `SRS_BIN`            | `./objs/srs`                        | SRS binary path                  |
| `SRS_RESTART_DELAY`  | `2`                                 | Seconds to wait before restart   |

Mounting a modified config without rebuilding:

```bash
podman run --rm -it \
  --name srs-edge \
  -e SRS_SERVER=192.168.1.250 -e DEVICE_NAME=edge01 -e CANDIDATE=192.168.100.10 \
  -v ./push.srt.conf:/usr/local/srs/push.srt.conf:ro \
  -p 1935:1935 -p 1985:1985 -p 8080:8080 -p 8000:8000/udp \
  srs-push-srt:latest
```
