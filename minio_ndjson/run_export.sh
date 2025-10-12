#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

IN_DOCKER="no"
[ -f "/.dockerenv" ] && IN_DOCKER="yes"
[ "${NO_VENV:-0}" = "1" ] && IN_DOCKER="yes"   # force no venv if you want

if [ "$IN_DOCKER" = "yes" ]; then
  echo "Running inside Docker (or NO_VENV=1) -> using system Python/pip (no venv)."
  # Best-effort ensure pip is available
  if ! command -v pip >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y python3-pip
  fi
  # Some python images ship only 'pip3'
  PIP_BIN="$(command -v pip || true)"
  [ -z "$PIP_BIN" ] && PIP_BIN="$(command -v pip3 || true)"
  if [ -z "$PIP_BIN" ]; then
    echo "ERROR: pip not found even after apt-get install." >&2
    exit 1
  fi
  "$PIP_BIN" install --no-cache-dir -r requirements.txt
  python3 export_and_upload.py
  exit 0
fi

# ----- Host path: use a venv -----
maybe_sudo() {
  if command -v sudo >/dev/null 2>&1; then sudo "$@"; else "$@"; fi
}

# Ensure venv support
if ! python3 -m venv --help >/dev/null 2>&1; then
  if command -v apt-get >/dev/null 2>&1; then
    echo "Installing python3-venv/python3-pip…"
    maybe_sudo apt-get update -y
    PY_MINOR="$(python3 -c 'import sys; print(sys.version_info.minor)')"
    VENV_PKG="python3.${PY_MINOR}-venv"
    if apt-cache show "${VENV_PKG}" >/dev/null 2>&1; then
      maybe_sudo apt-get install -y "${VENV_PKG}" python3-pip
    else
      maybe_sudo apt-get install -y python3-venv python3-pip
    fi
  else
    echo "Warning: no python3-venv available. Continuing may fail."
  fi
fi

# Create venv if missing
if [ ! -x ".venv/bin/python" ]; then
  rm -rf .venv
  python3 -m venv .venv
fi

PY=".venv/bin/python"
PIP=".venv/bin/pip"

# Bootstrap pip inside the venv (some distros need this)
"$PY" -m ensurepip --upgrade >/dev/null 2>&1 || true

# If pip is still missing, try to install it via system pip into the venv (rare)
if [ ! -x "$PIP" ]; then
  if command -v pip3 >/dev/null 2>&1; then
    # Install/upg pip wheel, then try ensurepip again
    pip3 install --upgrade pip wheel >/dev/null 2>&1 || true
    "$PY" -m ensurepip --upgrade >/dev/null 2>&1 || true
  fi
fi

# Final check
if ! "$PY" -m pip --version >/dev/null 2>&1; then
  echo "ERROR: pip is not available inside the venv. Set NO_VENV=1 to skip venv." >&2
  exit 1
fi

# Install deps & run
"$PY" -m pip install -U pip
"$PY" -m pip install -r requirements.txt
"$PY" export_and_upload.py
