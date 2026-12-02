# Zerops x ProxySQL

<!-- #ZEROPS_EXTRACT_START:intro# -->
[ProxySQL](https://proxysql.com/) 3.0 (Stable series) on a [Zerops](https://zerops.io) Ubuntu runtime service,
in front of every Zerops managed MariaDB and PostgreSQL service of the project, discovered automatically on
start: connection pooling and multiplexing, query routing and rules, query statistics, and the same ports
and credentials as the databases themselves.
<!-- #ZEROPS_EXTRACT_END:intro# -->

⬇️ **Full recipe page and deploy with one-click**

[![Deploy on Zerops](https://github.com/zeropsio/recipe-shared-assets/blob/main/deploy-button/light/deploy-button.svg)](https://app.zerops.io/recipes/proxysql?environment=production)

This repository is the app of the [ProxySQL recipe](https://github.com/zeropsio/recipes/tree/main/proxysql).
The recipe's import YAMLs create the services and point them here with `buildFromGit`.

## What is in here

| File          | Purpose                                                                                       |
|---------------|-----------------------------------------------------------------------------------------------|
| `zerops.yaml` | Build and runtime configuration: ProxySQL from its official apt repository, ports |
| `start.sh`    | Discovers the database services, renders `proxysql.cnf`, starts ProxySQL in the foreground, applies `PROXYSQL_ADMIN_SQL`, signals readiness |

<!-- #ZEROPS_EXTRACT_START:maintenance-guide# -->

## How it works

- **Stateless containers.** Every start renders `proxysql.cnf` from the environment and builds a fresh
  configuration database from it (`proxysql --initial`). All containers of the service end up with the same
  configuration, so the service scales horizontally. A deploy starts the new containers, waits until they are
  ready, then stops the old ones; client connections open on an old container are closed at that moment.
- **Discovery without an API token.** The project variable `envIsolation` contains `service@proxysql`, so
  every service exposes its variables to this service, prefixed with its hostname (`mariadb_user`,
  `db_password`, …). On start, `start.sh` finds the services whose `connectionString` is `mysql://…`
  (MariaDB) or `postgresql://…` (PostgreSQL), whatever their hostnames, and takes their hostname, port,
  user, password, database name and, on highly-available PostgreSQL, replica port. Other services are
  ignored. The runtime log lists every service found and its hostgroups. Variables are read on start:
  restart the service after adding or removing a database service or rotating a database password.
- **Backends are the managed service endpoints.** Failover inside the database clusters stays with Zerops;
  ProxySQL reconnects to the endpoint.
- **Same ports, same users, routing by user.** ProxySQL listens on the databases' own ports and accepts each
  service's user with its password, using them for the backend connection as well, so the user decides the
  database service. Two services of one protocol with the same user cannot be told apart: the first by
  hostname is served, the others are skipped with a log message (e.g. a second PostgreSQL service, whose
  default user is also `db`; create a differently named user there and add it with `PROXYSQL_ADMIN_SQL`).

Services sorted by hostname get consecutive hostgroups:

| ProxySQL port | Protocol   | Routed to                                                    | Hostgroups     |
|---------------|------------|--------------------------------------------------------------|----------------|
| `3306`        | MySQL      | the MariaDB service of the user                              | 10, 11, …      |
| `5432`        | PostgreSQL | the primary of the PostgreSQL service of the user            | 20, 22, …      |
| `5433`        | PostgreSQL | its read replicas (HA); the primary on single-node services  | 21, 23, …      |
| `6032`        | MySQL      | ProxySQL admin                                               |                |
| `6132`        | PostgreSQL | ProxySQL admin                                               |                |

- **Version reporting.** ProxySQL answers the client handshake itself, so `start.sh` reads the real version
  of the first service of each protocol at startup and reports it to clients (ORMs pick their dialect by
  it, e.g. MariaDB vs. MySQL).
- **IPv4 and IPv6.** Zerops service hostnames resolve to both; ProxySQL listens on both.
- **Nothing found, no start.** Without any MariaDB or PostgreSQL service visible, the start fails with a
  message about `envIsolation`.

## Connecting applications

Point the application at the host `proxysql` with the databases' own users and passwords, built from the
managed services' variables in the application's `zerops.yaml`:

```yaml
MYSQL_URL: mysql://${mariadb_user}:${mariadb_password}@proxysql:3306/${mariadb_hostname}
POSTGRES_URL: postgresql://${postgresql_user}:${postgresql_password}@proxysql:5432/${postgresql_dbName}
POSTGRES_READ_URL: postgresql://${postgresql_user}:${postgresql_password}@proxysql:5433/${postgresql_dbName}
```

The `proxysql` service does not publish such connection strings itself, because Zerops does not resolve
references nested in another service's variables. TLS is optional on the client side (ProxySQL generates a
certificate per container); backend connections are plaintext inside the project's private network, as the
managed databases expect.

## Configuration

| Where                                     | What                                                                  |
|-------------------------------------------|-----------------------------------------------------------------------|
| `proxysql=3.0.13` in `run.prepareCommands` | ProxySQL version. Written literally so that changing it rebuilds the cached runtime image. |
| `ADMIN_PASSWORD` secret                   | Password of the admin users `admin` (localhost) and `radmin` (remote), and of the read-only statistics users `stats` (localhost) and `rstats` (remote). |
| `MYSQL_BACKEND_MAX_CONNECTIONS` secret    | Server connections each container opens to MariaDB at most (default `50`). |
| `PGSQL_BACKEND_MAX_CONNECTIONS` secret    | The same for each PostgreSQL endpoint, primary and replicas (default `10`). |
| `PROXYSQL_THREADS` secret                 | Worker threads per protocol (default: number of CPU cores at startup). |
| `MYSQL_INIT_CONNECT` secret               | SQL run on every new MariaDB backend connection (default `SET SESSION wsrep_sync_wait=1`: causal reads on highly-available, Galera-based MariaDB). Set to an empty value to disable. |
| `PROXYSQL_ADMIN_SQL` secret               | Admin SQL applied to every container after each start, see below.     |

Change a secret variable in the service's **Environment variables** and restart the service (or deploy) to
apply it.

### Durable customization: `PROXYSQL_ADMIN_SQL`

Changes made on the admin interface live only in the container where they were made, until it restarts.
For query rules, additional users and variables that must hold on every container, put the statements into
the `PROXYSQL_ADMIN_SQL` secret variable. They are executed through the MySQL-protocol admin interface
after every start, before the container is marked ready; a failing statement stops the start, and the
deploy (or restart) fails with the error in the runtime log. Load each change to runtime, there is no need
to save it to disk:

```sql
-- Cache a heavy report query for 5 s (MariaDB)
INSERT INTO mysql_query_rules (rule_id, active, match_digest, cache_ttl, apply)
  VALUES (1, 1, '^SELECT .* FROM report_', 5000, 1);
LOAD MYSQL QUERY RULES TO RUNTIME;

-- A user created in a second PostgreSQL service, whose default user `db` is already routed to the
-- first one (CREATE ROLE app2 LOGIN PASSWORD '...' there). The runtime log shows the service's
-- hostgroups, e.g. 22 (primary) and 23 (read replicas).
INSERT INTO pgsql_users (username, password, default_hostgroup) VALUES ('app2', '<password>', 22);
INSERT INTO pgsql_query_rules (rule_id, active, username, proxy_port, destination_hostgroup, apply)
  VALUES (2, 1, 'app2', 5433, 23, 1);
LOAD PGSQL USERS TO RUNTIME;
LOAD PGSQL QUERY RULES TO RUNTIME;
```

Hostgroups are assigned in hostname order, so adding a database service can renumber those of services
sorted after it; check the runtime log after such a change. Rule IDs 100 and up are used by the generated
configuration. To change the generated part itself, fork this repository, edit `start.sh` and deploy your
fork to the `proxysql` service.

## Administration

In the `proxysql` service's terminal (`admin` may log in from localhost only):

```shell
MYSQL_PWD="$ADMIN_PASSWORD" mariadb -h 127.0.0.1 -P 6032 -u admin
PGPASSWORD="$ADMIN_PASSWORD" psql "host=127.0.0.1 port=6132 user=admin dbname=admin"
```

From another service, or from your machine over `zcli vpn up`, use the `radmin` user on `proxysql:6032`
(`proxysql.zerops:6032` over VPN). Each container has its own admin interface and statistics; the service
hostname reaches one of them.

```sql
SELECT hostgroup, srv_host, srv_port, status, ConnUsed, ConnFree, Queries FROM stats_pgsql_connection_pool;
SELECT hostgroup, srv_host, srv_port, status, ConnUsed, ConnFree, Queries FROM stats_mysql_connection_pool;
SELECT count_star, sum_time, digest_text FROM stats_mysql_query_digest ORDER BY sum_time DESC LIMIT 10;
```

## Compatibility notes

- **PostgreSQL protocol support is younger than the MySQL one.** ProxySQL 3.0.x does not support, among
  others, `LISTEN`/`NOTIFY`, named portals (cursor-based fetching, e.g. JDBC `setFetchSize`), the extended
  protocol `Flush` message, and mixed per-column result formats. Simple and extended queries, prepared
  statements, transactions and `COPY ... FROM STDIN` over the simple protocol work. Java clients that hit
  portal errors work with `preferQueryMode=simple`; for Go's pgx use text result formats or
  `QueryExecModeSimpleProtocol`. Connect directly to `postgresql:5432` for anything else.
- **Multiplexing is disabled per session** when a session creates temporary tables, uses user variables,
  `LOCK`, `GET_LOCK()` or `SQL_CALC_FOUND_ROWS` (MySQL), or keeps a transaction open; such sessions keep their
  backend connection, as without a proxy.
- **Read replicas are asynchronous to the reader.** Port `5433` may serve data slightly behind the primary.
  Send reads that must see their own writes to `5432`.
- **New database users.** ProxySQL authenticates clients itself, so a user created in the database must
  also be added to `mysql_users`/`pgsql_users` (see `PROXYSQL_ADMIN_SQL`) with its cleartext password.

<!-- #ZEROPS_EXTRACT_END:maintenance-guide# -->

Need help setting your project up? Join [Zerops Discord community](https://discord.gg/zeropsio).
