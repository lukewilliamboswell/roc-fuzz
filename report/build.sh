#!/bin/sh
# Build the roc-signals profile report into report/dist/.
#
#   report/build.sh            # --opt=size wasm (what would be embedded)
#   report/build.sh --test     # also run the pure modules' expects and the
#                              # .scm specs in a native runner (--opt=dev: the
#                              # default optimised native build took >27 min)
#   report/build.sh --embed    # also copy dist/ into the host as gzipped
#                              # assets (src/perf/assets/, see
#                              # report/dev/embed_assets.py); rebuild the host
#                              # afterwards. Without this the host embeds the
#                              # checked-in placeholders.
#
# Needs the Roc nightly roc-signals is tested with (ROC, default below) and a
# roc-signals checkout beside this repo (SIGNALS), whose platform/ the app
# names by relative path and whose runtime files are copied next to the wasm.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ROC=${ROC:-$HOME/roc_nightly-macos_apple_silicon-2026-11-18-a520eed/roc}
SIGNALS=${SIGNALS:-$here/../../roc-signals}
out=$here/dist
mkdir -p "$out"

embed=no
test=no
for arg in "$@"; do
	case "$arg" in
		--test) test=yes ;;
		--embed) embed=yes ;;
		*) echo "usage: report/build.sh [--test] [--embed]" >&2; exit 2 ;;
	esac
done

# `roc build` still writes a module when the app has errors (they become
# runtime crashes): refuse to go on.
(cd "$here/app" && "$ROC" check main.roc)

if [ "$test" = yes ]; then
	for m in Scan Profile Flame Fmt Stats Draw Detail Bench BenchDraw BenchView Live Route Decode; do
		"$ROC" test "$here/app/$m.roc"
	done
	case "$(uname -s)-$(uname -m)" in
		Darwin-arm64) native=arm64mac ;; Darwin-x86_64) native=x64mac ;; *) native=x64musl ;;
	esac
	(cd "$here/app" && "$ROC" build --target=$native --opt=dev main.roc --output="$out/spec-runner" && "$out/spec-runner" specs/*.scm)
fi

cd "$here/app"
start=$(date +%s)
"$ROC" build --target=wasm32 --opt=size main.roc --output="$out/app.wasm"
echo "wasm build: $(( $(date +%s) - start )) s"
cp "$here/app/index.html" "$out/index.html"
for f in runtime.mjs environment.mjs worker.mjs startup.mjs file-service.mjs handoffs.mjs; do
	cp "$SIGNALS/platform/$f" "$out/$f"
done
ls -l "$out"
if [ "$embed" = yes ]; then
	python3 "$here/dev/embed_assets.py" --dist "$out"
fi
