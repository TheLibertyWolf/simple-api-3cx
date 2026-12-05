#!/bin/bash
set -euo pipefail

# This runs as root from systemd before the unprivileged HTTP service starts.
# It is idempotent so a 3CX update may drop the role or its grants safely.
readonly DB_HOST=127.0.0.1
readonly DB_PORT=5432
readonly DB_NAME=database_single
readonly DB_ROLE=simple_api_3cx
readonly PGPASS_DIR=/etc/simple-api-3cx
readonly PGPASS_FILE="$PGPASS_DIR/postgresql.pgpass"

if [[ $EUID -ne 0 ]]; then
  echo "This provisioner must run as root." >&2
  exit 1
fi

if ! id phonesystem >/dev/null 2>&1; then
  echo "3CX service account phonesystem is missing." >&2
  exit 1
fi

install -d -o root -g phonesystem -m 0750 "$PGPASS_DIR"

if [[ -f "$PGPASS_FILE" ]]; then
  IFS=: read -r host port database role password < "$PGPASS_FILE"
  if [[ $host != "$DB_HOST" || $port != "$DB_PORT" || $database != "$DB_NAME" || $role != "$DB_ROLE" || -z $password ]]; then
    echo "Invalid PostgreSQL credential file: $PGPASS_FILE" >&2
    exit 1
  fi
else
  password="$(openssl rand -base64 48 | tr -d '\n')"
  temp_file="$(mktemp "$PGPASS_DIR/.postgresql.pgpass.XXXXXX")"
  printf '%s:%s:%s:%s:%s\n' "$DB_HOST" "$DB_PORT" "$DB_NAME" "$DB_ROLE" "$password" > "$temp_file"
  chown phonesystem:phonesystem "$temp_file"
  chmod 0600 "$temp_file"
  mv -f "$temp_file" "$PGPASS_FILE"
fi

# libpq refuses password files that are accessible by any other account.
# Normalize an existing file created by an earlier version as well.
chown phonesystem:phonesystem "$PGPASS_FILE"
chmod 0600 "$PGPASS_FILE"

# Use the local postgres peer identity for provisioning, never the API role.
runuser -u postgres -- env PGHOST=/var/run/postgresql PGPORT="$DB_PORT" PGUSER=postgres PGPASSFILE=/dev/null \
  psql -X -q -v ON_ERROR_STOP=1 -v db_password="$password" -d "$DB_NAME" <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'simple_api_3cx') THEN
    CREATE ROLE simple_api_3cx LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;
  END IF;
END
$$;

ALTER ROLE simple_api_3cx LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT PASSWORD :'db_password';
GRANT CONNECT ON DATABASE database_single TO simple_api_3cx;
GRANT USAGE ON SCHEMA public TO simple_api_3cx;
REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM simple_api_3cx;
GRANT SELECT ON TABLE public.users, public.extension, public.dn, public.fwdprofile,
  public.queue, public.queue2dn, public.callcent_queuecalls TO simple_api_3cx;

DO $$
DECLARE report_function regprocedure;
BEGIN
  FOR report_function IN
    SELECT p.oid::regprocedure
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.proname IN ('call_cent_queue_team_proc', 'call_cent_queue_lost_calls_proc')
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO simple_api_3cx', report_function);
  END LOOP;
END
$$;
SQL

runuser -u phonesystem -- env PGHOST="$DB_HOST" PGPORT="$DB_PORT" PGUSER="$DB_ROLE" \
  PGPASSFILE="$PGPASS_FILE" PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=10000" \
  psql -X -w -q -t -A -d "$DB_NAME" -c 'select 1' >/dev/null

echo "simple-api-3cx PostgreSQL role is ready."
