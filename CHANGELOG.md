# Changelog

All notable changes to pg-app-role-manager will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **`init --read-only-role`**: New optional flag to set the name of the read-only role explicitly.
  Defaults to `<schema>_ro` as before. Since schema names may repeat across databases in a
  PostgreSQL cluster but role names must be unique cluster-wide, this lets callers avoid
  collisions when the default derived name would clash with a role from another database.

### Breaking Changes
- **`rehome` requires an explicit source schema**: `--schema` (target schema) is renamed to
  `--target-schema`, and a new required `--source-schema` flag replaces the previous hardcoded
  assumption that objects always live in `public`. This lets `rehome` move objects out of any
  schema, not just `public`. Update any scripts using `rehome --schema <target>` to
  `rehome --source-schema public --target-schema <target>`.

### Fixed
- **Read-only role missing grants on new objects**: the read-only role only got access to
  objects created by the app role itself, because default privileges follow the role that
  *creates* an object. Objects created by the admin user or by login users that are members
  of the app role got no read-only grants. The event trigger now grants the read-only role
  SELECT / EXECUTE / USAGE on objects in mapped schemas, and `init` also registers the
  read-only default privileges for the admin user. The read-only role is recorded in a new
  `readonly_role` column of `public.schema_ownership_config`. Re-run `init` on existing
  databases to upgrade; it also grants on existing objects.
- **Mapping insert SQL injection**: the schema-to-role mapping is now written with bound
  parameters, so names containing `'` work.
- **Trigger function placement**: the trigger function is created as
  `public.auto_transfer_schema_ownership()` with a pinned `search_path`. Previously a second
  `init` run created a stray copy in the app schema and left the active function unchanged.
- **DigitalOcean Managed PostgreSQL Compatibility**: `init` no longer hard-fails when event
  trigger creation is denied. Managed PostgreSQL services that prohibit event triggers (e.g.
  DigitalOcean) now receive a clear warning and a fully-configured database; only the
  automatic ownership transfer trigger is skipped.

## [1.1.4] - 2026-05-10

### Fixed
- **Read-Only Role Default Privileges**: Grants on future objects now correctly apply to the app role
  - Root cause: `ALTER DEFAULT PRIVILEGES` without `FOR ROLE` scopes defaults to the *session user at execution time* (the admin/master user), not the schema owner role. Tables are created by the schema owner, so the defaults never fired.
  - Previous fix attempt used `ALTER DEFAULT PRIVILEGES FOR ROLE <role>`, which requires superuser — fails on managed PostgreSQL (RDS, Cloud SQL, etc.).
  - Solution: grant the app role to `CURRENT_USER`, then `SET ROLE` to the app role before running the four `ALTER DEFAULT PRIVILEGES` statements, and `RESET ROLE` after. This works universally regardless of superuser availability.
- **Read-Only Role Missing Privileges**: Extended coverage to functions and types
  - Added `GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA` for existing functions
  - Added `ALTER DEFAULT PRIVILEGES … GRANT EXECUTE ON FUNCTIONS` for future functions
  - Added `ALTER DEFAULT PRIVILEGES … GRANT USAGE ON TYPES` for future types
  - Note: PostgreSQL has no `GRANT USAGE ON ALL TYPES IN SCHEMA` bulk form; existing types must be granted individually if needed

### Fixed
- **Event Trigger for SERIAL Sequences**: Fixed bug where trigger function failed on tables with SERIAL/BIGSERIAL columns
  - Error: "cannot change owner of sequence... Sequence is linked to table"
  - Root cause: Trigger attempted to `ALTER SEQUENCE` ownership for sequences owned by table columns
  - Solution: Skip ownership transfer for sequences with automatic dependencies (`deptype IN ('a', 'i')` in `pg_depend`)
  - Behavior: `ALTER TABLE` automatically transfers ownership of dependent sequences
  - Impact: Django migrations and other frameworks using SERIAL columns now work correctly

- **Event Trigger for Unhandled Object Types**: Fixed bug where trigger function failed on indexes and other DDL
  - Error: "case not found / CASE statement is missing ELSE part"
  - Root cause: CASE statements only handled specific object types (table, sequence, view, function, type)
  - Solution: Added ELSE clauses to gracefully ignore unhandled object types (index, trigger, constraint, etc.)
  - Impact: Django migrations and other frameworks that create indexes now work correctly

## [1.0.0] - 2026-01-09

### Added
- **Role Membership Visibility**: `list-mappings` now displays "Granted To" column
  - Shows which users/roles have been granted membership in each target role
  - Displays "(none)" when no members exist
  - Provides complete visibility into schema access patterns
  - Helps administrators understand who can create objects in managed schemas

### Changed
- **Output Format**: Enhanced table layout with 6 columns instead of 4
  - Added "Granted To" column between "Target Role" and timestamps
  - Queries `pg_auth_members` to discover role memberships
  - Gracefully handles query failures with empty member lists

## [0.2.0] - 2026-01-09

### Breaking Changes
- **Removed Commands**: `add-mapping` and `remove-mapping` commands removed
  - Schema-to-role mappings are now **immutable** after initialization
  - Rationale: Avoiding complex ownership transfer logic and potential for inconsistent state
  - Migration: Use `init` to establish mappings; manual SQL required to change existing mappings
- **API Change**: `list-mappings` no longer accepts `--dbname` flag
  - Now scans all non-system databases automatically
  - Displays database name in output table

### Added
- **TLS/SSL Support**: Full encryption support matching PostgreSQL semantics
  - `--sslmode disable`: No encryption
  - `--sslmode prefer` (default): Try TLS, fallback to unencrypted if TLS fails
  - `--sslmode require`: Require TLS encryption (no certificate verification)
  - Environment variable: `PGSSLMODE`
  - Implementation uses rustls with custom certificate verifier
  - No verify-ca or verify-full modes (certificate validation not implemented)
- **Multi-Database Scanning**: `list-mappings` now queries all user databases
  - Automatically discovers non-system databases via `pg_database`
  - Output includes database name column
  - Summary shows total mappings across all databases
  - Gracefully handles connection failures and missing config tables
- **System Database Protection**: Blocks operations on system databases
  - PostgreSQL core: postgres, template0, template1
  - AWS RDS: rdsadmin
  - Azure: azure_maintenance
  - GCP Cloud SQL: cloudsqladmin
  - Applies to both `init` and `list-mappings` commands
- **Password Security**: Password values hidden in help output
  - `--password` flag uses `hide_env_values = true`
  - Environment variable name still shown, but value obscured
  - Prevents credential leakage in screenshots and documentation
- **Completion Reports**: All commands display summary report upon completion
  - Shows aggregated counts of actions (Created, Skipped, Updated)
  - Provides clear feedback about operations performed
- **Verbosity Levels**: Added `-v` and `-vv` flags for SQL visibility
  - `-v`: Shows SQL statements (excludes trigger function)
  - `-vv`: Shows all SQL including trigger function definition
- **Static Binary Support**: x86_64-unknown-linux-musl target
  - Fully static binary, no libc dependency
  - Portable across Linux distributions
  - Required build target per project standards
- **README Documentation**: Comprehensive usage documentation

### Changed
- **Config Table Location**: Schema-qualified as `public.schema_ownership_config`
  - Prevents ambiguity with custom `search_path` settings
  - Ensures consistent behavior regardless of session configuration
- **Report Output**: Removed "Removed" and "NotFound" action types
  - Only relevant action types retained: Created, Skipped, Updated

### Fixed
- `init` command properly falls back to `PGDATABASE` environment variable
- Clear error messages when required parameters missing
- **Graceful Handling of Uninitialized Databases**:
  - `list-mappings`: Shows friendly message when config table doesn't exist
  - Skips databases without schema_ownership_config during multi-database scan
  - All commands detect missing table (SQLSTATE 42P01) and provide guidance

## [0.1.0] - 2026-01-08

### Added

#### Core Functionality
- **CLI Framework**: Full-featured command-line interface with four main commands
  - `init`: Initialize database, schema, role, and automatic ownership transfer system
  - `add-mapping`: Add schema-to-role ownership mappings
  - `list-mappings`: Display all configured schema ownership mappings
  - `remove-mapping`: Remove schema-to-role ownership mappings

#### Database Management
- **Automatic Schema Ownership Transfer**: PostgreSQL event trigger system that automatically transfers ownership of newly created objects to configured roles
- **Idempotent Operations**: All database operations check for existing objects and skip gracefully
- **Per-Database Configuration**: Schema ownership configuration stored in each database separately (not globally)

#### Connection Management
- **PostgreSQL Standard Environment Variables Support**:
  - `PGHOST` (default: localhost)
  - `PGPORT` (default: 5432)
  - `PGUSER` (required)
  - `PGPASSWORD` (required)
  - `PGDATABASE` (optional, context-dependent)
- **CLI Flag Overrides**: Command-line flags take precedence over environment variables
- **Pure Rust Implementation**: No external C library dependencies (uses tokio-postgres with native protocol)

#### Schema Ownership Pattern Implementation
- **Database Creation**: Creates target database if it doesn't exist
- **Schema Creation**: Creates specified schema with proper ownership
- **Role Management**: Creates NOLOGIN roles for schema management
- **Comprehensive Permission Grants**:
  - `CONNECT` on database
  - `USAGE` and `CREATE` on schema
  - `ALL PRIVILEGES` on tables, sequences, and functions
  - Default privilege alterations for future objects
- **Event Trigger Installation**: Installs trigger function and event trigger for automatic ownership transfer
- **Configuration Table**: Creates `schema_ownership_config` table to store schema-to-role mappings

#### Event Trigger Features
- **Object Type Support**: Handles tables, sequences, views, materialized views, functions, and types
- **Smart Ownership Transfer**: Only transfers ownership if current owner differs from target role
- **Short-Circuit Logic**: Skips transfer if object already owned by target role
- **Security**: Runs with `SECURITY DEFINER` for proper privilege elevation

#### SQL Security
- **Identifier Quoting**: Proper PostgreSQL identifier quoting to prevent SQL injection
- **Parameterized Queries**: Uses prepared statements where applicable
- **Safe Template Rendering**: Careful escaping in SQL template generation

#### Error Handling
- **User-Friendly Error Messages**: Context-rich error reporting using anyhow
- **Connection Error Handling**: Clear messages for connection failures
- **Operation Failure Context**: Each database operation includes descriptive error context

### Technical Details

#### Dependencies
- `clap` v4.5 - Command-line argument parsing with derive and environment variable support
- `tokio` v1 - Async runtime with full features
- `tokio-postgres` v0.7 - PostgreSQL client with native protocol implementation
- `anyhow` v1.0 - Error handling and context
- `chrono` v0.4 - Timestamp handling for config table
- `postgres-types` v0.2 - PostgreSQL type support with chrono integration

#### Architecture
- **Modular Design**:
  - `src/cli.rs` - Command-line interface definitions
  - `src/db.rs` - Database connection management
  - `src/sql_templates.rs` - SQL template rendering and identifier quoting
  - `src/commands/` - Individual command implementations
  - `src/main.rs` - Application entry point and command dispatch

#### Commands

##### `init`
```bash
pg-app-role-manager init --database <DATABASE> --schema <SCHEMA> --role <ROLE>
```
Initializes the complete schema ownership pattern:
1. Creates database (if needed)
2. Creates schema (if needed)
3. Creates management role (if needed)
4. Configures schema ownership and permissions
5. Installs event trigger system
6. Adds initial schema-to-role mapping

##### `add-mapping`
```bash
pg-app-role-manager add-mapping --schema <SCHEMA> --role <ROLE>
```
Adds or updates a schema-to-role ownership mapping. Validates that both schema and role exist before creating the mapping.

##### `list-mappings`
```bash
pg-app-role-manager list-mappings
```
Displays all configured schema ownership mappings from the `schema_ownership_config` table.

##### `remove-mapping`
```bash
pg-app-role-manager remove-mapping --schema <SCHEMA>
```
Removes a schema-to-role ownership mapping. Reports the number of rows affected.

#### Global Connection Flags
All commands support:
- `--host <HOST>` - PostgreSQL host (env: `PGHOST`, default: localhost)
- `--port <PORT>` - PostgreSQL port (env: `PGPORT`, default: 5432)
- `--user <USER>` - PostgreSQL user (env: `PGUSER`, required)
- `--password <PASSWORD>` - PostgreSQL password (env: `PGPASSWORD`, required)
- `--dbname <DBNAME>` - Target database (env: `PGDATABASE`, context-dependent)

### Design Decisions

#### Out of Scope
- **User Grants**: Does NOT implement `GRANT role TO user` - administrators must handle this manually
- **Global Configuration**: Configuration is per-database, not stored in a global location
- **Dry-Run Mode**: No `--dry-run` flag in initial release
- **SSL/TLS Options**: No SSL connection configuration in initial release
- **Interactive Prompts**: No interactive password prompting
- **Automated Tests**: No unit or integration tests in initial release

#### Idempotency Strategy
- Database/schema/role creation: Check existence before creating
- Event trigger: Check `pg_event_trigger` before creating
- Config table: Uses `CREATE TABLE IF NOT EXISTS`
- Trigger function: Uses `CREATE OR REPLACE FUNCTION`
- Initial mapping: Uses `ON CONFLICT DO UPDATE`

### Security Considerations
- Passwords are passed via command-line flags or environment variables
- SQL injection prevention through identifier quoting and parameterized queries
- Event trigger function runs with `SECURITY DEFINER` to enable ownership transfers
- No privilege escalation beyond what's necessary for schema ownership management

### Known Limitations
- Requires PostgreSQL superuser or role with appropriate privileges to create databases, roles, and event triggers
- Event trigger only fires on DDL commands (not for objects created via dumps/restores)
- Password handling via CLI flags may expose credentials in process lists (use environment variables in production)

[unreleased]: https://github.com/yourusername/pg-app-role-manager/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/yourusername/pg-app-role-manager/compare/v0.2.0...v1.0.0
[0.2.0]: https://github.com/yourusername/pg-app-role-manager/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/yourusername/pg-app-role-manager/releases/tag/v0.1.0
