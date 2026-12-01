#!/usr/bin/env bash
#
# start.sh — one-command, idempotent bootstrap for the llama_terminal stack.
#
#   ./start.sh            # bring the whole stack up (safe to rerun; safe after reboot)
#   ./start.sh stop       # docker compose down
#   ./start.sh status     # docker compose ps
#
# Replaces every manual step from the README:
#   1. creates .env from defaults if missing
#   2. creates models/, makes the scripts executable
#   3. mounts the keys tmpfs (KEYS_DIR) if it is not mounted yet
#   4. creates the api_key / auth.conf placeholders and enforces uid-1000
#      ownership (fixes the "placeholders created with sudo touch" trap)
#   5. resolves the llama.cpp tag -> commit SHA and builds the image
#      only if it is absent (FORCE_BUILD=1 to rebuild; SHA is still pinned)
#   6. docker compose up -d  (never plain `restart` — key rotates every up)
#   7. waits for keygen exit 0 + healthy services, prints the dashboard URL
#
# Overrides via environment:  LLAMA_VERSION=v1.0.0  FORCE_BUILD=1  WAIT_TIMEOUT=900
#
# Runs fine as root (systemd) or as your user (asks for sudo only for the
# one-line tmpfs mount, once per host boot).

set -euo pipefail
cd "$(dirname "$0")"

# ----- configuration --------------------------------------------------------
LLAMA_REPO="https://github.com/ggml-org/llama.cpp.git"
LLAMA_VERSION="${LLAMA_VERSION:-v1.0.0}"
IMAGE_TAG="llama-server:${LLAMA_VERSION}"
KEYS_UID=1000
WAIT_TIMEOUT="${WAIT_TIMEOUT:-900}"   # seconds; 15 min covers a slow cold model load
MODELS_DIR="./models"

log()  { printf '\033[1;36m▸\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

as_root() {   # escalate only when not already root
    if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

command -v docker >/dev/null 2>&1 || die "docker not found"
docker compose version >/dev/null 2>&1 || die "docker compose (v2 plugin) not available"

case "${1:-up}" in
    stop)   exec docker compose down ;;
    status) exec docker compose ps ;;
    up|start) ;;
    *) die "usage: $0 [up|stop|status]" ;;
esac

# read a single KEY=VALUE out of .env without sourcing it (no eval of user content)
get_env() {
    grep -E "^$1=" .env 2>/dev/null | tail -n1 | cut -d= -f2- | cut -d'#' -f1 | tr -d ' '
}

# ----- 1. .env --------------------------------------------------------------
if [ ! -f .env ]; then
    log "No .env found — writing defaults (edit to taste, rerun afterwards)"
    cat > .env <<'EOF'
# ---------- image ----------
IMAGE=llama-server:v1.0.0
CONTAINER_NAME=llama-server

MODEL_DIR=./models

# ---------- server tuning ----------
CONTEXT=8192             # KV cache budget lives here; keep modest on CPU
THREADS=8                # ~ physical cores minus 2
PARALLEL=1               # concurrent requests; 1 keeps memory predictable

# ---------- resources ----------
CPU_LIMIT=6
MEM_LIMIT=12g

# ---------- ui ----------
UI_CONTAINER_NAME=llama-ui
UI_PORT=8081                      # anything free on 127.0.0.1
UI_HTML_FILE=./terminal.html
UI_NGINX_CONF=./nginx-default.conf

# ---------- auth ----------
KEYS_DIR=/run/llama-keys
KEYGEN_CONTAINER_NAME=llama-keygen
KEYGEN_SCRIPT=./keygen.sh        # path to the script
EOF
    warn ".env created with defaults — review CONTEXT/THREADS/CPU_LIMIT/MEM_LIMIT for your machine"
fi

KEYS_DIR="$(get_env KEYS_DIR)";  : "${KEYS_DIR:=/run/llama-keys}"
UI_PORT="$(get_env UI_PORT)";    : "${UI_PORT:=8081}"
KEYGEN_NAME="$(get_env KEYGEN_CONTAINER_NAME)"; : "${KEYGEN_NAME:=llama-keygen}"
SRV_NAME="$(get_env CONTAINER_NAME)";           : "${SRV_NAME:=llama-server}"
UI_NAME="$(get_env UI_CONTAINER_NAME)";         : "${UI_NAME:=llama-ui}"

# ----- 2. directories & permissions -----------------------------------------
mkdir -p "$MODELS_DIR"
chmod +x ask.sh keygen.sh start.sh 2>/dev/null || true

# ----- 3. keys tmpfs (RAM-only, by design) ----------------------------------
if ! mountpoint -q "$KEYS_DIR" 2>/dev/null; then
    log "Mounting keys tmpfs at $KEYS_DIR (sudo, once per host boot)"
    as_root mkdir -p "$KEYS_DIR"
    as_root mount -t tmpfs -o "size=1m,mode=750,uid=${KEYS_UID},gid=${KEYS_UID}" tmpfs "$KEYS_DIR"
fi
mountpoint -q "$KEYS_DIR" 2>/dev/null \
    || die "$KEYS_DIR is not a tmpfs mount — refusing to put keys on disk. Mount it first (see README)."

# ----- 4. placeholder files (must exist before container creation) ----------
# Bind-mount sources must exist when compose creates the containers. They also
# must be writable by uid 1000 (the uid keygen runs as) — so we enforce that
# ownership instead of leaving whatever `sudo touch` produced behind.
for name in api_key auth.conf; do
    f="$KEYS_DIR/$name"
    if [ ! -e "$f" ]; then
        touch "$f" 2>/dev/null || as_root touch "$f"
        log "Created placeholder $f"
    fi
    if [ "$(stat -c %u "$f")" != "$KEYS_UID" ]; then
        as_root chown "${KEYS_UID}:${KEYS_UID}" "$f"
        log "Fixed ownership of $f -> uid ${KEYS_UID} (was wrongly owned)"
    fi
done

# ----- 5. image (build only if missing; SHA still hard-pinned) ---------------
if [ "${FORCE_BUILD:-0}" != "1" ] && docker image inspect "$IMAGE_TAG" >/dev/null 2>&1; then
    ok "Image $IMAGE_TAG already built — skipping (FORCE_BUILD=1 to rebuild)"
else
    log "Resolving llama.cpp ${LLAMA_VERSION} -> commit SHA via git ls-remote"
    remote="$(git ls-remote "$LLAMA_REPO" \
                    "refs/tags/${LLAMA_VERSION}" "refs/tags/${LLAMA_VERSION}^{}" \
              2>/dev/null || true)"
    # prefer the peeled (commit) SHA of annotated tags, fall back to the tag ref
    SHA="$(printf '%s\n' "$remote" | awk -v t="refs/tags/${LLAMA_VERSION}^{}" \
                                     -v p="refs/tags/${LLAMA_VERSION}" \
           '$2==t{s=$1} $2==p && s==""{s=$1} END{print s}')"
    [ -n "$SHA" ] || die "could not resolve tag ${LLAMA_VERSION} at ${LLAMA_REPO} (offline?)"
    log "Building $IMAGE_TAG from commit ${SHA:0:12} — CPU-only build, takes a while"
    docker build \
        --build-arg "LLAMA_VERSION=${LLAMA_VERSION}" \
        --build-arg "LLAMA_COMMIT_SHA=${SHA}" \
        -t "$IMAGE_TAG" .
    ok "Built and SHA-verified $IMAGE_TAG"
fi

# keep .env's IMAGE in sync with what we just ensured exists
cur_image="$(get_env IMAGE)"
if [ -z "$cur_image" ]; then
    printf 'IMAGE=%s\n' "$IMAGE_TAG" >> .env
elif [ "$cur_image" != "$IMAGE_TAG" ]; then
    sed -i -E "s|^IMAGE=.*|IMAGE=${IMAGE_TAG}|" .env
    log "Updated .env: IMAGE=${IMAGE_TAG}"
fi

# ----- 6. start ---------------------------------------------------------------
if ! ls "$MODELS_DIR"/*.gguf >/dev/null 2>&1; then
    warn "no .gguf files in $MODELS_DIR yet — the router will advertise nothing;"
    warn "drop models in and rerun this script when ready"
fi

log "docker compose up -d (a fresh API key is rotated on every up)"
docker compose up -d

# ----- 7. wait for readiness --------------------------------------------------
# keygen must exit 0 and both long-running services must pass their healthchecks
# (llama-server's start_period is 5m; a cold model load can exceed that slightly)
inspect() { docker inspect -f "$2" "$1" 2>/dev/null || echo "$3"; }

log "Waiting for health (first cold model load can take minutes)"
elapsed=0
interval=5
while :; do
    k="$(inspect "$KEYGEN_NAME" '{{.State.Status}}/{{.State.ExitCode}}' '?')"
    s="$(inspect "$SRV_NAME"  '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' '?')"
    u="$(inspect "$UI_NAME"    '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' '?')"

    case "$k" in
        exited/0) ;;
        exited/*) die "keygen failed (exit ${k#exited/}) — check: docker compose logs keygen" ;;
    esac

    if [ "$k" = "exited/0" ] && [ "$s" = "healthy" ] && [ "$u" = "healthy" ]; then
        break
    fi

    if [ "$elapsed" -ge "$WAIT_TIMEOUT" ]; then
        die "timed out after ${WAIT_TIMEOUT}s — inspect with: docker compose ps && docker compose logs"
    fi

    printf '.'
    sleep "$interval"
    elapsed=$((elapsed + interval))
done
echo

# ----- 8. done ------------------------------------------------------------------
ok "Stack is up — key rotated for this session"
printf '    dashboard : http://127.0.0.1:%s\n' "$UI_PORT"
printf '    CLI       : ./ask.sh "your prompt"\n'
printf '    status    : ./start.sh status\n'
