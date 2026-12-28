#! /bin/sh

set -eu
set -o pipefail

source ./env.sh

max_tries=3

# Streamed, so nothing touches the container disk. A stream upload is capped
# at 10000 parts, so 64MB parts allow dumps up to 640GB.
aws configure set default.s3.multipart_chunksize 64MB

# Called as a loop condition, where set -e does not apply, so every step
# checks its own status.
backup() {
  timestamp=$(date +"%Y-%m-%dT%H:%M:%S")
  s3_key="${S3_PREFIX}/${POSTGRES_DATABASE}_${timestamp}.dump.gpg"
  s3_uri="s3://${S3_BUCKET}/${s3_key}"

  echo "Streaming backup of $POSTGRES_DATABASE database to $S3_BUCKET..."
  # A bad key fails here instead of after the whole dump. An upload that is
  # started and aborted needs the same permission as the backup and never
  # makes an object that restore.sh could take. A failed abort does not stop
  # the backup: it leaves only an empty upload.
  if ! upload_id=$(aws $aws_args s3api create-multipart-upload \
      --bucket "$S3_BUCKET" \
      --key "$s3_key" \
      --query UploadId \
      --output text); then
    return 1
  fi
  aws $aws_args s3api abort-multipart-upload \
    --bucket "$S3_BUCKET" \
    --key "$s3_key" \
    --upload-id "$upload_id"

  if ! pg_dump --format=custom \
          -h $POSTGRES_HOST \
          -p $POSTGRES_PORT \
          -U $POSTGRES_USER \
          -d $POSTGRES_DATABASE \
          $PGDUMP_EXTRA_OPTS \
    | gpg --symmetric --batch --passphrase "$PASSPHRASE" --compress-algo none \
    | aws $aws_args s3 cp - "$s3_uri"; then
    echo "Backup failed, removing truncated upload..."
    aws $aws_args s3 rm "$s3_uri"
    return 1
  fi
}

try=1
until backup; do
  echo "Try $try of $max_tries failed."
  if [ "$try" -ge "$max_tries" ]; then
    echo "Giving up, no backup was made."
    exit 1
  fi
  try=$((try + 1))
  sleep 60
done

echo "Backup complete."

sec=$((86400*BACKUP_KEEP_DAYS))
date_from_remove=$(date -d "@$(($(date +%s) - sec))" +%Y-%m-%d)
backups_query="Contents[?LastModified<='${date_from_remove} 00:00:00'].{Key: Key}"

echo "Removing old backups from $S3_BUCKET..."
aws $aws_args s3api list-objects \
  --bucket "${S3_BUCKET}" \
  --prefix "${S3_PREFIX}" \
  --query "${backups_query}" \
  --output text \
  | xargs -n1 -t -I 'KEY' aws $aws_args s3 rm s3://"${S3_BUCKET}"/'KEY'
echo "Removal complete."
