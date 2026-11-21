#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
finish() {
    result=$?
    if [[ -t 0 ]]; then
        read -r -p "Нажмите Return, чтобы закрыть…" _ || true
    fi
    exit "$result"
}
trap finish EXIT
bash "$PROJECT_DIR/Scripts/setup-environment.sh"
