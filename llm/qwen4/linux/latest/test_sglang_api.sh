#!/usr/bin/env bash
# Run the shared OpenAI-compatible API smoke test against SGLang (default port 30000).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export BASE_URL="${BASE_URL:-http://127.0.0.1:${PORT:-30000}/v1}"
exec bash "$SCRIPT_DIR/test_api.sh"