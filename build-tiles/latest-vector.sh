#!/bin/bash
# latest-vector.sh: find and build the monthly OpenStreetMap vector tiles of
# maps.black with no person at the keyboard (for a CI workflow).
#
# This script is standalone: on an empty Linux host (x86_64 or arm64) it gets
# its tools from their official sources, at pinned versions, with sha256 checks:
#   - go-pmtiles release binary (to extract the zoom variants);
#   - Go toolchain, then mkmetalink from git at a pinned commit (to make the
#     .meta4 and .torrent files; it needs the --stdin option).
#
# prepare-latest-vector.sh (in this folder) is the interactive path for a
# person and stays as it is. This script is the path for automation.
#
# Modes:
#   check    Read the date of the file that maps.black serves now, and look
#            for that month in the public folder. Print the result. In GitHub
#            Actions, also write it to $GITHUB_OUTPUT (date, size, state).
#            state: new (not published, old enough to build), wait (too new,
#            see MIN_AGE_HOURS), published (this date is there already),
#            month-done (another file of this month, or of a later month, is
#            published: see the month marker below).
#   verify   Build all files for the month that maps.black serves now, WITHOUT
#            an upload, and compare the .meta4 and .torrent of each file with
#            the published ones. Use it while maps.black still serves a month
#            that is already published: it proves that the build gives the
#            same result as the published files (determinism).
#   publish  Build the month that maps.black serves now and upload it to the
#            bucket (S3 API of Garage). Stops if any file of that month is in
#            the bucket already: it never replaces an object. Upload order:
#            the .pmtiles files, then the .torrent files, then the .meta4
#            files, the z14 .meta4 last (it marks a complete month, see check).
#            If a step fails, it deletes the objects that this run uploaded.
#            A real publish (no TEST_DATE) then writes the month marker.
#            It does not write the index page of the folder.
#
# Month marker: the object latest-vector.txt in the folder (READ_BASE) holds
# the date of the last month that a real publish made, for example
# 2026-11-01. One month gets one version: check and publish skip a file of
# maps.black whose month is not later than the month of the marker. It is the
# only object that a publish replaces. With no marker (404), check and publish
# use only the date rule (the z14 .meta4 of that date) and say so. To publish
# a second file of a month, change or delete the marker by hand first.
#
# Files made for date D (the date of Last-Modified on maps.black):
#   openstreetmap-openmaptiles.D.z00-z14.pmtiles  the maps.black file as it is
#   openstreetmap-openmaptiles.D.z00-z11.pmtiles  pmtiles extract --maxzoom=11
#   openstreetmap-openmaptiles.D.z00-z01.pmtiles  pmtiles extract --maxzoom=1
# and a .meta4 and a .torrent for each. The z14 file (about 89 GB) never goes
# to the local disk: it goes through a pipe into mkmetalink. The z11 and z01
# files are extracted with HTTP range requests (no z14 download) and need
# about 10 GB of local disk.
#
# Settings (environment variables, all optional):
#   WORK            work folder (default /tmp/latest-vector). Tools, caches
#                   and output go here, nothing into $HOME. To clean: rm -rf.
#   SOURCE_BASE     default https://maps.black
#   PUBLIC_BASE     default https://iiab.switnet.org/maps/2
#   MIRROR_BASE     default https://mirror.switnet.org/iiab/maps/2
#                   PUBLIC_BASE and MIRROR_BASE go into each .meta4 and
#                   .torrent, in this order. The published files use them.
#   PMTILES_VERSION 1.30.3 (default, as in prepare-latest-vector.sh), 1.31.2
#                   (upstream release) or 1.31.2-r2 (build of upstream 1.31.2 +
#                   parallel range downloads, from
#                   github.com/chapmanjacobd/go-pmtiles; the same binary and
#                   sha256 that IIAB roles/maps uses, hosted on
#                   iiab.switnet.org/binaries)
#   MIN_AGE_HOURS   check: how old the maps.black file must be before a build
#                   (default 12). maps.black can still change a new file.
#   NEED_FREE_GB    verify: free disk needed in WORK (default 12)
#   VARIANTS        verify: which files to build and compare (default
#                   "11 1 14"). For a short test, for example VARIANTS=1.
#   KEEP_DATA       verify: 1 keeps the .pmtiles files after the check
#                   (default 0: delete them, keep the .meta4 and .torrent)
#
#   READ_BASE       URL base to read the published files from (check, the
#                   verify reference, the publish checks). Default PUBLIC_BASE.
#
# publish only:
#   S3_ENDPOINT     default https://s3.iiab.switnet.org
#   S3_BUCKET       default maps
#   S3_PREFIX       default 2 (objects are S3_PREFIX/<file name>)
#   S3_REGION       default garage
#   S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY
#                   the key (in CI: from the secrets). If they are not set and
#                   the script runs in a terminal, it asks for them (the
#                   secret is not shown on the screen).
#   TEST_DATE       test only: use this date (YYYY-MM-DD) in the file names in
#                   place of the maps.black date. It must differ from the real
#                   date. After the upload, the .meta4 and .torrent files are
#                   compared with the published ones of the real date (after
#                   the date in the text is changed back): they must be
#                   identical. Delete the test objects after the test.
#   READBACK        1 = after the upload, read each file back from READ_BASE
#                   through mkmetalink and compare (for the z14: about 89 GB
#                   more of download). Default 0.
#
# Exit status: 0 = done (check, publish) or all identical (verify); 1 = verify
# or a publish check found a difference; 2 = setup error, wrong use or a failed
# step.
set -uo pipefail

BASE=openstreetmap-openmaptiles
SOURCE_BASE=${SOURCE_BASE:-https://maps.black}
SOURCE=$SOURCE_BASE/$BASE.pmtiles
PUBLIC_BASE=${PUBLIC_BASE:-https://iiab.switnet.org/maps/2}
MIRROR_BASE=${MIRROR_BASE:-https://mirror.switnet.org/iiab/maps/2}
WORK=${WORK:-/tmp/latest-vector}
PMTILES_VERSION=${PMTILES_VERSION:-1.30.3}
MIN_AGE_HOURS=${MIN_AGE_HOURS:-12}
NEED_FREE_GB=${NEED_FREE_GB:-12}
KEEP_DATA=${KEEP_DATA:-0}
VARIANTS=${VARIANTS:-11 1 14}
READ_BASE=${READ_BASE:-$PUBLIC_BASE}
S3_ENDPOINT=${S3_ENDPOINT:-https://s3.iiab.switnet.org}
S3_BUCKET=${S3_BUCKET:-maps}
S3_PREFIX=${S3_PREFIX:-2}
S3_REGION=${S3_REGION:-garage}
TEST_DATE=${TEST_DATE:-}
READBACK=${READBACK:-0}
MARKER=latest-vector.txt

# Pinned tools. To change a version, change its sha256 too (from the release
# page of the project; go.dev/dl for Go).
GO_VERSION=go1.26.12
declare -A GO_SHA256=(
  [amd64]=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f
  [arm64]=f9d17b1a3568a74cf5ff519f43de64dd6b90460fb0fc875324b3df8aba991428
)
declare -A PMTILES_SHA256=(
  [1.30.3-x86_64]=adda9f979b719416d0c0069f57401a21c32078c46870a94f9bbda95d850f199f
  [1.30.3-arm64]=bbcd1f2c67ca56f5f69eca50d2ab5d91e1de0de11d86d410604b8c2034a6fea7
  [1.31.2-x86_64]=3ed7dbf4ec2e6dfe5e25b6f70d1ffc932729f93c86db353bf514dd71010a312f
  [1.31.2-arm64]=f8bd47e7ea866863489cad588fbaf2f31f42e5821f7a03f009b3769f05801cb1
  [1.31.2-r2-x86_64]=065c820e802528ba4009902ced49355538a938fc56602571e5f163494c618faf
  [1.31.2-r2-arm64]=e3234a33297145f58686b381554b4eeae66a0ba4e6a3b91e13a9700119643306
)
pmtiles_url() {
  local name=go-pmtiles_${PMTILES_VERSION}_Linux_$PMARCH.tar.gz
  case $PMTILES_VERSION in
    *-r2) echo "https://iiab.switnet.org/binaries/pmtiles-$PMTILES_VERSION/$name" ;;
    *) echo "https://github.com/protomaps/go-pmtiles/releases/download/v$PMTILES_VERSION/$name" ;;
  esac
}
RCLONE_VERSION=v1.76.1
declare -A RCLONE_SHA256=(
  [amd64]=76e009a1d5d9325eeec3f9e0f6140c48f7b06a8cc66cec4d8ce8f1024ffa6c31
  [arm64]=3eef4b7ed3f71f9d8c37ab63939caafb35f61441819bb91c53b4ce5c1181c698
)
# mkmetalink with --stdin. Upstream is github.com/chapmanjacobd/mkmetalink;
# the --stdin change is offered there as a pull request. Until it is merged,
# build from the fork at this commit.
MKMETALINK_REPO=https://github.com/Ark74/mkmetalink
MKMETALINK_COMMIT=042e52e6fb721b54d935fb850b8c57f411f2fcb1

die() { echo "ERROR: $*" >&2; exit 2; }
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

case $(uname -m) in
  x86_64) GOARCH=amd64; PMARCH=x86_64 ;;
  aarch64|arm64) GOARCH=arm64; PMARCH=arm64 ;;
  *) die "unsupported CPU $(uname -m) (x86_64 or arm64 only)" ;;
esac

TOOLS=$WORK/tools
export GOPATH=$WORK/gopath GOCACHE=$WORK/gocache GOMODCACHE=$WORK/gopath/pkg/mod
export GOFLAGS=-modcacherw GOTOOLCHAIN=local GOTELEMETRY=off
# pmtiles and Go write temporary files here, not to a small /tmp.
export TMPDIR=$WORK/tmp

need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c is necessary"; done; }

# fetch URL FILE SHA256: download and check, or stop.
fetch() {
  curl -fsSL --retry 3 -o "$2.part" "$1" || die "download failed: $1"
  echo "$3  $2.part" | sha256sum -c --quiet - || die "sha256 does not match: $1"
  mv "$2.part" "$2"
}

setup_pmtiles() {
  PMTILES=$TOOLS/pmtiles-$PMTILES_VERSION
  [ -x "$PMTILES" ] && return
  local sum=${PMTILES_SHA256[$PMTILES_VERSION-$PMARCH]:-}
  [ -n "$sum" ] || die "no pinned sha256 for pmtiles $PMTILES_VERSION $PMARCH"
  local name=go-pmtiles_${PMTILES_VERSION}_Linux_$PMARCH.tar.gz
  fetch "$(pmtiles_url)" "$TOOLS/$name" "$sum"
  mkdir -p "$TOOLS/pm" && tar -C "$TOOLS/pm" -xzf "$TOOLS/$name" pmtiles || die "cannot unpack $name"
  mv "$TOOLS/pm/pmtiles" "$PMTILES" && rm -rf "${TOOLS:?}/pm" "${TOOLS:?}/${name:?}"
  log "pmtiles: $("$PMTILES" version 2>&1 | head -1)"
}

setup_mkmetalink() {
  MKMETALINK=$TOOLS/mkmetalink-${MKMETALINK_COMMIT:0:12}
  [ -x "$MKMETALINK" ] && return
  if [ ! -x "$TOOLS/go/bin/go" ]; then
    local name=$GO_VERSION.linux-$GOARCH.tar.gz
    fetch "https://go.dev/dl/$name" "$TOOLS/$name" "${GO_SHA256[$GOARCH]}"
    tar -C "$TOOLS" -xzf "$TOOLS/$name" || die "cannot unpack $name"
    rm -f "$TOOLS/$name"
  fi
  local src=$TOOLS/mkmetalink-src
  rm -rf "$src"
  git clone -q "$MKMETALINK_REPO" "$src" || die "git clone $MKMETALINK_REPO failed"
  git -C "$src" checkout -q "$MKMETALINK_COMMIT" || die "commit $MKMETALINK_COMMIT not found"
  (cd "$src" && "$TOOLS/go/bin/go" test -count=1 ./... > "$TOOLS/mkmetalink-test.log" 2>&1) \
    || die "mkmetalink go test failed, see $TOOLS/mkmetalink-test.log"
  (cd "$src" && CGO_ENABLED=0 "$TOOLS/go/bin/go" build -trimpath -o "$MKMETALINK" .) \
    || die "mkmetalink build failed"
  "$MKMETALINK" --help 2>&1 | grep -q -- --stdin || die "mkmetalink has no --stdin"
  log "mkmetalink: $MKMETALINK_REPO at ${MKMETALINK_COMMIT:0:12} (go test passed)"
}

setup_rclone() {
  RCLONE=$TOOLS/rclone-$RCLONE_VERSION
  [ -x "$RCLONE" ] && return
  local name=rclone-$RCLONE_VERSION-linux-$GOARCH
  fetch "https://downloads.rclone.org/$RCLONE_VERSION/$name.zip" "$TOOLS/$name.zip" "${RCLONE_SHA256[$GOARCH]}"
  # First choice: unzip. Fallback: the zipfile module of python3.
  if command -v unzip >/dev/null; then
    unzip -q -o "$TOOLS/$name.zip" "$name/rclone" -d "$TOOLS" || die "cannot unpack $name.zip"
  elif command -v python3 >/dev/null; then
    echo "NOTE: unzip not found; fallback: python3 zipfile"
    python3 -I -m zipfile -e "$TOOLS/$name.zip" "$TOOLS" || die "cannot unpack $name.zip"
  else
    die "unzip or python3 is necessary"
  fi
  chmod +x "$TOOLS/$name/rclone" && mv "$TOOLS/$name/rclone" "$RCLONE"
  rm -rf "${TOOLS:?}/${name:?}" "$TOOLS/$name.zip"
  log "rclone: $("$RCLONE" version 2>/dev/null | head -1)"
}

# setup_s3: the rclone remote "g", from the environment only (no config file).
setup_s3() {
  if [ -z "${S3_ACCESS_KEY_ID:-}" ] || [ -z "${S3_SECRET_ACCESS_KEY:-}" ]; then
    [ -t 0 ] || die "S3_ACCESS_KEY_ID and S3_SECRET_ACCESS_KEY are not set"
    read -r -p "S3 access key ID: " S3_ACCESS_KEY_ID
    read -r -s -p "S3 secret key (not shown): " S3_SECRET_ACCESS_KEY; echo
  fi
  # No rclone config file: the remote comes only from the environment, and a
  # config file of the user (~/.config/rclone) is never read.
  export RCLONE_CONFIG=$WORK/rclone.conf.none
  export RCLONE_CONFIG_G_TYPE=s3 RCLONE_CONFIG_G_PROVIDER=Other
  export RCLONE_CONFIG_G_ENDPOINT=$S3_ENDPOINT RCLONE_CONFIG_G_REGION=$S3_REGION
  export RCLONE_CONFIG_G_FORCE_PATH_STYLE=true RCLONE_CONFIG_G_NO_CHECK_BUCKET=true
  export RCLONE_CONFIG_G_ACCESS_KEY_ID=$S3_ACCESS_KEY_ID
  export RCLONE_CONFIG_G_SECRET_ACCESS_KEY=$S3_SECRET_ACCESS_KEY
  unset S3_SECRET_ACCESS_KEY
  DEST=g:$S3_BUCKET/$S3_PREFIX
  # Large parts (storage-iiab decision D23): about 4 x 200 MiB of RAM.
  RC_FLAGS=(--s3-chunk-size 200Mi --s3-upload-concurrency 4 --s3-disable-checksum
            --retries 3 --low-level-retries 10 --stats 0 --contimeout 30s --timeout 10m)
  # Short calls (list, delete): fail fast when the endpoint does not answer.
  RC_SHORT=(--retries 2 --low-level-retries 3 --contimeout 15s --timeout 1m)
  "$RCLONE" lsf "${RC_SHORT[@]}" "$DEST/" --files-only --max-depth 1 > "$RUN/bucket-list.txt" 2> "$RUN/rclone-list.log" \
    || { tail -3 "$RUN/rclone-list.log"; die "cannot list $DEST (key, endpoint or rights)"; }
}

content_type() {
  case $1 in
    *.meta4|*.txt) echo text/plain ;;
    *) echo application/octet-stream ;;
  esac
}

# upload FILE: put one local file to DEST, never over an existing object.
upload() {
  local name
  name=$(basename "$1")
  UPLOADED+=("$name")
  "$RCLONE" copyto --immutable "${RC_FLAGS[@]}" --header-upload "Content-Type: $(content_type "$name")" \
    "$1" "$DEST/$name" >> "$RUN/rclone-upload.log" 2>&1 \
    || { tail -5 "$RUN/rclone-upload.log"; die "upload of $name failed"; }
  log "uploaded $name"
}

# cleanup_uploads: on a failed publish, delete only what this run uploaded.
cleanup_uploads() {
  local rc=$? name
  [ "$rc" -ne 0 ] && [ "${#UPLOADED[@]}" -gt 0 ] || return 0
  echo "publish failed (exit $rc): deleting the ${#UPLOADED[@]} objects of this run" >&2
  local left=0
  for name in "${UPLOADED[@]}"; do
    if "$RCLONE" deletefile "${RC_SHORT[@]}" "$DEST/$name" >/dev/null 2>&1; then
      echo "  deleted $name" >&2
    elif ! "$RCLONE" lsf "${RC_SHORT[@]}" "$DEST/" --files-only --max-depth 1 > "$RUN/cleanup-list.txt" 2>/dev/null; then
      echo "  COULD NOT CHECK $name (bucket not reachable): check it by hand" >&2; left=1
    elif grep -qxF "$name" "$RUN/cleanup-list.txt"; then
      echo "  COULD NOT DELETE $name: delete it by hand" >&2; left=1
    fi
  done
  [ "$left" = 0 ] || echo "publish failed and left objects in $DEST: see the list above" >&2
  return 0
}

# source_info: set SRC_LM (Last-Modified), SRC_SIZE, SRC_DATE (YYYY-MM-DD, UTC).
source_info() {
  local h
  h=$(curl -fsSI --retry 3 "$SOURCE" | tr -d '\r') || die "HEAD $SOURCE failed"
  SRC_LM=$(awk -F': ' 'tolower($1)=="last-modified"{print $2}' <<<"$h")
  SRC_SIZE=$(awk -F': ' 'tolower($1)=="content-length"{print $2}' <<<"$h")
  [ -n "$SRC_LM" ] || die "no Last-Modified from $SOURCE"
  [[ $SRC_SIZE =~ ^[0-9]+$ ]] || die "no Content-Length from $SOURCE"
  SRC_DATE=$(date -u -d "$SRC_LM" +%F) || die "cannot read the date '$SRC_LM'"
}

# published DATE: true if the z14 .meta4 of DATE is in the public folder. The
# .meta4 files are written last, so they mark a complete month. Only HTTP 404
# means "not published": any other answer (server down, 5xx) stops the script,
# so that an outage never looks like a new month.
published() {
  local code
  code=$(curl -sI --retry 3 -o /dev/null -w '%{http_code}' "$READ_BASE/$BASE.$1.z00-z14.pmtiles.meta4")
  case $code in
    200) return 0 ;;
    404) return 1 ;;
    *) die "cannot tell if $1 is published: HTTP $code from $READ_BASE" ;;
  esac
}

# marker_date: set MARKER_DATE from the month marker in READ_BASE, or to ""
# when there is no marker.
marker_date() {
  local code
  code=$(curl -sS --retry 3 -o "$WORK/marker.txt" -w '%{http_code}' "$READ_BASE/$MARKER")
  case $code in
    200) MARKER_DATE=$(head -1 "$WORK/marker.txt" | tr -d '\r')
         [[ $MARKER_DATE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] \
           || die "$READ_BASE/$MARKER does not hold a date YYYY-MM-DD" ;;
    404) MARKER_DATE=""
         echo "NOTE: no month marker $READ_BASE/$MARKER: only the date rule applies" >&2 ;;
    *) die "cannot read the month marker: HTTP $code from $READ_BASE/$MARKER" ;;
  esac
}

# month_done DATE: true if the marker shows the month of DATE, or a later one.
month_done() {
  [ -n "$MARKER_DATE" ] && [[ ! "${1:0:7}" > "${MARKER_DATE:0:7}" ]]
}

gh_output() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "$1=$2" >> "$GITHUB_OUTPUT"; return 0; }

# timed NAME CMD...: run CMD; with GNU time, keep its report in time-NAME.txt.
timed() {
  local name=$1; shift
  if [ "$HAVE_TIME" = 1 ]; then
    /usr/bin/time -v -o "$RUN/time-$name.txt" "$@"
  else
    "$@"
  fi
}

time_line() {
  local f=$RUN/time-$1.txt
  [ -f "$f" ] || { echo "$1: no measure (GNU time not found)"; return; }
  awk -F': ' -v n="$1" '
    /Elapsed \(wall clock\)/{w=$2} /Percent of CPU/{c=$2}
    /Maximum resident set size/{m=$2}
    END{printf "%s: wall %s, CPU %s, peak memory %.1f MiB\n", n, w, c, m/1024}' "$f"
}

mode_check() {
  source_info
  local now age_h state
  now=$(date -u +%s)
  age_h=$(( (now - $(date -u -d "$SRC_LM" +%s)) / 3600 ))
  mkdir -p "$WORK" || die "cannot make $WORK"
  marker_date
  if published "$SRC_DATE"; then
    state=published
  elif month_done "$SRC_DATE"; then
    state=month-done
  elif [ "$age_h" -lt "$MIN_AGE_HOURS" ]; then
    state="wait"
  else
    state=new
  fi
  echo "source:    $SOURCE"
  echo "date:      $SRC_DATE (Last-Modified: $SRC_LM, $age_h h old)"
  echo "size:      $SRC_SIZE bytes"
  echo "marker:    ${MARKER_DATE:-(none)}"
  echo "state:     $state"
  gh_output date "$SRC_DATE"
  gh_output size "$SRC_SIZE"
  gh_output state "$state"
}

# metalink_stdin NAME TIMENAME: make the .meta4 and .torrent of NAME from
# standard input (SIZE bytes).
metalink_stdin() {
  timed "$2" "$MKMETALINK" --stdin --size "$SIZE" \
    -m "$PUBLIC_BASE/$1" -m "$MIRROR_BASE/$1" -o "$3" "$1" > "$RUN/$2.log" 2>&1
}

# mode_build verify|publish: the same build for both modes. verify compares
# with the published files; publish uploads.
mode_build() {
  local mode=$1
  need curl git tar sha256sum cmp awk df mkfifo
  mkdir -p "$TOOLS" "$TMPDIR" || die "cannot make $WORK"
  HAVE_TIME=0
  if /usr/bin/time -v true >/dev/null 2>&1; then HAVE_TIME=1
  else echo "NOTE: GNU time not found (/usr/bin/time -v): no CPU and memory figures"; fi

  source_info
  local lm0=$SRC_LM real_date=$SRC_DATE date=$SRC_DATE
  SIZE=$SRC_SIZE
  log "source serves $real_date ($SIZE bytes, Last-Modified $lm0)"
  if [ "$mode" = verify ]; then
    [ -z "$TEST_DATE" ] || die "TEST_DATE is for publish only"
    published "$date" || die "$date is not published in $READ_BASE: nothing to compare. verify needs a published month"
  else
    if [ -n "$TEST_DATE" ]; then
      [[ $TEST_DATE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "TEST_DATE must be YYYY-MM-DD"
      [ "$TEST_DATE" != "$real_date" ] || die "TEST_DATE must differ from the real date $real_date"
      date=$TEST_DATE
      log "TEST: the files get the date $date in place of $real_date"
    else
      # A real month needs all three files: the z14 .meta4 marks it complete.
      [ "$(tr ' ' '\n' <<<"$VARIANTS" | sort -n | xargs)" = "1 11 14" ] \
        || die "a real publish needs VARIANTS with 1, 11 and 14 (now '$VARIANTS'); use TEST_DATE for a part"
      local age_h=$(( ($(date -u +%s) - $(date -u -d "$lm0" +%s)) / 3600 ))
      [ "$age_h" -ge "$MIN_AGE_HOURS" ] || die "the source is $age_h h old, less than MIN_AGE_HOURS=$MIN_AGE_HOURS"
    fi
    published "$date" && die "$date is published already in $READ_BASE"
    if [ -z "$TEST_DATE" ]; then
      marker_date
      ! month_done "$date" \
        || die "the month marker says $MARKER_DATE: the month of $date is done (one version a month). To publish it anyway, change the marker first"
    fi
  fi

  local free_gb
  free_gb=$(df -P -B1G "$WORK" | awk 'NR==2{print $4}')
  [ "$free_gb" -ge "$NEED_FREE_GB" ] || die "only $free_gb GB free in $WORK, need $NEED_FREE_GB (NEED_FREE_GB)"

  setup_pmtiles
  setup_mkmetalink
  RUN=$WORK/$mode-$date-$(date -u +%Y%m%dT%H%M%SZ)
  mkdir -p "$RUN/new" "$RUN/ref" || die "cannot make $RUN"
  log "output: $RUN"

  local names=() z name
  for z in $VARIANTS; do
    [ "$z" = 14 ] || { [[ $z =~ ^[0-9]+$ ]] && [ "$z" -lt 14 ]; } || die "VARIANTS: '$z' is not a zoom from 0 to 14"
    names+=("$BASE.$date.z00-z$(printf %02d "$z").pmtiles")
  done

  UPLOADED=()
  if [ "$mode" = publish ]; then
    setup_rclone
    setup_s3
    log "destination: $DEST (endpoint $S3_ENDPOINT)"
    for name in "${names[@]}"; do
      ! grep -qxF "$name" "$RUN/bucket-list.txt" \
        || die "$name is in the bucket already, but the month is not complete (no z14 .meta4). A failed run can leave files: check them and delete them by hand. Nothing is replaced"
    done
    trap cleanup_uploads EXIT
    # A cancelled job (SIGINT, SIGTERM) also runs the cleanup.
    trap 'exit 130' INT TERM
  fi

  local t0 t1 rc_curl rc_tee rc_mk rc_up up_pid
  for z in $VARIANTS; do
    name=$BASE.$date.z00-z$(printf %02d "$z").pmtiles
    if [ "$z" = 14 ]; then
      # The z14 file is the source file as it is: a stream, no local copy.
      t0=$(date +%s)
      if [ "$mode" = verify ]; then
        log "z14: stream $SIZE bytes into mkmetalink"
        curl -fsS "$SOURCE" | metalink_stdin "$name" mkmetalink-z14 "$RUN/new"
        rc_curl=${PIPESTATUS[0]} rc_tee=0 rc_mk=${PIPESTATUS[1]} rc_up=0
      else
        log "z14: stream $SIZE bytes to $DEST/$name and into mkmetalink at the same time"
        mkfifo "$RUN/z14.fifo" || die "mkfifo"
        UPLOADED+=("$name")
        "$RCLONE" rcat --size "$SIZE" "${RC_FLAGS[@]}" \
          --header-upload "Content-Type: $(content_type "$name")" "$DEST/$name" \
          < "$RUN/z14.fifo" > "$RUN/rclone-z14.log" 2>&1 &
        up_pid=$!
        curl -fsS "$SOURCE" | tee "$RUN/z14.fifo" | metalink_stdin "$name" mkmetalink-z14 "$RUN/new"
        rc_curl=${PIPESTATUS[0]} rc_tee=${PIPESTATUS[1]} rc_mk=${PIPESTATUS[2]}
        wait "$up_pid"; rc_up=$?
      fi
      t1=$(date +%s)
      [ "$rc_curl" -eq 0 ] || die "z14 download failed (curl exit $rc_curl)"
      [ "$rc_mk" -eq 0 ] || { tail -5 "$RUN/mkmetalink-z14.log"; die "mkmetalink z14 failed (exit $rc_mk)"; }
      [ "$rc_tee" -eq 0 ] || die "z14: tee failed (exit $rc_tee)"
      [ "$rc_up" -eq 0 ] || { tail -5 "$RUN/rclone-z14.log"; die "z14 upload failed (rclone exit $rc_up)"; }
      log "z14: $(( t1 - t0 )) s, $(awk -v s="$SIZE" -v t="$(( t1 - t0 ))" 'BEGIN{printf "%.1f", (t>0 ? s/t/1048576 : 0)}') MiB/s"
      continue
    fi
    log "extract z00-z$(printf %02d "$z") (pmtiles extract --maxzoom=$z, range requests)"
    timed "extract-z$z" "$PMTILES" extract "$SOURCE" "$RUN/new/$name.tmp" --maxzoom="$z" \
      > "$RUN/extract-z$z.log" 2>&1 || { tail -5 "$RUN/extract-z$z.log"; die "pmtiles extract z$z failed"; }
    mv "$RUN/new/$name.tmp" "$RUN/new/$name"
    log "metalink for $name"
    timed "mkmetalink-z$z" "$MKMETALINK" -m "$PUBLIC_BASE/$name" -m "$MIRROR_BASE/$name" \
      -o "$RUN/new" "$RUN/new/$name" > "$RUN/mkmetalink-z$z.log" 2>&1 \
      || { tail -5 "$RUN/mkmetalink-z$z.log"; die "mkmetalink z$z failed"; }
    [ "$mode" = publish ] && upload "$RUN/new/$name"
  done

  # The source must not change during the build: else the files mix two months.
  source_info
  [ "$SRC_LM" = "$lm0" ] && [ "$SRC_SIZE" = "$SIZE" ] \
    || die "the source changed during the build (was $lm0 $SIZE, now $SRC_LM $SRC_SIZE): build again"

  local result=OK ext ref_name
  if [ "$mode" = publish ]; then
    for name in "${names[@]}"; do upload "$RUN/new/$name.torrent"; done
    # The .meta4 files last, and the z14 .meta4 as the very last object: it
    # marks a complete month (see published).
    for name in "${names[@]}"; do [[ $name == *z00-z14* ]] || upload "$RUN/new/$name.meta4"; done
    for name in "${names[@]}"; do [[ $name == *z00-z14* ]] && upload "$RUN/new/$name.meta4"; done
    trap - EXIT INT TERM
    log "upload done: ${#UPLOADED[@]} objects"
    # The month marker (not with TEST_DATE). It replaces the old marker. If it
    # fails, the month stays published (the date rule still sees it).
    if [ -z "$TEST_DATE" ]; then
      printf '%s\n' "$date" > "$RUN/$MARKER"
      if "$RCLONE" copyto "${RC_FLAGS[@]}" --header-upload "Content-Type: text/plain" \
           "$RUN/$MARKER" "$DEST/$MARKER" >> "$RUN/rclone-upload.log" 2>&1; then
        log "month marker: $MARKER = $date"
      else
        tail -5 "$RUN/rclone-upload.log"
        echo "ERROR: the month marker was not written. Write it by hand: $MARKER = $date"
        result=FAIL
      fi
    fi
    echo
    echo "---- publish checks (read from $READ_BASE) ----"
    local want got
    for name in "${names[@]}"; do
      for f in "$name" "$name.torrent" "$name.meta4"; do
        if [ "$f" = "$name" ] && [[ $name == *z00-z14* ]]; then want=$SIZE
        else want=$(stat -c %s "$RUN/new/$f"); fi
        got=$(curl -fsSI --retry 3 "$READ_BASE/$f" | tr -d '\r' | awk -F': ' 'tolower($1)=="content-length"{print $2}')
        if [ "$got" = "$want" ]; then echo "OK   $f: $got bytes"
        else echo "FAIL $f: size $got, want $want"; result=FAIL; fi
      done
    done
    if [ -z "$TEST_DATE" ]; then
      got=$(curl -fsS --retry 3 "$READ_BASE/$MARKER" | head -1)
      if [ "$got" = "$date" ]; then echo "OK   $MARKER: $got"
      else echo "FAIL $MARKER: '$got', want $date"; result=FAIL; fi
    fi
  fi

  # verify: the new files must be identical to the published ones. publish
  # with TEST_DATE: the same, after the test date is changed back to the real
  # date in the text (both dates have the same length).
  if [ "$mode" = verify ] || [ -n "$TEST_DATE" ]; then
    echo
    echo "---- compare with the published $real_date files in $READ_BASE ----"
    for name in "${names[@]}"; do
      ref_name=${name/$date/$real_date}
      for ext in meta4 torrent; do
        if ! curl -fsS --retry 3 -o "$RUN/ref/$ref_name.$ext" "$READ_BASE/$ref_name.$ext"; then
          echo "FAIL $ref_name.$ext: cannot get the published file"; result=FAIL; continue
        fi
        LC_ALL=C sed "s/$date/$real_date/g" "$RUN/new/$name.$ext" > "$RUN/ref/$name.$ext.as-real"
        if cmp -s "$RUN/ref/$ref_name.$ext" "$RUN/ref/$name.$ext.as-real"; then
          echo "OK   $name.$ext: identical to $ref_name.$ext"
        else
          echo "FAIL $name.$ext: differs from $ref_name.$ext"; result=FAIL
        fi
      done
    done
  fi

  # READBACK: read each uploaded data file back and hash it again.
  if [ "$mode" = publish ] && [ "$READBACK" = 1 ]; then
    echo
    echo "---- read back from $READ_BASE ----"
    mkdir -p "$RUN/readback"
    for name in "${names[@]}"; do
      SIZE=$(curl -fsSI --retry 3 "$READ_BASE/$name" | tr -d '\r' | awk -F': ' 'tolower($1)=="content-length"{print $2}')
      if curl -fsS "$READ_BASE/$name" | metalink_stdin "$name" "readback-${name##*.z00-}" "$RUN/readback" \
         && cmp -s "$RUN/new/$name.meta4" "$RUN/readback/$name.meta4"; then
        echo "OK   $name: read back, same hashes"
      else
        echo "FAIL $name: read back differs or failed"; result=FAIL
      fi
    done
  fi

  echo
  echo "---- resources ($(uname -m), $(nproc) CPUs, $(awk '/MemTotal/{printf "%.1f GiB", $2/1048576}' /proc/meminfo) RAM) ----"
  for z in $VARIANTS; do
    [ "$z" = 14 ] || time_line "extract-z$z"
    time_line "mkmetalink-z$z"
  done
  echo "disk used in $RUN: $(du -sh "$RUN" | cut -f1)"

  if [ "$KEEP_DATA" != 1 ]; then
    rm -f "$RUN"/new/*.pmtiles
    echo "(.pmtiles deleted, KEEP_DATA=1 keeps them; .meta4 and .torrent stay)"
  fi
  [ -n "$TEST_DATE" ] && echo "TEST objects to delete after the test: ${UPLOADED[*]}"
  echo "RESULT: $result"
  echo "To clean: rm -rf $WORK"
  [ "$result" = OK ]
}

case ${1:-} in
  check) need curl awk date; mode_check ;;
  verify|publish) mode_build "$1" ;;
  *) echo "usage: $0 check|verify|publish   (see the comments at the top)" >&2; exit 2 ;;
esac
