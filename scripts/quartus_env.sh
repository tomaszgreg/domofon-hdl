#!/usr/bin/env bash

_quartus_env_sourced() {
  [[ "${BASH_SOURCE[0]}" != "$0" ]]
}

_quartus_env_prepend_path() {
  local entry="$1"
  [[ -d "$entry" ]] || return 0
  case ":$PATH:" in
    *":$entry:"*) ;;
    *) PATH="$entry:$PATH" ;;
  esac
}

ALTERA_PRO_ROOT="${ALTERA_PRO_ROOT:-$HOME/altera_pro/26.1}"

if [[ ! -d "$ALTERA_PRO_ROOT" ]]; then
  echo "ALTERA_PRO_ROOT does not exist: $ALTERA_PRO_ROOT" >&2
  echo "Set it explicitly, for example:" >&2
  echo "  ALTERA_PRO_ROOT=\$HOME/altera_pro/26.1 source scripts/quartus_env.sh" >&2
  echo "Quartus environment was not changed." >&2
  if _quartus_env_sourced; then
    return 1
  fi
  exit 1
fi

export ALTERA_PRO_ROOT
export QUARTUS_ROOTDIR="$ALTERA_PRO_ROOT/quartus"

_quartus_env_prepend_path "$ALTERA_PRO_ROOT/questa_fse/linux_x86_64"
_quartus_env_prepend_path "$ALTERA_PRO_ROOT/questa_fse/bin"
_quartus_env_prepend_path "$ALTERA_PRO_ROOT/qsys/bin"
_quartus_env_prepend_path "$ALTERA_PRO_ROOT/quartus/linux64"
_quartus_env_prepend_path "$ALTERA_PRO_ROOT/quartus/bin"
export PATH

echo "ALTERA_PRO_ROOT=$ALTERA_PRO_ROOT"
echo "quartus_sh=$(command -v quartus_sh || true)"
echo "qsys-script=$(command -v qsys-script || true)"
echo "vsim=$(command -v vsim || true)"

unset -f _quartus_env_sourced
unset -f _quartus_env_prepend_path
