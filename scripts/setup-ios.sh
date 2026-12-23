#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Keep the Python environment in Application Support instead of the workspace:
# a venv inside ~/Desktop or ~/Documents triggers macOS TCC folder prompts when
# the app probes or runs it.
support="${XPIN_IOS_HOME:-$HOME/Library/Application Support/XPinPerfTest}"
venv="$support/ios-venv"
mkdir -p "$support"
if command -v uv >/dev/null; then
    export UV_CACHE_DIR="$support/uv-cache"
    uv venv --allow-existing --python 3.12 "$venv"
    uv pip install --python "$venv/bin/python" -r ios/requirements.txt
else
    "${PYTHON3:-python3}" -c 'import sys; sys.version_info >= (3, 11) or sys.exit("需要 Python 3.11 或更高版本，建议使用 3.12")'
    "${PYTHON3:-python3}" -m venv "$venv"
    "$venv/bin/python" -m pip install -r ios/requirements.txt
fi
"$venv/bin/python" -B ios/xpin_ios.py check
