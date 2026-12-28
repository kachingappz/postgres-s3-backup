#! /bin/sh

# Runs src/backup.sh with stub pg_dump, gpg, aws and sleep, and a local
# directory as the bucket. Usage: sh test/backup_test.sh
# backup.sh runs in busybox ash as in the image; set TEST_SHELL for another
# shell, for example TEST_SHELL=bash.

set -u

src=$(cd "$(dirname "$0")/../src" && pwd) || exit 1
shell=${TEST_SHELL:-busybox ash}
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
failed=0
full=$(printf 'BEGIN\nEND')

mkdir "$tmp/bin"

cat > "$tmp/bin/pg_dump" <<'EOF'
#! /bin/sh
printf '%s\n' "pg_dump $*" >> "$STUB_LOG"
printf 'BEGIN\n'
case "$PG_DUMP_FAIL" in
  always) exit 1 ;;
  once) [ "$(grep -c '^pg_dump ' "$STUB_LOG")" -gt 1 ] || exit 1 ;;
esac
printf 'END\n'
EOF

cat > "$tmp/bin/gpg" <<'EOF'
#! /bin/sh
printf '%s\n' "gpg $*" >> "$STUB_LOG"
if [ "$GPG_FAIL" = once ] && [ "$(grep -c '^gpg ' "$STUB_LOG")" -eq 1 ]; then
  exit 2
fi
exec cat
EOF

cat > "$tmp/bin/aws" <<'EOF'
#! /bin/sh
printf '%s\n' "aws $*" >> "$STUB_LOG"
key() { printf '%s\n' "$BUCKET_DIR/${1#s3://$S3_BUCKET/}"; }
cmd="$1 $2"
shift 2
[ "${1:-}" = --only-show-errors ] && shift
case "$cmd" in
  "configure set") ;;
  "s3 cp")
    if [ "$1" != - ]; then
      echo "aws stub: only cp from stdin: $*" >&2
      exit 2
    fi
    if [ "$S3_DENY" = write ]; then
      cat > /dev/null
      echo "upload failed: AccessDenied" >&2
      exit 1
    fi
    path=$(key "$2")
    mkdir -p "${path%/*}"
    cat > "$path"
    ;;
  "s3 rm")
    if [ "$S3_DENY" = delete ]; then
      echo "delete failed: AccessDenied" >&2
      exit 1
    fi
    rm -f "$(key "$1")"
    ;;
  "s3api list-objects")
    if [ "$S3_DENY" = list ]; then
      echo "list-objects failed: AccessDenied" >&2
      exit 254
    fi
    ;;
  "s3api create-multipart-upload")
    if [ "$S3_DENY" = write ]; then
      echo "create-multipart-upload failed: AccessDenied" >&2
      exit 254
    fi
    echo test-upload-id
    ;;
  "s3api abort-multipart-upload")
    if [ "$S3_DENY" = delete ]; then
      echo "abort-multipart-upload failed: AccessDenied" >&2
      exit 254
    fi
    ;;
  *)
    echo "aws stub: unexpected call: $cmd $*" >&2
    exit 2
    ;;
esac
EOF

cat > "$tmp/bin/sleep" <<'EOF'
#! /bin/sh
printf '%s\n' "sleep $*" >> "$STUB_LOG"
# Object names have 1 s resolution, so the next try needs a new second.
exec /bin/sleep 1
EOF

chmod +x "$tmp/bin/"*

# run_case <number> <name> <PG_DUMP_FAIL> <GPG_FAIL> <S3_DENY>
run_case() {
  name=$2
  dir="$tmp/case$1"
  log="$dir/stub.log"
  objects="$dir/bucket/backup"
  why=""
  mkdir -p "$dir/work" "$objects"
  cp "$src"/*.sh "$dir/work/"
  : > "$log"
  (
    cd "$dir/work" || exit 1
    export PATH="$tmp/bin:$PATH" STUB_LOG="$log" BUCKET_DIR="$dir/bucket" \
      PG_DUMP_FAIL="$3" GPG_FAIL="$4" S3_DENY="$5" \
      POSTGRES_DATABASE=testdb POSTGRES_HOST=localhost POSTGRES_PORT=5432 \
      POSTGRES_USER=user POSTGRES_PASSWORD=password PGDUMP_EXTRA_OPTS= \
      PASSPHRASE=passphrase BACKUP_KEEP_DAYS=7 \
      S3_ACCESS_KEY_ID=key S3_SECRET_ACCESS_KEY=secret S3_REGION=region \
      S3_BUCKET=test-bucket S3_PREFIX=backup S3_ENDPOINT=
    exec $shell backup.sh
  ) > "$dir/output" 2>&1
  status=$?
}

# expect <what> <actual> <wanted>
expect() {
  [ "$2" = "$3" ] || why="${why:+$why, }$1 is $2, not $3"
}

expect_failure() {
  [ "$status" -ne 0 ] || why="${why:+$why, }status is 0, not non-zero"
}

calls() { grep -c "^$1" "$log"; }
lines() { grep -c "^$1\$" "$dir/output"; }
dump_objects() { ls -A "$objects" | grep -c '\.dump\.gpg$'; }

full_objects() {
  n=0
  for f in "$objects"/*.dump.gpg; do
    if [ -f "$f" ] && [ "$(cat "$f")" = "$full" ]; then
      n=$((n + 1))
    fi
  done
  echo "$n"
}

report() {
  if [ -z "$why" ]; then
    echo "ok - $name"
  else
    echo "not ok - $name: $why"
    sed 's/^/# /' "$dir/output"
    failed=1
  fi
}

run_case 1 "good first try" never never none
expect status "$status" 0
expect dumps "$(calls 'pg_dump ')" 1
expect "dump objects" "$(dump_objects)" 1
expect "full objects" "$(full_objects)" 1
expect prunes "$(calls 'aws s3api list-objects ')" 1
expect sleeps "$(calls 'sleep ')" 0
expect "s3 cp calls" "$(calls 'aws s3 cp ')" 1
expect "s3 cp calls to other names" \
  "$(grep '^aws s3 cp ' "$log" \
    | grep -vc ' s3://test-bucket/backup/testdb_[^ ]*\.dump\.gpg$')" 0
expect "create-multipart-upload calls" \
  "$(calls 'aws s3api create-multipart-upload ')" 1
expect "create-multipart-upload calls for the backup name" \
  "$(grep '^aws s3api create-multipart-upload ' "$log" \
    | grep -c ' --key backup/testdb_[^ ]*\.dump\.gpg ')" 1
expect "abort-multipart-upload calls" \
  "$(calls 'aws s3api abort-multipart-upload ')" 1
expect "first of abort-multipart-upload and pg_dump" \
  "$(awk '/^aws s3api abort-multipart-upload /{print "abort"; exit} /^pg_dump /{print "pg_dump"; exit}' "$log")" \
  "abort"
report

run_case 2 "pg_dump fails once" once never none
expect status "$status" 0
expect dumps "$(calls 'pg_dump ')" 2
expect sleeps "$(calls 'sleep ')" 1
expect "dump objects" "$(dump_objects)" 1
expect "full objects" "$(full_objects)" 1
expect "complete lines" "$(lines 'Backup complete\.')" 1
expect prunes "$(calls 'aws s3api list-objects ')" 1
report

run_case 3 "pg_dump fails always" always never none
expect status "$status" 1
expect dumps "$(calls 'pg_dump ')" 3
expect sleeps "$(calls 'sleep ')" 2
expect "dump objects" "$(dump_objects)" 0
expect "complete lines" "$(lines 'Backup complete\.')" 0
expect prunes "$(calls 'aws s3api list-objects ')" 0
report

run_case 4 "S3 write refused" never never write
expect status "$status" 1
expect dumps "$(calls 'pg_dump ')" 0
expect "s3 cp calls" "$(calls 'aws s3 cp ')" 0
expect sleeps "$(calls 'sleep ')" 2
expect "complete lines" "$(lines 'Backup complete\.')" 0
expect prunes "$(calls 'aws s3api list-objects ')" 0
report

run_case 5 "S3 delete refused" never never delete
expect status "$status" 0
expect dumps "$(calls 'pg_dump ')" 1
expect "full objects" "$(full_objects)" 1
report

run_case 6 "prune fails" never never list
expect_failure
expect dumps "$(calls 'pg_dump ')" 1
expect "full objects" "$(full_objects)" 1
report

run_case 7 "gpg fails once" never once none
expect status "$status" 0
expect dumps "$(calls 'pg_dump ')" 2
report

exit "$failed"
