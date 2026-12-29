#!/bin/bash
# Restore a Cairn server from a verified backup, or rehearse the whole cycle.
#
#   scripts/disaster-recovery.sh restore <backup.sqlite> <target-dir>
#       Verifies the backup, copies database, grants and manifest into an empty
#       target directory (mode 0700/0600), proves the copy is byte-identical by
#       verifying it again, then opens it once to migrate the schema and print stats.
#   scripts/disaster-recovery.sh drill <db> <grants> <work-dir>
#       Backs up a live store, restores the backup into <work-dir>/restored, starts a
#       server on the restored copy and checks /healthz. Never touches the source.
#
# CAIRN_SERVER overrides the binary (default target/debug/cairn-server, or
# cairn-server on PATH when there is no debug build).
set -euo pipefail
if [ -n "${CAIRN_SERVER:-}" ]; then
  SERVER=$CAIRN_SERVER
elif [ -x target/debug/cairn-server ]; then
  SERVER=target/debug/cairn-server
else
  SERVER=$(command -v cairn-server || echo target/debug/cairn-server)
fi
umask 077

# The drill's throwaway server, stopped on every exit path (die exits the shell,
# so a RETURN trap would never run).
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

die() { echo "error: $*" >&2; exit 1; }
[ -x "$SERVER" ] || die "no server binary at $SERVER (run cargo build -p cairn-server)"

restore() {
  local backup=$1 target=$2
  [ -f "$backup" ] || die "no backup at $backup"
  local stem=${backup%.sqlite}
  "$SERVER" admin backup verify "$backup"
  [ -f "$backup.json" ] || die "no manifest beside $backup"
  if [ -e "$target" ] && [ -n "$(ls -A "$target")" ]; then
    die "$target is not empty; restore into a fresh directory"
  fi
  mkdir -p -m 700 "$target"
  local name; name=$(basename "$stem")
  cp "$backup" "$target/$name.sqlite"
  cp "$backup.json" "$target/$name.sqlite.json"
  if [ -f "$stem.grants.json" ]; then
    cp "$stem.grants.json" "$target/$name.grants.json"
  fi
  # The manifest digests prove the copy is byte-identical before anything opens it.
  "$SERVER" admin backup verify "$target/$name.sqlite"
  mv "$target/$name.sqlite" "$target/cairn.sqlite"
  [ -f "$target/$name.grants.json" ] && mv "$target/$name.grants.json" "$target/grants.json"
  mv "$target/$name.sqlite.json" "$target/restored-from.json"
  if [ -f "$target/grants.json" ]; then
    "$SERVER" admin stats --db "$target/cairn.sqlite" --grants "$target/grants.json"
  else
    echo "warning: the backup holds no grants; copy grants.json into $target before serving" >&2
  fi
  echo "Restored into $target. Review current grants and revocations before serving."
}

drill() {
  local db=$1 grants=$2 work=$3
  mkdir -p -m 700 "$work"
  local out
  out=$("$SERVER" admin backup create --db "$db" --grants "$grants" --out "$work/backups")
  echo "$out"
  local backup=${out#Verified backup: }
  restore "$backup" "$work/restored"
  local log="$work/server.log"
  # Keep the quotas stored in the restored database and keep the copy local even in a service shell.
  CAIRN_BIND=127.0.0.1 CAIRN_PORT=0 CAIRN_WEB_ORIGIN="" CAIRN_QUOTAS="" CAIRN_METRICS_TOKEN="" \
    "$SERVER" "$work/restored/cairn.sqlite" "$work/restored/grants.json" >"$log" 2>&1 &
  server_pid=$!
  local url=""
  for _ in $(seq 50); do
    url=$(head -n1 "$log" 2>/dev/null | grep -o 'http://[^ ]*' || true)
    [ -n "$url" ] && break
    sleep 0.1
  done
  [ -n "$url" ] || die "restored server did not start: $(cat "$log")"
  local health; health=$(curl -q --noproxy "*" -fsS "$url/healthz") || die "restored server is unhealthy"
  [ "$health" = "ok" ] || die "unexpected health answer: $health"
  echo "Drill passed: restored server at $url is healthy"
  cleanup
  server_pid=""
}

case "${1:-}" in
  restore) [ $# -eq 3 ] || die "usage: $0 restore <backup.sqlite> <target-dir>"; restore "$2" "$3" ;;
  drill) [ $# -eq 4 ] || die "usage: $0 drill <db> <grants> <work-dir>"; drill "$2" "$3" "$4" ;;
  *) die "usage: $0 restore <backup.sqlite> <target-dir> | drill <db> <grants> <work-dir>" ;;
esac
