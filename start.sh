#!/usr/bin/env bash
# Discovers the managed MariaDB and PostgreSQL services of the project, renders
# the ProxySQL configuration for them and runs ProxySQL in the foreground of the
# Zerops runtime container.
#
# The container is stateless: every start builds a fresh configuration
# database from the rendered proxysql.cnf (--initial). The configuration that
# survives restarts, deploys and scaling is therefore what this script renders
# plus the optional PROXYSQL_ADMIN_SQL variable, never changes made by hand on
# the admin interface (those stay in one container until it restarts).
set -euo pipefail

log() { echo "[start] $*"; }

: "${ADMIN_PASSWORD:?ADMIN_PASSWORD env secret is missing}"

PROXYSQL_HOME="${HOME}/proxysql"
DATADIR="${PROXYSQL_HOME}/data"
CNF="${PROXYSQL_HOME}/proxysql.cnf"
READY_FILE="${PROXYSQL_HOME}/ready"

# libconfig string literal: backslashes and double quotes escaped.
q() { local s=${1//\\/\\\\}; printf '"%s"' "${s//\"/\\\"}"; }

# Listen on IPv4 and IPv6 separately: Zerops service hostnames resolve to
# both, clients try the IPv6 address first, and ProxySQL sets IPV6_V6ONLY,
# so an IPv6 wildcard alone would not accept IPv4 connections.
ifaces() { printf '0.0.0.0:%s;[::]:%s' "$1" "$1"; }

# Value of another service's variable, e.g. var mariadb user -> $mariadb_user.
# Empty when the variable is missing or holds an unresolved reference.
var() {
  local name="${1}_${2}"
  local value="${!name:-}"
  [[ "$value" == *'${'* ]] && value=""
  printf '%s' "$value"
}

MYSQL_PORT=3306
PGSQL_PORT=5432
PGSQL_READER_PORT=5433

# Upper bound of server connections each ProxySQL container opens to each
# backend endpoint. Every container has its own pool, so a database sees up
# to (number of ProxySQL containers) x this value. Keep the total below the
# database's max_connections minus what other clients need.
MYSQL_BACKEND_MAX_CONNECTIONS="${MYSQL_BACKEND_MAX_CONNECTIONS:-50}"
PGSQL_BACKEND_MAX_CONNECTIONS="${PGSQL_BACKEND_MAX_CONNECTIONS:-10}"
THREADS="${PROXYSQL_THREADS:-$(nproc)}"

# --- Discovery ---------------------------------------------------------------
#
# The recipe sets the project's envIsolation to `service@proxysql`: every
# service of the project exposes its variables to this service, prefixed with
# its hostname (mariadb_user, db_password, ...). No API token is involved.
# Managed MariaDB and PostgreSQL services are recognized by the scheme of their
# connectionString variable; their user, password, hostname and ports are
# taken from their other variables. Variables are read when the container
# starts: restart the service after adding or removing a database service or
# rotating its password.
#
# Clients log in to ProxySQL with a database service's own user and password,
# ProxySQL logs in to that service with them, so the user decides the backend.
# Services sorted by hostname get consecutive hostgroups:
#   MariaDB:    10, 11, 12, ...
#   PostgreSQL: primary 20, 22, 24, ...; read replicas 21, 23, 25, ...
# A service whose user name is already taken by an earlier service of the same
# protocol cannot be told apart by user (e.g. two PostgreSQL services both with
# the default user `db`): it still gets its hostgroups, but no user. Create a
# differently named user in it and register that user with PROXYSQL_ADMIN_SQL.

mysql_servers=() mysql_users=()
pgsql_servers=() pgsql_users=() pgsql_rules=()
declare -A mysql_seen=() pgsql_seen=()
mysql_first="" pgsql_first=""
mysql_hg=10 pgsql_hg=20

mapfile -t candidates < <(compgen -e | sed -n 's/^\([a-z0-9]\{1,25\}\)_connectionString$/\1/p' | sort -u)
for svc in "${candidates[@]}"; do
  # Only the scheme is used, so the raw value is fine even if it holds
  # references (`mysql://${user}:...`).
  cs_name="${svc}_connectionString"
  cs="${!cs_name:-}"
  user=$(var "$svc" user)
  password=$(var "$svc" password)
  host=$(var "$svc" hostname)
  host="${host:-$svc}"
  [[ -n "$user" && -n "$password" ]] || continue

  case "$cs" in
    mysql://*)
      port=$(var "$svc" port); port="${port:-3306}"
      database=$(var "$svc" dbName); database="${database:-$svc}"
      mysql_servers+=("{ hostgroup=${mysql_hg}, address=$(q "$host"), port=${port}, max_connections=${MYSQL_BACKEND_MAX_CONNECTIONS}, comment=$(q "$svc") }")
      if [[ -n "${mysql_seen[$user]:-}" ]]; then
        log "MariaDB service ${svc}: ${host}:${port} -> hostgroup ${mysql_hg}, NO USER: its user ${user}" \
            "is already routed to service ${mysql_seen[$user]}"
      else
        mysql_seen[$user]=$svc
        mysql_users+=("{ username=$(q "$user"), password=$(q "$password"), default_hostgroup=${mysql_hg}, default_schema=$(q "$database"), active=1 }")
        log "MariaDB service ${svc}: ${host}:${port}, user ${user} -> hostgroup ${mysql_hg}, ProxySQL port ${MYSQL_PORT}"
        [[ -z "$mysql_first" ]] && mysql_first=$svc
      fi
      mysql_hg=$((mysql_hg + 1))
      ;;
    postgresql://*)
      port=$(var "$svc" port); port="${port:-5432}"
      # The replica port exists only on highly-available services. Without
      # it, the reader hostgroup holds the primary, so the reader port and
      # read routing rules keep working on single-node services.
      replica_port=$(var "$svc" portReplicas)
      writer=$pgsql_hg reader=$((pgsql_hg + 1))
      pgsql_servers+=("{ hostgroup=${writer}, address=$(q "$host"), port=${port}, max_connections=${PGSQL_BACKEND_MAX_CONNECTIONS}, comment=$(q "${svc} primary") }")
      pgsql_servers+=("{ hostgroup=${reader}, address=$(q "$host"), port=${replica_port:-$port}, max_connections=${PGSQL_BACKEND_MAX_CONNECTIONS}, comment=$(q "${svc} read replicas") }")
      note=""
      [[ -z "$replica_port" ]] && note=" (single-node service: the primary)"
      if [[ -n "${pgsql_seen[$user]:-}" ]]; then
        log "PostgreSQL service ${svc}: ${host}:${port} -> hostgroup ${writer}, read replicas" \
            "${host}:${replica_port:-$port}${note} -> hostgroup ${reader}, NO USER: its user ${user}" \
            "is already routed to service ${pgsql_seen[$user]}"
      else
        pgsql_seen[$user]=$svc
        pgsql_users+=("{ username=$(q "$user"), password=$(q "$password"), default_hostgroup=${writer}, active=1 }")
        # This user's connections to ProxySQL's reader port go to the replicas.
        pgsql_rules+=("{ rule_id=$((100 + writer)), active=1, username=$(q "$user"), proxy_port=${PGSQL_READER_PORT}, destination_hostgroup=${reader}, apply=1, comment=$(q "${svc} reader port") }")
        log "PostgreSQL service ${svc}: ${host}:${port}, user ${user} -> hostgroup ${writer}" \
            "(ProxySQL port ${PGSQL_PORT}), read replicas ${host}:${replica_port:-$port}${note}" \
            "-> hostgroup ${reader} (ProxySQL port ${PGSQL_READER_PORT})"
        [[ -z "$pgsql_first" ]] && pgsql_first=$svc
      fi
      pgsql_hg=$((pgsql_hg + 2))
      ;;
  esac
done

mysql_on=false pgsql_on=false
(( ${#mysql_users[@]} )) && mysql_on=true
(( ${#pgsql_users[@]} )) && pgsql_on=true
if [[ $mysql_on == false && $pgsql_on == false ]]; then
  log "no MariaDB or PostgreSQL service found. Database services expose their variables to this" \
      "service when the project's envIsolation variable contains service@${hostname:-proxysql}" \
      "(or the database service's own envIsolation does). Fix that, then restart this service."
  exit 1
fi

# ProxySQL answers the client handshake itself, before it picks a backend, so
# it reports its own server_version. Report the real version of the first
# service of each protocol: ORMs and drivers choose dialects by it (e.g.
# Doctrine and Prisma tell MariaDB from MySQL by the "MariaDB" in it). Their
# credentials also serve ProxySQL's health monitor. Falls back to a fixed
# version when the backend cannot be reached at this moment.
mysql_version="10.6.0-MariaDB" pgsql_version="16.0"
mysql_monitor_user="monitor" mysql_monitor_password="monitor"
pgsql_monitor_user="monitor" pgsql_monitor_password="monitor" pgsql_monitor_db="postgres"
if [[ $mysql_on == true ]]; then
  s=$mysql_first
  mysql_monitor_user=$(var "$s" user) mysql_monitor_password=$(var "$s" password)
  h=$(var "$s" hostname) p=$(var "$s" port)
  v=$(MYSQL_PWD="$mysql_monitor_password" timeout 10 mariadb --connect-timeout=5 --skip-ssl -N -B \
        -h "${h:-$s}" -P "${p:-3306}" -u "$mysql_monitor_user" -e 'SELECT VERSION()' 2>/dev/null || true)
  [[ -n "$v" ]] && mysql_version="$v"
  log "MySQL protocol reports version ${mysql_version} (service ${s})"
fi
if [[ $pgsql_on == true ]]; then
  s=$pgsql_first
  pgsql_monitor_user=$(var "$s" user) pgsql_monitor_password=$(var "$s" password)
  d=$(var "$s" dbName); pgsql_monitor_db="${d:-postgres}"
  h=$(var "$s" hostname) p=$(var "$s" port)
  v=$(PGPASSWORD="$pgsql_monitor_password" PGCONNECT_TIMEOUT=5 timeout 10 psql -X -A -t -w \
        "host=${h:-$s} port=${p:-5432} user=${pgsql_monitor_user} dbname=${pgsql_monitor_db} sslmode=disable" \
        -c 'SHOW server_version' 2>/dev/null | awk '{print $1}' || true)
  [[ -n "$v" ]] && pgsql_version="$v"
  log "PostgreSQL protocol reports version ${pgsql_version} (service ${s})"
fi

# --- Configuration -----------------------------------------------------------

# libconfig list body: the entries separated by commas.
list() { local first=1 item; for item in "$@"; do (( first )) || printf ',\n'; printf '  %s' "$item"; first=0; done; }

mkdir -p "$DATADIR"
rm -f "$READY_FILE"

{
  cat <<EOF
datadir=$(q "$DATADIR")
# Log to stdout/stderr (the Zerops runtime log) rather than a file.
errorlog=""

admin_variables=
{
  # "admin" and "stats" may only log in from localhost (ProxySQL rule),
  # "radmin" and the read-only "rstats" from anywhere in the project's
  # private network or over the Zerops VPN.
  admin_credentials=$(q "admin:${ADMIN_PASSWORD};radmin:${ADMIN_PASSWORD}")
  stats_credentials=$(q "stats:${ADMIN_PASSWORD};rstats:${ADMIN_PASSWORD}")
  mysql_ifaces="$(ifaces 6032)"
  pgsql_ifaces="$(ifaces 6132)"
}

mysql_variables=
{
  threads=${THREADS}
  interfaces="$(ifaces "$MYSQL_PORT")"
  server_version=$(q "$mysql_version")
  default_schema="information_schema"
  monitor_username=$(q "$mysql_monitor_user")
  monitor_password=$(q "$mysql_monitor_password")
  monitor_enabled=${mysql_on}
  # Highly-available Zerops MariaDB is a Galera cluster behind proxies that
  # send reads to other nodes than writes, so in autocommit mode a SELECT can
  # miss a row the same session has just inserted. wsrep_sync_wait=1 makes
  # reads wait until their node has applied every earlier commit. Set on each
  # backend connection when it is opened (a client's own SET of this variable
  # does not reach the backend through ProxySQL). Harmless without Galera.
  # MYSQL_INIT_CONNECT="" turns it off.
  init_connect=$(q "${MYSQL_INIT_CONNECT-SET SESSION wsrep_sync_wait=1}")
  # Zerops proxies in front of highly-available databases close connections
  # idle for 60 minutes; ping idle backend connections well before that and
  # recycle them every 30 minutes.
  ping_interval_server_msec=60000
  connection_max_age_ms=1800000
  connect_timeout_server=3000
  connect_timeout_server_max=10000
  commands_stats=true
  sessions_sort=true
}

pgsql_variables=
{
  threads=${THREADS}
  interfaces="$(ifaces "$PGSQL_PORT");$(ifaces "$PGSQL_READER_PORT")"
  server_version=$(q "$pgsql_version")
  monitor_username=$(q "$pgsql_monitor_user")
  monitor_password=$(q "$pgsql_monitor_password")
  monitor_dbname=$(q "$pgsql_monitor_db")
  monitor_enabled=${pgsql_on}
  ping_interval_server_msec=60000
  connection_max_age_ms=1800000
  connect_timeout_server=3000
  connect_timeout_server_max=10000
}
EOF

  if [[ $mysql_on == true ]]; then
    printf '\nmysql_servers=\n(\n%s\n)\n' "$(list "${mysql_servers[@]}")"
    printf '\nmysql_users=\n(\n%s\n)\n' "$(list "${mysql_users[@]}")"
  fi
  if [[ $pgsql_on == true ]]; then
    printf '\npgsql_servers=\n(\n%s\n)\n' "$(list "${pgsql_servers[@]}")"
    printf '\npgsql_users=\n(\n%s\n)\n' "$(list "${pgsql_users[@]}")"
    printf '\npgsql_query_rules=\n(\n%s\n)\n' "$(list "${pgsql_rules[@]}")"
  fi
} > "${CNF}.tmp"
chmod 600 "${CNF}.tmp"
mv -f "${CNF}.tmp" "$CNF"

log "starting $(proxysql --version 2>/dev/null | grep -m1 'ProxySQL version')" \
    "(MariaDB services: ${#mysql_servers[@]}, PostgreSQL services: $(( ${#pgsql_servers[@]} / 2 )))"
# -f: stay in the foreground, -e: no restarting angel process (Zerops restarts
# the container when ProxySQL dies), --initial: rebuild the configuration
# database from proxysql.cnf on every start, --idle-threads: idle client
# connections (typical for pooled application connections) are handled by
# auxiliary threads instead of the workers.
proxysql -f -e --initial --idle-threads --no-version-check -c "$CNF" -D "$DATADIR" &
PROXYSQL_PID=$!

shutdown() {
  log "received stop signal, stopping ProxySQL"
  kill -TERM "$PROXYSQL_PID" 2>/dev/null || true
}
trap shutdown TERM INT

admin() {
  MYSQL_PWD="$ADMIN_PASSWORD" mariadb --skip-ssl -h 127.0.0.1 -P 6032 -u admin -N -B "$@"
}

for _ in $(seq 1 60); do
  admin -e 'SELECT 1' >/dev/null 2>&1 && break
  kill -0 "$PROXYSQL_PID" 2>/dev/null || { wait "$PROXYSQL_PID"; exit $?; }
  sleep 1
done

# Optional customization that survives restarts and applies to every
# container: SQL statements for the admin interface (MySQL protocol), e.g.
# query rules or additional users, each change followed by its LOAD ... TO
# RUNTIME statement. See the README.
if [[ -n "${PROXYSQL_ADMIN_SQL:-}" ]]; then
  log "applying PROXYSQL_ADMIN_SQL"
  if ! printf '%s\n' "$PROXYSQL_ADMIN_SQL" | admin; then
    log "PROXYSQL_ADMIN_SQL failed, stopping"
    kill -TERM "$PROXYSQL_PID" 2>/dev/null || true
    wait "$PROXYSQL_PID" || true
    exit 1
  fi
fi

# The readiness check waits for this file, so a deploy only receives traffic
# once the configuration above is in place.
touch "$READY_FILE"
log "ready"

# `wait` returns early when a trapped signal arrives, so keep waiting until
# ProxySQL has actually exited and propagate its exit code.
set +e
rc=0
while kill -0 "$PROXYSQL_PID" 2>/dev/null; do
  wait "$PROXYSQL_PID"
  rc=$?
done
log "ProxySQL exited with code ${rc}"
exit "$rc"
