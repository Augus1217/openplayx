#!/usr/bin/env bash
# Scans sources that hold a folder the account may not open: the rest of the
# library must still appear. Real SMB, WebDAV, FTP, SFTP and S3 servers in
# their own containers and on their own ports, plus a local folder.
set -euo pipefail
cd "$(dirname "$0")/../.."
name="openplayx-restricted-$$"
work="$(mktemp -d)"
cleanup() {
  for kind in smb webdav ftp sftp s3; do docker rm -f "$name-$kind" >/dev/null 2>&1 || true; done
  chmod -R u+rwX "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
video="$PWD/test/fixtures/test_video_short.mp4"
# "Private" cannot be opened; "Zoo" comes after it. Keep in sync with
# restricted_folders_test.dart.
tree='mkdir -p "$1/Allowed" "$1/Private" "$1/Zoo" && for f in Allowed/one Private/two Zoo/three top; do cp "$2" "$1/$f.mp4"; done && chmod -R a+rX "$1" && chmod 000 "$1/Private"'
run() { docker run -d --name "$name-$1" -v "$video:/video.mp4:ro" "${@:2}" >/dev/null; }
plant() { docker exec "$name-$1" sh -c "$tree" sh "$2" /video.mp4; }
samba_image="$(sed -n 's/^    image: \(dockurr\/samba.*\)/\1/p' tool/source_services/compose.yaml)"

sh -c "$tree" sh "$work/local" "$video"

run smb -p 127.0.0.1:20446:445 -e NAME=media -e USER=openplayx-test -e PASS=test-only-password \
  -e RW=false "$samba_image"
# Without a volume the image shares /shared; wait until it exists.
for _ in $(seq 40); do docker exec "$name-smb" test -d /shared && break; sleep 0.25; done
plant smb /shared

run ftp -p 127.0.0.1:22123:21 -p 127.0.0.1:32100-32109:32100-32109 \
  -e 'USERS=openplayx-test|test-only-password|/media' -e ADDRESS=127.0.0.1 \
  -e MIN_PORT=32100 -e MAX_PORT=32109 \
  delfer/alpine-ftp-server@sha256:b27013e7436cea343826ba7edb77aa3a8b2d22df14e366b82d10a3b0b5ecc880
plant ftp /media

run sftp -p 127.0.0.1:22224:22 \
  alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc sh -c '
    apk add -q openssh && ssh-keygen -A && adduser -D openplayx-test &&
    echo openplayx-test:test-only-password | chpasswd && exec /usr/sbin/sshd -D -e'
plant sftp /media

# Apache refuses in three ways: by rule (403), because another account is
# wanted (401), and because of the file system.
cat > "$work/dav.conf" <<'CONF'
LoadModule dav_module modules/mod_dav.so
LoadModule dav_fs_module modules/mod_dav_fs.so
DavLockDB /tmp/DavLock
Alias /files /media
<Directory /media>
  Dav On
  AuthType Basic
  AuthName files
  AuthUserFile /tmp/users
  Require valid-user
</Directory>
<Directory /media/rule/Private>
  Require all denied
</Directory>
<Directory /media/account/Private>
  Require user somebody-else
</Directory>
CONF
run webdav -p 127.0.0.1:28081:80 -v "$work/dav.conf:/dav.conf:ro" \
  httpd@sha256:5f1037c652aeef1cba075073b478cccb3427c3926acf939f838f3eba33425b34 sh -c '
    htpasswd -bc /tmp/users openplayx-test test-only-password &&
    echo "Include /dav.conf" >> conf/httpd.conf && exec httpd-foreground'
for refusal in rule account system; do plant webdav "/media/$refusal"; done
docker exec "$name-webdav" chmod 755 /media/rule/Private /media/account/Private

run s3 -p 127.0.0.1:29001:9000 -e RUSTFS_ACCESS_KEY=root-test -e RUSTFS_SECRET_KEY=root-test-only \
  rustfs/rustfs:latest
for port in 20446 22123 22224 28081 29001; do
  for _ in $(seq 80); do nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.5; done
done
s3() {
  curl -fsS --retry 10 --retry-all-errors --user root-test:root-test-only \
    --aws-sigv4 aws:amz:us-east-1:s3 "$@" >/dev/null
}
bucket=http://127.0.0.1:29001/media
s3 -X PUT "$bucket"
for file in Allowed/one Private/two Zoo/three top; do s3 -T "$video" "$bucket/$file.mp4"; done
s3 -X PUT "$bucket?policy" -d '{"Version":"2012-10-17","Statement":[
  {"Effect":"Allow","Principal":{"AWS":["*"]},"Action":["s3:ListBucket","s3:GetObject"],
   "Resource":["arn:aws:s3:::media","arn:aws:s3:::media/*"]},
  {"Effect":"Deny","Principal":{"AWS":["*"]},"Action":["s3:ListBucket"],
   "Resource":["arn:aws:s3:::media"],"Condition":{"StringLike":{"s3:prefix":["Private/*"]}}}]}'
sleep 2
flutter test --no-pub --dart-define="RESTRICTED_LOCAL=$work/local" \
  tool/source_services/restricted_folders_test.dart "$@"
