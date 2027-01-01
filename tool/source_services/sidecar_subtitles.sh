#!/usr/bin/env bash
# Checks that the subtitle files beside a video are listed and read from real
# SMB, WebDAV, FTP, SFTP, S3, Jellyfin, Emby, Plex and DLNA servers. Uses its
# own containers, ports and temporary files, so running services are not
# touched.
set -euo pipefail
cd "$(dirname "$0")/../.."
name="openplayx-sidecars-$$"
work="$(mktemp -d)"
cleanup() {
  for kind in smb webdav ftp sftp s3 jellyfin emby plex dlna; do
    docker rm -f "$name-$kind" >/dev/null 2>&1 || true
  done
  rm -rf "$work"
}
trap cleanup EXIT
# Keep in sync with sidecar_subtitles_test.dart.
film="$work/media/Film (2024)"
mkdir -p "$film/Subs"
cp test/fixtures/test_video_short.mp4 "$film/Film (2024).mp4"
line() { printf '1\n00:00:00,000 --> 00:00:09,000\n%s\n' "$1"; }
line 'No language' >"$film/Film (2024).srt"
line '中文字幕' >"$film/Film (2024).zh.srt"
line 'English subtitle' >"$film/Film (2024).en.srt"
line 'Sous-titre' >"$film/Subs/French.srt"
line 'Of another film' >"$film/Other.srt"
chmod -R a+rX "$work"

image() { sed -n "s|^ *image: \($1.*\)|\1|p" tool/source_services/compose.yaml | head -1; }
account=(--read-only --user openplayx-test --pass test-only-password)
serve() { # kind, port arguments, rclone arguments
  local kind="$1" ports="$2"; shift 2
  # shellcheck disable=SC2086
  docker run -d --name "$name-$kind" $ports -v "$work:/data:ro" "$(image rclone/)" serve "$@" >/dev/null
}
serve webdav '-p 127.0.0.1:28082:8080' webdav /data --addr :8080 "${account[@]}" &
serve ftp '-p 127.0.0.1:22125:2121 -p 127.0.0.1:32020-32029:32020-32029' ftp /data --addr :2121 \
  "${account[@]}" --passive-port 32020-32029 --public-ip 127.0.0.1 &
serve sftp '-p 127.0.0.1:22226:2022' sftp /data --addr :2022 "${account[@]}" &
serve s3 '-p 127.0.0.1:29002:9000' s3 /data --addr :9000 --read-only \
  --auth-key openplayx-test,test-only-password &
docker run -d --name "$name-smb" -p 127.0.0.1:20447:445 -e NAME=media -e USER=openplayx-test \
  -e PASS=test-only-password -e RW=false -v "$work/media:/storage:ro" "$(image dockurr/samba)" >/dev/null &
docker run -d --name "$name-jellyfin" -p 127.0.0.1:28096:8096 --tmpfs /config --tmpfs /cache \
  -v "$work/media:/media:ro" "$(image jellyfin/)" >/dev/null &
docker run -d --name "$name-emby" -p 127.0.0.1:28097:8096 --tmpfs /config \
  -v "$work/media:/media:ro" "$(image emby/)" >/dev/null &
docker run -d --name "$name-plex" -p 127.0.0.1:23240:32400 --tmpfs /config --tmpfs /transcode \
  -e ADVERTISE_IP=http://127.0.0.1:23240/ -e PLEX_UID=1000 -e PLEX_GID=1000 \
  -e ALLOWED_NETWORKS=192.168.0.0/16,10.0.0.0/8,172.16.0.0/12,127.0.0.0/8 \
  -v "$work/media:/media:ro" "$(image plexinc/)" >/dev/null &
docker run -d --name "$name-dlna" -p 127.0.0.1:28200:8200 -e MINIDLNA_MEDIA_DIR=/media \
  -e MINIDLNA_PORT=8200 -v "$work/media:/media:ro" "$(image vladgh/)" >/dev/null &
wait
JELLYFIN_PORT=28096 EMBY_PORT=28097 PLEX_PORT=23240 SOURCE_HOST=127.0.0.1 \
  SOURCE_DEFINES="$work/defines.json" python3 -B tool/source_services/bootstrap.py >/dev/null
for port in 28082 22125 22226 29002 20447 28200; do
  for _ in $(seq 60); do nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.5; done
done
sleep 2
if [ -n "${SIDECAR_SHELL:-}" ]; then bash -c "$SIDECAR_SHELL"; fi
flutter test --no-pub --dart-define-from-file="$work/defines.json" \
  tool/source_services/sidecar_subtitles_test.dart "$@"
