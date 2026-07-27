#!/bin/bash
# Restart SRS if it exits. Substitute $SRS_SERVER and $DEVICE_NAME into push.srt.conf at start.
set -u

CONF_TEMPLATE="${SRS_CONF_TEMPLATE:-push.srt.conf}"
CONF_RUNTIME="${SRS_CONF_RUNTIME:-/tmp/push.srt.run.conf}"
SRS_BIN="${SRS_BIN:-./objs/srs}"
RESTART_DELAY="${SRS_RESTART_DELAY:-2}"

if [ -z "${SRS_SERVER:-}" ]; then
    echo "ERROR: SRS_SERVER is not set. Pass it when starting the container, e.g.:" >&2
    echo "  podman run -e SRS_SERVER=192.168.1.250 -e DEVICE_NAME=edge01 ..." >&2
    exit 1
fi

if [ -z "${DEVICE_NAME:-}" ]; then
    echo "ERROR: DEVICE_NAME is not set. Pass it when starting the container, e.g.:" >&2
    echo "  podman run -e SRS_SERVER=192.168.1.250 -e DEVICE_NAME=edge01 ..." >&2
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

echo "entrypoint: SRS_SERVER=$SRS_SERVER"
echo "entrypoint: DEVICE_NAME=$DEVICE_NAME"
echo "entrypoint: streams=stream/${DEVICE_NAME}_visual, stream/${DEVICE_NAME}_thermal"
echo "entrypoint: template=$CONF_TEMPLATE -> $CONF_RUNTIME"

export SRS_SERVER DEVICE_NAME

while true; do
    envsubst '$SRS_SERVER $DEVICE_NAME' < "$CONF_TEMPLATE" > "$CONF_RUNTIME"
    echo "entrypoint: starting $SRS_BIN -c $CONF_RUNTIME"
    "$SRS_BIN" -c "$CONF_RUNTIME" &
    srs_pid=$!
    wait "$srs_pid"
    exit_code=$?
    srs_pid=""
    echo "entrypoint: SRS exited with code $exit_code; restarting in ${RESTART_DELAY}s..."
    sleep "$RESTART_DELAY"
done
