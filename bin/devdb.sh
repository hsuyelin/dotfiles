#!/usr/bin/env bash
# Local, opt-in database lifecycle. Never installs or registers a service.
set -euo pipefail
umask 077

config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
pg="$config_home/postgreSQL"
redis="$config_home/redis"
red='' green='' blue='' reset=''
if [[ -t 1 && -z "${NO_COLOR+x}" && "${TERM:-dumb}" != dumb ]]; then
  red=$'\033[31m' green=$'\033[32m' blue=$'\033[36m' reset=$'\033[0m'
fi
info() { printf '%s[INFO]%s %s\n' "$blue" "$reset" "$*"; }
ok() { printf '%s[OK]%s %s\n' "$green" "$reset" "$*"; }
error() { printf '%s[ERROR]%s %s\n' "$red" "$reset" "$*" >&2; }
usage() { printf 'Usage: devdb {start|stop|restart|status|reset [--yes]}\n'; }

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  start|stop|restart|status|reset) action=$1 ;;
  *) usage >&2; exit 2 ;;
esac
if [[ $# != 1 && ! ( "$action" == reset && $# == 2 && "${2:-}" == --yes ) ]]; then
  usage >&2
  exit 2
fi
if [[ ! -d "$pg" || ! -d "$redis" ]]; then
  error "Disabled: both $pg and $redis must exist."
  exit 1
fi
for executable in "$pg/bin/pg_ctl" "$pg/bin/postgres" "$pg/bin/psql" "$redis/bin/redis-server" "$redis/bin/redis-cli"; do
  [[ -x "$executable" ]] || { error "Missing executable: $executable"; exit 1; }
done
for file in "$pg/postgresql.conf" "$pg/password" "$pg/pgpass" "$redis/redis.conf" "$redis/password"; do
  [[ -r "$file" ]] || { error "Missing private configuration: $file"; exit 1; }
done
if [[ "$action" != reset && ! -r "$pg/data/PG_VERSION" ]]; then
  error "Missing cluster version: $pg/data/PG_VERSION; use reset to rebuild storage."
  exit 1
fi
for directory in "$pg/state" "$redis/state" "$redis/data"; do
  [[ -d "$directory" ]] || { error "Missing XDG directory link: $directory"; exit 1; }
done

pg_running() { "$pg/bin/pg_ctl" -D "$pg/data" status >/dev/null 2>&1; }
redis_cli() {
  REDISCLI_AUTH="$(< "$redis/password")" "$redis/bin/redis-cli" \
    -s "$redis/state/redis.sock" --raw "$@"
}

# 0 = our live server, 1 = stopped, 2 = uncertain ownership/unreachable.
# Never stop an unrelated Redis listening on the same TCP port.
redis_state() {
  local pid server_pid
  [[ -r "$redis/state/redis.pid" ]] || return 1
  read -r pid < "$redis/state/redis.pid" || return 2
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 2
  ps -p "$pid" -o pid= >/dev/null || return 1
  server_pid=$(redis_cli INFO server 2>/dev/null | tr -d '\r' | sed -n 's/^process_id://p') || return 2
  [[ "$server_pid" == "$pid" ]] || return 2
}

start_pg() {
  if pg_running; then return 0; fi
  info 'Starting PostgreSQL...'
  # pg_ctl parses -o as shell syntax; escape paths before passing them through.
  local option
  printf -v option '%q' "config_file=$pg/postgresql.conf"
  if ! "$pg/bin/pg_ctl" -D "$pg/data" -l "$pg/state/startup.log" \
      -o "-c $option" -w -t 30 start; then
    error "PostgreSQL failed; see $pg/state/startup.log"
    return 1
  fi
  ok 'PostgreSQL started.'
}

start_redis() {
  local state=0 attempt
  redis_state || state=$?
  case "$state" in
    0) return 0 ;;
    2) error "Cannot identify managed Redis; inspect $redis/state/redis.pid and redis.log."; return 1 ;;
  esac
  info 'Starting Redis...'
  if ! "$redis/bin/redis-server" "$redis/redis.conf"; then
    error "Redis failed; see $redis/state/redis.log"
    return 1
  fi
  for ((attempt=0; attempt<50; attempt++)); do
    if redis_state; then ok 'Redis started.'; return 0; fi
    sleep 0.1
  done
  error "Redis did not become ready; see $redis/state/redis.log"
  return 1
}

stop_pg() {
  if ! pg_running; then info 'PostgreSQL 当前服务未启动。'; return 0; fi
  info 'Stopping PostgreSQL...'
  if ! "$pg/bin/pg_ctl" -D "$pg/data" -m fast -w -t 30 stop; then
    error 'PostgreSQL did not stop.'
    return 1
  fi
  ok 'PostgreSQL stopped.'
}

stop_redis() {
  local state=0 response
  local -a shutdown=(SHUTDOWN)
  if [[ "${1:-}" == reset ]]; then shutdown+=(NOSAVE FORCE); fi
  redis_state || state=$?
  case "$state" in
    1) info 'Redis 当前服务未启动。'; return 0 ;;
    2) error 'Cannot identify managed Redis; refusing to stop another process.'; return 1 ;;
  esac
  if [[ "${1:-}" == reset ]]; then
    info 'Stopping Redis (discarding storage for reset)...'
  else
    info 'Stopping Redis (persisting data)...'
  fi
  if ! response=$(redis_cli "${shutdown[@]}" 2>&1); then
    error "Redis shutdown failed: $response"
    return 1
  fi
  # redis-cli can return success for a server-side error, e.g. persistence failure.
  if [[ -n "$response" ]]; then error "Redis shutdown failed: $response"; return 1; fi
  ok 'Redis stopped.'
}

# Encode userinfo byte-by-byte, including UTF-8 and URI delimiters.
urlencode() {
  local LC_ALL=C value=$1 char byte i
  for ((i=0; i<${#value}; i++)); do
    char=${value:i:1}
    case "$char" in
      [a-zA-Z0-9.~_-]) printf '%s' "$char" ;;
      *) printf -v byte '%d' "'$char"; printf '%%%02X' "$((byte & 255))" ;;
    esac
  done
}
pg_url() {
  printf 'postgresql://%s:%s@127.0.0.1:%s/postgres' \
    "$(urlencode "${2:-$(id -un)}")" "$(urlencode "$(< "$pg/password")")" "$1"
}
redis_url() {
  printf 'redis://:%s@127.0.0.1:%s/0' "$(urlencode "$(< "$redis/password")")" "$1"
}

connections() {
  local settings user pg_port redis_port
  if ! settings=$(PGPASSFILE="$pg/pgpass" "$pg/bin/psql" -X -w -h "$pg/state" -d postgres -At \
      -c "SELECT current_user || ':' || current_setting('port')"); then
    error 'PostgreSQL is running but its connection settings could not be read.'
    return 1
  fi
  user=${settings%:*}
  pg_port=${settings##*:}
  redis_port=$(redis_cli CONFIG GET port | tail -n 1)
  [[ "$redis_port" =~ ^[0-9]+$ ]] || { error 'Cannot read Redis connection settings.'; return 1; }
  ok 'Connection settings (URLs include passwords; do not share this output):'
  printf '  PostgreSQL  %s\n' "$(pg_url "$pg_port" "$user")"
  printf '  Redis       %s\n' "$(redis_url "$redis_port")"
}

start_all() {
  local failed=0
  start_pg || failed=1
  start_redis || failed=1
  [[ "$failed" == 0 ]] || return 1
  connections
}
stop_all() {
  local failed=0
  stop_redis "${1:-}" || failed=1
  stop_pg || failed=1
  return "$failed"
}

# Destruction is restricted to the six explicitly provisioned XDG directories.
# Resolve physical paths and reject overlaps before stopping or removing anything.
reset_paths() {
  local kind base service link expected actual other protected
  local -a roots=() protected_roots=()
  protected_roots+=("$(cd "$config_home" && pwd -P)" "$(cd "$HOME" && pwd -P)")
  for service in "$pg" "$redis"; do
    protected_roots+=("$(cd "$service" && pwd -P)" "$(cd "$service/bin" && pwd -P)")
  done
  for kind in data state cache; do
    case "$kind" in
      data) base="${XDG_DATA_HOME:-$HOME/.local/share}" ;;
      state) base="${XDG_STATE_HOME:-$HOME/.local/state}" ;;
      cache) base="${XDG_CACHE_HOME:-$HOME/.cache}" ;;
    esac
    [[ "$base" == /* && -d "$base" ]] || { error "Invalid XDG $kind root: $base"; return 1; }
    base=$(cd "$base" && pwd -P) || return 1
    for service in postgreSQL redis; do
      link="$config_home/$service/$kind"
      expected="${base%/}/$service"
      if [[ ! -L "$link" || ! -d "$expected" || -L "$expected" ]]; then
        error "Reset requires a directory link to the dedicated XDG directory: $link -> $expected"
        return 1
      fi
      actual=$(cd "$link" && pwd -P) || return 1
      [[ "$actual" == "$expected" ]] || { error "Unsafe reset target: $link -> $actual (expected $expected)"; return 1; }
      for protected in "${protected_roots[@]}"; do
        if [[ "$actual" == "$protected" || "$protected" == "$actual/"* ]]; then
          error "Reset target contains configuration, home or binaries: $actual"
          return 1
        fi
      done
      for other in ${roots[@]+"${roots[@]}"}; do
        if [[ "$actual" == "$other" || "$actual" == "$other/"* || "$other" == "$actual/"* ]]; then
          error "Overlapping reset targets: $actual and $other"
          return 1
        fi
      done
      roots+=("$actual")
    done
  done
  reset_roots=("${roots[@]}")
}

reset_all() {
  local answer directory pid
  local -a reset_roots=() old_pids=()
  reset_paths || return 1
  printf '%s[WARNING]%s RESET permanently deletes ALL PostgreSQL databases, Redis keys, persistence, logs, state and caches. Configuration/passwords are kept.\n' "$red" "$reset"
  printf '  %s\n' "${reset_roots[@]}"
  if [[ "${2:-}" != --yes ]]; then
    printf 'Type RESET to continue: ' >&2
    if ! IFS= read -r answer || [[ "$answer" != RESET ]]; then
      info 'Reset cancelled; no services stopped or storage changed.'
      return 1
    fi
  fi
  # Keep the old process IDs: pg_ctl may not understand an incompatible cluster.
  for directory in "$pg/data/postmaster.pid" "$redis/state/redis.pid"; do
    if [[ -r "$directory" ]]; then
      IFS= read -r pid < "$directory" || true
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && ps -p "$pid" -o pid= >/dev/null; then
        old_pids+=("$pid")
      fi
    fi
  done
  if ! stop_all reset; then
    error 'Reset aborted: could not safely stop both services; storage was not deleted.'
    return 1
  fi
  for pid in ${old_pids[@]+"${old_pids[@]}"}; do
    if ps -p "$pid" -o pid= >/dev/null; then
      error "Reset aborted: process $pid is still alive; storage was not deleted."
      return 1
    fi
  done
  [[ -x "$pg/bin/initdb" ]] || { error 'Missing initdb; storage was not deleted.'; return 1; }
  # Prepare a working replacement before deletion; preserve credentials via initdb.
  reset_stage=$(mktemp -d "${reset_roots[0]}.reset.XXXXXX") || return 1
  if ! "$pg/bin/initdb" -D "$reset_stage" --username="$(id -un)" \
      --pwfile="$pg/password" --encoding=UTF8 --locale=en_US.UTF-8 \
      --auth-local=peer --auth-host=scram-sha-256; then
    error 'Reset aborted: replacement initialization failed; original storage was not deleted.'
    return 1
  fi
  for directory in "${reset_roots[@]}"; do
    # -P never follows nested links; the managed directory and its link survive.
    if ! find -P "$directory" -depth -mindepth 1 -delete; then
      error "Reset incomplete: could not clear $directory; services remain stopped."
      return 1
    fi
    chmod 700 "$directory" || return 1
  done
  if ! (shopt -s dotglob nullglob; mv -- "$reset_stage"/* "${reset_roots[0]}/"); then
    error 'Reset incomplete: could not install replacement cluster; services remain stopped.'
    return 1
  fi
  rmdir "$reset_stage" || return 1
  reset_stage=''
  ok 'Storage reset. Both services are stopped; configuration/passwords preserved. Run devdb start to connect.'
}
process_details() {
  local pid=$1 started rss
  started=$(ps -p "$pid" -o lstart=) || return 1
  rss=$(ps -p "$pid" -o rss=) || return 1
  printf '  PID         %s\n  Started     %s\n' "$pid" "$started"
  awk -v rss="$rss" 'BEGIN { printf "  Memory      %.1f MiB (main-process RSS)\n", rss / 1024 }'
}
status_all() {
  local failed=0 state=0 pid port
  if pg_running; then
    ok 'PostgreSQL running.'
    read -r pid < "$pg/data/postmaster.pid"
    port=$(sed -n '4p' "$pg/data/postmaster.pid")
    printf '  Address     %s\n' "$(pg_url "$port")"
    process_details "$pid" || failed=1
  else
    info 'PostgreSQL 当前服务未启动。'
    port=$("$pg/bin/postgres" -D "$pg/data" -c "config_file=$pg/postgresql.conf" -C port)
    printf '  Address     %s\n  Started     -\n  Memory      -\n' "$(pg_url "$port")"
    failed=1
  fi
  redis_state || state=$?
  case "$state" in
    0)
      ok 'Redis running.'
      read -r pid < "$redis/state/redis.pid"
      port=$(redis_cli CONFIG GET port | tail -n 1)
      printf '  Address     %s\n' "$(redis_url "$port")"
      process_details "$pid" || failed=1
      ;;
    1)
      info 'Redis 当前服务未启动。'
      port=$(awk '$1 == "port" { print $2; exit }' "$redis/redis.conf")
      printf '  Address     %s\n  Started     -\n  Memory      -\n' "$(redis_url "$port")"
      failed=1
      ;;
    2) error 'Redis ownership/readiness cannot be established.'; failed=1 ;;
  esac
  return "$failed"
}

# Serialize lifecycle operations. SIGKILL leaves a lock; never guess it is safe to remove.
if [[ "$action" != status ]]; then
  lock="$pg/.devdb.lock"
  if ! mkdir "$lock" 2>/dev/null; then
    error "Another operation holds $lock; if interrupted by SIGKILL, remove it only after checking no devdb command is running."
    exit 1
  fi
  trap '[[ -z ${reset_stage:-} ]] || rm -rf -- "$reset_stage"; rmdir "$lock"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
fi
case "$action" in
  start) start_all ;;
  stop) stop_all ;;
  restart) stop_all && start_all ;;
  status) status_all ;;
  reset) reset_all "$@" ;;
esac
