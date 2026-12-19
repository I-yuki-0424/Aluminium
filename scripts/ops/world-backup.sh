#!/usr/bin/env bash
# scripts/ops/world-backup.sh [run|restore-test [ARCHIVE]|status|install|--selftest]   backups of the two standing worlds (REMAINING-WORK R1, plan 106): creative (fabric121-creative)
# and survival (fabric121-survival-hard). Nothing is stopped or restarted: per world `rcon-cli save-off`, `save-all flush`, one tar.gz of the save streamed out of the running
# container (docker exec ... tar), `save-on` (also on every error exit). The save is world/, ops/whitelist/ban lists, server.properties, usercache, config/, schematics/.
#   run           every world: archive + SHA-256, verified (gzip test, tar listing, level.dat present), then kept: LOCAL_KEEP (4) generations in $BK_ROOT (default
#                 /mnt/data/forgeaip-play/backups/worlds/<world>/, about 100-250 MB each), and a copy on the owner's PC in WSL ($PC_DIR, PC_KEEP 14 generations; the PC has
#                 over 600 GB free; the ssh way of scripts/pc/host.sh). The PC copy is best effort: PC away = a line in status.json, the local copy stands. Exit 1 when a
#                 world has no verified local copy now.
#   restore-test  unpack the newest archive (or ARCHIVE) into a scratch folder beside it and check it: file count and byte size equal the archive's listing, level.dat is
#                 gzip, every region file (.mca) has a whole header and its chunk offsets lie inside the file. The scratch folder is removed. Exit 0 = restorable.
#   status        newest generation per world and where the copies are (status.json).
# A real restore (owner's decision, world stopped): `tar -xzf ARCHIVE -C <volume>/_data` after `docker stop`; this script never writes into a live world.
# Timer: scripts/ops/systemd/aip-world-backup.{service,timer} (user units, every 6 h, Persistent); `install` puts them and this script (to /mnt/data/forgeaip-play/backups/world-backup.sh) in place; run it again after a change. Off-site: the root nightly vps-backup also copies /home/coder (live volumes, not consistent).
set -uo pipefail
umask 077
BK_ROOT=${BK_ROOT:-/mnt/data/forgeaip-play/backups/worlds}
LOCAL_KEEP=${LOCAL_KEEP:-4}; PC_KEEP=${PC_KEEP:-14}
PC_HOST=${FORGEAIP_PC:-sigure@100.120.92.113}; PC_KEY=${FORGEAIP_PC_KEY:-$HOME/.ssh/vps-to-pc}; PC_DIR=${PC_DIR:-/root/aip/backups/worlds}
DOCKER=${DOCKER:-docker}
WORLDS=${WORLDS:-"creative:fabric121-creative survival:fabric121-survival-hard"}
KEEP_PATHS=(world ops.json whitelist.json banned-players.json banned-ips.json server.properties usercache.json config schematics)

say() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
pc_ssh() { ssh -T -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=8 -i "$PC_KEY" "$PC_HOST" "wsl.exe -d Ubuntu-24.04 -- bash -c \"$1\"" 2>/dev/null | tr -d '\r'; }

# prune_dir DIR KEEP: keeps the KEEP newest *.tar.gz (and their .sha256) of DIR
prune_dir() {
  local d=$1 k=$2 f
  ls -1 "$d"/*.tar.gz 2>/dev/null | sort -r | tail -n +$((k + 1)) | while read -r f; do rm -f "$f" "$f.sha256"; done
}
# region_check DIR: every .mca under DIR has a whole 8 KiB header and every chunk it lists starts and ends inside the file (the last sector may be unpadded); prints `regions N chunks M`, exit 1 on a bad file
region_check() {
  python3 -I - "$1" <<'PY'
import os, struct, sys
n = c = 0
for r, _, fs in os.walk(sys.argv[1]):
    for f in fs:
        if not f.endswith('.mca'):
            continue
        p = os.path.join(r, f); sz = os.path.getsize(p)
        if sz == 0:
            n += 1; continue   # the server creates empty region files; vanilla reads them as empty
        if sz < 8192:
            print('bad region size', p, sz); sys.exit(1)
        with open(p, 'rb') as fh:
            hdr = fh.read(4096)
            for i in range(1024):
                off = struct.unpack('>I', b'\0' + hdr[4 * i:4 * i + 3])[0]
                if off:
                    if off < 2 or off * 4096 + 5 > sz:
                        print('bad chunk offset', p, i, off, sz); sys.exit(1)
                    fh.seek(off * 4096); ln = struct.unpack('>I', fh.read(4))[0]
                    if ln < 1 or off * 4096 + 4 + ln > sz:   # the last sector of a vanilla file may be unpadded
                        print('bad chunk length', p, i, off, ln, sz); sys.exit(1)
                    c += 1
        n += 1
print('regions', n, 'chunks', c)
PY
}
# verify_archive TGZ: gzip + tar readable, the listing has level.dat; prints the file count
verify_archive() {
  gzip -t "$1" 2>/dev/null || return 1
  tar -tzf "$1" 2>/dev/null | awk '/\/level\.dat$/ { l = 1 } { n++ } END { if (!l || !n) exit 1; print n }'
}

backup_world() {   # backup_world NAME CONTAINER
  local w=$1 c=$2 d="$BK_ROOT/$1" ts tmp out sha ok=0 n rc
  mkdir -p "$d" || return 1
  [ "$($DOCKER inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] || { say "$w: $c is not running: skipped"; return 2; }
  ts=$(date -u +%Y%m%dT%H%M%SZ); tmp="$d/.tmp-$ts"; out="$d/$w-$ts.tar.gz"
  $DOCKER exec "$c" rcon-cli save-off >/dev/null || { say "$w: save-off failed: nothing copied"; return 1; }
  # save-on is sent after the copy whatever happened (a signal sends save-on to every world: trap in run(); a kill -9 leaves it off until the next run, which sends save-on first)
  { $DOCKER exec "$c" rcon-cli save-all flush >/dev/null && $DOCKER exec "$c" tar -C /data -czf - "${KEEP_PATHS[@]}" > "$tmp" 2>"$tmp.err"; }; rc=$?
  $DOCKER exec "$c" rcon-cli save-on >/dev/null && ok=1
  [ "$ok" = 1 ] || say "$w: save-on FAILED: the world keeps autosave off; run it by hand"
  [ "$rc" = 0 ] || { say "$w: flush or tar exit $rc: $(head -c 200 "$tmp.err" 2>/dev/null)"; rm -f "$tmp" "$tmp.err"; return 1; }
  rm -f "$tmp.err"
  n=$(verify_archive "$tmp") || { say "$w: the archive does not verify"; rm -f "$tmp"; return 1; }
  mv "$tmp" "$out"; (cd "$d" && sha256sum "$(basename "$out")" > "$out.sha256")
  sha=$(cut -c1-12 "$out.sha256")
  say "$w: $out $(du -h "$out" | cut -f1), $n files, sha $sha"
  prune_dir "$d" "$LOCAL_KEEP"
  pc_copy "$w" "$out" && PC_NOTE=ok || PC_NOTE="not copied"
  jq -n --arg w "$w" --arg f "$(basename "$out")" --arg sha "$sha" --argjson n "$n" --arg pc "$PC_NOTE" --arg t "$ts" --argjson b "$(stat -c %s "$out")" \
    '{world: $w, newest: $f, bytes: $b, files: $n, sha12: $sha, pc: $pc, at: $t}' > "$d/status.json"
  return 0
}
# pc_copy WORLD FILE: stream FILE to the PC, compare the SHA-256 there, then keep PC_KEEP generations
pc_copy() {
  local w=$1 f=$2 b want got
  b=$(basename "$f"); want=$(cut -d' ' -f1 "$f.sha256")
  got=$(pc_ssh "mkdir -p $PC_DIR/$w && cat > $PC_DIR/$w/$b.tmp && sha256sum $PC_DIR/$w/$b.tmp" < "$f" | awk '{print $1}')
  if [ "$got" = "$want" ]; then
    pc_ssh "cd $PC_DIR/$w && mv $b.tmp $b && echo $want  $b > $b.sha256 && ls -1 *.tar.gz | sort -r | tail -n +$((PC_KEEP + 1)) | while read x; do rm -f \$x \$x.sha256; done" >/dev/null
    say "$w: copy on the PC verified"; return 0
  fi
  pc_ssh "rm -f $PC_DIR/$w/$b.tmp" >/dev/null; say "$w: PC copy failed or PC away (the local copy stands)"; return 1
}

run() {
  local rc=0 e w c r
  exec 9> "$BK_ROOT/.lock" && flock -n 9 || { say "another backup is running: nothing done"; return 1; }
  for e in $WORLDS; do $DOCKER exec "${e#*:}" rcon-cli save-on >/dev/null 2>&1; done   # a run cut off between save-off and save-on must not leave autosave off
  trap 'for e in $WORLDS; do $DOCKER exec "${e#*:}" rcon-cli save-on >/dev/null 2>&1; done; exit 1' INT TERM HUP
  for e in $WORLDS; do w=${e%%:*}; c=${e#*:}; backup_world "$w" "$c"; r=$?; [ $r = 1 ] && rc=1; done
  return $rc
}

restore_test() {   # restore_test [ARCHIVE]: unpack into a scratch folder, compare, check regions
  local e w a rc=0 s n bytes fn fb rgo
  for e in $WORLDS; do
    w=${e%%:*}; a=${1:-$(ls -1 "$BK_ROOT/$w"/*.tar.gz 2>/dev/null | sort | tail -1)}
    [ -n "$a" ] || { say "$w: no archive"; rc=1; continue; }
    s=$(mktemp -d "$BK_ROOT/.restore-test.XXXXXX") || return 1
    n=$(tar -tzf "$a" | grep -vc '/$'); bytes=$(tar -tvzf "$a" | awk '$1 !~ /^d/ { b += $3 } END { print b + 0 }')
    if tar -xzf "$a" -C "$s"; then
      fn=$(find "$s" -type f | wc -l); fb=$(find "$s" -type f -printf '%s\n' | awk '{ b += $1 } END { print b + 0 }')
      if [ "$fn" = "$n" ] && [ "$fb" = "$bytes" ] && gzip -t "$s/world/level.dat" 2>/dev/null && rgo=$(region_check "$s/world"); then
        say "$w: restore test OK: $(basename "$a"): $fn files, $fb bytes equal to the archive, level.dat gzip, $rgo"
      else say "$w: restore test FAILED: $(basename "$a"): files $fn of $n, bytes $fb of $bytes ${rgo:-}"; rc=1; fi
    else say "$w: unpack failed"; rc=1; fi
    rm -rf "$s"; [ -n "${1:-}" ] && break
  done
  return $rc
}

status() { for e in $WORLDS; do cat "$BK_ROOT/${e%%:*}/status.json" 2>/dev/null || echo "{\"world\":\"${e%%:*}\",\"newest\":null}"; done; }

selftest() {
  local tmp ok=0 bad=0; tmp=$(mktemp -d) || exit 1; trap "rm -rf '$tmp'" EXIT
  t() { if eval "$2"; then ok=$((ok + 1)); else bad=$((bad + 1)); echo "FAIL: $1" >&2; fi; }
  # a stand-in docker: logs every call; `exec C tar ...` tars the fixture /data of $tmp/data; `exec C rcon-cli X` answers
  mkdir -p "$tmp/data/world/region" "$tmp/data/config"; echo c > "$tmp/data/config/c"; echo '{}' > "$tmp/data/ops.json"; for f in whitelist.json banned-players.json banned-ips.json server.properties usercache.json; do echo x > "$tmp/data/$f"; done; mkdir -p "$tmp/data/schematics"; echo s > "$tmp/data/schematics/a"
  printf 'nbt' | gzip > "$tmp/data/world/level.dat"
  python3 -I - "$tmp/data/world/region/r.0.0.mca" <<'PY'
import struct, sys
b = bytearray(8192 + 4096); b[0:4] = struct.pack('>I', (2 << 8) | 1); b[8192:8196] = struct.pack('>I', 100); open(sys.argv[1], 'wb').write(b)
PY
  cat > "$tmp/docker" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$tmp/calls"
case \$1 in
  inspect) echo true;;
  exec) shift; shift; case \$1 in rcon-cli) echo ok;; tar) shift 3; [ -e "$tmp/tarfail" ] && exit 2; tar -C "$tmp/data" "\$@";; esac;;
esac
EOF
  chmod +x "$tmp/docker"
  export BK_ROOT=$tmp/bk DOCKER=$tmp/docker WORLDS="creative:cc" LOCAL_KEEP=2 PC_HOST=nobody@127.0.0.1 PC_KEY=/nonexistent
  pc_copy() { return 1; }   # no ssh in the selftest
  mkdir -p "$BK_ROOT"; run >/dev/null; sleep 1; run >/dev/null; sleep 1; run >/dev/null
  t "three runs, two generations kept" '[ "$(ls "$BK_ROOT"/creative/*.tar.gz | wc -l)" = 2 ] && [ "$(ls "$BK_ROOT"/creative/*.sha256 | wc -l)" = 2 ]'
  t "order: save-off, flush, tar, save-on" '[ "$(grep -v inspect "$tmp/calls" | sed -n 2,5p | awk "{print (\$3==\"tar\") ? \"tar\" : \$4}" | tr "\n" " ")" = "save-off save-all tar save-on " ]'
  t "the world is never stopped, restarted or removed" '! grep -qE "(^| )(stop|restart|kill|rm|down)( |$)" "$tmp/calls"'
  t "status.json written" '[ "$(jq -r .world "$BK_ROOT/creative/status.json")" = creative ]'
  t "restore test passes" 'restore_test >/dev/null && ! ls -d "$BK_ROOT"/.restore-test.* 2>/dev/null'
  : > "$tmp/calls"; touch "$tmp/tarfail"; run >/dev/null; r=$?
  t "tar failure: exit 1, save-on still sent, no archive added" '[ $r = 1 ] && grep -q "save-on" "$tmp/calls" && [ "$(ls "$BK_ROOT"/creative/*.tar.gz | wc -l)" = 2 ]'
  rm -f "$tmp/tarfail"
  python3 -I -c "
import sys; p=sys.argv[1]; b=bytearray(open(p,'rb').read()); b[0:4]=bytes([0,0,9,3]); open(p,'wb').write(b)" "$tmp/data/world/region/r.0.0.mca"
  sleep 1; run >/dev/null
  t "a region with a chunk outside the file fails the restore test" '! restore_test >/dev/null'
  echo "world-backup selftest: $ok ok, $bad failed"; [ "$bad" = 0 ]
}

case ${1:-run} in
  run) run;;
  restore-test) restore_test "${2:-}";;
  status) status;;
  install)   # the script to its stable path (a removed worktree must not break the timer), the units, the timer on
    here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); mkdir -p "$(dirname "$BK_ROOT")" "$HOME/.config/systemd/user"
    install -m 755 "$here/world-backup.sh" "$(dirname "$BK_ROOT")/world-backup.sh"
    cp "$here"/systemd/aip-world-backup.{service,timer} "$HOME/.config/systemd/user/"
    systemctl --user daemon-reload && systemctl --user enable --now aip-world-backup.timer && systemctl --user list-timers aip-world-backup.timer --no-pager;;
  --selftest) selftest;;
  *) sed -n 2,6p "$0"; exit 2;;
esac
