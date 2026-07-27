#!/bin/bash
# Single image, two roles. SRS_ROLE selects which config template to run:
#
#   SRS_ROLE=edge   (default) push.srt.conf   — RTSP ingest → local RTMP/WebRTC + SRT push
#   SRS_ROLE=server           server.srt.conf — SRT receive → RTMP/WebRTC/DASH/HTTP-FLV
#
# Restarts SRS if it exits. Substitutes env vars into the template at start.
set -u

SRS_ROLE="${SRS_ROLE:-edge}"
SRS_BIN="${SRS_BIN:-./objs/srs}"
CONF_RUNTIME="${SRS_CONF_RUNTIME:-/tmp/srs.run.conf}"
RESTART_DELAY="${SRS_RESTART_DELAY:-2}"

usage() {
    cat >&2 <<'EOF'
Usage: set SRS_ROLE to "edge" or "server".

  Edge (default) — requires SRS_SERVER and DEVICE_NAME:
    podman run -e SRS_ROLE=edge -e SRS_SERVER=192.168.1.250 -e DEVICE_NAME=edge01 \
      -e CANDIDATE=192.168.100.10 \
      -p 1935:1935 -p 1985:1985 -p 8080:8080 -p 8000:8000/udp -p 9972:9972 ...

  Server — requires CANDIDATE:
    podman run -e SRS_ROLE=server -e CANDIDATE=192.168.1.250 \
      -p 1935:1935 -p 1985:1985 -p 8080:8080 -p 8000:8000/udp \
      -p 10080:10080/udp -p 9972:9972 ...
EOF
}

# Role selects the template and which variables must be substituted.
case "$SRS_ROLE" in
    edge)
        DEFAULT_TEMPLATE="push.srt.conf"
        SUBST_VARS='$SRS_SERVER $DEVICE_NAME $CANDIDATE'
        ;;
    server)
        DEFAULT_TEMPLATE="server.srt.conf"
        SUBST_VARS='$CANDIDATE'
        ;;
    *)
        echo "ERROR: SRS_ROLE must be 'edge' or 'server', got: '$SRS_ROLE'" >&2
        usage
        exit 1
        ;;
esac

CONF_TEMPLATE="${SRS_CONF_TEMPLATE:-$DEFAULT_TEMPLATE}"

# CANDIDATE is the IP browsers use to reach THIS container. Wrong value means the
# WHEP/WHIP SDP exchange succeeds but no media ever flows.
if [ "$SRS_ROLE" = "server" ] && [ -z "${CANDIDATE:-}" ]; then
    echo "ERROR: CANDIDATE is not set. Set it to the IP browsers use to reach this server." >&2
    usage
    exit 1
fi
# Edge keeps the historical default so existing run commands keep working.
CANDIDATE="${CANDIDATE:-192.168.100.10}"

if [ "$SRS_ROLE" = "edge" ]; then
    if [ -z "${SRS_SERVER:-}" ]; then
        echo "ERROR: SRS_SERVER is not set. Edge role needs the SRT receive server IP." >&2
        usage
        exit 1
    fi

    if [ -z "${DEVICE_NAME:-}" ]; then
        echo "ERROR: DEVICE_NAME is not set. Edge role needs a unique device name." >&2
        usage
        exit 1
    fi

    # Stream names become stream/${DEVICE_NAME}_visual and stream/${DEVICE_NAME}_thermal,
    # so DEVICE_NAME must be safe for an RTMP/SRT stream path.
    case "$DEVICE_NAME" in
        *[!A-Za-z0-9_-]*)
            echo "ERROR: DEVICE_NAME must contain only [A-Za-z0-9_-]: '$DEVICE_NAME'" >&2
            exit 1
            ;;
    esac
fi

# Unused vars must still be defined, or envsubst would leave the placeholder in place.
SRS_SERVER="${SRS_SERVER:-}"
DEVICE_NAME="${DEVICE_NAME:-}"

if [ ! -f "$CONF_TEMPLATE" ]; then
    echo "ERROR: config template not found: $CONF_TEMPLATE" >&2
    exit 1
fi

if [ ! -x "$SRS_BIN" ]; then
    echo "ERROR: SRS binary not found or not executable: $SRS_BIN" >&2
    exit 1
fi

# Forward SIGTERM/SIGINT to SRS so podman stop works cleanly.
srs_pid=""
cleanup() {
    if [ -n "$srs_pid" ] && kill -0 "$srs_pid" 2>/dev/null; then
        echo "entrypoint: stopping SRS (pid $srs_pid)..."
        kill -TERM "$srs_pid" 2>/dev/null || true
        wait "$srs_pid" 2>/dev/null || true
    fi
    exit 0
}
trap cleanup TERM INT

echo "entrypoint: SRS_ROLE=$SRS_ROLE"
echo "entrypoint: CANDIDATE=$CANDIDATE"
if [ "$SRS_ROLE" = "edge" ]; then
    echo "entrypoint: SRS_SERVER=$SRS_SERVER"
    echo "entrypoint: DEVICE_NAME=$DEVICE_NAME"
    echo "entrypoint: streams=stream/${DEVICE_NAME}_visual, stream/${DEVICE_NAME}_thermal"
fi
echo "entrypoint: template=$CONF_TEMPLATE -> $CONF_RUNTIME"

export SRS_SERVER DEVICE_NAME CANDIDATE

while true; do
    envsubst "$SUBST_VARS" < "$CONF_TEMPLATE" > "$CONF_RUNTIME"
    echo "entrypoint: starting $SRS_BIN -c $CONF_RUNTIME"
    "$SRS_BIN" -c "$CONF_RUNTIME" &
    srs_pid=$!
    wait "$srs_pid"
    exit_code=$?
    srs_pid=""
    echo "entrypoint: SRS exited with code $exit_code; restarting in ${RESTART_DELAY}s..."
    sleep "$RESTART_DELAY"
done
