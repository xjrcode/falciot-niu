#!/bin/zsh
# The 50-second film of Niu, in Catalan, Spanish and English (tools/film/README.md).
#
#   tools/film/film.sh record <built Niu.app>   records the three takes with the current sources, then renders the films
#   tools/film/film.sh render <record folder>   renders the films again from takes already recorded
#
# record  needs a release build (./build-app.sh): it takes the libraries from .build/release and the resources from the
#         bundle given. It compiles a copy of Sources/Niu with film.patch and Story.swift; the repository is only read. The
#         windows stay in the background and the app never takes the keyboard.
# Work    everything goes under $FILM_WORK, else build/film. Each run makes a new folder and prints it.
# Network the first run downloads MongoDB Community (SHA-256 checked) and graphql-core into the work folder.
set -eu

here=${0:A:h}; repo=${here:h:h}
W=${${FILM_WORK:-$repo/build/film}:A}
MONGO=8.0.12
MONGO_SHA=f5215f45b2165573eea71bea99096469c99cb61c9cbbce34548ba908d05fec4c
LANGS=(ca es en)
typeset -A MONGO_PORT=(ca 39872 es 39873 en 39874)   # one for each take: they all call their database "sales"
API_PORT=38192   # also written in Story.swift and payments.py

die() { echo "film.sh: $1" >&2; exit 1; }

render() {
  local takes=${1:A} out l
  for l in $LANGS; do [ -s $takes/take-$l.mp4 ] || die "no take-$l.mp4 in $takes"; done
  out=$(mktemp -d $takes/export.XXXXXX)
  for l in film sheet verify; do
    swiftc -O -suppress-warnings -module-cache-path $out/cache $here/$l.swift -o $out/$l || die "$l.swift does not compile"
  done
  cp $repo/docs/img/icon.png $out/
  for l in $LANGS; do ln -s ../take-$l.mp4 $out/; done
  cd $out
  local jobs_=()
  for l in $LANGS; do
    ./film . $l 1
    ./film . $l 50 & jobs_+=($!)
  done
  for l in $jobs_; do wait $l || die "a film was not rendered"; done
  ./verify
  # One picture of every scene, to look at before the film is used.
  for l in $LANGS; do ./sheet Niu-Global-50s-$l.mp4 6.9 11 14.8 17 20.3 22 25.5 28.9 36 40 45 49; done
  rm -rf cache film sheet verify icon.png take-*.mp4 *.mp4.sb-*(N)   # the last: what the export leaves behind
  echo $out
}

compile() {   # <work folder>: the patched sources, linked with the packages .build/release already holds
  local P=$repo/.build R=$repo/.build/release G=$repo/.build/out/Intermediates.noindex/GeneratedModuleMaps
  cd $1
  mkdir obj
  python3 - <<'MAP'
from pathlib import Path
import json
files = {"": {"swift-dependencies": "obj/all.swiftdeps"}}
for f in Path("src").rglob("*.swift"):
    base = "obj/" + str(f.relative_to("src")).replace("/", "_")
    files[str(f)] = {"object": base + ".o", "swift-dependencies": base + ".swiftdeps", "dependencies": base + ".d"}
Path("map.json").write_text(json.dumps(files))
MAP
  swiftc -incremental -output-file-map map.json -j 8 -enable-batch-mode -swift-version 6 -module-cache-path $PWD/cache \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances \
    -module-name Niu -target arm64-apple-macosx26.0 -I $R -F $R -I $P/checkouts/Yams/Sources/CYaml/include \
    -Xcc -fmodule-map-file=$G/NiuDuck.modulemap -Xcc -fmodule-map-file=$G/NiuSQLiteShim.modulemap \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks -lsqlite3 $R/*.o src/**/*.swift \
    -o Niu.app/Contents/MacOS/Niu > compile.log 2>&1 || { grep -m8 'error:' compile.log; die "the patched app does not compile ($PWD/compile.log)"; }
  codesign --force --sign - Niu.app 2> /dev/null
}

takes() {   # <work folder> <attempt>: the three takes at once, each with its own new MongoDB
  local work=$1 data=$1/data/$2 l p i up
  services=()
  for l in $LANGS; do
    mkdir -p $data/$l
    $W/mongod-$MONGO --dbpath $data/$l --bind_ip 127.0.0.1 --port $MONGO_PORT[$l] --logpath $work/mongod-$l.log > /dev/null & services+=($!)
  done
  PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=$W/lib python3 $here/payments.py > $work/payments.log 2>&1 & services+=($!)
  trap 'kill $services 2> /dev/null; wait $services 2> /dev/null' EXIT
  for i in {1..50}; do
    up=1; for p in $MONGO_PORT $API_PORT; do listening $p || up=0; done
    [ $up = 1 ] && break; sleep 0.2
  done
  for p in $services; do kill -0 $p 2> /dev/null || die "a service did not start ($work)"; done

  local jobs_=()
  rm -f $work/take-*.mp4(N)
  for l in $LANGS; do
    FILM_MONGO=$MONGO_PORT[$l] NIU_SCREENSHOT_BACK=1 $work/Niu.app/Contents/MacOS/Niu --profile $(mktemp -d $work/profile.XXXXXX) \
      --screenshot $work/take-$l.mp4 --screenshot-view log --appearance dark --lang $l --glass \
      -ApplePersistenceIgnoreState YES > $work/take-$l.log 2>&1 & jobs_+=($!)
  done
  for p in $jobs_; do wait $p || die "a take failed ($work/take-*.log)"; done
  kill $services; wait $services 2> /dev/null || true; trap - EXIT
}

listening() { lsof -nP -iTCP:$1 -sTCP:LISTEN > /dev/null 2>&1; }

record() {
  local app=${1:A} work l p i
  [ -x $app/Contents/MacOS/Niu ] || die "$app is not a built Niu.app"
  [ -d $repo/.build/release ] || die "no release build: run ./build-app.sh first"
  # The film writes to these services: never to one that was already there.
  for p in $MONGO_PORT $API_PORT; do listening $p && die "port $p is in use"; done
  mkdir -p $W
  work=$(mktemp -d $W/record.XXXXXX)
  echo $work

  cp -R $repo/Sources/Niu $work/src
  ditto $app $work/Niu.app
  patch -d $work/src -p1 < $here/film.patch > $work/patch.log || { cat $work/patch.log; die "film.patch no longer fits the sources"; }
  cp $here/Story.swift $work/src/App/
  (compile $work) & local building=$!

  if [ ! -x $W/mongod-$MONGO ]; then
    curl -fsSL https://fastdl.mongodb.org/osx/mongodb-macos-arm64-$MONGO.tgz -o $work/mongo.tgz
    echo "$MONGO_SHA  $work/mongo.tgz" | shasum -a 256 -c - > /dev/null || die "the MongoDB download is not the expected one"
    tar -xzf $work/mongo.tgz -C $work --strip-components 2 '*/bin/mongod'
    mv $work/mongod $W/mongod-$MONGO; rm $work/mongo.tgz
  fi
  [ -d $W/lib/graphql ] || python3 -m pip install --quiet --target $W/lib graphql-core==3.2.6
  wait $building || die "nothing was recorded"

  # Now and then the system hands over a few frames a second instead of thirty, and the animations look cut. Nothing in
  # the app shows it, so the takes are counted, and recorded again (on empty databases) when they fall short.
  swiftc -O -suppress-warnings -module-cache-path $work/cache $here/rate.swift -o $work/rate || die "rate.swift does not compile"
  for i in 1 2 3; do
    takes $work $i
    $work/rate $work/take-${^LANGS}.mp4 && break
    [ $i -lt 3 ] || die "three recordings in a row with too few frames a second ($work)"
    echo "too few frames a second: recording again"
  done

  # What the captions say has to be true: twenty tables, the path, the restored total, five paid invoices, and Reus
  # with the 154.9 the restore put back.
  for l in $LANGS; do
    grep -q '^tables 20$' $work/take-$l.log || die "take-$l: not twenty tables"
    grep -q '^path cities.*customers.*orders.*invoices' $work/take-$l.log || die "take-$l: the path was not found"
    grep -q '^restored true' $work/take-$l.log || die "take-$l: the total was not restored"
    [ $(grep '^rows Optional' $work/take-$l.log | grep -o 'INV-[0-9]*' | wc -l) -eq 5 ] || die "take-$l: not five paid invoices"
    grep '^rows Optional' $work/take-$l.log | grep -q 'INV-1006.*Reus.*154\.9' || die "take-$l: Reus does not show 154.9"
    grep -q '^recorded ' $work/take-$l.log || die "take-$l: the recording did not end"
  done
  rm -rf $work/{obj,cache,src,Niu.app,data,map.json,rate} $work/profile.*
  render $work
}

services=()
case ${1:-} in
  record) [ $# -eq 2 ] || die "usage: film.sh record <built Niu.app>"; record $2 ;;
  render) [ $# -eq 2 ] || die "usage: film.sh render <record folder>"; render $2 ;;
  *) sed -n '2,13p' $0; exit 2 ;;
esac
