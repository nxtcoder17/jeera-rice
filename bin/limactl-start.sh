#!/usr/bin/env bash
set -e

status=$(limactl list docker --format '{{.Status}}' 2>/dev/null || true)

log() {
    echo "$@" >&2
}

case "$status" in
    Running)
        log "Lima docker is already running."
        ;;
    Stopped|Broken)
        log "Starting existing Lima docker instance..."
        limactl start docker >&2
        ;;
    "")
        log "Creating and starting Lima docker instance..."
        limactl start template:docker >&2
        ;;
    *)
        echo "Unexpected status: $status"
        exit 1
        ;;
esac

echo "export DOCKER_HOST=$(limactl list docker --format 'unix://{{.Dir}}/sock/docker.sock')"
