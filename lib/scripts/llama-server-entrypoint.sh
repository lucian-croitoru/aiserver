#!/usr/bin/bash

# Container entrypoint for the llama-inference image.
# Loads the instance .env file (same format as /etc/llama-inference/<name>.env)
# and starts llama-server with its LLAMA_SERVER_ARGS.

set -Eeuo pipefail

ENV_FILE="${LLAMA_ENV_FILE:-/config/llama.env}"

if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: env file not found at $ENV_FILE"
    echo "Mount your instance config, e.g.:"
    echo "  docker run ... --shm-size=8g -v /path/to/instance.env:$ENV_FILE ..."
    exit 1
fi

# Load instance configuration (KEY=VALUE, multi-line LLAMA_SERVER_ARGS supported)
set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

if [[ -z "${LLAMA_SERVER_ARGS:-}" ]]; then
    echo "ERROR: LLAMA_SERVER_ARGS is not set in $ENV_FILE"
    exit 1
fi

DELAY="${LLAMA_SERVER_DELAY:-0}"
if [[ "$DELAY" -gt 0 ]]; then
    echo "Waiting ${DELAY}s before starting llama-server..."
    sleep "$DELAY"
fi

SERVER_BINARY="/usr/local/llama.cpp/build/bin/llama-server"
echo "Running: $SERVER_BINARY $LLAMA_SERVER_ARGS"
exec "$SERVER_BINARY" $LLAMA_SERVER_ARGS
