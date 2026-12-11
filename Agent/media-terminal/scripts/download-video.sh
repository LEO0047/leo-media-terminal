#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 || "${1:-}" == "--help" ]]; then
    printf 'Usage: %s EXISTING_DESTINATION HTTP_OR_HTTPS_VIDEO_URL\n' "${0##*/}" >&2
    exit 2
fi

destination=$1
url=$2
case "$url" in
    http://?*|https://?*) ;;
    *) printf 'An HTTP or HTTPS video URL is required.\n' >&2; exit 2 ;;
esac

if [[ ! -d "$destination" || ! -w "$destination" ]]; then
    printf 'Destination is unavailable or unwritable.\n' >&2
    exit 2
fi

for tool in yt-dlp aria2c ffmpeg; do
    if ! command -v "$tool" >/dev/null; then
        printf 'Missing dependency: %s\n' "$tool" >&2
        exit 2
    fi
done

exec yt-dlp --ignore-config --no-playlist --continue --no-overwrites \
    --abort-on-unavailable-fragments --concurrent-fragments 4 \
    --downloader 'http:aria2c' --downloader 'dash,m3u8:native' \
    --downloader-args 'aria2c:--no-conf=true --no-netrc=true --max-connection-per-server=4 --split=4 --min-split-size=8M --max-tries=2 --retry-wait=0 --timeout=20' \
    --socket-timeout 20 --retries 2 --fragment-retries 2 \
    --no-warnings --no-progress --no-color --no-simulate \
    --print 'after_move:filepath' \
    -P "$destination" -o '%(title).150B [%(id).32B].%(ext)s' -- "$url"
