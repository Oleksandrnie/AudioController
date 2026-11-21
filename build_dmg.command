#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
finish() {
    result=$?
    if [[ "$result" -eq 0 ]]; then
        printf '\nСборка завершена. Приложение находится в build/, DMG — в installers/.\n'
    else
        printf '\nСборка завершилась с ошибкой (код %s). Подробности выше.\n' "$result" >&2
    fi
    if [[ -t 0 ]]; then
        read -r -p "Нажмите Return, чтобы закрыть…" _ || true
    fi
}
trap finish EXIT
printf 'Сборка AudioController…\nПроект: %s\n\n' "$PROJECT_DIR"
bash "$PROJECT_DIR/Scripts/build-installer.sh"
