#!/bin/sh
# Windows (Git Bash) build environment for this bootloader repo.
#
# This machine has no `make`, no usable `python3` (D:\FkDev\python312 is the
# *embeddable* distro: no pip, ignores PYTHONPATH) and no ARM toolchain in PATH.
# We therefore build a small shim dir under .blenv/bin and prepend it to PATH.
#
# Usage:  . fkclaude/scripts/win_env.sh      (source it, don't execute it)
#
# Overridable:
#   PIO_PYTHON     - python.exe used for the python3 shim
#   ARM_TOOLCHAIN  - dir containing arm-none-eabi-gcc
#   NRFUTIL_PKG    - dir containing adafruit-nrfutil.py + site-packages
#   NRFJPROG_DIR   - dir containing nrfjprog.exe

# BL_REPO_ROOT lets the rig run against a checkout that does not contain it - which is
# what testing a clean PR branch requires, since such a branch has no fkclaude/ at all.
REPO_ROOT=${BL_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE:-$0}")/../.." && pwd)}
BLENV="$REPO_ROOT/.blenv"
SHIMS="$BLENV/bin"
PYLIB="$BLENV/pylib"

: "${PIO_PYTHON:=/d/FkDev/.platformio/penv/Scripts/python.exe}"
: "${ARM_TOOLCHAIN:=/d/FkDev/.platformio/packages/toolchain-gccarmnoneeabi/bin}"
: "${NRFUTIL_PKG:=/d/FkDev/.platformio/packages/tool-adafruit-nrfutil}"
: "${NRFJPROG_DIR:=/c/Program Files/Nordic Semiconductor/nrf-command-line-tools/bin}"

mkdir -p "$SHIMS" "$PYLIB"

# --- GNU make (standalone build from github.com/mbuilov/gnumake-windows) -----
if [ ! -x "$SHIMS/make.exe" ]; then
  _found=""
  for _c in \
    /d/FkDev/cli_home/temp/claude/D--FkDev-FkProj-VSC-Adafruit-nRF52-Bootloader-OTAFIX/*/scratchpad/bin/make.exe
  do
    [ -x "$_c" ] && _found="$_c" && break
  done
  if [ -n "$_found" ]; then
    cp "$_found" "$SHIMS/make.exe"
  else
    echo "win_env: fetching GNU make for Windows..." >&2
    curl -fsSL -o "$SHIMS/make.exe" \
      https://github.com/mbuilov/gnumake-windows/raw/master/gnumake-4.4.1-x64.exe \
      || { echo "win_env: could not obtain make.exe" >&2; return 1 2>/dev/null || exit 1; }
  fi
fi

# --- intelhex (needed by tools/hexmerge.py) ---------------------------------
if [ ! -d "$PYLIB/intelhex" ]; then
  _found=""
  for _c in \
    /d/FkDev/cli_home/temp/claude/D--FkDev-FkProj-VSC-Adafruit-nRF52-Bootloader-OTAFIX/*/scratchpad/pylib
  do
    [ -d "$_c/intelhex" ] && _found="$_c" && break
  done
  if [ -n "$_found" ]; then
    cp -r "$_found/." "$PYLIB/"
  else
    echo "win_env: pip-installing intelhex into $PYLIB ..." >&2
    "$PIO_PYTHON" -m pip install --quiet --target "$PYLIB" intelhex \
      || { echo "win_env: intelhex install failed" >&2; return 1 2>/dev/null || exit 1; }
  fi
fi

# --- python3 shim ----------------------------------------------------------
cat > "$SHIMS/python3" <<EOF
#!/bin/sh
export PYTHONPATH="$(cygpath -m "$PYLIB")"
exec "$PIO_PYTHON" "\$@"
EOF
chmod +x "$SHIMS/python3"

# --- adafruit-nrfutil shim (Makefile uses it for .zip / .pkg generation) ----
cat > "$SHIMS/adafruit-nrfutil" <<EOF
#!/bin/sh
export PYTHONPATH="$(cygpath -m "$NRFUTIL_PKG/site-packages");$(cygpath -m "$PYLIB")"
exec "$PIO_PYTHON" "$(cygpath -m "$NRFUTIL_PKG/adafruit-nrfutil.py")" "\$@"
EOF
chmod +x "$SHIMS/adafruit-nrfutil"

PATH="$SHIMS:$ARM_TOOLCHAIN:$NRFJPROG_DIR:$PATH"
export PATH

# The Makefile sets MKDIR=mkdir (no -p) on Windows_NT, which fails for nested
# dirs under sh. Always pass MKDIR="mkdir -p" on the make command line.
export BL_MAKE_ARGS='MKDIR=mkdir -p'
