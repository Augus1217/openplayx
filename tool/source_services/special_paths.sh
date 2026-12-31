#!/usr/bin/env bash
# Checks pasted addresses of folders with spaces, Chinese, `%`, `#` and `+`
# against real SMB, WebDAV, FTP, SFTP and S3 servers. Uses its own containers,
# ports and temporary files, so running services are not touched.
set -euo pipefail
cd "$(dirname "$0")/../.."
name="openplayx-special-paths-$$"
work="$(mktemp -d)"
cleanup() {
  for kind in smb webdav ftp sftp s3; do docker rm -f "$name-$kind" >/dev/null 2>&1 || true; done
  rm -rf "$work"
}
trap cleanup EXIT
# Keep in sync with special_paths_test.dart.
for folder in 'My Movies 电影' '100% #1 a+b' 'My%20Movies'; do
  mkdir -p "$work/media/$folder"
  cp test/fixtures/test_video_short.mp4 "$work/media/$folder/"
done
chmod -R a+rX "$work"

rclone_image="$(sed -n 's/^  image: \(rclone.*\)/\1/p' tool/source_services/compose.yaml)"
samba_image="$(sed -n 's/^    image: \(dockurr\/samba.*\)/\1/p' tool/source_services/compose.yaml)"
account=(--read-only --user openplayx-test --pass test-only-password)
serve() { # kind, port arguments, rclone arguments
  local kind="$1" ports="$2"; shift 2
  # shellcheck disable=SC2086
  docker run -d --name "$name-$kind" $ports -v "$work:/data:ro" "$rclone_image" serve "$@" >/dev/null
}
serve webdav '-p 127.0.0.1:28080:8080' webdav /data --addr :8080 "${account[@]}" &
serve ftp '-p 127.0.0.1:22121:2121 -p 127.0.0.1:32000-32009:32000-32009' ftp /data --addr :2121 \
  "${account[@]}" --passive-port 32000-32009 --public-ip 127.0.0.1 &
serve sftp '-p 127.0.0.1:22222:2022' sftp /data --addr :2022 "${account[@]}" &
serve s3 '-p 127.0.0.1:29000:9000' s3 /data --addr :9000 --read-only \
  --auth-key openplayx-test,test-only-password &
docker run -d --name "$name-smb" -p 127.0.0.1:20445:445 -e NAME=media -e USER=openplayx-test \
  -e PASS=test-only-password -e RW=false -v "$work/media:/storage:ro" "$samba_image" >/dev/null &
wait
for port in 28080 22121 22222 29000 20445; do
  for _ in $(seq 60); do nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.5; done
done
sleep 2
flutter test --no-pub tool/source_services/special_paths_test.dart "$@"
