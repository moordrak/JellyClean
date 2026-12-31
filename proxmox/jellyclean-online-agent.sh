#!/bin/bash
# JellyClean - agent za Online Storage (radi na NAS-u, kao root).
#
# Pokreće se samo preko SSH ključa JellyCleana (command="... agent.sh <mapa s postavkama>",restrict).
# Prebacuje mape filmova i serija između NAS-a i online pohrane rcloneom. Pravila koja vrijede uvijek:
#   • naziv filma ili serije je JEDNA mapa unutar zadanog korijena (bez /, .., i naziva koji počinju točkom ili crticom)
#   • kopija se briše samo ako ju je napravio ovaj agent i ako izvor još postoji
#   • izvor na NAS-u agent nikad ne dira; to radi JellyClean (Kanta)
#   • ono što je na online pohrani ne briše se, nego premješta u kantu na toj pohrani
AGENT_VERSION=4
set -u
export LC_ALL=C
CONFDIR=${1:-/etc/jellyclean-online}
CONF=$CONFDIR/agent.conf
RUN=${JC_ONLINE_RUN:-/run/jellyclean-online}
PEND=$CONFDIR/pending

command -v jq >/dev/null 2>&1 || { echo '{"ok":false,"error":"na NAS-u nedostaje jq"}'; exit 0; }
fail() { jq -cn --arg e "$1" '{ok:false,error:$e}'; exit 0; }
[ -r "$CONF" ] || fail "nema postavki agenta ($CONF)"
# postavke: RCLONE_CONF, REMOTE (npr. pohrana:media/movies), LOCAL, VIEW, OWNER (uid:gid), INST
# serije (nije obavezno): TV_REMOTE, TV_LOCAL, TV_VIEW
# nije obavezno: FILES (datoteka odjednom, svi poslovi zajedno, 1-8), SSH_CMD (naredba kojom rclone otvara SFTP, npr. kroz postojeći SSH tunel)
. "$CONF"
export RCLONE_CONFIG=$RCLONE_CONF
FILES=${FILES:-1}
case $FILES in [1-8]) ;; *) FILES=1 ;; esac
[ -z "${SSH_CMD:-}" ] || export RCLONE_SFTP_SSH=$SSH_CMD
command -v rclone >/dev/null 2>&1 || fail "na NAS-u nedostaje rclone"
mkdir -p "$RUN" "$PEND"
chmod 700 "$RUN"
REMOTE=${REMOTE%/}; LOCAL=${LOCAL%/}; VIEW=${VIEW%/}
[ -n "$REMOTE" ] && [ -n "$LOCAL" ] || fail "nepotpune postavke agenta"
TV_REMOTE=${TV_REMOTE:-}; TV_LOCAL=${TV_LOCAL:-}; TV_VIEW=${TV_VIEW:-}
TV_REMOTE=${TV_REMOTE%/}; TV_LOCAL=${TV_LOCAL%/}; TV_VIEW=${TV_VIEW%/}
TRASH=${REMOTE}-jellyclean-kanta
TV_TRASH=${TV_REMOTE:+${TV_REMOTE}-jellyclean-kanta}
RC=(rclone --contimeout 20s --timeout 5m --retries 3 --low-level-retries 10)

FILM= ID= J= KIND= W=film
dec() { printf '%s' "${1:-}" | tr '_-' '/+' | base64 -d 2>/dev/null; printf x; }
kind() {   # prazno = filmovi, tv = serije
  KIND=${1:-}
  case $KIND in
    "") ;;
    tv) [ -n "$TV_REMOTE" ] && [ -n "$TV_LOCAL" ] && [ -n "$TV_VIEW" ] || fail "mape za serije nisu postavljene na NAS-u"
        REMOTE=$TV_REMOTE; LOCAL=$TV_LOCAL; VIEW=$TV_VIEW; TRASH=$TV_TRASH; W=serija ;;
    *) fail "nepoznata vrsta" ;;
  esac
}
film() {   # $1 = naziv mape (base64), $2 = tv za serije
  FILM=$(dec "${1:-}"); FILM=${FILM%x}
  [ -n "$FILM" ] || fail "nedostaje naziv filma"
  case $FILM in */*|.*|-*|*[[:cntrl:]]*) fail "neispravan naziv mape" ;; esac
  [ "${#FILM}" -le 250 ] || fail "predug naziv mape"
  kind "${2:-}"
  ID=$(printf '%s' "${KIND:+$KIND/}$FILM" | sha1sum | cut -c1-16)
  [ "${#ID}" = 16 ] || fail "neispravan naziv mape"
  J=$RUN/$ID
}
pstart() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f20; }
alive() {   # radi li još proces posla (PID + vrijeme pokretanja, da ne pogodi tuđi proces)
  local p s
  p=$(cat "$J/pid" 2>/dev/null) || return 1
  s=$(cat "$J/start" 2>/dev/null) || return 1
  [ -n "$p" ] && [ -n "$s" ] && [ "$(pstart "$p")" = "$s" ]
}
local_has() { [ -d "$LOCAL/$FILM" ] && [ -n "$(find "$LOCAL/$FILM" -type f -print -quit 2>/dev/null)" ]; }
remote_state() {  # ima | nema | greska
  local out rc
  out=$("${RC[@]}" lsf --max-depth 1 "$REMOTE/$FILM" 2>/dev/null); rc=$?
  if [ $rc = 0 ]; then if [ -n "$out" ]; then echo ima; else echo nema; fi
  elif [ $rc = 3 ]; then echo nema
  else echo greska; fi
}
REL=
relpath() {   # $1 = putanja unutar pohrane (base64): bez .., praznih dijelova i dijelova koji počinju točkom ili crticom
  REL=$(dec "${1:-}"); REL=${REL%x}
  case /$REL/ in *//*|*/.*|*/-*|*[[:cntrl:]]*) fail "neispravna putanja" ;; esac
  [ "${#REL}" -le 3000 ] || fail "preduga putanja"
}
rtype() {   # mapa | datoteka | nema | greska
  local out rc
  out=$("${RC[@]}" lsjson --stat "$1" 2>/dev/null); rc=$?
  case $rc in
    0) case $(printf '%s' "$out" | jq -r '.IsDir' 2>/dev/null) in true) echo mapa ;; false) echo datoteka ;; *) echo greska ;; esac ;;
    3|4) echo nema ;;
    *) echo greska ;;
  esac
}
is_crypt() { rclone listremotes --long 2>/dev/null | awk -v r="${REMOTE%%:*}:" '$1==r && $2=="crypt"{f=1} END{exit !f}'; }
clear_marks() { rm -f "${PEND:?}/${ID:?}" "${PEND:?}/${ID:?}.checked"; }
clear_job() { rm -rf "${RUN:?}/${ID:?}"; }
refresh_view() { pkill -HUP -f "rclone mount .* $VIEW( |\$)"; }

# ------------------------------------------------------------ posao u pozadini ---
# FILES vrijedi za sve poslove zajedno: kroz jednu SSH vezu poslužitelji obično puštaju 10 kanala,
# a rclone za kontrolni zbroj svake datoteke otvori još jedan. Svaki posao dobije barem jednu datoteku.
take_files() {
  local me=$J d n used=0
  exec 8>"$RUN/files.lock"; flock -w 30 8
  for d in "$RUN"/*/; do
    J=${d%/}; [ "$J" != "$me" ] && [ -f "$J/files" ] && alive && used=$((used + $(cat "$J/files")))
  done
  J=$me; n=$((FILES - used))
  [ $n -ge 1 ] || n=1
  echo $n > "$J/files"
  exec 8>&-
}
stage() { printf '%s' "$1" > "$J/phase"; }
finish() { printf '%s' "$2" > "$J/error"; stage "$1"; exit 0; }
run_rclone() {   # $1 = dnevnik, ostalo = argumenti
  local log=$1; shift
  "${RC[@]}" --use-json-log --stats 1s --stats-log-level NOTICE --log-file "$log" "$@" </dev/null >/dev/null 2>&1 &
  echo $! > "$J/rpid"
  wait $!
}
last_error() { jq -rR 'fromjson? | select(.level=="error" or .level=="critical") | .msg' "$1" 2>/dev/null | tail -n1 | cut -c1-300; }
worker() {
  local src dst
  if [ "$OP" = up ]; then src=$LOCAL/$FILM; dst=$REMOTE/$FILM
  else src=$REMOTE/$FILM; dst=$LOCAL/$FILM; fi
  stage copy
  # zadano je jedna datoteka = jedna veza: pohrana ih obično dopušta malo, a dio treba ostati za gledanje
  take_files
  run_rclone "$J/copy.log" copy --transfers "$(cat "$J/files")" --checkers 2 --multi-thread-streams 1 --create-empty-src-dirs "$src" "$dst" \
    || finish failed "Kopiranje nije uspjelo: $(last_error "$J/copy.log")"
  if [ "$OP" = down ] && [ -n "${OWNER:-}" ]; then chown -R "$OWNER" "$dst"; fi
  stage check
  if is_crypt; then      # kriptirana pohrana: zbroj se izračuna iz lokalne kopije, bez ponovnog skidanja
    run_rclone "$J/check.log" cryptcheck --checkers 2 "$LOCAL/$FILM" "$REMOTE/$FILM" \
      || finish failed "Usporedba je našla razliku: $(last_error "$J/check.log")"
    ! grep -q 'hashes could not be checked' "$J/check.log" || run_rclone "$J/check2.log" check --download --checkers 2 "$src" "$dst" \
      || finish failed "Usporedba je našla razliku: $(last_error "$J/check2.log")"
    printf ok > "$PEND/$ID.checked"
    finish done ""
  fi
  # usporedba kontrolnih zbrojeva; ako ih pohrana ne zna izračunati, usporedi preuzimanjem
  run_rclone "$J/check.log" check --checkers 2 "$src" "$dst" \
    || finish failed "Usporedba je našla razliku: $(last_error "$J/check.log")"
  if grep -q 'hashes could not be checked' "$J/check.log"; then
    run_rclone "$J/check2.log" check --download --checkers 2 "$src" "$dst" \
      || finish failed "Usporedba je našla razliku: $(last_error "$J/check2.log")"
  fi
  printf ok > "$PEND/$ID.checked"
  finish done ""
}

job_json() {   # stanje jednog posla
  local d=$1 name op kind phase err rpid conns=0 st rd=0 size run=false tun=false
  J=$d
  name=$(cat "$d/name"); op=$(cat "$d/op"); kind=$(cat "$d/kind" 2>/dev/null); size=$(cat "$d/size" 2>/dev/null); rpid=$(cat "$d/rpid" 2>/dev/null)
  alive && run=true
  phase=$(cat "$d/phase" 2>/dev/null); err=$(cat "$d/error" 2>/dev/null)
  if [ $run = false ]; then
    case $phase in done|failed) ;; *) phase=failed; err="Posao na NAS-u je prekinut" ;; esac
  fi
  [ $run = true ] && [ "$phase" = copy ] && [ -n "${SSH_CMD:-}" ] && tun=true
  st=$(tail -n 40 "$d/copy.log" 2>/dev/null | jq -cR 'fromjson? | .stats // empty' 2>/dev/null | tail -n1)
  if [ $run = true ] && [ -n "$rpid" ]; then
    conns=$(ss -tnpH state established 2>/dev/null | grep -c "pid=$rpid,")
    [ "$phase" = check ] && rd=$(sed -n 's/^rchar: //p' "/proc/$rpid/io" 2>/dev/null)
  fi
  jq -cn --arg n "$name" --arg op "$op" --arg k "$kind" --arg ph "$phase" --arg e "$err" --argjson s "${st:-null}" --argjson c "${conns:-0}" \
     --argjson rd "${rd:-0}" --argjson sz "${size:-0}" --argjson t $tun '
    {name:$n, kind:$k, op:$op, phase:$ph, error:$e, size:$sz, bytes:($s.bytes//0), total:($s.totalBytes//0),
     speed:([$s.transferring[]?|(.speedAvg//.speed//0)]|add//0), avg:($s.speed//0), eta:$s.eta, conns:$c, files:(if $t then ([$s.transferring[]?]|length) else 0 end), check_read:$rd}'
}

# --------------------------------------------------------------------- naredbe ---
if [ "${2:-}" = --worker ]; then   # pokreće ga samo "start" ispod
  film "${4:-}" "${5:-}"; OP=$3; worker; exit 0
fi
set -f
# shellcheck disable=SC2086
set -- ${SSH_ORIGINAL_COMMAND:-version}
set +f
CMD=$1; shift
case $CMD in
  version)
    [ -d "$LOCAL" ] || fail "mapa s filmovima ne postoji: $LOCAL"
    m=false; mountpoint -q "$VIEW" && m=true
    tv=null
    if [ -n "$TV_REMOTE" ]; then
      [ -d "$TV_LOCAL" ] || fail "mapa sa serijama ne postoji: $TV_LOCAL"
      tm=false; mountpoint -q "$TV_VIEW" && tm=true
      tv=$(jq -cn --arg r "$TV_REMOTE" --argjson m $tm '{remote:$r,view_mounted:$m}')
    fi
    jq -cn --argjson v $AGENT_VERSION --arg r "$REMOTE" --arg l "$LOCAL" --arg w "$VIEW" --arg rv "$(rclone version | head -n1)" \
      --argjson m $m --argjson tv "$tv" '{ok:true,version:$v,remote:$r,local:$l,view:$w,rclone:$rv,view_mounted:$m,tv:$tv}' ;;
  about)
    out=$("${RC[@]}" about --json "${REMOTE%%:*}:" 2>/dev/null)
    fr=$(df -B1 --output=avail "$LOCAL" | tail -n1 | tr -d ' ')
    jq -cn --argjson a "${out:-null}" --argjson f "${fr:-0}" '{ok:true,remote:$a,local_free:$f}' ;;
  status)
    for d in "$RUN"/*/; do [ -f "$d/name" ] && job_json "${d%/}"; done | jq -cs '{ok:true,jobs:.}' ;;
  start)
    OP=${1:-}; [ "$OP" = up ] || [ "$OP" = down ] || fail "nepoznat smjer"
    film "${2:-}" "${3:-}"
    exec 9>"$RUN/lock"; flock -w 30 9 || fail "agent je zauzet"
    if alive; then fail "taj posao već radi"; fi
    rs=$(remote_state); [ "$rs" != greska ] || fail "online pohrana ne odgovara"
    mine=$(cat "$PEND/$ID" 2>/dev/null)
    if [ "$OP" = up ]; then
      local_has || fail "$W ne postoji na NAS-u"
      [ "$rs" = nema ] || [ "$mine" = up ] || fail "$W s tim nazivom već postoji na online pohrani"
      size=$(du -sb "$LOCAL/$FILM" | cut -f1)
    else
      [ "$rs" = ima ] || fail "$W ne postoji na online pohrani"
      [ ! -e "$LOCAL/$FILM" ] || [ "$mine" = down ] || fail "$W s tim nazivom već postoji na NAS-u"
      size=$("${RC[@]}" size --json "$REMOTE/$FILM" 2>/dev/null | jq -r '.bytes // 0')
    fi
    clear_job; clear_marks; mkdir -p "$J"
    printf '%s' "$FILM" > "$J/name"; printf '%s' "$OP" > "$J/op"; printf '%s' "$KIND" > "$J/kind"; printf '%s' "$size" > "$J/size"; printf copy > "$J/phase"
    printf '%s' "$OP" > "$PEND/$ID"
    setsid bash "$0" "$CONFDIR" --worker "$OP" "$2" "$KIND" </dev/null >/dev/null 2>&1 9>&- &
    p=$!; pstart $p > "$J/start"; echo $p > "$J/pid"
    jq -cn --argjson s "${size:-0}" '{ok:true,size:$s}' ;;
  cancel)   # zaustavi i obriši nedovršenu ili nepotrebnu kopiju
    film "${1:-}" "${2:-}"
    op=$(cat "$PEND/$ID" 2>/dev/null) || fail "nema započetog posla"
    if alive; then
      p=$(cat "$J/pid"); kill -TERM -- "-$p" 2>/dev/null
      for _ in $(seq 1 40); do alive || break; sleep 0.25; done
      alive && kill -KILL -- "-$p" 2>/dev/null
      sleep 0.5
    fi
    if [ "$op" = up ]; then
      local_has || fail "original na NAS-u ne postoji - kopija NIJE obrisana"
      [ "$(remote_state)" = nema ] || "${RC[@]}" purge "$REMOTE/${FILM:?}" 2>/dev/null
      [ "$(remote_state)" = nema ] || fail "nedovršena kopija nije obrisana s online pohrane"
      refresh_view
    else
      [ "$(remote_state)" = ima ] || fail "$W se na online pohrani ne vidi - kopija na NAS-u NIJE obrisana"
      rm -rf "${LOCAL:?}/${FILM:?}"
      [ ! -e "$LOCAL/$FILM" ] || fail "nedovršena kopija nije obrisana s NAS-a"
    fi
    clear_job; clear_marks
    echo '{"ok":true}' ;;
  forget)   # posao je gotov do kraja
    film "${1:-}" "${2:-}"
    if alive; then fail "posao još radi"; fi
    clear_job; clear_marks
    echo '{"ok":true}' ;;
  seen)     # neka se promjena na online pohrani odmah vidi u mapi za gledanje
    film "${1:-}" "${2:-}"; refresh_view; sleep 1
    s=false; [ -n "$(ls -A "$VIEW/$FILM" 2>/dev/null)" ] && s=true
    jq -cn --argjson s $s '{ok:true,seen:$s}' ;;
  trash)    # nakon vraćanja na NAS: online kopija ide u kantu na online pohrani
    film "${1:-}" "${2:-}"
    [ "$(cat "$PEND/$ID" 2>/dev/null)" = down ] && [ -f "$PEND/$ID.checked" ] || fail "kopija na NAS-u nije provjerena"
    local_has || fail "kopije nema na NAS-u"
    # Jellyfin praznu mapu smatra nedostupnom i ne zaboravlja zadnji naslov iz nje, pa u njoj uvijek ostaje oznaka
    "${RC[@]}" touch "$REMOTE/.online-storage" 2>/dev/null
    if [ "$(remote_state)" != nema ]; then
      "${RC[@]}" moveto "$REMOTE/$FILM" "$TRASH/$(date +%Y%m%d-%H%M%S)/$FILM" 2>/dev/null
    fi
    [ "$(remote_state)" = nema ] || fail "online kopija nije premještena u kantu"
    refresh_view
    echo '{"ok":true}' ;;
  list)     # sve datoteke na online pohrani, za Preglednik
    kind "${1:-}"
    out=$("${RC[@]}" lsjson -R --files-only --no-mimetype "$REMOTE" 2>/dev/null) || { [ $? = 3 ] && out="[]"; } || fail "online pohrana ne odgovara"      # 3 = mape još nema
    printf '%s' "$out" | jq -c '{ok:true,items:[.[]|[.Path,.Size,.ModTime]]}' ;;
  discard)  # obrisano iz Preglednika: premjesti u kantu na online pohrani. Nastavak -obrisano znači da kopije na NAS-u nema.
    kind "${2:-}"; relpath "${1:-}"
    film "$(printf '%s' "${REL%%/*}" | base64 -w0 | tr '/+' '_-')" "$KIND"
    [ ! -e "$PEND/$ID" ] || fail "prebacivanje za ${REL%%/*} nije završeno"
    case $(rtype "$REMOTE/$REL") in mapa|datoteka) ;; nema) fail "na online pohrani toga više nema" ;; *) fail "online pohrana ne odgovara" ;; esac
    "${RC[@]}" touch "$REMOTE/.online-storage" 2>/dev/null
    b=$(date +%Y%m%d-%H%M%S)-obrisano
    [ "$(rtype "$TRASH/$b/$REL")" = nema ] || fail "kanta je zauzeta, pokušaj ponovo"
    "${RC[@]}" moveto "$REMOTE/$REL" "$TRASH/$b/$REL" 2>/dev/null
    [ "$(rtype "$REMOTE/$REL")" = nema ] || fail "nije premješteno u kantu"
    refresh_view
    echo '{"ok":true}' ;;
  restore)  # vrati obrisano iz kante; ništa postojeće se ne prepisuje
    kind "${2:-}"; relpath "${1:-}"
    case $REL in *-obrisano/*) ;; *) fail "vratiti se može samo ono što je obrisano" ;; esac
    n=${REL#*/}; case $n in */*) fail "neispravna putanja" ;; esac
    case $(rtype "$TRASH/$REL") in
      mapa) "${RC[@]}" move --ignore-existing --delete-empty-src-dirs --create-empty-src-dirs "$TRASH/$REL" "$REMOTE/$n" 2>/dev/null ;;
      datoteka) [ "$(rtype "$REMOTE/$n")" = nema ] || fail "na starom mjestu već nešto postoji"
        "${RC[@]}" moveto "$TRASH/$REL" "$REMOTE/$n" 2>/dev/null ;;
      nema) fail "u kanti toga više nema" ;;
      *) fail "online pohrana ne odgovara" ;;
    esac
    refresh_view
    [ -z "$("${RC[@]}" lsf -R --files-only "$TRASH/$REL" 2>/dev/null)" ] || fail "dio datoteka na starom mjestu već postoji, one su ostale u kanti"
    "${RC[@]}" rmdirs "$TRASH/${REL%%/*}" 2>/dev/null
    echo '{"ok":true}' ;;
  trashlist)
    for k in "" tv; do
      t=$TRASH; [ -z "$k" ] || t=$TV_TRASH
      [ -n "$t" ] || continue
      out=$("${RC[@]}" lsjson -R --files-only "$t" 2>/dev/null) || out='[]'
      printf '%s' "$out" | jq -c --arg kind "$k" '[.[]|{k:(.Path|split("/")[0:2]|join("/")),s:.Size}]|group_by(.k)|map({path:.[0].k,kind:$kind,size:(map(.s)|add)})'
    done | jq -cs '{ok:true,items:(add // [])}' ;;
  trashempty)
    for t in "$TRASH" "$TV_TRASH"; do
      [ -n "$t" ] || continue
      "${RC[@]}" lsf --max-depth 1 "$t" >/dev/null 2>&1; rc=$?
      [ $rc != 3 ] || continue      # te kante nema
      [ $rc = 0 ] && "${RC[@]}" purge "$t" 2>/dev/null || fail "kanta na online pohrani nije ispražnjena"
    done
    echo '{"ok":true}' ;;
  revoke)
    ak=$(readlink -f /root/.ssh/authorized_keys)
    [ -n "${INST:-}" ] && [ -f "$ak" ] || fail "ključ nije pronađen"
    left=$(grep -v " jellyclean-online $INST\$" "$ak"); printf '%s\n' "$left" > "$ak"
    echo '{"ok":true}' ;;
  *) fail "nepoznata naredba" ;;
esac
