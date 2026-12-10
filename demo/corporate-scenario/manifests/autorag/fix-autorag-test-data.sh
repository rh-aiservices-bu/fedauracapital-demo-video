#!/usr/bin/env bash
# Fed Aura Capital: repair the AutoRAG evaluation dataset in a workspace bucket.
#
# The workshop uploads automation/gitops/deployments/user/autorag/files/
# autorag-test-data.json, which predates a field rename in AutoRAG. On
# RHOAI 3.6 the run dies in the FIRST real step, documents-discovery:
#
#   ai4rag.utils.data.test_data_loader.TestDataLoaderError: Incorrect or
#   incomplete keys in test data record at index 0. Each record must contain
#   exactly: ['correct_answer_document_keys', 'correct_answers', 'question'].
#
# Two things are wrong with the shipped file:
#
#   1. the key is called correct_answer_document_ids, not
#      correct_answer_document_keys. _parse_and_validate compares the record's
#      key SET for equality against BENCHMARK_RECORD_KEYS, so a rename is
#      required - adding the new key alongside the old one still fails.
#
#   2. the values are bare basenames ("fha.pdf"). ai4rag names an ingested
#      document by its S3 OBJECT KEY: text_extraction.py sets
#      `doc_name = doc_key or input_file.name` and keeps the directory
#      structure "so that files sharing a basename in different folders stay
#      distinct downstream". The knowledge source for this demo is the docs/
#      folder, so the ground-truth keys have to read "docs/fha.pdf". With bare
#      basenames the pipeline runs but every retrieval scores 0.
#
# The corrected file lives next to this script. Run this before creating the
# AutoRAG run (or after the workshop re-syncs the bucket via ArgoCD).
#
# Usage:
#   ./fix-autorag-test-data.sh                 # wksp-user1
#   NS=wksp-user2 ./fix-autorag-test-data.sh
#   NS=wksp-user3 PREFIX=docs/ ./fix-autorag-test-data.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
NS=${NS:-wksp-user1}
CONN=${CONN:-autorag}           # the S3 dashboard connection / Secret name
KEY=${KEY:-autorag-test-data.json}
SRC=${SRC:-"$HERE/autorag-test-data.json"}

command -v aws >/dev/null || { echo "aws CLI not found"; exit 1; }
oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
[ -f "$SRC" ] || { echo "corrected dataset not found: $SRC"; exit 1; }

# The in-cluster endpoint in the Secret is not reachable from a laptop, so go
# through the minio route when there is one and fall back to the Secret value.
BUCKET=$(oc get secret "$CONN" -n "$NS" -o jsonpath='{.data.AWS_S3_BUCKET}' 2>/dev/null | base64 -d)
[ -n "$BUCKET" ] || { echo "no connection Secret '$CONN' in $NS (keys: AWS_S3_BUCKET...)"; exit 1; }

ROUTE=$(oc get route minio-api -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null)
if [ -n "$ROUTE" ]; then
  EP="https://${ROUTE}"
else
  EP=$(oc get secret "$CONN" -n "$NS" -o jsonpath='{.data.AWS_S3_ENDPOINT}' | base64 -d)
  echo "NOTE: no minio-api route in $NS, using $EP - this only works from inside the cluster"
fi

export AWS_ACCESS_KEY_ID=$(oc get secret "$CONN" -n "$NS" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)
export AWS_SECRET_ACCESS_KEY=$(oc get secret "$CONN" -n "$NS" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)
export AWS_DEFAULT_REGION=$(oc get secret "$CONN" -n "$NS" -o jsonpath='{.data.AWS_DEFAULT_REGION}' 2>/dev/null | base64 -d)
export AWS_DEFAULT_REGION=${AWS_DEFAULT_REGION:-us-east-1}

a() { aws --no-verify-ssl --endpoint-url "$EP" "$@" 2>/dev/null; }

echo "=== ${NS}: s3://${BUCKET}/${KEY} via ${EP} ==="

# Validate the replacement before touching the bucket.
python3 -I - "$SRC" <<'PY' || exit 1
import json, sys
REQ = frozenset({"question", "correct_answers", "correct_answer_document_keys"})
d = json.load(open(sys.argv[1]))
assert isinstance(d, list) and d, "dataset must be a non-empty list"
for i, r in enumerate(d):
    assert set(r.keys()) == REQ, f"record {i} keys {sorted(r.keys())} != {sorted(REQ)}"
    assert r["correct_answers"] and r["correct_answer_document_keys"], f"record {i} has an empty list"
print(f"  replacement validates: {len(d)} records")
PY

# NB: capture, do not pipe into `grep -q`. Under `set -o pipefail` grep exits as
# soon as it matches, aws takes SIGPIPE, and the pipeline reports failure - so
# the backup would be skipped silently on exactly the runs that need it.
EXISTING=$(a s3 ls "s3://${BUCKET}/${KEY}")
HAVE_BAK=$(a s3 ls "s3://${BUCKET}/${KEY}.workshop-bak")
if [ -n "$EXISTING" ] && [ -z "$HAVE_BAK" ]; then
  # Only ever taken once. This script is idempotent and gets re-run after an
  # ArgoCD re-sync, so copying unconditionally would overwrite the pristine
  # shipped file with the already-corrected one and the backup would be a lie.
  if a s3 cp "s3://${BUCKET}/${KEY}" "s3://${BUCKET}/${KEY}.workshop-bak" >/dev/null; then
    echo "  backed up the shipped file to ${KEY}.workshop-bak"
  else
    echo "  WARNING: could not back up ${KEY} - aborting so the original survives"
    exit 1
  fi
elif [ -n "$HAVE_BAK" ]; then
  echo "  ${KEY}.workshop-bak already exists - keeping it (pristine copy)"
fi

a s3 cp "$SRC" "s3://${BUCKET}/${KEY}" >/dev/null && echo "  uploaded the corrected dataset"

# Read it back out of S3 - the only check that proves what the pipeline will see.
TMP=$(mktemp); trap 'rm -f "$TMP"' EXIT
a s3 cp "s3://${BUCKET}/${KEY}" "$TMP" >/dev/null
python3 -I - "$TMP" <<'PY'
import json, sys
REQ = frozenset({"question", "correct_answers", "correct_answer_document_keys"})
d = json.load(open(sys.argv[1]))
bad = [i for i, r in enumerate(d) if set(r.keys()) != REQ]
keys = sorted({k for r in d for k in r["correct_answer_document_keys"]})
print(f"  verified in S3: {len(d)} records, {len(bad)} bad")
print(f"  document keys:  {keys}")
PY

echo
echo "Now create (or Retry) the AutoRAG run. The documents folder selected as the"
echo "knowledge source must match the prefix in correct_answer_document_keys."
