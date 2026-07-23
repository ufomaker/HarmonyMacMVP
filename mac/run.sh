#!/bin/zsh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
"$ROOT/scripts/build_app.sh"
open "$ROOT/dist/Harmony Mac协同.app"
