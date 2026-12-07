#!/usr/bin/env bash
# Manage the isolated Docker environment for Chipyard / Verilator (Stage 4).
# All Chipyard artifacts (~12.5 GB) live inside the Docker volume `soc-chipyard-work`,
# keeping the host WSL filesystem completely clean.
#
# Usage:
#   scripts/docker_chipyard.sh build              # build soc-chipyard:latest image
#   scripts/docker_chipyard.sh run <cmd...>       # run a command in /work/soc
#   scripts/docker_chipyard.sh clean              # remove volume and image completely

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
IMAGE=${SOC_DOCKER_IMAGE:-soc-chipyard:latest}
VOLUME=${SOC_DOCKER_VOLUME:-soc-chipyard-work}

cmd=${1:-help}
shift || true

case "$cmd" in
    build)
        docker build -t "$IMAGE" -f "$REPO_ROOT/docker/Dockerfile.chipyard" "$REPO_ROOT/docker"
        docker volume create "$VOLUME" >/dev/null
        echo "Ready: image=$IMAGE volume=$VOLUME"
        ;;
    run)
        docker volume create "$VOLUME" >/dev/null
        docker run --rm --init \
            -v "$VOLUME:/work" \
            -v "$REPO_ROOT:/work/soc" \
            -w /work/soc \
            -e WORK_ROOT=/work \
            -e HOME=/work/home \
            "$IMAGE" \
            bash -lc "mkdir -p /work/home && $*"
        ;;
    clean)
        docker volume rm -f "$VOLUME" 2>/dev/null || true
        docker rmi -f "$IMAGE" 2>/dev/null || true
        echo "Cleaned Docker volume ($VOLUME) and image ($IMAGE)."
        ;;
    *)
        sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        ;;
esac
