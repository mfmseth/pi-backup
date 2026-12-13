#!/bin/sh
# Smoke test for a pi-backup image, run by build.yml (before publishing) and
# test.yml (on pull requests): every tool runs, the refusal paths behave, an
# encrypted backup + restore round trip works against a local S3 server, and a
# failing 1Password read is retried. Usage: smoke-test.sh <image> <pocket-id version>
set -eux
img=$1
pocket_id=$2
cd "$(mktemp -d)"
docker run --rm --entrypoint op "$img" --version
docker run --rm --entrypoint pocket-id "$img" version | grep -F "$pocket_id"
docker run --rm --entrypoint rclone "$img" version
docker run --rm --entrypoint age "$img" --version
docker run --rm --entrypoint sh "$img" -c 'jq --version && tar --version | head -1 && unzip 2>&1 | head -1'
docker run --rm --entrypoint sh "$img" -c 'sh -n /usr/local/bin/pi-backup'
# No token -> clear error, non-zero exit.
! docker run --rm "$img" list 2>err.txt; grep -q "OP_SERVICE_ACCOUNT_TOKEN is not set" err.txt || { cat err.txt; exit 1; }
# Unknown restore target -> usage, non-zero exit.
! docker run --rm -e OP_SERVICE_ACCOUNT_TOKEN=x "$img" restore nope 2>&1 | tee out.txt; grep -q "usage: pi-backup restore" out.txt
# Encrypted round trip through a local S3 server (rclone's): back up
# Technitium twice with KEEP=1, check the object is age-encrypted and
# the older one was pruned, then restore it into an empty directory.
docker network create t
docker run -d --name s3 --network t --entrypoint sh "$img" -c \
  'mkdir -p /data/b-technitium && exec rclone serve s3 --config /dev/null --auth-key testkey,testsecret --addr :9000 /data'
docker run --rm --entrypoint age-keygen "$img" >key.txt 2>/dev/null
sleep 2  # let the S3 server start
s3="--network t -e S3_ENDPOINT=http://s3:9000 -e S3_ACCESS_KEY_ID=testkey -e S3_SECRET_ACCESS_KEY=testsecret -e S3_BUCKET_PREFIX=b"
mkdir -p dns/zones dns2 && echo '{}' >dns/dns.config && echo zone >dns/zones/a.zone
for i in 1 2; do
  docker run --rm $s3 -e TARGETS=technitium -e KEEP=1 -e AGE_RECIPIENT="$(grep -o 'age1[0-9a-z]*' key.txt)" \
    -v "$PWD/dns:/etc/dns" "$img" backup; sleep 1
done
docker run --rm $s3 -e TARGETS=technitium "$img" list | tee list.txt
test "$(wc -l <list.txt)" = 1
docker exec s3 sh -c 'head -c 21 /data/b-technitium/*' | grep -qx 'age-encryption.org/v1'
docker run --rm $s3 -e AGE_IDENTITY="$(grep AGE-SECRET-KEY key.txt)" -v "$PWD/dns2:/etc/dns" "$img" restore technitium
diff -r dns dns2
# An existing config is never overwritten without FORCE=1.
! docker run --rm $s3 -e AGE_IDENTITY="$(grep AGE-SECRET-KEY key.txt)" -v "$PWD/dns2:/etc/dns" "$img" restore technitium 2>err.txt
grep -q FORCE=1 err.txt
# A failing op is retried: this fake fails twice, then returns the
# age public key, and the backup still goes through.
printf '#!/bin/sh\nn=$(cat /tmp/n 2>/dev/null || echo 0); echo $((n + 1)) >/tmp/n\n[ "$n" -ge 2 ] || exit 1\ngrep -o "age1[0-9a-z]*" /key.txt\n' >fakeop
chmod +x fakeop
docker run --rm $s3 -e TARGETS=technitium -e OP_SERVICE_ACCOUNT_TOKEN=x -e OP_RETRY_WAIT=0 \
  -v "$PWD/fakeop:/usr/local/bin/op" -v "$PWD/key.txt:/key.txt" -v "$PWD/dns:/etc/dns" "$img" backup 2>&1 | tee retry.txt
test "$(grep -c 'op failed, retrying' retry.txt)" = 2
grep -q 'uploaded technitium/' retry.txt
