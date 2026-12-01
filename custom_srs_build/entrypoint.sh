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
        SUBST_VARS='$SRS_SERVER $DEVICE_NAME $CANDIDATE $PLAY_HOOK $SRT_PUSH_ENABLED'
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
    # SRT push to the server is opt-in: SRT_PUSH=on renders the exec blocks enabled.
    # Default off, so a missing server or a hook that refuses the loopback play
    # can't start an ffmpeg respawn loop.
    SRT_PUSH="${SRT_PUSH:-off}"
    case "$SRT_PUSH" in
        on|off) ;;
        *)
            echo "ERROR: SRT_PUSH must be 'on' or 'off', got: '$SRT_PUSH'" >&2
            exit 1
            ;;
    esac
    if [ "$SRT_PUSH" = "on" ] && [ -z "${SRS_SERVER:-}" ]; then
        echo "ERROR: SRT_PUSH=on needs SRS_SERVER (the SRT receive server IP)." >&2
        usage
        exit 1
    fi
    SRT_PUSH_ENABLED="$SRT_PUSH"

    if [ -z "${DEVICE_NAME:-}" ]; then
        echo "ERROR: DEVICE_NAME is not set. Edge role needs a unique device name." >&2
        usage
        exit 1
    fi

    # Stream names are stream/${DEVICE_NAME}_{visual,thermal,fusion,varifocal},
    # so DEVICE_NAME must be safe for an RTMP/SRT stream path.
    case "$DEVICE_NAME" in
        *[!A-Za-z0-9_-]*)
            echo "ERROR: DEVICE_NAME must contain only [A-Za-z0-9_-]: '$DEVICE_NAME'" >&2
            exit 1
            ;;
    esac

    # on_play / on_publish callback. Must be the viewer hook on this host.
    # A non-loopback URL would let playback auth leave the device.
    PLAY_HOOK="${PLAY_HOOK:-http://127.0.0.1:8090/srs/hook}"
    case "$PLAY_HOOK" in
        http://127.0.0.1:*|http://127.0.0.1/*|http://localhost:*|http://localhost/*|http://\[::1\]:*|http://\[::1\]/*)
            ;;
        *)
            echo "ERROR: PLAY_HOOK must be an http URL on 127.0.0.1, localhost, or [::1]: '$PLAY_HOOK'" >&2
            exit 1
            ;;
    esac
    case "$PLAY_HOOK" in
        *';'*|*' '*)
            echo "ERROR: PLAY_HOOK must not contain spaces or semicolons" >&2
            exit 1
            ;;
    esac
fi

# Unused vars must still be defined, or envsubst would leave the placeholder in place.
SRS_SERVER="${SRS_SERVER:-}"
DEVICE_NAME="${DEVICE_NAME:-}"
PLAY_HOOK="${PLAY_HOOK:-}"
SRT_PUSH_ENABLED="${SRT_PUSH_ENABLED:-off}"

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
    echo "entrypoint: srt push: $SRT_PUSH_ENABLED (set SRT_PUSH=on to enable)"
    echo "entrypoint: DEVICE_NAME=$DEVICE_NAME"
    echo "entrypoint: streams=stream/${DEVICE_NAME}_visual, stream/${DEVICE_NAME}_thermal, stream/${DEVICE_NAME}_fusion, stream/${DEVICE_NAME}_varifocal"
    echo "entrypoint: PLAY_HOOK=$PLAY_HOOK"
fi
echo "entrypoint: template=$CONF_TEMPLATE -> $CONF_RUNTIME"

export SRS_SERVER DEVICE_NAME CANDIDATE PLAY_HOOK SRT_PUSH_ENABLED

# Bearer auth is enforced by SRS itself only when this binary accepts
# http_api.auth type bearer and rtc_bearer_enabled. SRS 8.0.3 built on
# 2026-06-02 rejects that config, so the block stays off and the viewer hook
# remains the playback check.
SRS_HTTP_API_AUTH_FILE=""
if [ "$SRS_ROLE" = "edge" ] && [ -n "${SRS_BEARER_TOKEN:-}" ]; then
    case "$SRS_BEARER_TOKEN" in
        *[!A-Za-z0-9._~-]*)
            echo "ERROR: SRS_BEARER_TOKEN must contain only [A-Za-z0-9._~-]" >&2
            exit 1
            ;;
    esac
    if [ "${#SRS_BEARER_TOKEN}" -lt 16 ] || [ "${#SRS_BEARER_TOKEN}" -gt 256 ]; then
        echo "ERROR: SRS_BEARER_TOKEN must be 16-256 characters" >&2
        exit 1
    fi
    probe_conf="/tmp/srs-bearer-probe.conf"
    probe_log="/tmp/srs-bearer-probe.log"
    cat > "$probe_conf" << EOF
daemon              off;
listen              19359;
pid                 /tmp/srs-bearer-probe.pid;
srs_log_tank        console;
http_api {
    enabled         on;
    listen          127.0.0.1:19859;
    auth {
        enabled              on;
        type                 bearer;
        token                ${SRS_BEARER_TOKEN};
        rtc_bearer_enabled   on;
    }
}
EOF
    chmod 600 "$probe_conf"
    "$SRS_BIN" -c "$probe_conf" > "$probe_log" 2>&1 &
    probe_pid=$!
    sleep 0.4
    if kill -0 "$probe_pid" 2>/dev/null; then
        kill -TERM "$probe_pid" 2>/dev/null || true
        wait "$probe_pid" 2>/dev/null || true
        SRS_HTTP_API_AUTH_FILE="/tmp/srs-http-api-auth.conf"
        cat > "$SRS_HTTP_API_AUTH_FILE" << EOF
    auth {
        enabled              on;
        type                 bearer;
        token                ${SRS_BEARER_TOKEN};
        rtc_bearer_enabled   on;
    }
EOF
        chmod 600 "$SRS_HTTP_API_AUTH_FILE"
        echo "entrypoint: SRS bearer auth enabled for /api/ and /rtc/"
    else
        wait "$probe_pid" 2>/dev/null || true
        echo "entrypoint: this SRS binary does not enforce bearer tokens; playback still requires the hook JWT" >&2
    fi
    rm -f "$probe_conf" /tmp/srs-bearer-probe.pid
fi

while true; do
    envsubst "$SUBST_VARS" < "$CONF_TEMPLATE" > "$CONF_RUNTIME"
    if [ -n "$SRS_HTTP_API_AUTH_FILE" ]; then
        awk -v authfile="$SRS_HTTP_API_AUTH_FILE" '
            /^http_api[[:space:]]*\{/ { in_api = 1 }
            in_api && /^}/ && !inserted {
                while ((getline line < authfile) > 0) print line
                close(authfile)
                inserted = 1
                in_api = 0
            }
            { print }
        ' "$CONF_RUNTIME" > "${CONF_RUNTIME}.auth"
        mv "${CONF_RUNTIME}.auth" "$CONF_RUNTIME"
        chmod 600 "$CONF_RUNTIME"
    fi
    echo "entrypoint: starting $SRS_BIN -c $CONF_RUNTIME"
    "$SRS_BIN" -c "$CONF_RUNTIME" &
    srs_pid=$!
    wait "$srs_pid"
    exit_code=$?
    srs_pid=""
    echo "entrypoint: SRS exited with code $exit_code; restarting in ${RESTART_DELAY}s..."
    sleep "$RESTART_DELAY"
done
