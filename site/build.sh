#!/bin/sh
# Build blood-lang.org (pure Blood via anomalyco/blood-web, zero Node/npm/Bun).
# Outputs dist/assets/ and dist/worker/ for site/thermite.js.
set -eu

BLOOD_WEB_REPO="${BLOOD_WEB_REPO:-https://github.com/anomalyco/blood-web.git}"
BLOOD_WEB_REV="${BLOOD_WEB_REV:-423c15a8ccf97de23b2a6db472fd9088d42d9a9e}"
BLOOD_BIN="${BLOOD_BIN:-blood}"
BLOOD_DB="${BLOOD_DB:-target/blood-store}"
BASE_PATH="${BASE_PATH:-}"

BLOOD_WEB_SRC=""
if [ -n "${BLOOD_WEB_DIR:-}" ]; then
  BLOOD_WEB_SRC="$(cd "$BLOOD_WEB_DIR" && pwd -P)"
fi

cd "$(dirname "$0")"
BLOOD_WEB_DST="$(pwd -P)/.blood-web"

if [ -n "$BLOOD_WEB_SRC" ]; then
  if [ "$BLOOD_WEB_SRC" != "$BLOOD_WEB_DST" ]; then
    src_prefix="${BLOOD_WEB_SRC%/}/"
    case "$BLOOD_WEB_SRC" in
      "$BLOOD_WEB_DST"/*)
        echo "error: BLOOD_WEB_DIR overlaps .blood-web: $BLOOD_WEB_SRC" >&2
        exit 1
        ;;
    esac
    case "$BLOOD_WEB_DST" in
      "$src_prefix"*)
        echo "error: BLOOD_WEB_DIR overlaps .blood-web: $BLOOD_WEB_SRC" >&2
        exit 1
        ;;
    esac
    tmp_bw="$(mktemp -d .blood-web.tmp.XXXXXX)"
    trap 'rm -rf "$tmp_bw"' EXIT
    trap 'rm -rf "$tmp_bw"; exit 1' INT TERM
    cp -R "$BLOOD_WEB_SRC" "$tmp_bw/tree"
    rm -rf "$tmp_bw/tree/.blood-web-local"
    (set -C; : > "$tmp_bw/tree/.blood-web-local")
    if [ -L .blood-web ]; then rm -f .blood-web; else rm -rf .blood-web; fi
    mv "$tmp_bw/tree" .blood-web
    rmdir "$tmp_bw"
    trap - EXIT INT TERM
  fi
else
  cur_rev=""
  if [ ! -L .blood-web ] && [ -d .blood-web/.git ] && [ ! -e .blood-web/.blood-web-local ] && [ ! -L .blood-web/.blood-web-local ]; then
    cur_rev="$(git -C .blood-web rev-parse HEAD 2>/dev/null || true)"
  fi
  if [ ! -d .blood-web/pkg/web ] || [ ! -d .blood-web/pkg/web/build ] || [ "$cur_rev" != "$BLOOD_WEB_REV" ]; then
    if [ -L .blood-web ]; then rm -f .blood-web; else rm -rf .blood-web; fi
    git init -q .blood-web
    git -C .blood-web remote add origin "$BLOOD_WEB_REPO"
    git -C .blood-web fetch -q --depth 1 origin "$BLOOD_WEB_REV"
    git -C .blood-web checkout -q FETCH_HEAD
  fi
fi

mkdir -p target
export BLOOD_CALLS=off

"$BLOOD_BIN" --db "$BLOOD_DB" check --all-errors
"$BLOOD_BIN" --db "$BLOOD_DB" lint
if [ "${SKIP_TESTS:-0}" != "1" ]; then
  "$BLOOD_BIN" --db "$BLOOD_DB" test --engine native worker/worker_tests.blood
  "$BLOOD_BIN" --db "$BLOOD_DB" test --engine native builder/changelog_tests.blood
  "$BLOOD_BIN" --db "$BLOOD_DB" test --engine native app/motion_tests.blood
  "$BLOOD_BIN" --db "$BLOOD_DB" test --engine native app/parity_tests.blood
fi

"$BLOOD_BIN" --db "$BLOOD_DB" build bl_app.bw_call -o target/page.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$BLOOD_BIN" --db "$BLOOD_DB" build bl_worker.root -o target/server.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$BLOOD_BIN" --db "$BLOOD_DB" build bl_seq.root -o target/seq.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$BLOOD_BIN" --db "$BLOOD_DB" build bl_anime_seq.root -o target/anime-seq.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$BLOOD_BIN" --db "$BLOOD_DB" build bl_req.bw_call -o target/requiem.wasm --emit cdylib --target wasm32-unknown-unknown --opt z
"$BLOOD_BIN" --db "$BLOOD_DB" build bl_site.main -o target/site-build

rm -rf dist
mkdir -p dist/worker
if [ -n "$BASE_PATH" ]; then
  ./target/site-build dist/assets .. "$BASE_PATH"
else
  ./target/site-build dist/assets ..
fi

mv dist/assets/server/server.wasm dist/worker/server.wasm
mv dist/assets/server/blood-worker.js dist/worker/blood-worker.js
rm -rf dist/assets/server
cat > dist/worker/index.js <<'EOF'
import wasm from "./server.wasm";
import { createWorker } from "./blood-worker.js";
export default createWorker(wasm);
EOF