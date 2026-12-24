#!/bin/zsh
# The website's pictures (docs/img), each in its variants: flat or Liquid Glass, light or dark.
#
#   tools/shots/shots.sh --app build/<name>/Niu.app --out <folder> [picture name ...]
#
# --app   a built bundle (APP=build/<name>/Niu.app ./build-app.sh). Its binary is launched directly, never with `open`:
#         the window is photographed in the background and the app never takes the keyboard (about 5-15 s a picture).
# --out   where the pictures go (docs/img to replace the website's, or a trial folder to look at first).
# Names   none: every picture of the table below.
#
# Every capture gets a new, empty profile folder (the app fills it with the built-in demo data: invented names only)
# under the work folder, $SHOTS_WORK, else $TMPDIR/niu-shots. A capture is 2560x1600 (the window at 2x); it is resized
# to 2200x1375, cropped (dates) or kept as it is (settings, a window of its own).
#
# Pictures of a real server need its URL in the environment, as the scenes in Sources/Niu/App/Screenshot*.swift read
# it; a picture whose variable is unset is skipped with a message. The scenes only make and drop objects named
# niu_test_* on those servers. Never point them at a server with data you care about.
#   NIU_MCP_PG_URL      postgres://user:password@host:port/database   (structure, enums, roles, role-privileges, slots)
#   NIU_MCP_MYSQL_URL   mysql://user:password@host:port/database      (global-sql)
#   NIU_MONGO_URL       mongodb://host:port (or NIU_TLS_MONGO_URL)    (mongo-*, dates, global-sql)
#   NIU_TEST_GRAPHQL    the GraphQL test server of tools/connectors   (api-sql, api-table, global-sql)
#
# Known scene races (look at these pictures before keeping them): query and completion sometimes show the demo's
# orders tab in front of the query tab (the demo opens orders by itself after the scene has opened its query tab).
# completion is retried until its `completion-check` lines appear; query has no such line, so it is not.
set -u

app=""; out=""; only=()
while [ $# -gt 0 ]; do case $1 in
  --app) app=${2:-}; shift ;;
  --out) out=${2:-}; shift ;;
  -h|--help) sed -n '2,25p' $0; exit 0 ;;
  *) only+=($1) ;;
esac; shift; done
bin=$app/Contents/MacOS/Niu
[ -x "$bin" ] && [ -n "$out" ] || { echo "usage: shots.sh --app <built Niu.app> --out <folder> [picture ...]"; exit 2; }
W=${SHOTS_WORK:-${TMPDIR:-/tmp}/niu-shots}
mkdir -p $W $out || exit 1

# name             scene              variants  size    needs (comma: all of them; |: any one of them)
#   variants: four = light, dark, glass-light, glass-dark; light = <name>-light.png only.
#   size: web = 2200x1375; dates = the 1460x790 crop at x 580, y 380 of the 2560x1600 capture; window = as captured.
TABLE='
hero               workspace          four      web     -
connections        groups             four      web     -
query              query              four      web     -
csv                csv                four      web     -
completion         completion         four      web     -
history            history            four      web     -
review             pending            four      web     -
fk                 fk-referenced      four      web     -
filter-value       filter-menu        four      web     -
columns            grid-columns       four      web     -
row-az             row-panel-order    four      web     -
backup             backup-restore     four      web     -
queues             queue-board        four      web     -
queue-jobs         bull-jobs          four      web     -
editor             editor-tls         light     web     -
filters            table-filters      light     web     -
pivot              table-pivot        four      web     -
chart              table-chart-marked four      web     -
chart-lines        table-chart-lines  four      web     -
schema-map         schema-map         four      web     -
schema-path        schema-map-path    four      web     -
schema-whole       schema-map-whole   four      web     -
settings           settings-fonts     light     window  -
structure          struct-triggers    four      web     NIU_MCP_PG_URL
enums              struct-enums       four      web     NIU_MCP_PG_URL
roles              roles-pg-role      four      web     NIU_MCP_PG_URL
role-privileges    roles-pg-objects   four      web     NIU_MCP_PG_URL
slots              slots-pg           four      web     NIU_MCP_PG_URL
mongo-tree         mongo-tree         four      web     NIU_MONGO_URL|NIU_TLS_MONGO_URL
mongo-table        mongo-table        four      web     NIU_MONGO_URL|NIU_TLS_MONGO_URL
mongo-json         mongo-json         four      web     NIU_MONGO_URL|NIU_TLS_MONGO_URL
mongo-cards        mongo-cards        four      web     NIU_MONGO_URL|NIU_TLS_MONGO_URL
dates              mongo-cards-date   four      dates   NIU_MONGO_URL|NIU_TLS_MONGO_URL
api-sql            api-sql            four      web     NIU_TEST_GRAPHQL
api-table          api-table          four      web     NIU_TEST_GRAPHQL
global-sql         global-sql         four      web     NIU_MCP_PG_URL,NIU_MCP_MYSQL_URL,NIU_MONGO_URL,NIU_TEST_GRAPHQL
'

# The variables of `needs` that are missing, space-separated (empty: all there).
missing() {
  local need=$1 m="" group alt ok
  [ "$need" = - ] && return
  for group in ${(s:,:)need}; do
    ok=0
    for alt in ${(s:|:)group}; do [ -n "${(P)alt:-}" ] && ok=1; done
    [ $ok = 1 ] || m="$m $group"
  done
  echo ${m# }
}

# One capture: <scene> <light|dark> <flat|glass> <capture file>. A new profile folder every time.
capture() {
  local scene=$1 look=$2 g=$3 file=$4 prof
  prof=$(mktemp -d $W/profile-XXXXXX) || return 1
  local args=(--profile $prof --screenshot $file --screenshot-view $scene --appearance $look --lang en)
  [ $g = glass ] && args+=(--glass)
  timeout 60 $bin $args -ApplePersistenceIgnoreState YES > ${file%.png}.log 2>&1 < /dev/null
}

fail=0; done_=0; skipped=()
for line in ${(f)TABLE}; do
  parts=(${=line}); [ ${#parts} -eq 5 ] || continue
  name=$parts[1] scene=$parts[2] variants=$parts[3] size=$parts[4] needs=$parts[5]
  [ ${#only} -eq 0 ] || (( ${only[(Ie)$name]} )) || continue
  m=$(missing $needs)
  if [ -n "$m" ]; then echo "$name: skipped, needs $m (scene $scene)"; skipped+=($name); continue; fi
  looks=(light-flat); [ $variants = four ] && looks=(light-flat dark-flat light-glass dark-glass)
  for v in $looks; do
    look=${v%-*} g=${v#*-}
    f=$out/$name$([ $g = glass ] && echo -glass)-$look.png
    R=$(mktemp -d $W/run-$name-XXXXXX) || exit 1
    cap=$R/capture.png
    for try in 1 2 3; do
      rm -f $cap
      capture $scene $look $g $cap
      # completion: the scene prints its checks only when its query tab was in front.
      [ $scene = completion ] && ! grep -q completion-check ${cap%.png}.log && { echo "$name $g $look: no completion check, again"; continue; }
      break
    done
    if [ ! -s $cap ]; then echo "$name $g $look: NO PICTURE (see ${cap%.png}.log)"; fail=1; continue; fi
    case $size in
      web) sips -z 1375 2200 $cap --out $f > /dev/null ;;
      dates) sips -c 790 1460 --cropOffset 380 580 $cap --out $f > /dev/null ;;   # height width, then y x
      window) cp $cap $f ;;
    esac || { echo "$name $g $look: resize FAILED"; fail=1; continue; }
    echo "$name $g $look -> $f"; done_=$((done_ + 1))
  done
done
echo "$done_ pictures in $out$([ ${#skipped} -gt 0 ] && echo "; skipped (no server): ${skipped[*]}")"
exit $fail
