# shellcheck shell=bash
# Creates (or reuses) the Neon project that holds Paperless's Postgres database and prints the connection
# details. Safe to re-run.
#
#   NEON_API_KEY=napi_... nix run .#neon-bootstrap
#
#   homelab-paperless  Postgres only
#
# Optional environment: NEON_ORG_ID, NEON_REGION (default aws-ap-southeast-1).
#
# Output: stdout = two paste-ready blocks (secrets for sops, endpoints for the host's Nix file);
# stderr = progress. The API key is read from the environment and written nowhere.
: "${NEON_API_KEY:?pass your Neon API key: NEON_API_KEY=napi_... nix run .#neon-bootstrap (Neon console > Account settings > API keys)}"
NEON_ORG_ID="${NEON_ORG_ID:-}"
NEON_REGION="${NEON_REGION:-aws-ap-southeast-1}"
api=https://console.neon.tech/api/v2

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
log() { echo "==> $*" >&2; }

# call METHOD PATH [JSON]  ->  body on 2xx; error text on stderr and return 1 otherwise
call() {
  local m=$1 p=$2 code
  if [ $# -ge 3 ]; then
    code=$(curl -sS -o "$work/resp" -w '%{http_code}' -X "$m" -H "Authorization: Bearer $NEON_API_KEY" \
      -H 'Content-Type: application/json' --data "$3" "$api$p")
  else
    code=$(curl -sS -o "$work/resp" -w '%{http_code}' -X "$m" -H "Authorization: Bearer $NEON_API_KEY" "$api$p")
  fi
  case $code in
    2*) cat "$work/resp" ;;
    *) echo "Neon API $m $p -> HTTP $code: $(cat "$work/resp")" >&2; return 1 ;;
  esac
}

# ensure_project NAME -> project id (created if missing). The list call is a separate step on purpose:
# a failure inside a pipeline would be masked, and we must never create a project because a list failed.
ensure_project() {
  local name=$1 q resp id body
  q="search=$name&limit=100"
  [ -n "$NEON_ORG_ID" ] && q="$q&org_id=$NEON_ORG_ID"
  resp=$(call GET "/projects?$q")
  id=$(printf '%s' "$resp" | jq -r --arg n "$name" '[.projects[] | select(.name==$n)][0].id // empty')
  if [ -z "$id" ]; then
    log "creating Neon project $name in $NEON_REGION"
    body=$(jq -nc --arg n "$name" --arg r "$NEON_REGION" --arg o "$NEON_ORG_ID" \
      '{project: ({name:$n, region_id:$r, pg_version:17} + (if $o != "" then {org_id:$o} else {} end))}')
    call POST /projects "$body" >"$work/created-$name.json"
    id=$(jq -r '.project.id' "$work/created-$name.json")
  else
    log "project $name already exists ($id)"
  fi
  printf '%s' "$id"
}

# db_params PROJECT_ID PROJECT_NAME -> "host role password dbname" (tab separated)
db_params() {
  local pid=$1 name=$2 resp uri u cred rest host role pass db
  if [ -f "$work/created-$name.json" ]; then
    jq -r '.connection_uris[0].connection_parameters | [.host, .role, .password, .database] | @tsv' "$work/created-$name.json"
  else
    resp=$(call GET "/projects/$pid/connection_uri?database_name=neondb&role_name=neondb_owner")
    uri=$(printf '%s' "$resp" | jq -r '.uri')
    u=${uri#*://}; cred=${u%%@*}; rest=${u#*@}
    role=${cred%%:*}; pass=${cred#*:}; host=${rest%%/*}; db=${rest#*/}; db=${db%%\?*}
    printf '%s\t%s\t%s\t%s\n' "$host" "$role" "$pass" "$db"
  fi
}

# ---------------------------------------------------------------- paperless: database only
pl_id=$(ensure_project homelab-paperless)
IFS=$'\t' read -r pl_host pl_role pl_pass pl_db <<<"$(db_params "$pl_id" homelab-paperless)"

# ---------------------------------------------------------------- output
cat <<OUT

# ===== 1. secrets: merge into  sops secrets/homelab.yaml  =====
paperless:
  db-password: '$pl_pass'

# ===== 2. endpoints: put into hosts/<name>/default.nix (identifiers, not credentials) =====
homelab.paperless.database = { host = "$pl_host"; name = "$pl_db"; user = "$pl_role"; };

# Next: deploy, then on the host run: sudo homelab-doctor   (checks the database)
OUT
