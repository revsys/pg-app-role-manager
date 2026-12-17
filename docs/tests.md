# Tests

All automated tests are unit tests in `#[cfg(test)] mod tests` blocks inside
`src/`. There is no `tests/` directory, no async test, and nothing that needs a
database: the suite checks CLI parsing, SQL text generation and small helpers.
Behavior against PostgreSQL is checked by hand (see
[Manual database verification](#manual-database-verification)).

```bash
cargo test                                   # all 90 tests
cargo test sql_templates::                   # one module
cargo test -- --list                         # list test names
cargo clippy --all-targets                   # lint, including test code
```

| Module | Tests | Covers |
|---|---:|---|
| `src/cli.rs` | 20 | clap parsing, required flags, defaults, `-v` counting |
| `src/db.rs` | 10 | `SslMode` parsing, connection-string building |
| `src/sql_templates.rs` | 39 | every SQL statement `init` issues, identifier quoting |
| `src/report.rs` | 9 | `ActionOutcome` display, summary formatting |
| `src/commands/list_mappings.rs` | 6 | `truncate_with_ellipsis` |
| `src/utils.rs` | 6 | `quote_identifier` |
| **Total** | **90** | |

`src/main.rs`, `src/commands/init.rs` and `src/commands/rehome.rs` have no
tests (see [Not covered](#not-covered)).

---

## `src/cli.rs` (20)

Each test builds a `Cli` with `Cli::try_parse_from([...])`. `--user` and
`--password` are passed explicitly where a subcommand is parsed, so results do
not depend on `PGUSER` / `PGPASSWORD` in the shell.

### Successful parses

| Test | Asserts |
|---|---|
| `init_parses_all_fields` | `init --schema --role` parses; user, password, schema and role land in the right fields |
| `init_with_optional_database` | `init --database mydb` sets `database = Some("mydb")` |
| `init_read_only_role_defaults_to_none` | `--read-only-role` omitted gives `None` (`main.rs` then derives `<schema>_ro`) |
| `init_parses_read_only_role` | `--read-only-role ro_role` is captured |
| `rehome_parses_schemas_without_database` | `rehome` parses with only `--source-schema` / `--target-schema`; `database` is `None`. Will be removed when `--target-database` becomes required (see `TODO.md`) |
| `rehome_with_database` | `rehome --database mydb ...` captures all three values |
| `list_mappings_parses` | `list-mappings` gives `Command::ListMappings` |
| `version_parses` | `version` parses with no connection options |

### Verbosity counting

| Test | Asserts |
|---|---|
| `verbosity_absent_is_zero` | no `-v` gives `verbose == 0` |
| `single_v_is_one` | `-v` gives `1` |
| `double_v_is_two` | `-vv` gives `2` |

### Required arguments

`--schema`, `--role`, `--source-schema` and `--target-schema` have no
environment fallback, so these tests are reliable in any shell.

| Test | Asserts |
|---|---|
| `init_requires_schema` | `init` without `--schema` is a parse error |
| `init_requires_role` | `init` without `--role` is a parse error |
| `rehome_requires_source_schema` | `rehome` without `--source-schema` is a parse error |
| `rehome_requires_target_schema` | `rehome` without `--target-schema` is a parse error |
| `rehome_requires_schemas_when_both_missing` | `rehome` with neither schema flag is a parse error |

### Environment-dependent tests

These change process environment variables. `std::env::set_var` /
`remove_var` are `unsafe` in Rust 2024 because tests run on parallel threads,
so each test holds the module-level `ENV_LOCK` mutex, saves the variable,
removes it, parses, and restores it.

| Test | Variable | Asserts |
|---|---|---|
| `version_succeeds_without_user_env` | `PGUSER` | `version` parses with no user available |
| `version_succeeds_without_password_env` | `PGPASSWORD` | `version` parses with no password available |
| `default_host_and_port` | `PGHOST`, `PGPORT` | defaults are `localhost` and `5432` |
| `default_sslmode` | `PGSSLMODE` | default is `prefer` |

The two `version_*` tests cover parsing only. The "user/password required"
check lives in `main.rs` after parsing and is not unit-tested.

---

## `src/db.rs` (10)

### `SslMode::from_str`

| Test | Asserts |
|---|---|
| `from_str_disable` | `"disable"` gives `Disable` |
| `from_str_prefer` | `"prefer"` gives `Prefer` |
| `from_str_require` | `"require"` gives `Require` |
| `from_str_is_case_insensitive` | `DISABLE`, `Prefer`, `REQUIRE` are accepted |
| `from_str_rejects_verify_full` | `verify-full` (not implemented) is an error |
| `from_str_rejects_empty_string` | `""` is an error |
| `from_str_rejects_unknown_value` | `"tls"` is an error |
| `default_is_prefer` | `SslMode::default()` is `Prefer` |

### `ConnectionConfig::build_connection_string`

| Test | Asserts |
|---|---|
| `connection_string_with_dbname` | output contains `host=`, `port=`, `user=`, `password=`, `dbname=` with the given values |
| `connection_string_without_dbname_defaults_to_postgres` | `dbname: None` gives `dbname=postgres` |

Values containing spaces or quotes are not tested; the function does not
escape them (`TODO.md` item 2).

---

## `src/sql_templates.rs` (39)

Every test builds an `SqlTemplates` and checks the generated SQL text. Most use
`make()`, which uses database `mydb`, schema `myschema`, app role `myrole`, and
read-only role `myschema_ro`. Some tests compare the whole string; others check
for required fragments (`contains`), and the read-only tests also check for
fragments that must be absent.

### App role, schema and database

| Test | Asserts |
|---|---|
| `create_database` | exactly `CREATE DATABASE "mydb"` |
| `create_schema` | exactly `CREATE SCHEMA "myschema"` |
| `create_role` | exactly `CREATE ROLE "myrole" NOLOGIN` |
| `grant_connect` | `GRANT CONNECT ON DATABASE` with `"mydb"` and `"myrole"` |
| `alter_schema_owner` | exactly `ALTER SCHEMA "myschema" OWNER TO "myrole"` |
| `grant_schema_usage` | `GRANT USAGE ON SCHEMA` with schema and role |
| `grant_schema_create` | `GRANT CREATE ON SCHEMA` |
| `grant_all_tables` | `GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA` with schema and role |
| `grant_all_sequences` | `ALL SEQUENCES IN SCHEMA` |
| `grant_all_functions` | `ALL FUNCTIONS IN SCHEMA` (procedures are not included by PostgreSQL; `TODO.md` item 9) |
| `alter_default_privileges_tables` | `ALTER DEFAULT PRIVILEGES IN SCHEMA ... ON TABLES TO` |
| `alter_default_privileges_sequences` | `... ON SEQUENCES TO` |
| `alter_default_privileges_functions` | `... ON FUNCTIONS TO` |
| `alter_database_search_path_contains_both_identifiers` | exactly `ALTER DATABASE "mydb" SET search_path TO "myschema"` |

### Read-only role

| Test | Asserts |
|---|---|
| `create_readonly_role_uses_explicit_ro_role` | exactly `CREATE ROLE "myschema_ro" NOLOGIN` |
| `create_readonly_role_is_independent_of_schema_name` | a read-only name unrelated to the schema is used verbatim |
| `grant_connect_readonly_targets_ro_role` | `GRANT CONNECT` to the read-only role, not to `"myrole"` |
| `grant_schema_usage_readonly_targets_ro_role` | `GRANT USAGE ON SCHEMA` to the read-only role, not to `"myrole"` |
| `grant_select_tables_is_select_only` | `GRANT SELECT ON ALL TABLES`; no `ALL PRIVILEGES`, `INSERT`, `UPDATE`, `DELETE` |
| `grant_select_sequences_is_select_only` | `GRANT SELECT ON ALL SEQUENCES`; no `ALL PRIVILEGES` |
| `grant_execute_functions_targets_ro_role` | `GRANT EXECUTE ON ALL FUNCTIONS` to the read-only role, not to `"myrole"` |
| `grant_role_to_current_user_contains_role` | `GRANT "myrole" TO CURRENT_USER` |
| `set_role_contains_role` | exactly `SET ROLE "myrole"` |
| `alter_default_privileges_select_tables_is_select_only` | `GRANT SELECT ON TABLES` to the read-only role; no `FOR ROLE`, no `ALL PRIVILEGES` |
| `alter_default_privileges_select_sequences_is_select_only` | `GRANT SELECT ON SEQUENCES`; no `FOR ROLE`, no `ALL PRIVILEGES` |
| `alter_default_privileges_execute_functions_targets_ro_role` | `GRANT EXECUTE ON FUNCTIONS`; no `FOR ROLE` |
| `alter_default_privileges_usage_types_targets_ro_role` | `GRANT USAGE ON TYPES`; no `FOR ROLE` |

The "no `FOR ROLE`" assertions protect the 1.1.4 fix: `FOR ROLE` needs
superuser on managed PostgreSQL. `init` runs these statements under
`SET ROLE <app_role>` and again as the admin user.

### Config table, trigger and mapping

| Test | Asserts |
|---|---|
| `create_config_table_contains_expected_columns` | table name and `schema_name`, `target_role`, `created_at`, `updated_at` columns |
| `config_table_has_readonly_role_column` | `readonly_role name` in the CREATE, and `ADD COLUMN IF NOT EXISTS readonly_role` in the upgrade statement |
| `create_trigger_function_contains_key_elements` | function name, `SECURITY DEFINER`, `pg_event_trigger_ddl_commands`, and each handled object type (`table`, `sequence`, `view`, `materialized view`, `function`, `type`) |
| `trigger_function_is_schema_qualified_and_pins_search_path` | `FUNCTION public.auto_transfer_schema_ownership()`, `SET search_path = pg_catalog, pg_temp`, and the event trigger calls the qualified name |
| `trigger_function_grants_readonly_role` | reads `readonly_role`; contains the four `GRANT ... %s TO %I` forms (tables, sequences, functions, types) |
| `create_event_trigger_contains_key_elements` | trigger name and `ddl_command_end` |
| `upsert_mapping_is_parameterized` | `VALUES ($1, $2, $3)` and `ON CONFLICT`; no schema or role name appears in the text |
| `upsert_mapping_only_fills_missing_readonly_role` | update is guarded by `readonly_role IS NULL`; `target_role` is never updated (mappings are immutable) |

### Identifier escaping

| Test | Asserts |
|---|---|
| `schema_name_with_embedded_quote_is_escaped` | schema `bad"schema` gives `CREATE SCHEMA "bad""schema"` |
| `role_name_with_embedded_quote_is_escaped` | role `bad"role` gives `CREATE ROLE "bad""role" NOLOGIN` |
| `database_name_with_embedded_quote_is_escaped` | database `bad"db` gives `CREATE DATABASE "bad""db"` |
| `readonly_role_name_escapes_embedded_quote` | read-only role `bad"ro_role` is escaped the same way |

These checks are on text only. That the trigger body is valid PL/pgSQL and
behaves correctly is checked manually.

---

## `src/report.rs` (9)

| Test | Asserts |
|---|---|
| `outcome_display_created` | `Created` displays as `"Created"` |
| `outcome_display_skipped` | `"Skipped"` |
| `outcome_display_updated` | `"Updated"` |
| `outcome_display_moved` | `"Moved"` |
| `empty_summary_shows_zero_total` | an empty report shows `Total actions: 0` |
| `empty_summary_omits_per_type_lines` | an empty report has no `Created:` / `Skipped:` / `Updated:` / `Moved:` lines |
| `counts_one_of_each_outcome` | one of each outcome gives a total of 4 and a count of 1 per type |
| `omits_zero_count_types` | two `Moved` give `Moved: 2` and no other per-type lines |
| `summary_contains_command_name` | header is `=== Rehome Summary ===` for a report named `Rehome` |

The tests call `format_summary()` so nothing is printed. `record()` also
prints each action to stdout, which appears only with `cargo test -- --nocapture`.

---

## `src/commands/list_mappings.rs` (6)

All six cover `truncate_with_ellipsis(s, max_len)`, which shortens long role
lists in the output table to `max_len - 5` characters plus `[...]`.

| Test | Asserts |
|---|---|
| `short_string_returned_unchanged` | shorter than `max_len` is unchanged |
| `string_exactly_max_len_returned_unchanged` | exactly `max_len` is unchanged |
| `string_one_over_max_is_truncated` | one over ends with `[...]` |
| `truncated_result_is_no_longer_than_max_when_max_is_large` | 100 chars at `max_len` 20 gives exactly 20 bytes |
| `max_len_of_five_produces_only_ellipsis_marker` | `max_len` 5 gives just `[...]` |
| `max_len_below_five_does_not_panic` | `max_len` 0 and 3 do not panic (no assertion on output) |

All inputs are ASCII. The function slices by byte and panics on multi-byte
UTF-8 (`TODO.md` item 7).

---

## `src/utils.rs` (6)

`quote_identifier` wraps a name in double quotes and doubles embedded double
quotes. Every generated identifier goes through it.

| Test | Asserts |
|---|---|
| `normal_identifier` | `foo` gives `"foo"` |
| `empty_string` | the empty string gives `""` (an empty quoted identifier; PostgreSQL rejects it, the function does not) |
| `single_embedded_double_quote` | `fo"o` gives `"fo""o"` |
| `two_consecutive_embedded_double_quotes` | `a""b` gives `"a""""b"` |
| `reserved_word_is_just_wrapped` | `select` gives `"select"` |
| `identifier_with_spaces` | `my schema` gives `"my schema"` |

---

## Not covered

No automated test talks to PostgreSQL, so none of the following is checked by
`cargo test`:

- **`main.rs`:** the user/password check, `--database` / `PGDATABASE` fallback,
  and the `<schema>_ro` default.
- **`db::connect`:** TLS negotiation, the `prefer` fallback, connection errors.
- **`init`:** statement order, idempotent re-runs, the immutability checks for
  the app role and read-only role, the `SET ROLE` / `RESET ROLE` sequence,
  handling of a refused event trigger, and the mapping upsert outcome
  (Created / Updated / Skipped).
- **The event trigger:** ownership transfer, read-only grants, skipping of
  column-owned sequences, and nested firing.
- **`rehome`:** catalog queries, move order, exclusion of the tool's own
  objects, and the interaction with the event trigger.
- **`list-mappings`:** database discovery, skipping databases without the
  config table, role-membership lookup, and table formatting.

`TODO.md` item 12 proposes an integration harness (disposable PostgreSQL via
docker or `testcontainers`) for these.

---

## Manual database verification

Until that harness exists, behavior is verified on a throwaway local cluster.
Keep its files under `target/` (gitignored) and use TCP on a spare port so it
can't touch another instance:

```bash
mkdir -p target/pgtest
initdb -D target/pgtest/data -U postgres --auth=trust
pg_ctl -D target/pgtest/data -l target/pgtest/log \
  -o "-p 55432 -k $PWD/target/pgtest -c listen_addresses=localhost" start

export PGHOST=localhost PGPORT=55432 PGUSER=postgres PGPASSWORD=x PGSSLMODE=disable
cargo build
B=./target/debug/pg-app-role-manager
P="psql -X -h localhost -p 55432 -U postgres"
```

`--auth=trust` ignores the password, but the CLI still requires one.

### Checks used for the 1.1.9 read-only role fix

```bash
# fresh install, including a ' in the names
$B init --database demo --schema "o'brien" --role "o'mgr"

# a member login creates objects; the trigger must hand them to the app role
# and grant the read-only role
$P -c "create role u login; grant \"o'mgr\" to u; create role ro login; grant \"o'brien_ro\" to ro;"
$P -d demo -U u -c "create table t (id serial); create view v as select * from t;"
$P -d demo -c "\ddp" -c "select relname, pg_get_userbyid(relowner), relacl
                         from pg_class where relnamespace = 'o''brien'::regnamespace"

# the read-only login can read but not write
$P -d demo -U ro -c "select * from t; select * from v;"
$P -d demo -U ro -c "insert into t default values"     # expect: permission denied

# re-run is idempotent: mapping Skipped, no stray function in the app schema
$B init --database demo --schema "o'brien" --role "o'mgr"
$P -d demo -c "select pronamespace::regnamespace from pg_proc
               where proname = 'auto_transfer_schema_ownership'"   # expect: public only

# a different read-only role is rejected
$B init --database demo --schema "o'brien" --role "o'mgr" --read-only-role other_ro
```

To test an upgrade, run `init` with the previous release first (for example a
`git worktree` of tag `1.1.8`), create some objects, then re-run `init` with
the new build and check that `readonly_role` is filled in and the read-only
role can read the older objects.

### Rehome

```bash
$P -d demo -c "create table public.rt (id serial); create view public.rv as select * from public.rt;"
$B rehome --database demo --source-schema public --target-schema "o'brien"
$P -d demo -c "select relname, pg_get_userbyid(relowner), relacl from pg_class
               where relname in ('rt', 'rv', 'rt_id_seq')"
```

Expected: everything is owned by the app role and the read-only role can read
`rt` and `rv`. `rt_id_seq` has no read-only grant (`TODO.md` item 9a).

### Teardown

```bash
pg_ctl -D target/pgtest/data stop -m fast && rm -rf target/pgtest
```
