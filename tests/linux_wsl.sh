#!/usr/bin/env bash
# Usage: bash tests/linux_wsl.sh /path/to/pragtical /path/to/works-manual.docx
# Optional: DOCLENS_WSL_GUI=1 (real X11), DOCLENS_WSL_FONTS=/path/to/Windows/Fonts,
# DOCLENS_WSL_UNO_DEB=/path/to/version-matched/python3-uno.deb, DOCLENS_WSL_LOG=/tmp/...
# No packages are installed. Never uses the original app's user directory or source DOCX.
set -euo pipefail
[[ $# == 2 ]] || { echo 'usage: linux_wsl.sh PRAGTICAL_BINARY SAMPLE_DOCX' >&2; exit 2; }
app=$(realpath -- "$1"); sample=$(realpath -- "$2")
[[ -x $app && -d ${app%/*}/data && -f $sample ]] || exit 2
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
for cmd in python3 timeout soffice unzip pdftoppm pdfinfo pdftotext mutool pgrep; do command -v "$cmd" >/dev/null; done
root=$(mktemp -d /tmp/doclens-wsl-test-XXXXXXXX)
log=${DOCLENS_WSL_LOG:-/tmp/doclens-wsl-acceptance.log}
failures=0
owned_processes() {
  local pid
  for pid in $(pgrep -x 'soffice.bin|soffice|oosplash|pdftoppm|pdftotext|pdfinfo|mutool|pragtical' || true); do
    if grep -zFxq "TMPDIR=$root/tmp" "/proc/$pid/environ" 2>/dev/null; then echo "$pid"; fi
  done
}
cleanup() {
  local rc=$? left pid
  trap - EXIT
  left=$(owned_processes)
  if [[ -n $left ]]; then
    printf 'FAIL residual test processes: %s\n' "$left" | tee -a "$log" >&2
    # This is failure cleanup, never part of a passing lifecycle check.
    for pid in $left; do
      if grep -zFxq "TMPDIR=$root/tmp" "/proc/$pid/environ" 2>/dev/null; then kill -TERM "$pid" 2>/dev/null || true; fi
    done
    sleep .25
    for pid in $(owned_processes); do
      if grep -zFxq "TMPDIR=$root/tmp" "/proc/$pid/environ" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null || true; fi
    done
    rc=1
  else
    echo 'Owned test processes left: 0' | tee -a "$log"
  fi
  rm -rf -- "$root"
  if [[ -e $root ]]; then rc=1; else echo 'Disposable test directory removed' | tee -a "$log"; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ulimit -c 0
export HOME="$root/home" XDG_CONFIG_HOME="$root/config" XDG_DATA_HOME="$root/data-home" XDG_CACHE_HOME="$root/cache" TMPDIR="$root/tmp"
export DOCLENS_LINUX_PROJECT="$root/project"
mkdir -p "$HOME" "$TMPDIR" "$DOCLENS_LINUX_PROJECT"
cp -a -- "${app%/*}/data" "$root/data"
cp -L -- "$app" "$root/pragtical"
cp -- "$sample" "$DOCLENS_LINUX_PROJECT/中文 样本.docx"
cp -- "$sample" "$DOCLENS_LINUX_PROJECT/中文 取消.docx"
printf 'temporary Office owner file' > "$DOCLENS_LINUX_PROJECT/~\$锁文件.docx"
cd -- "$DOCLENS_LINUX_PROJECT"
printf '\n=== DocLens Linux acceptance %s ===\n' "$(date -Is)" | tee -a "$log"
printf 'Kernel: %s\n' "$(uname -sr)" >> "$log"
sha256sum -- '中文 样本.docx' '中文 取消.docx' > "$root/source.sha256"

# A version-matched Ubuntu .deb can be exercised without a global installation.
# -I retains venv/system site paths but ignores the hostile PYTHONPATH below.
if [[ -n ${DOCLENS_WSL_UNO_DEB:-} ]]; then
  dpkg-deb -x "$DOCLENS_WSL_UNO_DEB" "$root/uno-package"
  python3 -m venv --without-pip --system-site-packages "$root/uno-venv"
  site=("$root"/uno-venv/lib/python*/site-packages)
  program=$(dirname -- "$(readlink -f -- "$(command -v soffice)")")
  libs="$root/uno-package/usr/lib"
  printf '%s\n' "$libs/python3/dist-packages" "$libs/libreoffice/program" > "${site[0]}/doclens-uno.pth"
  export PATH="$root/uno-venv/bin:$PATH"
  export LD_LIBRARY_PATH="$program:$libs/libreoffice/program${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export URE_BOOTSTRAP="vnd.sun.star.pathname:$program/fundamentalrc"
fi
export PYTHONPATH="$root/untrusted"
mkdir -p "$PYTHONPATH"
printf 'raise AssertionError("inherited PYTHONPATH was used")\n' > "$PYTHONPATH/uno.py"
if [[ -n ${DOCLENS_WSL_FONTS:-} ]]; then
  mkdir "$root/fonts"
  for font in simsun.ttc simhei.ttf msyh.ttc msyhbd.ttc times.ttf arial.ttf calibri.ttf cambria.ttc Deng.ttf Dengb.ttf simkai.ttf simfang.ttf; do
    if [[ -f $DOCLENS_WSL_FONTS/$font ]]; then ln -s -- "$(realpath "$DOCLENS_WSL_FONTS/$font")" "$root/fonts/$font"; fi
  done
  export FONTCONFIG_FILE="$root/fonts.conf"
  printf '<?xml version="1.0"?><!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd"><fontconfig><include>/etc/fonts/fonts.conf</include><dir>%s/fonts</dir><cachedir>%s/font-cache</cachedir></fontconfig>\n' "$root" "$root" > "$FONTCONFIG_FILE"
fi
python3 -I -c 'import uno; assert uno.getComponentContext(); print("Isolated UNO:", uno.__file__)' | tee -a "$log"

fresh() {
  portable="$root/$1"
  export PRAGTICAL_USERDIR="$portable/user" DOCLENS_TEST_USERDIR="$portable/user"
  mkdir -p "$portable/user/plugins"
  ln "$root/pragtical" "$portable/pragtical"
  ln -s "$root/data" "$portable/data"
  cp -a -- "$repo/plugins/doclens" "$portable/user/plugins/"
}
run() {
  local name=$1 seconds=$2 marker=$3 rc=0; shift 3
  timeout --kill-after=5 "$seconds" "$@" > "$root/result.log" 2>&1 || rc=$?
  if ! grep -aEq "$marker" "$root/result.log" || grep -aFq 'Error executing code' "$root/result.log"; then rc=1; fi
  printf '\n--- %s exit=%d ---\n' "$name" "$rc" | tee -a "$log"
  tee -a "$log" < "$root/result.log" | grep -aE '^(PASS|FAIL|Traceback|[a-z_]+ pdf_text PASS|[a-z_]+ rotate=|[a-z_]+ positioned CJK|[a-z_]+ real CJK)' || true
  if ((rc)); then failures=$((failures+1)); tail -10 "$root/result.log" >&2; fi
}
cli() { "$portable/pragtical" run "$repo/tests/$1.lua"; }

run 'UNO owned process group timeout/cancel' 20 '^PASS UNO timeout' python3 -I \
  "$repo/tests/linux_uno_process.py" "$root" "$repo/plugins/doclens/helpers/lo_toc_export.py"
for test in workspace_restore exact_interaction; do
  fresh "$test"
  run "$test (MockGPU)" 40 '^PASS' "$portable/pragtical" run "$repo/tests/$test.lua"
done
fresh render-poppler
run 'render Poppler (MockGPU)' 60 '^PASS linux_render' "$portable/pragtical" run "$repo/tests/linux_render.lua"
mkdir "$root/mutool-path"
ln -s -- "$(command -v mutool)" "$root/mutool-path/mutool"
fresh render-mutool
run 'render standalone mutool (MockGPU)' 60 '^PASS linux_render' env PATH="$root/mutool-path" "$portable/pragtical" run "$repo/tests/linux_render.lua"

fresh 'TOC # % 中文'
run 'TOC (isolated UNO plugin and MockGPU)' 160 '^PASS libreoffice: standard .doc TOC' \
  python3 -I "$repo/tests/test_toc.py" "$portable" "$PWD/中文 样本.docx"
export DOCLENS_TOC_INPUT="$PWD/中文 样本.docx" DOCLENS_TOC_ENGINE=libreoffice DOCLENS_TOC_RESULT="$root/toc.json"
DOCLENS_TOC_REQUIRE_UNO=1 cli test_toc >> "$log" 2>&1
DOCLENS_TEST_REAL_PDF=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pdf_path"])' "$DOCLENS_TOC_RESULT")
export DOCLENS_TEST_REAL_PDF
for extractor in auto pdftotext none; do
  fresh "text-$extractor"
  run "text $extractor (MockGPU)" 55 ' pdf_text PASS$' env DOCLENS_TEST_TEXT_BACKEND="$extractor" \
    DOCLENS_TEST_PDFTOTEXT="$(command -v pdftotext)" "$portable/pragtical" run "$repo/tests/pdf_text.lua"
done
fresh 'conversion fallback # %'
printf 'raise RuntimeError("forced UNO export failure")\n' > "$portable/user/plugins/doclens/helpers/lo_toc_export.py"
DOCLENS_TOC_RESULT="$root/plain.json" cli test_toc >> "$log" 2>&1
python3 -I - "$root/plain.json" <<'PY' | tee -a "$log"
import json, sys
m = json.load(open(sys.argv[1]))
assert m['backend'] == 'libreoffice' and m['page_count'] > 0 and not m.get('export_mode')
print('PASS UNO failure -> plain LibreOffice export in #/% path')
PY
printf '{\\rtf1\\ansi DocLens conversion test \\u20013?\\u25991?}\n' > '中文 & 文字.rtf'
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><office:document xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:draw="urn:oasis:names:tc:opendocument:xmlns:drawing:1.0" xmlns:svg="urn:oasis:names:tc:opendocument:xmlns:svg-compatible:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" office:version="1.2" office:mimetype="application/vnd.oasis.opendocument.presentation"><office:body><office:presentation><draw:page draw:name="Slide"><draw:frame svg:x="2cm" svg:y="2cm" svg:width="12cm" svg:height="3cm"><draw:text-box><text:p>中文演示</text:p></draw:text-box></draw:frame></draw:page></office:presentation></office:body></office:document>' > '中文 & 演示.fodp'
for spec in 'doc:MS Word 97' 'odt' 'odp' 'ppt:MS PowerPoint 97'; do
  input='中文 & 文字.rtf'; [[ $spec != odp && $spec != ppt:* ]] || input='中文 & 演示.fodp'
  timeout --kill-after=5 20 soffice --headless --norestore "-env:UserInstallation=file://$root/fixtures-${spec%%:*}" \
    --convert-to "$spec" --outdir "$PWD" "$PWD/$input" >> "$log" 2>&1
  test -s "${input%.*}.${spec%%:*}"
done
fresh 'legacy # % 中文'
run 'legacy formats in private #/% profile path' 70 '^PASS legacy odp' "$portable/pragtical" run "$repo/tests/linux_formats.lua"
mkdir "$root/gnu-tar-path" "$root/xdg-stub"
ln -s -- "$(command -v tar)" "$root/gnu-tar-path/tar"
fresh archive-missing
run 'GNU tar-only PATH' 15 '^PASS GNU tar' env PATH="$root/gnu-tar-path" DOCLENS_LINUX_NO_UNZIP=1 \
  "$portable/pragtical" run "$repo/tests/linux_formats.lua"
printf '%s\n' '#!/bin/bash' 'printf "%s:%s\n" "$#" "$1" >> "$DOCLENS_LINUX_XDG_LOG"' > "$root/xdg-stub/xdg-open"
chmod +x "$root/xdg-stub/xdg-open"
fresh xdg
run 'external xdg-open dispatch (stub)' 15 '^PASS xdg-open argv' env PATH="$root/xdg-stub:$PATH" \
  DOCLENS_LINUX_XDG_LOG="$root/xdg.log" "$portable/pragtical" run "$repo/tests/linux_formats.lua"

if [[ ${DOCLENS_WSL_GUI:-0} == 1 ]]; then
  [[ -n ${DISPLAY:-} ]] || { echo 'GUI requested but no X11 DISPLAY' >&2; exit 1; }
  export SDL_VIDEO_DRIVER=x11
  python3 -I - <<'PY'
from zipfile import ZipFile
with ZipFile('中文 幻灯片.pptx', 'w') as z:
    z.writestr('[Content_Types].xml', '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>')
    z.writestr('ppt/presentation.xml', '<p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"/>')
    z.writestr('ppt/slides/slide1.xml', '<p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>中文幻灯片</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>')
PY
  gui() {
    local suite=$1 marker=$2 result=$3 rc=0
    timeout --kill-after=5 130 "$portable/pragtical" "$DOCLENS_LINUX_PROJECT" > "$root/gui.log" 2>&1 || rc=$?
    if [[ -f $PRAGTICAL_USERDIR/$result ]]; then
      tee -a "$log" < "$PRAGTICAL_USERDIR/$result" >&2
    fi
    if ((rc)) || ! grep -q -- "$marker" "$PRAGTICAL_USERDIR/$result"; then
      failures=$((failures+1)); tail -12 "$root/gui.log" >&2
      printf 'FAIL %s exit=%d\n' "$suite" | tee -a "$log"
    fi
  }
  for case in defaults preload; do
    fresh "gui-$case"
    cp -- "$repo/tests/linux_gui.lua" "$PRAGTICAL_USERDIR/init.lua"
    marker='^PASS default Reading'
    [[ $case != preload ]] || marker='^PASS live preload cancellation and last-tab close$'
    DOCLENS_LINUX_GUI_CASE="$case" gui "X11 real window $case" "$marker" linux-gui.log
  done
  fresh 'gui-delay # %'
  cp -- "$repo/tests/exact_text_delay.lua" "$PRAGTICAL_USERDIR/init.lua"
  export DOCLENS_TEST_DELAY_DOCX="$PWD/中文 样本.docx" DOCLENS_TEST_DELAY_PROFILE_ONLY=0
  for case in cold hot motion find find_early select; do
    DOCLENS_TEST_DELAY_CASE="$case" gui "X11 real window text delay $case" "^PASS exact text delay $case$" "text-delay-$case.log"
  done
else
  echo 'SKIP GUI (set DOCLENS_WSL_GUI=1 to test an actual X11 window)' | tee -a "$log"
fi
sha256sum --check "$root/source.sha256" | tee -a "$log"
if find "$root" -type d \( -name 'lo_u_*' -o -name '*_prof' \) -print -quit | grep -q .; then
  echo 'FAIL leftover Office profile in disposable cache' | tee -a "$log"; failures=$((failures+1))
fi
if find "$root/gui-preload" -name 'pdf-text-*.cache' -print -quit 2>/dev/null | grep -q .; then
  echo 'FAIL text disabled but a cache was written' | tee -a "$log"; failures=$((failures+1))
fi
printf 'Failed cases: %d\n' "$failures" | tee -a "$log"
((failures == 0))
