# How pg-app-role-manager Works

This document explains the program from two viewpoints: what the CLI does, and
what a target PostgreSQL instance ends up containing and how it behaves at
runtime. Known weak spots are tracked in `TODO.md` ("Analysis Findings").

---

## 1. The program's view

### Startup (`src/main.rs`)

clap parses the global connection options, each with an environment-variable
fallback (`PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`, `PGSSLMODE`),
plus one subcommand. `version` exits before any checks. Otherwise user and
password are required, and the program builds a `ConnectionConfig`.

### Connecting (`src/db.rs`)

Every command opens a fresh connection for each database it touches:

- `disable`: plain TCP.
- `require`: TLS, accepting any server certificate (no verification).
- `prefer`: tries TLS first and retries in plaintext if that fails.

### `init` (`src/commands/init.rs`)

A fixed sequence of about 30 statements. There is no transaction, and it stops
at the first error.

1. Connects to the `postgres` database and runs `CREATE DATABASE` if the target
   doesn't exist.
2. Reconnects to the target database.
3. Creates the schema if it's missing. If the schema already exists, it checks
   that it isn't mapped to a different role (mappings can't be changed once set).
4. Sets the database's default `search_path` to that schema.
5. Creates the app role and the read-only role (both `NOLOGIN`) if they're missing.
6. Grants the read-only role CONNECT, USAGE and SELECT on existing objects.
7. Grants the app role to the admin user it is connected as, switches to the app
   role (`SET ROLE`), sets the read-only role's default privileges, then switches
   back (`RESET ROLE`).
8. Hands the schema to the app role and gives it ALL privileges, both on existing
   objects and as defaults.
9. Creates `public.schema_ownership_config` (if it doesn't exist), the trigger
   function, and the event trigger. If creating the event trigger is refused for
   lack of privilege, it prints a warning and carries on.
10. Inserts the mapping row (`ON CONFLICT DO NOTHING`).

All SQL text comes from `src/sql_templates.rs`.

### `list-mappings` (`src/commands/list_mappings.rs`)

Lists every non-template, non-system database from `postgres`, connects to each
in turn, and reads its config table. Databases without the table (SQLSTATE
`42P01`) are skipped. For each target role it looks up members in
`pg_auth_members` and prints a fixed-width table.

### `rehome` (`src/commands/rehome.rs`)

Connects to one database, checks that both schemas exist, then reads the catalog
and runs `ALTER … SET SCHEMA` for each object, in this order: types (enums,
ranges, standalone composites, domains), tables, standalone sequences, views,
materialized views, then functions and procedures. It skips the tool's own
config table and trigger function. See `docs/rehome-analysis.md` for the design.

### State

Nothing about state lives in the program. All of it is in the database, so the
tool is a thin layer that generates and runs SQL.

---

## 2. The target database's view

### What `init` leaves behind

**Cluster-wide (shared by every database on the instance):**

| Object | What it is |
|---|---|
| `<db>` | The database. Its default `search_path` is set to `<schema>` only. |
| `<role>` | NOLOGIN. Owns the schema and has CONNECT on the database. |
| `<schema>_ro` (or `--read-only-role`) | NOLOGIN. Has CONNECT, schema USAGE, and SELECT/EXECUTE. |
| admin user | Now a permanent member of `<role>`. |

**Inside `<db>`:**

| Object | What it is |
|---|---|
| schema `<schema>` | Owned by `<role>`. |
| default privileges set by the admin user | ALL on tables, sequences and functions to `<role>`. |
| default privileges set as `<role>` and as the admin user | SELECT, EXECUTE and USAGE to the read-only role. |
| `public.schema_ownership_config` | Mapping table (schema, target role, read-only role), owned by the admin user. |
| `public.auto_transfer_schema_ownership()` | Runs with the admin user's rights (SECURITY DEFINER, `search_path` pinned to `pg_catalog, pg_temp`). |
| event trigger `auto_transfer_schema_ownership_trigger` | Fires at the end of every DDL command (`ddl_command_end`) in this database. |

The config table, the function and the event trigger exist once per database.
Several schemas in one database share them and simply add rows to the config
table. Roles are cluster-wide, which is why `--read-only-role` exists.

### What happens when an app creates something

Say `app_user`, a member of `<role>`, connects and runs
`CREATE TABLE things (id serial)`:

1. **search_path decides where it goes.** The database default puts the
   unqualified name in `<schema>`. This setting is what makes the pattern work for
   ORMs and migration tools, which rarely qualify names.
2. **The table is created owned by `app_user`.** Default privileges are looked up
   for the creator plus schema, i.e. (`app_user`, `<schema>`). None exist, so the
   ACL stays NULL.
3. **The event trigger runs** as the admin user. It goes through what the command
   created (`pg_event_trigger_ddl_commands()`): the table, its sequence and its index.
   - It looks up the schema in the config table, and the mapped role in `pg_roles`.
   - If the current owner isn't the target role, it runs `ALTER … OWNER TO <role>`.
   - Sequences that belong to a column (`pg_depend` deptype `a`/`i`) are skipped,
     because `ALTER TABLE OWNER` moves them along with the table. Indexes are
     ignored for the same reason.
   - It then grants the read-only role (the `readonly_role` column) SELECT on
     tables, views, materialized views and sequences, EXECUTE on functions and
     USAGE on types. This can't be left to default privileges, because those are
     keyed on the role that *creates* the object (`app_user` here), not on the
     eventual owner.
   - The ALTER and GRANT are themselves DDL, so the trigger fires again. The
     second time the owner already matches and the grant is a no-op.
4. **Result:** `<role>` owns the table and the read-only role can read it. Any member of `<role>` can alter or drop
   it, so ownership no longer depends on which login ran the migration. That is
   the main point of the pattern.

The read-only role is managed only by this tool and is not meant to be adjusted
out-of-band. The trigger reapplies its grants on every DDL that touches an object
in a mapped schema, so `schema_ownership_config` is the source of truth.

### Requirements on the database side

- **Superuser for the event trigger.** Creating one requires superuser. That's
  why managed services such as DigitalOcean refuse it, and `init` then only
  warns. Without the trigger, the schema ownership, grants and search_path still
  apply, but new objects are not reassigned.
- **Admin must be a member of the target role.** `ALTER … OWNER TO` needs this
  unless the admin is a superuser. The `GRANT <role> TO CURRENT_USER` step in
  `init` covers it. It also makes `SET ROLE` work on RDS and Cloud SQL, where the
  master user isn't a real superuser.
- **The trigger runs on all DDL in the database**, including DDL in schemas that
  aren't mapped. For those it does one indexed lookup and moves on, so the cost
  is small. It never fires for cluster-wide objects (roles, databases, tablespaces).
- **`rehome` and the trigger:** `ALTER … SET SCHEMA` is DDL, so the trigger
  sees each moved object in its new schema, hands it to that schema's role and
  grants the read-only role (verified on PostgreSQL 18.1). Exceptions: the
  sequences owned by a moved table's columns are not reported separately, so
  they get the new owner but no read-only grant (TODO item 9a). Procedures and
  aggregates keep their old owner (TODO item 9).

### Weak spots, seen from the database

- **Locked-down search_path.** Putting only `<schema>` on the path hides objects
  that extensions installed into `public`.
- **No event trigger, no automatic grants.** Where the event trigger can't be
  created (managed services), only the default privileges apply. Those cover
  objects created by the app role and the admin user, but not other logins.
- **Object types the trigger doesn't handle.** PostgreSQL reports procedures
  and aggregates as their own object types (`procedure`, `aggregate`), and the
  trigger only matches `function`. Those keep their creator as owner and get no
  read-only grant, so other members of the app role can't redefine them with
  `CREATE OR REPLACE` (they can still drop them, as schema owner). Foreign tables
  aren't handled either. Domains are reported as
  `type` and are covered (TODO item 9).
- **Mappings can't be changed by the tool.** You have to edit
  `schema_ownership_config` by hand, and existing objects keep their old owner.
  Re-running `init` with a different `--read-only-role` is rejected.
