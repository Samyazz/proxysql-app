#!/usr/bin/env bash
# Renders the ProxySQL configuration from the environment and runs ProxySQL in
# the foreground of the Zerops runtime container.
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

# Values that reference a service missing from the project are not resolved
# by Zerops and arrive as the literal text `${...}`. Treat those as unset, so
# removing the MariaDB or the PostgreSQL service just disables that protocol.
resolved() { [[ -n "${1:-}" && "$1" != *'${'* ]]; }

# libconfig string literal: backslashes and double quotes escaped.
q() { local s=${1//\\/\\\\}; printf '"%s"' "${s//\"/\\\"}"; }

# Listen on IPv4 and IPv6 separately: Zerops service hostnames resolve to
# both, clients try the IPv6 address first, and ProxySQL sets IPV6_V6ONLY,
# so an IPv6 wildcard alone would not accept IPv4 connections.
ifaces() { printf '0.0.0.0:%s;[::]:%s' "$1" "$1"; }

# Hostgroups. The numbers appear in query rules, keep them stable.
MYSQL_HG=10        # MariaDB service endpoint
PGSQL_WRITER_HG=20 # PostgreSQL primary (service port 5432)
PGSQL_READER_HG=21 # PostgreSQL read replicas (service port 5433, HA only)

MYSQL_PORT=3306
PGSQL_PORT=5432
PGSQL_READER_PORT=5433

mysql_on=false
if resolved "${mysqlBackendHost:-}" && resolved "${mysqlUser:-}" && resolved "${mysqlPassword:-}"; then
  mysql_on=true
fi
pgsql_on=false
if resolved "${pgsqlBackendHost:-}" && resolved "${pgsqlUser:-}" && resolved "${pgsqlPassword:-}"; then
  pgsql_on=true
fi
if [[ $mysql_on == false && $pgsql_on == false ]]; then
  log "no database backend configured (mysqlBackend*/pgsqlBackend* variables), refusing to start"
  exit 1
fi

# ProxySQL answers the client handshake itself, before it picks a backend, so
# it reports its own server_version. Report the real backend version: ORMs
# and drivers choose dialects by it (e.g. Doctrine and Prisma tell MariaDB
# from MySQL by the "MariaDB" in it). Falls back to a fixed value when the
# backend cannot be reached at this moment.
mysql_version="10.6.0-MariaDB"
pgsql_version="16.0"
if [[ $mysql_on == true ]]; then
  v=$(MYSQL_PWD="$mysqlPassword" timeout 10 mariadb --connect-timeout=5 --skip-ssl -N -B \
        -h "$mysqlBackendHost" -P "${mysqlBackendPort:-3306}" -u "$mysqlUser" -e 'SELECT VERSION()' 2>/dev/null || true)
  [[ -n "$v" ]] && mysql_version="$v"
  log "MariaDB backend ${mysqlBackendHost}:${mysqlBackendPort:-3306} reports version ${mysql_version}"
fi
pgsql_reader_backend_port=""
if [[ $pgsql_on == true ]]; then
  # The replica port exists only on highly-available PostgreSQL services.
  resolved "${pgsqlBackendReplicaPort:-}" && pgsql_reader_backend_port="$pgsqlBackendReplicaPort"
  v=$(PGPASSWORD="$pgsqlPassword" PGCONNECT_TIMEOUT=5 timeout 10 psql -X -A -t -w \
        "host=${pgsqlBackendHost} port=${pgsqlBackendPort:-5432} user=${pgsqlUser} dbname=${pgsqlDatabase:-postgres} sslmode=disable" \
        -c 'SHOW server_version' 2>/dev/null | awk '{print $1}' || true)
  [[ -n "$v" ]] && pgsql_version="$v"
  log "PostgreSQL backend ${pgsqlBackendHost}:${pgsqlBackendPort:-5432} reports version ${pgsql_version}," \
      "read replicas: ${pgsql_reader_backend_port:-none (single-node service)}"
fi

# Upper bound of server connections each ProxySQL container opens to each
# backend endpoint. Every container has its own pool, so the database sees up
# to (number of ProxySQL containers) x this value. Keep the total below the
# database's max_connections minus what other clients need.
MYSQL_BACKEND_MAX_CONNECTIONS="${MYSQL_BACKEND_MAX_CONNECTIONS:-50}"
PGSQL_BACKEND_MAX_CONNECTIONS="${PGSQL_BACKEND_MAX_CONNECTIONS:-10}"
THREADS="${PROXYSQL_THREADS:-$(nproc)}"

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
  monitor_username=$(q "${mysqlUser:-monitor}")
  monitor_password=$(q "${mysqlPassword:-monitor}")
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
  monitor_username=$(q "${pgsqlUser:-monitor}")
  monitor_password=$(q "${pgsqlPassword:-monitor}")
  monitor_dbname=$(q "${pgsqlDatabase:-postgres}")
  monitor_enabled=${pgsql_on}
  ping_interval_server_msec=60000
  connection_max_age_ms=1800000
  connect_timeout_server=3000
  connect_timeout_server_max=10000
}
EOF

  if [[ $mysql_on == true ]]; then
    cat <<EOF

mysql_servers=
(
  { hostgroup=${MYSQL_HG}, address=$(q "$mysqlBackendHost"), port=${mysqlBackendPort:-3306}, max_connections=${MYSQL_BACKEND_MAX_CONNECTIONS}, comment="MariaDB service" }
)

mysql_users=
(
  # The same credentials on both sides: clients log in to ProxySQL with the
  # MariaDB service's user and password, ProxySQL logs in to MariaDB with them.
  { username=$(q "$mysqlUser"), password=$(q "$mysqlPassword"), default_hostgroup=${MYSQL_HG}, default_schema=$(q "${mysqlDatabase:-$mysqlUser}"), active=1 }
)
EOF
  fi

  if [[ $pgsql_on == true ]]; then
    # Without read replicas the reader hostgroup holds the primary, so the
    # reader port and any read routing rules keep working on single-node
    # services.
    reader_port="${pgsql_reader_backend_port:-${pgsqlBackendPort:-5432}}"
    cat <<EOF

pgsql_servers=
(
  { hostgroup=${PGSQL_WRITER_HG}, address=$(q "$pgsqlBackendHost"), port=${pgsqlBackendPort:-5432}, max_connections=${PGSQL_BACKEND_MAX_CONNECTIONS}, comment="PostgreSQL primary" },
  { hostgroup=${PGSQL_READER_HG}, address=$(q "$pgsqlBackendHost"), port=${reader_port}, max_connections=${PGSQL_BACKEND_MAX_CONNECTIONS}, comment="PostgreSQL read replicas" }
)

pgsql_users=
(
  { username=$(q "$pgsqlUser"), password=$(q "$pgsqlPassword"), default_hostgroup=${PGSQL_WRITER_HG}, active=1 }
)

pgsql_query_rules=
(
  # Everything that arrives on ProxySQL's port ${PGSQL_READER_PORT} goes to the read replicas,
  # mirroring the service ports of Zerops PostgreSQL. Port ${PGSQL_PORT} goes to the
  # user's default hostgroup, the primary.
  { rule_id=100, active=1, proxy_port=${PGSQL_READER_PORT}, destination_hostgroup=${PGSQL_READER_HG}, apply=1, comment="reader port" }
)
EOF
  fi
} > "${CNF}.tmp"
chmod 600 "${CNF}.tmp"
mv -f "${CNF}.tmp" "$CNF"

log "starting $(proxysql --version 2>/dev/null | grep -m1 'ProxySQL version')" \
    "(MySQL protocol: ${mysql_on}, PostgreSQL protocol: ${pgsql_on})"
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
