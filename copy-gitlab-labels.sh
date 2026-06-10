#!/usr/bin/env bash

set -u
set -o pipefail

usage() {
  cat <<'EOF'
Usage:
  ./copy-gitlab-labels.sh [--promote] <source_api_base_url> <target_api_base_url> <source_project_id> <target_project_id> <private_token>

Examples:
  ./copy-gitlab-labels.sh https://gitlab.com/api/v4 https://gitlab.com/api/v4 123 456 glpat-xxxxxxxx
  ./copy-gitlab-labels.sh --promote https://gitlab.com/api/v4 https://gitlab.com/api/v4 123 456 glpat-xxxxxxxx

Notes:
  - If a base URL does not end with /api/v4, it is appended automatically.
  - The script copies label fields: name, description, and color.
  - Existing labels in the target project are skipped.
  - --promote promotes newly created target project labels to group labels.
EOF
}

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: required command not found: $cmd" >&2
    exit 1
  fi
}

normalize_api_base() {
  local url="${1%/}"
  if [[ "$url" == */api/v4 ]]; then
    printf '%s\n' "$url"
  else
    printf '%s/api/v4\n' "$url"
  fi
}

trim() {
  local s="$1"
  s="${s#${s%%[![:space:]]*}}"
  s="${s%${s##*[![:space:]]}}"
  printf '%s\n' "$s"
}

extract_next_page() {
  local header_file="$1"
  local next
  next=$(awk -F': ' 'tolower($1)=="x-next-page" {gsub("\r", "", $2); print $2}' "$header_file" | tail -n 1)
  trim "$next"
}

extract_error_message() {
  local body="$1"
  local msg

  msg=$(jq -r '
    if type == "object" then
      if (.message | type == "string") then .message
      elif (.message | type == "array") then (.message | join("; "))
      elif (.message | type == "object") then (.message | to_entries | map("\(.key): \(.value|tostring)") | join("; "))
      elif has("error") then (.error | tostring)
      else . | tostring
      end
    else
      . | tostring
    end
  ' 2>/dev/null <<<"$body")

  if [[ -z "$msg" || "$msg" == "null" ]]; then
    printf '%s\n' "$body"
  else
    printf '%s\n' "$msg"
  fi
}

is_already_exists_error() {
  local status="$1"
  local body="$2"

  if [[ "$status" == "409" ]]; then
    return 0
  fi

  jq -e '
    (
      (.message // empty | tostring | ascii_downcase | contains("already exists")) or
      (.message // empty | tostring | ascii_downcase | contains("has already been taken"))
    )
  ' >/dev/null 2>&1 <<<"$body"
}

api_request() {
  local method="$1"
  local url="$2"
  shift 2

  RESP_HEADER_FILE=$(mktemp "$TMP_DIR/headers.XXXXXX")
  RESP_BODY_FILE=$(mktemp "$TMP_DIR/body.XXXXXX")
  local err_file
  err_file=$(mktemp "$TMP_DIR/curlerr.XXXXXX")

  local status
  if ! status=$(curl --silent --show-error --location \
    --request "$method" \
    --header "PRIVATE-TOKEN: $PRIVATE_TOKEN" \
    --header "Accept: application/json" \
    --dump-header "$RESP_HEADER_FILE" \
    --output "$RESP_BODY_FILE" \
    --write-out "%{http_code}" \
    "$@" \
    "$url" 2>"$err_file"); then
    RESP_STATUS="000"
    RESP_BODY=$(cat "$err_file")
    rm -f "$err_file"
    return 1
  fi

  RESP_STATUS="$status"
  RESP_BODY=$(cat "$RESP_BODY_FILE")
  rm -f "$err_file"
  return 0
}

PROMOTE_LABELS=false

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --promote)
      PROMOTE_LABELS=true
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --*)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      break
      ;;
  esac
done

if [[ "$#" -ne 5 ]]; then
  usage >&2
  exit 1
fi

require_cmd curl
require_cmd jq

SOURCE_API_BASE=$(normalize_api_base "$1")
TARGET_API_BASE=$(normalize_api_base "$2")
SOURCE_PROJECT_ID="$3"
TARGET_PROJECT_ID="$4"
PRIVATE_TOKEN="$5"

TMP_DIR=$(mktemp -d)
LABELS_FILE="$TMP_DIR/source_labels.ndjson"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

SOURCE_PROJECT_ENC=$(jq -nr --arg v "$SOURCE_PROJECT_ID" '$v|@uri')
TARGET_PROJECT_ENC=$(jq -nr --arg v "$TARGET_PROJECT_ID" '$v|@uri')

echo "Fetching labels from source project: $SOURCE_PROJECT_ID"

page=1
per_page=100
total_fetched=0

while true; do
  list_url="$SOURCE_API_BASE/projects/$SOURCE_PROJECT_ENC/labels?page=$page&per_page=$per_page"

  if ! api_request GET "$list_url"; then
    echo "Error: failed to reach source GitLab API: $RESP_BODY" >&2
    exit 1
  fi

  if [[ "$RESP_STATUS" != "200" ]]; then
    echo "Error: source labels request failed with HTTP $RESP_STATUS" >&2
    echo "Details: $(extract_error_message "$RESP_BODY")" >&2
    exit 1
  fi

  if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$RESP_BODY"; then
    echo "Error: unexpected response while fetching source labels." >&2
    echo "Details: $(extract_error_message "$RESP_BODY")" >&2
    exit 1
  fi

  page_count=$(jq 'length' <<<"$RESP_BODY")
  total_fetched=$((total_fetched + page_count))
  jq -c '.[] | {name, description, color}' <<<"$RESP_BODY" >>"$LABELS_FILE"

  next_page=$(extract_next_page "$RESP_HEADER_FILE")
  if [[ -z "$next_page" ]]; then
    break
  fi
  page="$next_page"
done

if [[ ! -s "$LABELS_FILE" ]]; then
  echo "No labels found in source project. Nothing to copy."
  exit 0
fi

created=0
skipped=0
failed=0
processed=0
group_created=0
group_skipped=0
group_failed=0

echo "Copying labels to target project: $TARGET_PROJECT_ID"

while IFS= read -r label; do
  processed=$((processed + 1))

  name=$(jq -r '.name' <<<"$label")
  description=$(jq -r '.description // ""' <<<"$label")
  color=$(jq -r '.color // ""' <<<"$label")

  create_url="$TARGET_API_BASE/projects/$TARGET_PROJECT_ENC/labels"
  if ! api_request POST "$create_url" \
    --data-urlencode "name=$name" \
    --data-urlencode "description=$description" \
    --data-urlencode "color=$color"; then
    failed=$((failed + 1))
    echo "[$processed] FAIL    $name (request error: $RESP_BODY)" >&2
    continue
  fi

  case "$RESP_STATUS" in
    200|201)
      created=$((created + 1))
      echo "[$processed] CREATED $name"

      if [[ "$PROMOTE_LABELS" == true ]]; then
        label_id=$(jq -r '.id // empty' <<<"$RESP_BODY")
        if [[ -z "$label_id" ]]; then
          group_failed=$((group_failed + 1))
          echo "[$processed] PROMOTE FAIL $name (missing label id in create response)" >&2
          continue
        fi

        promote_url="$TARGET_API_BASE/projects/$TARGET_PROJECT_ENC/labels/$label_id/promote"
        if ! api_request PUT "$promote_url"; then
          group_failed=$((group_failed + 1))
          echo "[$processed] PROMOTE FAIL $name (request error: $RESP_BODY)" >&2
          continue
        fi

        case "$RESP_STATUS" in
          200|201)
            group_created=$((group_created + 1))
            echo "[$processed] PROMOTED $name"
            ;;
          *)
            if is_already_exists_error "$RESP_STATUS" "$RESP_BODY"; then
              group_skipped=$((group_skipped + 1))
              echo "[$processed] PROMOTE SKIPPED $name (already exists)"
            else
              group_failed=$((group_failed + 1))
              echo "[$processed] PROMOTE FAIL $name (HTTP $RESP_STATUS: $(extract_error_message "$RESP_BODY"))" >&2
            fi
            ;;
        esac
      fi
      ;;
    *)
      if is_already_exists_error "$RESP_STATUS" "$RESP_BODY"; then
        skipped=$((skipped + 1))
        echo "[$processed] SKIPPED $name (already exists)"
      else
        failed=$((failed + 1))
        echo "[$processed] FAIL    $name (HTTP $RESP_STATUS: $(extract_error_message "$RESP_BODY"))" >&2
      fi
      ;;
  esac
done <"$LABELS_FILE"

echo
echo "Summary"
echo "  Source labels fetched: $total_fetched"
echo "  Labels processed:      $processed"
echo "  Labels created:        $created"
echo "  Labels skipped:        $skipped"
echo "  Labels failed:         $failed"

if [[ "$PROMOTE_LABELS" == true ]]; then
  echo "  Labels promoted:       $group_created"
  echo "  Promote skipped:       $group_skipped"
  echo "  Promote failed:        $group_failed"
fi

if [[ "$failed" -gt 0 || "$group_failed" -gt 0 ]]; then
  exit 1
fi

exit 0
