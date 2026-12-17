# Rust CLI for PostgreSQL Schema Ownership Pattern - Remaining Tasks

## Project Decisions
- **Binary name**: `pg-app-role-manager`
- **Location**: Current directory (user-config/)
- **Build target**: x86_64-unknown-linux-musl (statically linked)
- **Dependencies**: All pure Rust (no external C libraries required)
- **Scope**: Per-database (config table and triggers in each database, not global)
- **Idempotency**: Skip and continue if objects exist
- **User grants**: NOT implemented (admins handle `GRANT role TO user` manually)
- **TLS semantics**: Matches PostgreSQL (require = encryption without cert verification)
- **Commands**: init, list-mappings only (add-mapping and remove-mapping removed to avoid complexity)
- **Schema owner immutability**: Once initialized, schema-to-role mappings are immutable

---

## Pending Work

### Rehome: Require explicit --target-database (no env-var fallback)

**Context**: `rehome`'s `--database` flag is currently optional and falls
back to the `PGDATABASE` env var (`src/main.rs:54-58`), which is exactly
what let a 1.1.6 run silently target the wrong database (e.g. `bruce-dev`
vs `bruce-prod`) — since PostgreSQL roles are cluster-wide, two databases
on the same instance can share a schema name, making this mistake easy to
make and hard to notice. The flag is renamed to `--target-database` and
becomes required, with no `PGDATABASE` fallback for `rehome` (`init` is
unaffected).

#### `src/cli.rs`

- [ ] `Command::Rehome`: rename `database: Option<String>` →
      `target_database: String` (`#[arg(long, required = true)]`)
- [ ] Remove `rehome_parses_schemas_without_database` test (behavior no
      longer exists)
- [ ] Update `rehome_with_database` to pass/assert `--target-database` /
      `target_database`
- [ ] Add `rehome_requires_target_database` test (mirrors
      `rehome_requires_source_schema`/`rehome_requires_target_schema`):
      omit `--target-database`, assert `is_err()`

#### `src/main.rs`

- [ ] `Command::Rehome` match arm: remove the `Option`/`PGDATABASE`-fallback
      resolution; destructure `target_database` directly and pass it as the
      `database` argument to `commands::rehome::execute(...)`

#### `src/commands/rehome.rs`

- [ ] No changes — `execute()`'s `database: String` parameter is unaffected
      by the CLI flag rename

#### Verification

- [ ] `cargo build` / `cargo build --target x86_64-unknown-linux-musl` —
      clean compile
- [ ] `cargo test` — full suite passes
- [ ] Manually confirm `rehome` without `--target-database` is rejected
      even when `PGDATABASE` is set in the environment

---

### Rehome: Configurable Source Schema — manual DB verification outstanding

Code changes complete and archived (see ARCHIVE.md, "Rehome: Configurable
Source Schema"). `cargo build` (both default and
`x86_64-unknown-linux-musl` targets) and `cargo test` (83 passed) are clean.
Not yet verified against a real/local Postgres instance — no test harness
exists in this repo for that, so it needs a manual pass:

- [ ] `rehome --target-database appdb --source-schema legacy_public --target-schema app_schema`
      moves all object types (types, tables, sequences, views, matviews,
      functions/procedures) correctly out of a non-`public` source schema
- [ ] Passing the same name for `--source-schema` and `--target-schema` is
      rejected with the "nothing to rehome" error
- [ ] A nonexistent `--source-schema` is rejected with a clear error
- [ ] `-v` output shows the parameterized query and bound source schema
- [ ] After a rehome from a non-`public` source, `public.schema_ownership_config`
      and `public.auto_transfer_schema_ownership` remain untouched in `public`

---

## Analysis Findings (2026-12-02)

Findings from a read-only review of the code, in rough severity order.
Items 1, 3 and 8 are done (see ARCHIVE.md); the remaining numbers are kept
so the references in `docs/how-it-works.md` still match.
Items marked *(verify)* are inferred from PostgreSQL semantics and should be
confirmed against a real instance before fixing.

### 2. Connection string is not escaped

**Context**: `ConnectionConfig::build_connection_string` (`src/db.rs:47-53`)
builds a libpq `key=value` string without quoting. A password (or user/host)
containing a space, `'` or `\` breaks login or injects extra options
(e.g. password `x sslmode=disable`).

- [ ] Build a `tokio_postgres::Config` via `.host()/.port()/.user()/.password()/.dbname()`
      and pass it to `config.connect(tls)` instead of `tokio_postgres::connect(&str, ..)`
- [ ] Update the `connection_string_*` tests accordingly

### 4. `rehome` tries to move extension-owned objects

**Context**: The `rehome` catalog queries (`src/commands/rehome.rs`) do not
exclude extension members. A `public` schema containing pgcrypto, uuid-ossp,
PostGIS, etc. makes `rehome` fail partway through with "is a member of
extension".

- [ ] Add `AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = <oid> AND d.deptype = 'e')`
      to the types, tables, sequences, views, matviews and functions queries
- [ ] Consider listing skipped extension objects in the report

### 5. `rehome` is not transactional

**Context**: A failure midway leaves some objects moved and some not.
`ALTER ... SET SCHEMA` is transactional in PostgreSQL.

- [ ] Run all moves inside `client.transaction()`; commit only on success
- [ ] Update `docs/rehome-analysis.md` ("Fail-fast" section)

### 6. Existence checks swallow errors

**Context**: `database_exists`, `schema_exists`, `role_exists`,
`event_trigger_exists` (`src/commands/init.rs`)
and `schema_exists` (`src/commands/rehome.rs:344`) use `query_one(..).is_ok()`.
Any error (connection loss, permission denied) is read as "does not exist".

- [ ] Switch to `query_opt(..).await?.is_some()` (`get_schema_mapping` already
      done; it treats only SQLSTATE `42P01` as "no mapping")

### 7. `truncate_with_ellipsis` panics on multi-byte UTF-8

**Context**: `src/commands/list_mappings.rs:9` byte-slices `&s[..n]`. Role and
database names can be non-ASCII.

- [ ] Truncate by `chars()` and add a non-ASCII test

### 9. Procedures and aggregates are not managed

**Context**: Verified on PostgreSQL 18.1 (re-checked 2026-12-17).
`pg_event_trigger_ddl_commands()`
reports `CREATE PROCEDURE` as object type `procedure` and `CREATE AGGREGATE` as
`aggregate`. The trigger only matches `function`, so procedures and aggregates
keep the creating login as owner and get no read-only grant. Separately,
`GRANT ... ON ALL FUNCTIONS IN SCHEMA` (used by `init` for both the app role and
the read-only role) skips procedures, but `ON ALL ROUTINES` covers all three.
`ALTER DEFAULT PRIVILEGES ... ON FUNCTIONS` *does* cover procedures, so only
the trigger and the bulk grants need changing. Domains are reported as `type`
and are already handled (verified: owner transferred, read-only role granted).
The same gap applies to procedures and aggregates moved by `rehome`: they keep
their original owner.

Effect of a procedure owned by an individual login user:
- other members of the app role can't `CREATE OR REPLACE` or `ALTER` it
  ("must be owner of function"), so a migration run by a different user that
  redefines it fails. (They *can* `DROP` it: the schema owner may drop any
  object in its schema, and members inherit that.)
- `DROP ROLE <login>` is blocked until ownership is reassigned
- a `SECURITY DEFINER` procedure runs with that login's privileges, not the app role's
- the read-only role only reaches it through the default `PUBLIC` EXECUTE;
  that breaks if `PUBLIC` EXECUTE is revoked as hardening. For the same reason
  the `ALL FUNCTIONS` vs `ALL ROUTINES` gap has low practical impact today.

- [ ] Trigger: add `procedure` and `aggregate` to the `pg_proc` owner lookup;
      transfer with `ALTER ROUTINE %s OWNER TO %I`; grant with
      `GRANT EXECUTE ON ROUTINE %s TO %I` (both verified with `object_identity`
      for aggregates and for procedures with OUT parameters)
- [ ] `init`: `grant_all_functions` and `grant_execute_functions` use
      `ON ALL ROUTINES IN SCHEMA`
- [ ] Keep `app-user-app-schema.sql` in sync
- [ ] `foreign table` is also unhandled (lower priority; needs an FDW)

### 9a. Column-owned sequences moved by `rehome` get no read-only grant

**Context**: Verified on PostgreSQL 18.1. For `CREATE TABLE ... (id serial)`
the event trigger sees the table *and* its sequence, so both get the
read-only grant. For `ALTER TABLE ... SET SCHEMA` (what `rehome` runs) only the
table is reported. The SERIAL/IDENTITY sequence moves with it, and ownership
follows through `ALTER TABLE OWNER`, but the read-only role gets no SELECT on
the sequence. Low impact (reading `last_value`), and re-running `init` repairs
it via `GRANT SELECT ON ALL SEQUENCES`.

- [ ] Trigger: for a `table` object, also grant SELECT on its owned sequences
      (`pg_depend` deptype `a`/`i`, `refobjid = obj.objid`)
- [ ] Or: have `rehome` run `GRANT SELECT ON ALL SEQUENCES IN SCHEMA` for the
      target's read-only role at the end

### 10. Behavior and documentation mismatches

- [ ] README says "No User Grants", but `init` runs `GRANT <role> TO CURRENT_USER`
      (`src/sql_templates.rs:152`). This is permanent and shows up in
      `list-mappings` "Granted To". Document it.
- [ ] `init` always reports "Config table: Created" even when it already
      existed (the mapping line is now accurate)
- [ ] Document that `ALTER DATABASE ... SET search_path TO <schema>` removes
      `public` from the path, so unqualified references to extensions in `public`
      stop resolving
- [ ] `rehome` should reject system databases like `init` does
- [ ] `list-mappings` only prints connect/query failures with `-v`, so databases
      can be skipped silently. Always warn on stderr.
- [ ] `sslmode=prefer` falls back to plaintext on *any* TLS-path error,
      including authentication failures (`src/db.rs:176`). Only fall back when
      the server rejects SSL.
- [ ] CHANGELOG: 1.1.5–1.1.8 changes sit under `[Unreleased]`; 1.1.4 has two
      `### Fixed` headings

### 11. Hygiene / simplification

- [ ] Remove the unused `webpki-roots` dependency
- [ ] Implement `std::str::FromStr` for `SslMode` instead of an inherent `from_str`
- [ ] Share the blocked-database list (`init.rs:10`, `list_mappings.rs:31`) and
      `schema_exists` (init + rehome) in one module
- [ ] Factor the four copies of the connect-and-spawn boilerplate in `src/db.rs::connect`
- [ ] Replace the six near-identical `move_*` functions in `rehome.rs` with
      one table-driven helper
- [ ] Add an `exec_and_record(sql, level, ctx, desc, outcome)` helper to remove
      the ~25 repeated log/execute/record triples in `init.rs`
- [ ] Review the committed pg_dump artifacts (`.t/foundation.pg18`,
      `docs/pg/foundation.schema`) for data or sensitive structure; consider removing them

### 12. Integration-test harness

**Context**: All ~80 tests are unit tests over SQL strings and CLI parsing.
Nothing exercises a real database, and the manual rehome verification above is
still open.

- [ ] Add a disposable-Postgres harness (docker / `testcontainers`), gated
      behind a feature or `#[ignore]`
- [ ] Cover: `init` twice (idempotent, no stray function); DDL by a member
      user (owner + RO grants); SERIAL/IDENTITY tables; `rehome` from a
      `public` with an extension installed; names containing `'` and `"`

---

### Future Enhancements (Not in Current Scope)
- [ ] Dry-run mode (--dry-run flag)
- [ ] Colored output
- [ ] Interactive password prompts
- [ ] Unit and integration tests
- [ ] Terminal width detection for truly dynamic pagination
- [ ] Advanced TLS features (client certificates, custom CA bundles, verify-ca/verify-full modes)

---

See ARCHIVE.md for all completed tasks.
