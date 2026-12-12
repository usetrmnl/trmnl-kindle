#!/usr/bin/env sh
pkill -f TRMNL.sh
pkill -f TRMNL_powerd.sh
# powerd mode with the Kindle UI stopped: remove kaf.lua (the UI's stand-in signal) and
# bring the UI back.
if pkill -f kaf.lua; then
  start lab126_gui >/dev/null 2>&1 || initctl start lab126_gui >/dev/null 2>&1
  start framework >/dev/null 2>&1 || /etc/init.d/framework start >/dev/null 2>&1
fi
# powerd mode turns the front light off: put back the level it had before, once.
FL_SAVED="$(dirname "$0")/.frontlight"
if [ -s "$FL_SAVED" ]; then
  lipc-set-prop com.lab126.powerd flIntensity "$(cat "$FL_SAVED")" >/dev/null 2>&1
  rm -f "$FL_SAVED"
fi
