#!/usr/bin/env bash
# tests/grown/hunt/run.sh -- classify every bug repro.
# Each B*.pie is expected to FAIL today; the observed failure mode is printed
# and compared with the expected mode recorded in README.md.
#   FRONT  pfrontc refused (front end / air-low)
#   CC     gcc refused the generated C
#   WRONG  ran, wrong exit / silent corruption
#   SIGNAL ran, died on a signal (132=SIGILL via trap, 136=SIGFPE)
set -u
cd "$(dirname "$0")"
PF=/home/user/Pridec/pfrontc
W=/tmp/grown-hunt
rm -rf "$W"; mkdir -p "$W"
for f in B*.pie z*.pie; do
  base=${f%.pie}
  rm -f "$W/$base.c" "$base.low.air" "$W/$base"x
  "$PF" "$f" --emit-c --plain >/dev/null 2>&1
  if [ -f "$base.c" ]; then
    if gcc "$base.c" -o "$W/$base"x 2>/dev/null; then
      sleep 0.2
      "$W/$base"x >/dev/null 2>&1
      rc=$?
      if [ $rc -eq 0 ]; then echo "  OK      $base"
      elif [ $rc -ge 128 ]; then echo "  SIGNAL  $base (exit $rc)"
      else echo "  WRONG   $base (exit $rc)"; fi
    else
      echo "  CC      $base"
    fi
  else
    echo "  FRONT   $base"
  fi
  rm -f "$base.c" "$base.low.air" "$W/$base"x
done
