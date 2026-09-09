#!/bin/sh
set -eu

: "${LOOM_OLLAMA_MODEL:?Set LOOM_OLLAMA_MODEL to an explicitly chosen super-light model; no default model is loaded}"

TMP_ROOT=$(mktemp -d /tmp/loom-opencode-smoke.XXXXXX)
OPENCODE_CONFIG="$TMP_ROOT/opencode.json"
OLLAMA_LOG="$TMP_ROOT/ollama.log"
OPENCODE_LOG="$TMP_ROOT/opencode.log"
OLLAMA_PID=

MODEL=$LOOM_OLLAMA_MODEL
OLLAMA_HOST=${LOOM_OLLAMA_HOST:-127.0.0.1:11435}
TIMEOUT_SECONDS=${LOOM_E2E_TIMEOUT_SECONDS:-60}

cleanup() {
    trap - EXIT HUP INT TERM
    if [ -n "$OLLAMA_PID" ]; then
        kill "$OLLAMA_PID" >/dev/null 2>&1 || true
        wait "$OLLAMA_PID" 2>/dev/null || true
    fi
    if [ "${LOOM_E2E_KEEP:-0}" = "1" ]; then
        printf 'Kept smoke-test workspace at %s\n' "$TMP_ROOT"
    else
        rm -rf "$TMP_ROOT"
    fi
}
trap cleanup EXIT HUP INT TERM

for command in ollama opencode timeout; do
    if ! command -v "$command" >/dev/null 2>&1; then
        printf 'Missing required command: %s\n' "$command" >&2
        exit 1
    fi
done

case "$OLLAMA_HOST" in
    http://*|https://*)
        OLLAMA_BASE_URL=$OLLAMA_HOST
        ;;
    *)
        OLLAMA_BASE_URL="http://$OLLAMA_HOST"
        ;;
esac

if [ -z "${LOOM_OLLAMA_HOST:-}" ]; then
    printf 'Starting resource-limited Ollama at %s...\n' "$OLLAMA_HOST"
    OLLAMA_HOST=$OLLAMA_HOST \
    OLLAMA_CONTEXT_LENGTH=2048 \
    OLLAMA_KEEP_ALIVE=0 \
    OLLAMA_FLASH_ATTENTION=1 \
    OLLAMA_KV_CACHE_TYPE=q8_0 \
    OLLAMA_MAX_LOADED_MODELS=1 \
    OLLAMA_MAX_QUEUE=1 \
    OLLAMA_NO_CLOUD=1 \
    OLLAMA_NUM_PARALLEL=1 \
        ollama serve >"$OLLAMA_LOG" 2>&1 &
    OLLAMA_PID=$!
fi

attempt=0
until OLLAMA_HOST=$OLLAMA_HOST ollama list >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 30 ]; then
        printf 'Ollama did not become ready. Log:\n' >&2
        cat "$OLLAMA_LOG" >&2
        exit 1
    fi
    sleep 1
done

if ! OLLAMA_HOST=$OLLAMA_HOST ollama show "$MODEL" >/dev/null 2>&1; then
    if [ "${LOOM_E2E_PULL:-0}" = "1" ]; then
        printf 'Pulling %s...\n' "$MODEL"
        OLLAMA_HOST=$OLLAMA_HOST ollama pull "$MODEL"
    else
        printf 'Missing model %s. Install it once with:\n' "$MODEL" >&2
        printf '  ollama pull %s\n' "$MODEL" >&2
        printf 'Or rerun with LOOM_E2E_PULL=1 to pull it automatically.\n' >&2
        exit 1
    fi
fi

cat >"$OPENCODE_CONFIG" <<EOF
{
  "\$schema": "https://opencode.ai/config.json",
  "model": "ollama/$MODEL",
  "small_model": "ollama/$MODEL",
  "enabled_providers": ["ollama"],
  "autoupdate": false,
  "default_agent": "smoke",
  "snapshot": false,
  "share": "disabled",
  "agent": {
    "smoke": {
      "description": "Minimal provider connectivity probe with no tools",
      "mode": "primary",
      "model": "ollama/$MODEL",
      "prompt": "You are a connectivity probe. Never call tools. Return only the exact token requested by the user.",
      "permission": {"*": "deny"}
    }
  },
  "provider": {
    "ollama": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Ollama (resource-limited local smoke test)",
      "options": {"baseURL": "$OLLAMA_BASE_URL/v1"},
      "models": {
        "$MODEL": {
          "name": "$MODEL",
          "limit": {"context": 2048, "output": 64}
        }
      }
    }
  }
}
EOF

printf 'Running one no-tools OpenCode response with %s...\n' "$MODEL"
if ! OPENCODE_CONFIG="$OPENCODE_CONFIG" \
    timeout "$TIMEOUT_SECONDS" \
    opencode run --pure --agent smoke --model "ollama/$MODEL" \
    "Reply with exactly LOOM_OK and nothing else." \
    </dev/null >"$OPENCODE_LOG" 2>&1; then
    printf 'OpenCode did not complete the connectivity probe. Output:\n' >&2
    cat "$OPENCODE_LOG" >&2
    exit 1
fi

if ! grep -Fq 'LOOM_OK' "$OPENCODE_LOG"; then
    printf 'OpenCode responded, but not with the expected token. Output:\n' >&2
    cat "$OPENCODE_LOG" >&2
    exit 1
fi

printf 'PASS: OpenCode reached Ollama/%s and received the expected response.\n' "$MODEL"
