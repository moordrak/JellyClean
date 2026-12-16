#!/bin/bash
# =============================================================================
#  jellyclean-seerr-agent – JEDINO što JellyCleanov SSH ključ smije pokrenuti
#  na računalu na kojem radi Seerr (LXC s /opt/seerr ili Docker host).
#
#  /root/.ssh/authorized_keys:
#    from="<IP JellyCleana>",command="/usr/local/sbin/jellyclean-seerr-agent <INST>",restrict ssh-ed25519 AAAA… jellyclean-seerr <INST>
#
#  Poslana naredba stiže u $SSH_ORIGINAL_COMMAND; dopuštene su samo ove radnje:
#    status     gdje je Seerr, verzija, je li prilagodba aktivna
#    apply      datoteke prilagodbe na stdin (CSS i logotipi), ugradnja u Seerr,
#               restart Seerra samo kad se ugradnja tek dodaje
#    remove     ukloni prilagodbu i restartaj Seerr
#    restart    restartaj Seerr
#    revoke     ukloni OVAJ ključ iz authorized_keys
#
#  Prilagodba = mapa <seerr>/jellyclean/ (inject.js, style.css, logo-*) i jedan
#  redak na vrhu <seerr>/dist/index.js koji učitava inject.js. Ništa drugo u
#  Seerru se ne mijenja. Nakon ažuriranja Seerra redak nestaje; JellyClean ga
#  tada sam vrati ako je uključeno "Automatski vrati nakon ažuriranja Seerra".
#
#  Ručno zadavanje (ako se Seerr ne pronađe sam): /etc/jellyclean-seerr.conf
#    SEERR_DIR=/opt/seerr        ili    SEERR_CONTAINER=seerr
#    SEERR_UNIT=seerr            (systemd jedinica za restart, LXC način)
# =============================================================================
set -uo pipefail
AGENT_VERSION=1
INJECT_VERSION=1
KEY=${1:-}
CONF=/etc/jellyclean-seerr.conf
MARK='// JELLYCLEAN-SEERR'
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

js() { local s=${1-}; s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/ }; s=${s//$'\r'/ }; s=${s//$'\t'/ }; printf '"%s"' "$s"; }
fail() { printf '{"ok":false,"error":%s}\n' "$(js "$1")"; exit 1; }
[[ $KEY =~ ^[A-Za-z0-9]+$ ]] || fail "agent je pokrenut bez ispravnog ID-a ključa"

CMD=${SSH_ORIGINAL_COMMAND:-status}
[[ ${#CMD} -le 100 && $CMD =~ ^[A-Za-z0-9\ ._-]*$ ]] || fail "neispravna naredba"
read -r -a ARGV <<<"$CMD"
ACT=${ARGV[0]:-status}
FROMIP=${SSH_CLIENT:-}; FROMIP=${FROMIP%% *}

# ------------------------------------------------------------ pronalaženje ---
MODE= DIR= CT= UNIT=
cval() { [ -r "$CONF" ] && sed -n "s/^$1=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}[[:space:]]*\$/\1/p" "$CONF" | tail -n1; }
ex() { if [ "$MODE" = docker ]; then docker exec "$CT" "$@" </dev/null; else "$@" </dev/null; fi; }
exi() { if [ "$MODE" = docker ]; then docker exec -i "$CT" "$@"; else "$@"; fi; }   # sa stdin

locate() {
  local d u c
  c=$(cval SEERR_CONTAINER); d=$(cval SEERR_DIR); UNIT=$(cval SEERR_UNIT)
  if [ -n "$c" ]; then MODE=docker CT=$c DIR=${d:-/app}
  elif [ -n "$d" ]; then MODE=local DIR=$d
  else
    for u in seerr jellyseerr overseerr; do
      d=$(systemctl show -p WorkingDirectory --value "$u" 2>/dev/null || true)
      if [ -n "$d" ] && [ -f "$d/dist/index.js" ]; then MODE=local DIR=$d UNIT=${UNIT:-$u}; break; fi
    done
    if [ -z "$MODE" ]; then
      for d in /opt/seerr /opt/jellyseerr /opt/overseerr /app; do
        if [ -f "$d/dist/index.js" ] && [ -f "$d/package.json" ]; then MODE=local DIR=$d; break; fi
      done
    fi
    if [ -z "$MODE" ] && command -v docker >/dev/null 2>&1; then
      c=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | awk 'tolower($0) ~ /seerr/ {print $1; exit}')
      [ -n "$c" ] && MODE=docker CT=$c DIR=/app
    fi
  fi
  [ -n "$MODE" ] || fail "Seerr nije pronađen na $(hostname) (ni /opt/seerr ni Docker kontejner sa 'seerr' u nazivu). Upiši SEERR_DIR ili SEERR_CONTAINER u $CONF."
  case $DIR in /*) ;; *) fail "neispravna mapa Seerra: $DIR";; esac
  if [ "$MODE" = docker ]; then
    command -v docker >/dev/null 2>&1 || fail "docker nije instaliran na $(hostname)"
    docker inspect "$CT" >/dev/null 2>&1 || fail "Docker kontejner $CT ne postoji"
    [ "$(docker inspect -f '{{.State.Running}}' "$CT" 2>/dev/null)" = true ] || fail "Docker kontejner $CT ne radi"
  fi
  ex test -f "$DIR/dist/index.js" || fail "u $DIR nema dist/index.js - je li to Seerr?"
  if [ "$MODE" = local ] && [ -z "$UNIT" ]; then
    u=$(grep -lsx "WorkingDirectory=$DIR/\{0,1\}" /etc/systemd/system/*.service /lib/systemd/system/*.service 2>/dev/null | head -n1)
    [ -n "$u" ] && UNIT=$(basename "$u" .service)
  fi
}

seerr_version() { ex cat "$DIR/package.json" 2>/dev/null | sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1; }
is_patched() { ex grep -qF "$MARK" "$DIR/dist/index.js" 2>/dev/null; }
inject_ver() { ex cat "$DIR/jellyclean/inject.js" 2>/dev/null | sed -n 's/.*INJECT_VERSION=\([0-9]*\).*/\1/p' | head -n1; }

restart_seerr() {
  if [ "$MODE" = docker ]; then
    docker restart "$CT" >/dev/null 2>&1 || return 1
  else
    [ -n "$UNIT" ] || return 2
    systemctl restart "$UNIT" >/dev/null 2>&1 || return 1
  fi
  return 0
}

put_file() {   # put_file <lokalna datoteka> <odredište u Seerru>; 3 pokušaja (kontejner se možda upravo pokreće)
  local i
  for i in 1 2 3; do
    exi sh -c 'umask 022; cat > "$1.jc-tmp" && chmod 644 "$1.jc-tmp" && mv -f "$1.jc-tmp" "$1"' _ "$2" < "$1" 2>/dev/null && return 0
    sleep 2
  done
  return 1
}

write_inject() {
cat <<'JC_INJECT_EOF'
/* JellyClean - prilagodba Seerra (logotip i prijava). Generirano, ne uređivati. INJECT_VERSION=1 */
'use strict';
const fs = require('fs'), path = require('path'), http = require('http');
const DIR = __dirname;
const MIME = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', webp: 'image/webp', gif: 'image/gif', svg: 'image/svg+xml' };
const LOGO = { '/logo_stacked.svg': 'login', '/logo_full.svg': 'nav' };
const SKIP = /^\/(api|_next|imageproxy|avatarproxy|api-docs)(\/|$)/;
let cache = { t: 0, css: '', logos: {} };

function load() {
  const now = Date.now();
  if (now - cache.t < 2000) return cache;
  let css = '';
  try { css = fs.readFileSync(path.join(DIR, 'style.css'), 'utf8'); } catch (e) { /* nema */ }
  const logos = {};
  try {
    for (const f of fs.readdirSync(DIR)) {
      const m = /^logo-(login|nav)\.([a-z]+)$/.exec(f);
      if (m && MIME[m[2]]) logos[m[1]] = { file: path.join(DIR, f), type: MIME[m[2]] };
    }
  } catch (e) { /* nema */ }
  cache = { t: now, css: css.replace(/</g, '\\3c '), logos };
  return cache;
}

function serveLogo(req, res, which) {
  const c = load();
  const l = c.logos[which] || (which === 'nav' ? c.logos.login : null);
  if (!l) return false;
  let buf;
  try { buf = fs.readFileSync(l.file); } catch (e) { return false; }
  res.writeHead(200, {
    'Content-Type': l.type, 'Content-Length': buf.length, 'Cache-Control': 'no-cache',
    'X-Content-Type-Options': 'nosniff',
    'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; img-src data:"
  });
  res.end(req.method === 'HEAD' ? undefined : buf);
  return true;
}

function wrapHtml(req, res) {
  // HTML bez kompresije i bez 304, da se <style> može umetnuti prije </head>
  delete req.headers['accept-encoding'];
  delete req.headers['if-none-match'];
  delete req.headers['if-modified-since'];
  let done = false;
  const ow = res.write, oe = res.end;
  const tx = (chunk) => {
    if (done || chunk == null || typeof chunk === 'function') return null;
    const ct = String(res.getHeader('content-type') || '');
    if (!/text\/html/i.test(ct) || res.getHeader('content-encoding')) { done = true; return null; }
    const isStr = typeof chunk === 'string';
    const i = isStr ? chunk.indexOf('</head>') : Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength).indexOf('</head>');
    if (i < 0) return null;
    done = true;
    const css = load().css;
    if (!css) return null;
    if (res.headersSent && res.getHeader('content-length')) return null;
    if (!res.headersSent) { res.removeHeader('content-length'); res.removeHeader('etag'); }
    const tag = '<style id="jellyclean-seerr">' + css + '</style>';
    if (isStr) return chunk.slice(0, i) + tag + chunk.slice(i);
    const b = Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    return Buffer.concat([b.subarray(0, i), Buffer.from(tag, 'utf8'), b.subarray(i)]);
  };
  // Next.js pošalje zaglavlja (s Content-Length) prije tijela - za HTML ga makni, pa ide chunked
  const owh = res.writeHead;
  res.writeHead = function (code, msg, hdrs) {
    const h = (typeof msg === 'object' && msg !== null) ? msg : hdrs;
    let ct = String(res.getHeader('content-type') || '');
    if (h && !Array.isArray(h)) for (const k of Object.keys(h)) if (k.toLowerCase() === 'content-type') ct = String(h[k]);
    if (/text\/html/i.test(ct) && load().css) {
      res.removeHeader('content-length'); res.removeHeader('etag');
      if (h && !Array.isArray(h)) for (const k of Object.keys(h)) if (/^(content-length|etag)$/i.test(k)) delete h[k];
    }
    return owh.apply(this, arguments);
  };
  res.write = function (chunk, enc, cb) {
    const n = tx(chunk);
    if (n === null) return ow.apply(this, arguments);
    return ow.call(this, n, typeof enc === 'string' ? enc : 'utf8', typeof enc === 'function' ? enc : cb);
  };
  res.end = function (chunk, enc, cb) {
    const n = tx(chunk);
    if (n === null) return oe.apply(this, arguments);
    return oe.call(this, n, typeof enc === 'string' ? enc : 'utf8', typeof enc === 'function' ? enc : cb);
  };
}

function handle(req, res) {
  if (req.method !== 'GET' && req.method !== 'HEAD') return false;
  const p = (req.url || '').split('?')[0];
  if (LOGO[p]) return serveLogo(req, res, LOGO[p]);
  if (SKIP.test(p) || /\.[A-Za-z0-9]{1,8}$/.test(p)) return false;
  if (!/text\/html/.test(req.headers.accept || '')) return false;
  wrapHtml(req, res);
  return false;
}

const origEmit = http.Server.prototype.emit;
http.Server.prototype.emit = function (ev, req, res) {
  if (ev === 'request' && req && res) {
    try { if (handle(req, res)) return true; } catch (e) { console.error('[JellyClean] ' + (e && e.message)); }
  }
  return origEmit.apply(this, arguments);
};
console.log('[JellyClean] prilagodba Seerra je učitana (' + DIR + ')');
JC_INJECT_EOF
}

patch_index() {   # vraća 0 ako je redak upravo dodan, 1 ako je već bio
  local t; t=$(mktemp) || fail "mktemp"
  is_patched && { rm -f "$t"; return 1; }
  ex cat "$DIR/dist/index.js" > "$t" || { rm -f "$t"; fail "ne mogu pročitati dist/index.js"; }
  [ -s "$t" ] || { rm -f "$t"; fail "dist/index.js je prazan"; }
  local line="try{require(require(\"path\").join(__dirname,\"..\",\"jellyclean\",\"inject.js\"))}catch(e){console.error(\"[JellyClean] \"+e.message)} $MARK"
  # iza "use strict" (ako postoji), da modul ostane u strogom načinu
  awk -v L="$line" 'NR==1 && /^["\x27]use strict["\x27];?[[:space:]]*$/ {print; print L; next} NR==1 {print L} {print}' "$t" > "$t.new"
  grep -qF "$MARK" "$t.new" || { rm -f "$t" "$t.new"; fail "ugradnja u dist/index.js nije uspjela"; }
  exi sh -c 'cat > "$1"' _ "$DIR/dist/index.js" < "$t.new" || { rm -f "$t" "$t.new"; fail "ne mogu zapisati dist/index.js"; }
  rm -f "$t" "$t.new"
  return 0
}

unpatch_index() {
  local t; t=$(mktemp) || fail "mktemp"
  is_patched || { rm -f "$t"; return 1; }
  ex cat "$DIR/dist/index.js" | grep -vF "$MARK" > "$t"
  [ -s "$t" ] || { rm -f "$t"; fail "dist/index.js bi ostao prazan - prekidam"; }
  exi sh -c 'cat > "$1"' _ "$DIR/dist/index.js" < "$t" || { rm -f "$t"; fail "ne mogu zapisati dist/index.js"; }
  rm -f "$t"
  return 0
}

status_json() {
  local p=false iv rev
  is_patched && p=true
  iv=$(inject_ver)
  rev=$(ex cat "$DIR/jellyclean/rev" 2>/dev/null | head -c 80 | tr -cd 'A-Za-z0-9._-')
  printf '{"ok":true,"agent":%s,"inject":%s,"inject_installed":%s,"key":%s,"host":%s,"mode":%s,"dir":%s,"container":%s,"unit":%s,"version":%s,"patched":%s,"rev":%s,"from":%s%s}\n' \
    "$AGENT_VERSION" "$INJECT_VERSION" "$(js "$iv")" "$(js "$KEY")" "$(js "$(hostname)")" "$(js "$MODE")" "$(js "$DIR")" \
    "$(js "$CT")" "$(js "$UNIT")" "$(js "$(seerr_version)")" "$p" "$(js "$rev")" "$(js "$FROMIP")" "${1:-}"
}

restart_note() {   # dodatna polja za JSON nakon pokušaja restarta
  local rc=$1
  case $rc in
    0) printf ',"restarted":true' ;;
    2) printf ',"restarted":false,"warning":%s' "$(js "systemd jedinica Seerra nije pronađena - restartaj Seerr ručno (ili upiši SEERR_UNIT u $CONF)")" ;;
    *) printf ',"restarted":false,"warning":%s' "$(js "restart Seerra nije uspio - restartaj ga ručno")" ;;
  esac
}

case $ACT in
  status|ping)
    locate
    status_json ;;

  apply)
    locate
    T=$(mktemp -d) || fail "mktemp"
    trap 'rm -rf "$T"' EXIT
    cur= n=0
    # format: "FILE <ime>", base64 redci, "END"; najviše 12 MB ukupno
    while IFS= read -r l; do
      l=${l%$'\r'}
      if [ -z "$cur" ]; then
        case $l in
          "FILE "*) cur=${l#FILE }
                    [[ $cur =~ ^(style\.css|rev|logo-(login|nav)\.(png|jpg|jpeg|webp|gif|svg))$ ]] || fail "nedopušteno ime datoteke: $cur"
                    : > "$T/$cur.b64"; n=$((n+1)) ;;
          "") ;;
          *) fail "neispravan ulaz" ;;
        esac
      elif [ "$l" = END ]; then
        base64 -d < "$T/$cur.b64" > "$T/$cur" 2>/dev/null || fail "neispravan base64 za $cur"
        rm -f "$T/$cur.b64"; cur=
      else
        printf '%s\n' "$l" >> "$T/$cur.b64"
      fi
    done < <(head -c 12582912)
    [ -z "$cur" ] || fail "ulaz je prekinut (nedostaje END)"
    [ -f "$T/style.css" ] || fail "nedostaje style.css"
    write_inject > "$T/inject.js"
    oldiv=$(inject_ver)
    ex sh -c 'mkdir -p "$1" && chmod 755 "$1"' _ "$DIR/jellyclean" || fail "ne mogu napraviti $DIR/jellyclean"
    ex sh -c 'rm -f "$1"/logo-login.* "$1"/logo-nav.*' _ "$DIR/jellyclean"
    for f in "$T"/*; do
      b=$(basename "$f")
      [ "$b" = rev ] && continue
      put_file "$f" "$DIR/jellyclean/$b" || fail "ne mogu zapisati $b"
    done
    # rev zadnji: znak da je sve ostalo zapisano
    if [ -f "$T/rev" ]; then put_file "$T/rev" "$DIR/jellyclean/rev" || fail "ne mogu zapisati rev"; fi
    # restart samo kad se redak tek dodaje ili se promijenila verzija inject.js (Node ga drži u memoriji)
    if patch_index; then extra=',"patched_now":true'; need=1
    else extra=',"patched_now":false'; [ "$oldiv" = "$INJECT_VERSION" ] && need=0 || need=1; fi
    if [ "$need" = 1 ]; then restart_seerr; extra=$extra$(restart_note $?); fi
    status_json "$extra" ;;

  remove)
    locate
    extra=',"restarted":false'
    ex rm -rf "$DIR/jellyclean"
    if unpatch_index; then restart_seerr; extra=$(restart_note $?); fi
    status_json "$extra" ;;

  restart)
    locate
    restart_seerr; rc=$?
    status_json "$(restart_note $rc)" ;;

  revoke)
    AK=$(readlink -f /root/.ssh/authorized_keys)
    [ -f "$AK" ] || fail "authorized_keys ne postoji"
    T=$(mktemp) || fail "mktemp"
    grep -vF " jellyclean-seerr $KEY" "$AK" > "$T" || true
    cat "$T" > "$AK"; rm -f "$T"
    printf '{"ok":true,"revoked":true}\n' ;;

  *) fail "nepoznata radnja: $ACT" ;;
esac
