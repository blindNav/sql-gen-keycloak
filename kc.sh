#!/usr/bin/env bash
# Keycloak for the sql-gen Text-to-SQL chatbot: the development realm "sqlgen" on a local Keycloak server.
# Guide: README.md.
#
# Usage:
#   ./kc.sh [--env-file FILE] <command> [arguments...]
#
# Commands:
#   up               a new machine in one command: env, install, start, passwords, check
#   env              create the env file (.env) and generate the passwords it lacks; existing values are kept
#   install          download Keycloak (about 165 MB, SHA-256 pinned) and unpack it into .keycloak/
#   start            start Keycloak in the background (dev mode, 127.0.0.1 only) and wait until the realm answers
#   stop             stop the server that "start" started
#   restart          stop, then start
#   status           installed version, process, address
#   logs [-f]        the last lines of the server log; -f follows it
#   wait             wait until the realm answers (for a server started another way, e.g. docker compose)
#   passwords        set the password of every realm user to SQLGEN_TEST_PASSWORD
#   unlock           clear the failed-login counters of the realm, so that a locked user can log in again
#   token USERNAME   print an access token of a realm user (password grant, client sql-gen-ui)
#   check            compare the running realm with the realm file and with what the API will verify
#   reset [--yes]    stop the server and delete its data: the next start imports the realm file again
#
# Settings come from the env file; a variable that is already set in the shell wins and its name is printed:
#   KC_PORT (8180)   KC_ADMIN_USER (admin)   KC_ADMIN_PASSWORD   SQLGEN_TEST_PASSWORD   KC_START_TIMEOUT (180 s)
# Tools: bash 4+, curl, jq, openssl, awk; install and start also need tar, sha256sum and OpenJDK 21 or later.
# No secret is printed or passed on a command line. "token" prints the token: that is its purpose.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

# Keycloak release. KC_SHA256 is the SHA-256 that Maven Central publishes for
# org.keycloak:keycloak-quarkus-dist:<version> (tar.gz), the same file as the archive of the GitHub release
# (README.md, "Upgrading Keycloak"). Change both values together, and the image tag in compose.yaml.
KC_VERSION="26.8.2"
KC_SHA256="dd124787283918bc597628887168333465ee2a811a389e0003569e52be7e487f"
KC_DOWNLOAD_URL="https://github.com/keycloak/keycloak/releases/download/$KC_VERSION/keycloak-$KC_VERSION.tar.gz"

REALM="sqlgen"
UI_CLIENT="sql-gen-ui"     # public client: the only one whose tokens carry the audience of the API
API_CLIENT="sql-gen-api"   # the audience that the API requires in "aud"
REALM_FILE="$ROOT/realm/$REALM-realm.json"

WORK_DIR="$ROOT/.keycloak"   # ignored by git: download, unpacked server with its data, log, pid
KC_HOME="$WORK_DIR/keycloak-$KC_VERSION"
PID_FILE="$WORK_DIR/keycloak.pid"
LOG_FILE="$WORK_DIR/keycloak.log"

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

die() {
  echo "kc.sh: $*" >&2
  exit 1
}

step() {
  printf '\n== %s\n' "$*"
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || die "$tool not found"
  done
}

# A path below the project, for messages.
short() {
  printf '%s' "${1#"$ROOT"/}"
}

env_file=".env"
if [[ "${1:-}" == --env-file ]]; then
  [[ $# -ge 2 ]] || die "--env-file needs a value"
  env_file="$2"
  shift 2
fi
command="${1:-}"
if (($# > 0)); then shift; fi

case "$command" in
  --help|-h|help) usage; exit 0 ;;
  "") usage >&2; exit 1 ;;
esac

# ---------------------------------------------------------------------------------------------------------------------
# Settings

declare -A file_values=()

read_env_file() {
  local line key value number=0
  file_values=()
  [[ -f "$env_file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    number=$((number + 1))
    if [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]]; then
      continue
    fi
    # The line is not printed: it may hold a secret.
    [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "$env_file line $number is not NAME=value"
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
      value="${BASH_REMATCH[1]}"
    fi
    file_values["$key"]="$value"
  done < "$env_file"
}

# setting NAME [DEFAULT]: the shell's value, else the env file's, else DEFAULT.
setting() {
  local name="$1"
  if [[ -n "${!name:-}" ]]; then
    printf '%s' "${!name}"
  elif [[ -n "${file_values[$name]:-}" ]]; then
    printf '%s' "${file_values[$name]}"
  else
    printf '%s' "${2:-}"
  fi
}

# required NAME: a setting without a default. Assign it on its own line: "local x=$(...)" would hide the failure.
required() {
  local value
  value="$(setting "$1")"
  [[ -n "$value" ]] || die "$1 is not set in $env_file: run ./kc.sh env"
  printf '%s' "$value"
}

SETTING_NAMES=(KC_PORT KC_ADMIN_USER KC_ADMIN_PASSWORD SQLGEN_TEST_PASSWORD KC_START_TIMEOUT)

load_settings() {
  local name overridden=()
  read_env_file
  for name in "${SETTING_NAMES[@]}"; do
    if [[ -n "${!name:-}" && -n "${file_values[$name]:-}" && "${!name}" != "${file_values[$name]}" ]]; then
      overridden+=("$name")
    fi
  done
  if ((${#overridden[@]} > 0)); then
    echo "kc.sh: taken from the shell instead of $env_file: ${overridden[*]}" >&2
  fi
  kc_port="$(setting KC_PORT 8180)"
  [[ "$kc_port" =~ ^[0-9]{1,5}$ ]] || die "KC_PORT must be a port number"
  admin_user="$(setting KC_ADMIN_USER admin)"
  start_timeout="$(setting KC_START_TIMEOUT 180)"
  [[ "$start_timeout" =~ ^[0-9]+$ ]] || die "KC_START_TIMEOUT must be a number of seconds"
  # "localhost", not 127.0.0.1: the API compares the issuer of a token byte for byte.
  kc_url="http://localhost:$kc_port"
  issuer="$kc_url/realms/$REALM"
}

# put NAME VALUE: write NAME=VALUE into the env file, replacing an existing line. The value travels through the
# environment of awk, not through a command line.
put() {
  local key="$1" value="$2" tmp
  file_values["$key"]="$value"
  tmp="$(mktemp "$env_file.XXXXXX")"
  ENV_KEY="$key" ENV_VALUE="$value" awk '
    BEGIN { key = ENVIRON["ENV_KEY"]; value = ENVIRON["ENV_VALUE"]; done = 0 }
    index($0, key "=") == 1 { if (!done) print key "=" value; done = 1; next }
    { print }
    END { if (!done) print key "=" value }' "$env_file" > "$tmp"
  chmod 600 "$tmp"
  mv -- "$tmp" "$env_file"
}

# secret NAME BYTES: keep the value of the env file, else generate BYTES random bytes as hex.
secret() {
  local key="$1" bytes="$2"
  if [[ -n "${file_values[$key]:-}" ]]; then
    echo "  $key: kept"
    return 0
  fi
  put "$key" "$(openssl rand -hex "$bytes")"
  echo "  $key: generated"
}

# plain NAME VALUE: a setting that is not a secret, written when the env file lacks it.
plain() {
  local key="$1"
  if [[ -n "${file_values[$key]:-}" ]]; then
    echo "  $key: kept (${file_values[$key]})"
    return 0
  fi
  put "$key" "$2"
  echo "  $key: $2"
}

write_env() {
  need openssl awk
  if [[ ! -e "$env_file" ]]; then
    (
      umask 077
      cat > "$env_file" <<'EOF'
# Settings and passwords of the local Keycloak, written by kc.sh. Never commit this file.
# kc.sh keeps the values it finds here (a variable that is already set in the shell wins); docker compose reads
# the same file. KC_ADMIN_PASSWORD is given to the server on its first start only.
EOF
    )
    echo "  $env_file: created"
  fi
  chmod 600 "$env_file"
  read_env_file
  plain KC_PORT 8180
  plain KC_ADMIN_USER admin
  secret KC_ADMIN_PASSWORD 24
  secret SQLGEN_TEST_PASSWORD 12
}

confirm() {
  local answer
  if ((assume_yes)); then
    return 0
  fi
  [[ -t 0 ]] || die "$1 -- not a terminal, so nobody can confirm: rerun with --yes"
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == y || "$answer" == Y || "$answer" == yes ]]
}

# ---------------------------------------------------------------------------------------------------------------------
# Install

check_java() {
  local java="java" major
  if [[ -n "${JAVA_HOME:-}" ]]; then java="$JAVA_HOME/bin/java"; fi   # the choice Keycloak's own kc.sh makes
  command -v "$java" >/dev/null || die "java not found (JAVA_HOME or PATH): Keycloak $KC_VERSION is run on OpenJDK 21 or later"
  major="$("$java" -version 2>&1 | sed -n '1s/.*version "\([0-9]*\).*/\1/p')"
  [[ -n "$major" && "$major" -ge 21 ]] \
    || die "java is version ${major:-unknown}: this script runs Keycloak $KC_VERSION on OpenJDK 21 or later"
}

archive_ok() {
  [[ -f "$1" ]] && printf '%s  %s\n' "$KC_SHA256" "$1" | sha256sum --check --status
}

install_keycloak() {
  local download_dir="$WORK_DIR/download" archive unpack progress=(--silent --show-error)
  if [[ -x "$KC_HOME/bin/kc.sh" ]]; then
    echo "  Keycloak $KC_VERSION: already in $(short "$KC_HOME")"
    return 0
  fi
  need curl tar sha256sum
  check_java
  mkdir -p "$WORK_DIR" "$download_dir"
  chmod 700 "$WORK_DIR"   # the server's database (password hashes, signing keys) will live below it
  archive="$download_dir/keycloak-$KC_VERSION.tar.gz"
  if ! archive_ok "$archive"; then
    echo "  downloading $KC_DOWNLOAD_URL (about 165 MB)"
    if [[ -t 2 ]]; then progress=(--progress-bar); fi
    curl "${progress[@]}" --fail --location --proto '=https' --proto-redir '=https' --retry 3 \
      --output "$archive.part" "$KC_DOWNLOAD_URL" || die "the download failed"
    mv -- "$archive.part" "$archive"
    archive_ok "$archive" \
      || die "the SHA-256 of $(short "$archive") is not the pinned value: the file is not used. Delete it and run install again; if it differs again, do not use it"
  fi
  echo "  SHA-256 of the archive: as pinned"
  # Unpack beside the target and move the finished tree: a half-unpacked server never looks installed.
  unpack="$WORK_DIR/unpack.$$"
  rm -rf -- "$unpack"
  mkdir -p "$unpack"
  tar -xzf "$archive" -C "$unpack" --no-same-owner
  [[ -f "$unpack/keycloak-$KC_VERSION/bin/kc.sh" ]] || die "the archive has no keycloak-$KC_VERSION/bin/kc.sh"
  mv -- "$unpack/keycloak-$KC_VERSION" "$KC_HOME"
  rmdir -- "$unpack"
  echo "  Keycloak $KC_VERSION: unpacked into $(short "$KC_HOME")"
}

# ---------------------------------------------------------------------------------------------------------------------
# Server process

# Local calls never go through a proxy of the environment.
kcurl() {
  curl --silent --noproxy localhost,127.0.0.1 --max-time 30 "$@"
}

realm_answers() {
  [[ "$(kcurl --max-time 5 --output /dev/null --write-out '%{http_code}' "$issuer/.well-known/openid-configuration" 2>/dev/null)" == 200 ]]
}

port_in_use() {
  (exec 3<>"/dev/tcp/127.0.0.1/$kc_port") 2>/dev/null
}

# The pid of the server that "start" started, when it is alive. A pid file can outlive its process and the number
# can be given to another process, so the command line must be the one of this Keycloak.
server_pid() {
  local pid
  [[ -f "$PID_FILE" ]] || return 1
  pid="$(<"$PID_FILE")"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  [[ "$(ps -ww -p "$pid" -o args= 2>/dev/null)" == *"$KC_HOME"* ]] || return 1
  printf '%s' "$pid"
}

# wait_ready [PID]: wait until the realm answers. With the pid of a server that was just started, stop waiting
# when that process ends.
wait_ready() {
  local started_pid="${1:-}" waited=0
  printf '  waiting for %s ' "$issuer"
  until realm_answers; do
    if [[ -n "$started_pid" ]] && ! kill -0 "$started_pid" 2>/dev/null; then
      printf '\n'
      tail -n 30 "$LOG_FILE" >&2 || true
      rm -f -- "$PID_FILE"
      die "Keycloak ended while it was starting (the last lines of $(short "$LOG_FILE") are above)"
    fi
    if ((waited >= start_timeout)); then
      printf '\n'
      die "no answer after $start_timeout s (./kc.sh logs; KC_START_TIMEOUT sets the limit)"
    fi
    sleep 2
    waited=$((waited + 2))
    printf '.'
  done
  printf ' ready\n'
}

start_server() {
  local pid admin_password name detach=(nohup)
  if pid="$(server_pid)"; then
    echo "  already running (pid $pid)"
    wait_ready
    return 0
  fi
  [[ -x "$KC_HOME/bin/kc.sh" ]] || die "Keycloak $KC_VERSION is not installed: run ./kc.sh install"
  need curl jq
  check_java
  jq -e --arg realm "$REALM" '.realm == $realm' "$REALM_FILE" >/dev/null \
    || die "$(short "$REALM_FILE") is missing or is not the realm $REALM"
  admin_password="$(required KC_ADMIN_PASSWORD)"
  if realm_answers; then
    die "$issuer already answers, but not from a server that this script started. Stop that server first"
  fi
  if port_in_use; then
    die "port $kc_port on 127.0.0.1 is in use (set another KC_PORT in $env_file)"
  fi

  # start-dev --import-realm reads <keycloak home>/data/import/*.json and skips a realm that already exists.
  mkdir -p "$KC_HOME/data/import"
  cp -- "$REALM_FILE" "$KC_HOME/data/import/$REALM-realm.json"

  # A session of its own: the server outlives the terminal, and "stop" can reach the whole process group.
  if command -v setsid >/dev/null; then detach=(setsid); fi
  (
    # Keycloak reads its configuration from KC_* variables: the server gets only the two that are set here. The
    # admin password goes through the environment of the server process, not through its command line.
    for name in $(compgen -e); do
      case "$name" in
        KC_*|KEYCLOAK_*|QUARKUS_*) unset "$name" ;;
      esac
    done
    export KC_BOOTSTRAP_ADMIN_USERNAME="$admin_user" KC_BOOTSTRAP_ADMIN_PASSWORD="$admin_password"
    exec "${detach[@]}" "$KC_HOME/bin/kc.sh" start-dev --import-realm \
      --http-host=127.0.0.1 --http-port="$kc_port" --hostname="$kc_url" > "$LOG_FILE" 2>&1 < /dev/null
  ) &
  pid=$!
  echo "$pid" > "$PID_FILE"
  wait_ready "$pid"
  echo "  Keycloak $KC_VERSION runs (pid $pid, log $(short "$LOG_FILE"))"
}

stop_server() {
  local pid waited=0
  if ! pid="$(server_pid)"; then
    rm -f -- "$PID_FILE"
    echo "  not running (no server that this script started)"
    return 0
  fi
  # The pid is Keycloak's launcher script, which passes TERM on to java and waits for it, or java itself.
  kill -TERM "$pid" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null; do
    if ((waited >= 30)); then
      # The process group when "start" used setsid, else the process.
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
      echo "  no exit after 30 s: killed"
      break
    fi
    sleep 1
    waited=$((waited + 1))
  done
  rm -f -- "$PID_FILE"
  echo "  stopped"
}

show_status() {
  local pid
  if [[ -x "$KC_HOME/bin/kc.sh" ]]; then
    echo "  installed  Keycloak $KC_VERSION in $(short "$KC_HOME")"
  else
    echo "  installed  no (./kc.sh install)"
  fi
  if pid="$(server_pid)"; then
    echo "  process    pid $pid"
  else
    echo "  process    none that this script started"
  fi
  if realm_answers; then
    echo "  realm      $issuer answers"
  else
    echo "  realm      $issuer does not answer"
  fi
  echo "  console    $kc_url/admin/ (user $admin_user, password: KC_ADMIN_PASSWORD of $env_file)"
}

reset_data() {
  local data="$KC_HOME/data"
  [[ "$data" == "$ROOT/.keycloak/keycloak-$KC_VERSION/data" ]] || die "refusing to delete $data"
  if [[ ! -d "$data" ]]; then
    echo "  no data in $(short "$data")"
    return 0
  fi
  confirm "Delete the local Keycloak data in $(short "$data") (realm, passwords, sessions, signing keys)?" \
    || die "stopped: nothing was deleted"
  stop_server
  rm -rf -- "$data"
  echo "  deleted. ./kc.sh start imports $(short "$REALM_FILE") again; then run ./kc.sh passwords"
}

# ---------------------------------------------------------------------------------------------------------------------
# Calls to the server. Passwords and tokens travel through stdin and private files, never through a command line.

tmpdir=""

make_tmpdir() {
  if [[ -z "$tmpdir" ]]; then
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/sqlgen-kc.XXXXXXXX")"
    trap 'rm -rf -- "$tmpdir"' EXIT
  fi
}

urlencode() {
  jq -rn --arg text "$1" '$text | @uri'
}

admin_login_at=0

# The access tokens of the master realm live for one minute.
admin_login() {
  local password status
  make_tmpdir
  password="$(required KC_ADMIN_PASSWORD)"
  status="$(printf '%s' "$password" | jq -sRj --arg user "$admin_user" \
      '@uri "grant_type=password&client_id=admin-cli&username=\($user)&password=\(.)"' \
    | kcurl --output "$tmpdir/admin.json" --write-out '%{http_code}' \
        -X POST "$kc_url/realms/master/protocol/openid-connect/token" --data-binary @-)" \
    || die "cannot reach $kc_url: run ./kc.sh start"
  [[ "$status" == 200 ]] \
    || die "the admin login as $admin_user was rejected (HTTP $status): KC_ADMIN_PASSWORD of $env_file is not the password of this server"
  (umask 077; jq -r '"Authorization: Bearer \(.access_token)"' "$tmpdir/admin.json" > "$tmpdir/admin.auth")
  rm -f -- "$tmpdir/admin.json"
  admin_login_at=$SECONDS
}

# admin_get PATH: the JSON of GET /admin<PATH>.
admin_get() {
  local status
  if ((SECONDS - admin_login_at > 30)); then admin_login; fi
  status="$(kcurl --output "$tmpdir/admin.out" --write-out '%{http_code}' -H @"$tmpdir/admin.auth" "$kc_url/admin$1")" \
    || die "cannot reach $kc_url"
  [[ "$status" == 200 ]] || die "GET /admin$1 answered HTTP $status"
  cat "$tmpdir/admin.out"
}

set_passwords() {
  local password usernames username id status count=0
  need curl jq
  password="$(required SQLGEN_TEST_PASSWORD)"
  ((${#password} >= 12)) || die "SQLGEN_TEST_PASSWORD has fewer than 12 characters (password policy of the realm)"
  admin_login
  mapfile -t usernames < <(jq -r '.users[].username' "$REALM_FILE")
  for username in "${usernames[@]}"; do
    id="$(admin_get "/realms/$REALM/users?exact=true&username=$(urlencode "$username")" | jq -r '.[0].id // empty')"
    [[ -n "$id" ]] || die "user $username is not in realm $REALM of the running server (./kc.sh reset imports the realm file again)"
    status="$(printf '%s' "$password" | jq -sR '{type: "password", temporary: false, value: .}' \
      | kcurl --output "$tmpdir/out" --write-out '%{http_code}' -X PUT "$kc_url/admin/realms/$REALM/users/$id/reset-password" \
          -H @"$tmpdir/admin.auth" -H 'Content-Type: application/json' --data-binary @-)" || die "cannot reach $kc_url"
    [[ "$status" == 204 ]] \
      || die "the password of $username was not set (HTTP $status $(jq -r '.error_description // .errorMessage // .error // empty' "$tmpdir/out" 2>/dev/null))"
    count=$((count + 1))
  done
  echo "  password set for $count users of realm $REALM"
}

# Brute-force detection locks a user for a time (two failed logins within one second are enough for a minute).
# A locked user gets the answer of a wrong password, also with the right one.
unlock_users() {
  local status
  need curl jq
  admin_login
  status="$(kcurl --output /dev/null --write-out '%{http_code}' -X DELETE -H @"$tmpdir/admin.auth" \
    "$kc_url/admin/realms/$REALM/attack-detection/brute-force/users")" || die "cannot reach $kc_url"
  [[ "$status" == 204 ]] || die "the failed-login counters were not cleared (HTTP $status)"
  echo "  failed-login counters of realm $REALM cleared: no user is locked"
}

# request_token USERNAME CLIENT PASSWORD: password grant. Prints the HTTP status; the answer is in $tmpdir/token.json.
# jq -j, not -r: curl sends the body as it is, and a final newline would become part of the password.
request_token() {
  printf '%s' "$3" | jq -sRj --arg user "$1" --arg client "$2" \
      '@uri "grant_type=password&client_id=\($client)&username=\($user)&password=\(.)"' \
    | kcurl --output "$tmpdir/token.json" --write-out '%{http_code}' \
        -X POST "$issuer/protocol/openid-connect/token" --data-binary @-
}

token_error() {
  jq -r '[.error, .error_description] | map(select(. != null)) | join(": ")' "$tmpdir/token.json" 2>/dev/null || true
}

print_token() {
  local password status
  (($# == 1)) || die "usage: ./kc.sh token USERNAME"
  need curl jq
  make_tmpdir
  password="$(required SQLGEN_TEST_PASSWORD)"
  status="$(request_token "$1" "$UI_CLIENT" "$password")" || die "cannot reach $kc_url: run ./kc.sh start"
  [[ "$status" == 200 ]] || die "no token for $1 (HTTP $status $(token_error))"
  jq -r '.access_token' "$tmpdir/token.json"
}

# ---------------------------------------------------------------------------------------------------------------------
# Check

problems=0

part() {
  printf '\n  %s\n' "$*"
}

ok() {
  printf '    ok    %s\n' "$*"
}

bad() {
  printf '    FAIL  %s\n' "$*"
  problems=$((problems + 1))
}

# expect DESCRIPTION FOUND EXPECTED
expect() {
  if [[ "$2" == "$3" ]]; then
    ok "$1"
  else
    bad "$1 (expected: $3, found: $2)"
  fi
}

# base64url text on stdin, bytes on stdout.
b64url_decode() {
  local text
  text="$(tr -- '-_' '+/')"
  case $((${#text} % 4)) in
    2) text+="==" ;;
    3) text+="=" ;;
  esac
  printf '%s' "$text" | openssl base64 -d -A
}

# jwt_json PART TOKEN: the header (1) or the claims (2) of a token as JSON.
jwt_json() {
  cut -d. -f"$1" <<<"$2" | b64url_decode
}

# signature_ok TOKEN: the RS256 signature verifies with the key of $tmpdir/jwks.json that the header names.
signature_ok() {
  local token="$1" kid
  kid="$(jwt_json 1 "$token" | jq -r '.kid // empty')"
  [[ -n "$kid" ]] || return 1
  jq -r --arg kid "$kid" '.keys[] | select(.kid == $kid and .use == "sig" and .alg == "RS256") | .x5c[0] // empty' \
      "$tmpdir/jwks.json" | openssl base64 -d -A > "$tmpdir/cert.der"
  openssl x509 -inform DER -in "$tmpdir/cert.der" -pubkey -noout > "$tmpdir/key.pem" 2>/dev/null || return 1
  cut -d. -f3 <<<"$token" | b64url_decode > "$tmpdir/signature"
  printf '%s' "${token%.*}" | openssl dgst -sha256 -verify "$tmpdir/key.pem" -signature "$tmpdir/signature" >/dev/null 2>&1
}

# token_problems TOKEN SUBJECT LIFESPAN: what is not as the API expects, as text; nothing when all is right.
token_problems() {
  local token="$1" header wrong
  header="$(jwt_json 1 "$token")"
  wrong="$(jwt_json 2 "$token" | jq -r --arg iss "$issuer" --arg aud "$API_CLIENT" --arg azp "$UI_CLIENT" \
      --arg sub "$2" --argjson lifespan "$3" '
    [ (select(.iss != $iss) | "iss"),
      (select((.aud | if type == "array" then . else [.] end | any(.[]; . == $aud)) | not) | "aud"),
      (select(.azp != $azp) | "azp"),
      (select(.sub != $sub) | "sub"),
      (select(((.exp // 0) - (.iat // 0)) != $lifespan) | "exp - iat"),
      (select(has("realm_access") or has("resource_access")) | "roles in the token")
    ] | join(", ")')"
  if [[ "$(jq -r '.alg' <<<"$header")" != RS256 ]]; then wrong="${wrong:+$wrong, }alg"; fi
  if ! signature_ok "$token"; then wrong="${wrong:+$wrong, }signature"; fi
  printf '%s' "$wrong"
}

# jq program. Input: an object of the realm file; $live[0]: the same object of the running realm. Output: the keys
# of the file whose value the running realm does not hold. Keycloak adds defaults, so the running realm may hold
# more: lists of plain values are compared as sets, lists of objects item by item.
JQ_DIFFERENCES='
  def held_by($live):
    . as $file
    | if type == "object" then
        ($live | type) == "object" and all(keys[]; . as $key | ($file[$key] | held_by($live[$key])))
      elif type == "array" then
        ($live | type) == "array"
        and (if all(.[]; type == "object")
             then all(.[]; . as $item | any($live[]; . as $candidate | $item | held_by($candidate)))
             else (map(tojson) | sort) == ($live | map(tojson) | sort) end)
      else . == $live end;
  . as $file
  | [keys[] as $key | select(($file[$key] | held_by($live[0][$key])) | not) | $key]
  | join(", ")'

# differences LIVE_FILE: an object of the realm file on stdin; prints the keys that differ in the running realm.
differences() {
  jq -r --slurpfile live "$1" "$JQ_DIFFERENCES"
}

# code_flow USERNAME PASSWORD right|wrong: the browser flow of the UI without a browser. Authorization request with
# a PKCE challenge, login form, then the code is exchanged with the right or a wrong verifier. Prints the HTTP
# status of the exchange (answer in $tmpdir/token.json), or the step that did not work.
code_flow() {
  local username="$1" password="$2" redirect verifier challenge action location code
  redirect="$(jq -r --arg client "$UI_CLIENT" '.clients[] | select(.clientId == $client) | .redirectUris[0]' "$REALM_FILE")"
  verifier="$(openssl rand -hex 32)"
  challenge="$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
  rm -f -- "$tmpdir/cookies" "$tmpdir/token.json"
  kcurl --cookie-jar "$tmpdir/cookies" --output "$tmpdir/login.html" --get "$issuer/protocol/openid-connect/auth" \
    --data-urlencode "client_id=$UI_CLIENT" --data-urlencode "response_type=code" --data-urlencode "scope=openid" \
    --data-urlencode "redirect_uri=$redirect" --data-urlencode "code_challenge=$challenge" \
    --data-urlencode "code_challenge_method=S256" || { printf 'no answer to the authorization request'; return 0; }
  action="$(grep -o 'action="[^"]*login-actions/authenticate[^"]*"' "$tmpdir/login.html" | head -n 1 \
    | sed -e 's/^action="//' -e 's/"$//' -e 's/&amp;/\&/g')" || true
  [[ "$action" == "$kc_url/"* ]] || { printf 'no login form in the answer'; return 0; }
  location="$(printf '%s' "$password" | jq -sRj --arg user "$username" '@uri "username=\($user)&password=\(.)"' \
    | kcurl --cookie "$tmpdir/cookies" --output /dev/null --write-out '%{redirect_url}' -X POST "$action" --data-binary @-)" \
    || { printf 'no answer to the login'; return 0; }
  code="$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$location")"
  [[ "$location" == "$redirect"* && -n "$code" ]] || { printf 'no code after the login'; return 0; }
  if [[ "$3" == wrong ]]; then verifier="$(openssl rand -hex 32)"; fi
  printf '%s\n%s\n' "$code" "$verifier" | jq -Rjn --arg client "$UI_CLIENT" --arg redirect "$redirect" \
      '[inputs] as [$code, $verifier]
       | @uri "grant_type=authorization_code&client_id=\($client)&redirect_uri=\($redirect)&code=\($code)&code_verifier=\($verifier)"' \
    | kcurl --output "$tmpdir/token.json" --write-out '%{http_code}' \
        -X POST "$issuer/protocol/openid-connect/token" --data-binary @- || printf 'no answer to the exchange'
}

run_check() {
  local password lifespan version found row rows id username enabled status token wrong redirect result client
  local first_user first_id users_ok=0 users_total=0
  need curl jq openssl
  make_tmpdir
  problems=0
  password="$(required SQLGEN_TEST_PASSWORD)"
  realm_answers || die "$issuer does not answer: run ./kc.sh start"
  admin_login
  version="$(admin_get /serverinfo | jq -r '.systemInfo.version')"
  lifespan="$(jq -r '.accessTokenLifespan' "$REALM_FILE")"
  echo "  Keycloak $version, realm $REALM at $kc_url, $(date '+%Y-%m-%d %H:%M %Z')"

  part "Discovery and keys (what the API reads)"
  kcurl --fail "$issuer/.well-known/openid-configuration" > "$tmpdir/discovery.json" || die "no discovery document"
  kcurl --fail "$issuer/protocol/openid-connect/certs" > "$tmpdir/jwks.json" || die "no key set"
  expect "issuer is $issuer" "$(jq -r '.issuer' "$tmpdir/discovery.json")" "$issuer"
  expect "jwks_uri is the issuer + /protocol/openid-connect/certs" \
    "$(jq -r '.jwks_uri' "$tmpdir/discovery.json")" "$issuer/protocol/openid-connect/certs"
  found="$(jq -r '[.keys[] | select(.use == "sig" and .alg == "RS256")] | length' "$tmpdir/jwks.json")"
  if ((found >= 1)); then ok "RS256 signing key in the key set ($found)"; else bad "no RS256 signing key in the key set"; fi

  part "Realm file against the running realm"
  admin_get "/realms/$REALM" > "$tmpdir/live.json"
  wrong="$(jq 'del(.clients, .users)' "$REALM_FILE" | differences "$tmpdir/live.json")"
  if [[ -z "$wrong" ]]; then ok "realm settings"; else bad "realm settings differ: $wrong"; fi
  mapfile -t rows < <(jq -r '.clients[].clientId' "$REALM_FILE")
  for client in "${rows[@]}"; do
    admin_get "/realms/$REALM/clients?clientId=$(urlencode "$client")" | jq '.[0] // empty' > "$tmpdir/live.json"
    wrong="$(jq --arg client "$client" '.clients[] | select(.clientId == $client)' "$REALM_FILE" | differences "$tmpdir/live.json")"
    if [[ -z "$wrong" ]]; then ok "client $client"; else bad "client $client differs: $wrong"; fi
  done
  admin_get "/realms/$REALM/users?max=1000" > "$tmpdir/users.json"
  mapfile -t rows < <(jq -r '.users[] | [.id, .username, (.enabled | tostring)] | @tsv' "$REALM_FILE")
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r id username enabled <<<"$row"
    users_total=$((users_total + 1))
    jq --arg username "$username" '.[] | select(.username == $username)' "$tmpdir/users.json" > "$tmpdir/live.json"
    wrong="$(jq --arg username "$username" '.users[] | select(.username == $username)' "$REALM_FILE" | differences "$tmpdir/live.json")"
    if [[ -z "$wrong" ]]; then users_ok=$((users_ok + 1)); else bad "user $username differs: $wrong"; fi
  done
  if ((users_ok == users_total)); then ok "$users_total users: id, username, name, email, enabled"; fi

  first_user="$(jq -r '[.users[] | select(.enabled)][0].username // empty' "$REALM_FILE")"
  first_id="$(jq -r '[.users[] | select(.enabled)][0].id // empty' "$REALM_FILE")"
  [[ -n "$first_user" ]] || die "the realm file has no enabled user"

  part "Access tokens (password grant, client $UI_CLIENT)"
  echo "  each ok: RS256 signature verified with the published key, iss, aud has $API_CLIENT, azp, sub, exp - iat = $lifespan s, no roles"
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r id username enabled <<<"$row"
    status="$(request_token "$username" "$UI_CLIENT" "$password")" || die "cannot reach $kc_url"
    if [[ "$enabled" != true ]]; then
      if [[ "$status" != 200 ]]; then
        ok "$username (disabled): no token (HTTP $status $(token_error))"
      else
        bad "$username is disabled in the realm file and got a token"
      fi
      continue
    fi
    if [[ "$status" != 200 ]]; then
      bad "$username: no token (HTTP $status $(token_error)); run ./kc.sh passwords"
      continue
    fi
    token="$(jq -r '.access_token' "$tmpdir/token.json")"
    wrong="$(token_problems "$token" "$id" "$lifespan")"
    if [[ -z "$wrong" ]]; then ok "$username: sub $id"; else bad "$username: wrong $wrong"; fi
  done

  part "Requests that must fail"
  # The wrong password comes before a correct login of the same user, which clears the failure count.
  status="$(request_token "$first_user" "$UI_CLIENT" "not-the-password-$RANDOM")" || die "cannot reach $kc_url"
  if [[ "$status" != 200 ]]; then ok "wrong password: no token (HTTP $status $(token_error))"; else bad "a wrong password got a token"; fi
  status="$(request_token "$first_user" "$UI_CLIENT" "$password")" || die "cannot reach $kc_url"
  [[ "$status" == 200 ]] || bad "$first_user gets no token after one failed login (HTTP $status $(token_error))"

  status="$(request_token "$first_user" "$API_CLIENT" "$password")" || die "cannot reach $kc_url"
  if [[ "$status" != 200 ]]; then ok "client $API_CLIENT: no token (HTTP $status $(token_error))"; else bad "client $API_CLIENT got a token"; fi

  status="$(request_token "$first_user" admin-cli "$password")" || die "cannot reach $kc_url"
  if [[ "$status" != 200 ]]; then
    ok "client admin-cli of the realm: no token (HTTP $status $(token_error))"
  elif [[ "$(jq -r '.access_token' "$tmpdir/token.json" | { read -r token; jwt_json 2 "$token"; } \
      | jq -r --arg aud "$API_CLIENT" '.aud | if type == "array" then . else [.] end | any(.[]; . == $aud)')" == false ]]; then
    ok "client admin-cli of the realm: its token lacks the audience $API_CLIENT, so the API must reject it"
  else
    bad "a token of client admin-cli carries the audience $API_CLIENT"
  fi

  redirect="$(jq -r --arg client "$UI_CLIENT" '.clients[] | select(.clientId == $client) | .redirectUris[0]' "$REALM_FILE")"
  result="$(kcurl --output /dev/null --write-out '%{http_code} %{redirect_url}' --get "$issuer/protocol/openid-connect/auth" \
    --data-urlencode "client_id=$UI_CLIENT" --data-urlencode "response_type=code" --data-urlencode "scope=openid" \
    --data-urlencode "redirect_uri=$redirect")" || die "cannot reach $kc_url"
  if [[ "$result" == "302 $redirect"*"error=invalid_request"* ]]; then
    ok "authorization request without a PKCE challenge: rejected (error=invalid_request)"
  else
    bad "authorization request without a PKCE challenge was not rejected (${result%%\?*})"
  fi
  result="$(kcurl --output /dev/null --write-out '%{http_code} %{redirect_url}' --get "$issuer/protocol/openid-connect/auth" \
    --data-urlencode "client_id=$UI_CLIENT" --data-urlencode "response_type=code" --data-urlencode "scope=openid" \
    --data-urlencode "redirect_uri=${redirect}not-registered" --data-urlencode "code_challenge=$(openssl rand -hex 32)" \
    --data-urlencode "code_challenge_method=S256")" || die "cannot reach $kc_url"
  if [[ "$result" == "400 " ]]; then
    ok "authorization request with a redirect URI that is not registered: rejected (HTTP 400, no redirect)"
  else
    bad "authorization request with a redirect URI that is not registered: ${result%%\?*}"
  fi

  part "Authorization code flow with PKCE (the browser flow of the UI, here without a browser)"
  result="$(code_flow "$first_user" "$password" wrong)"
  if [[ "$result" == 400 ]]; then
    ok "code exchange with a wrong verifier: rejected (HTTP 400 $(token_error))"
  else
    bad "code exchange with a wrong verifier: $result"
  fi
  result="$(code_flow "$first_user" "$password" right)"
  if [[ "$result" != 200 ]]; then
    bad "login and code exchange: $result $(token_error)"
  else
    token="$(jq -r '.access_token' "$tmpdir/token.json")"
    wrong="$(token_problems "$token" "$first_id" "$lifespan")"
    if [[ -z "$wrong" ]]; then
      ok "login of $first_user, code, exchange with the verifier: access token with the same claims"
    else
      bad "token of the code flow: wrong $wrong"
    fi
  fi

  printf '\n'
  if ((problems > 0)); then
    die "the check found $problems problem(s)"
  fi
  echo "  check passed"
}

# ---------------------------------------------------------------------------------------------------------------------

assume_yes=0
load_settings

case "$command" in
  up)
    step "1/5 Env file $env_file"
    write_env
    load_settings
    step "2/5 Keycloak $KC_VERSION"
    install_keycloak
    step "3/5 Server"
    start_server
    step "4/5 Passwords of the realm users"
    set_passwords
    step "5/5 Check"
    run_check
    cat <<EOF

Keycloak is ready.
  issuer         $issuer
  admin console  $kc_url/admin/   user $admin_user, password: KC_ADMIN_PASSWORD of $env_file
  realm users    $(jq -r '[.users[] | select(.enabled) | .username] | join(" ")' "$REALM_FILE")
                 password: SQLGEN_TEST_PASSWORD of $env_file
  a token        ./kc.sh token bao.tran
  stop           ./kc.sh stop
EOF
    ;;
  env)
    step "Env file $env_file"
    write_env
    ;;
  install)
    step "Keycloak $KC_VERSION"
    install_keycloak
    ;;
  start)
    step "Server"
    start_server
    ;;
  stop)
    step "Server"
    stop_server
    ;;
  restart)
    step "Server"
    stop_server
    start_server
    ;;
  status)
    show_status
    ;;
  logs)
    [[ -f "$LOG_FILE" ]] || die "no log yet: $(short "$LOG_FILE")"
    if [[ "${1:-}" == -f ]]; then
      exec tail -n 100 -f "$LOG_FILE"
    fi
    tail -n 100 "$LOG_FILE"
    ;;
  wait)
    need curl
    wait_ready
    ;;
  passwords)
    step "Passwords of the realm users"
    set_passwords
    ;;
  unlock)
    step "Failed logins"
    unlock_users
    ;;
  token)
    print_token "$@"
    ;;
  check)
    step "Check"
    run_check
    ;;
  reset)
    if [[ "${1:-}" == --yes ]]; then assume_yes=1; fi
    step "Reset"
    reset_data
    ;;
  *)
    die "unknown command '$command' (see ./kc.sh --help)"
    ;;
esac
