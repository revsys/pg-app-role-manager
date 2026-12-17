-- Reference implementation of the pattern that `pg-app-role-manager init` applies.
--
-- Example values:  database = foundation, schema = app,
--                  role = foundation_manager, read-only role = app_ro
--
-- Statement order mirrors src/commands/init.rs. Run as an admin user
-- (superuser is required for the event trigger).

-- ── Database ────────────────────────────────────────────────────────────────

CREATE DATABASE foundation;

\c foundation

-- ── Schema and search_path ──────────────────────────────────────────────────

CREATE SCHEMA app;

-- New connections create unqualified objects in the managed schema.
ALTER DATABASE foundation SET search_path TO app;

-- ── Roles ───────────────────────────────────────────────────────────────────
-- Roles are cluster-wide: the read-only role name must not collide with one
-- used by another database that has a schema of the same name.

CREATE ROLE foundation_manager NOLOGIN;
CREATE ROLE app_ro NOLOGIN;

-- ── Read-only role: existing objects ────────────────────────────────────────

GRANT CONNECT ON DATABASE foundation TO app_ro;
GRANT USAGE ON SCHEMA app TO app_ro;
GRANT SELECT ON ALL TABLES IN SCHEMA app TO app_ro;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA app TO app_ro;

-- ── Read-only role: default privileges ──────────────────────────────────────
-- Default privileges are keyed on the role that CREATES an object, so they are
-- registered twice: once for the app role (via SET ROLE, which needs no
-- superuser and works on RDS / Cloud SQL) and once for the admin user.
-- Objects created by any other role (e.g. a login user that is a member of
-- foundation_manager) are covered by the event trigger below.

-- Membership lets SET ROLE work, and lets the trigger run ALTER ... OWNER TO.
GRANT foundation_manager TO CURRENT_USER;

SET ROLE foundation_manager;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT SELECT ON TABLES TO app_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT SELECT ON SEQUENCES TO app_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT EXECUTE ON FUNCTIONS TO app_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT USAGE ON TYPES TO app_ro;
RESET ROLE;

ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT SELECT ON TABLES TO app_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT SELECT ON SEQUENCES TO app_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT EXECUTE ON FUNCTIONS TO app_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT USAGE ON TYPES TO app_ro;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA app TO app_ro;

-- ── App role: ownership and privileges ──────────────────────────────────────

GRANT CONNECT ON DATABASE foundation TO foundation_manager;

ALTER SCHEMA app OWNER TO foundation_manager;
GRANT USAGE ON SCHEMA app TO foundation_manager;
GRANT CREATE ON SCHEMA app TO foundation_manager;

GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA app TO foundation_manager;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA app TO foundation_manager;
GRANT ALL PRIVILEGES ON ALL FUNCTIONS IN SCHEMA app TO foundation_manager;

ALTER DEFAULT PRIVILEGES IN SCHEMA app
    GRANT ALL PRIVILEGES ON TABLES TO foundation_manager;
ALTER DEFAULT PRIVILEGES IN SCHEMA app
    GRANT ALL PRIVILEGES ON SEQUENCES TO foundation_manager;
ALTER DEFAULT PRIVILEGES IN SCHEMA app
    GRANT ALL PRIVILEGES ON FUNCTIONS TO foundation_manager;

-- ── Configuration table ─────────────────────────────────────────────────────
-- One per database, in public. One row per managed schema.

CREATE TABLE IF NOT EXISTS public.schema_ownership_config (
    schema_name name PRIMARY KEY,
    target_role name NOT NULL,
    readonly_role name,
    created_at timestamptz DEFAULT now(),
    updated_at timestamptz DEFAULT now()
);

-- Upgrade for config tables created before readonly_role existed.
ALTER TABLE public.schema_ownership_config ADD COLUMN IF NOT EXISTS readonly_role name;

-- ── Event trigger function ──────────────────────────────────────────────────
-- For every object created or altered in a configured schema:
--   1. transfer ownership to target_role (if not already owned by it)
--   2. grant readonly_role SELECT / EXECUTE / USAGE
-- Schema-qualified and with a pinned search_path: once the database
-- search_path points at the app schema, an unqualified CREATE would land there.

CREATE OR REPLACE FUNCTION public.auto_transfer_schema_ownership()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    obj record;
    target_role_name name;
    target_role_oid oid;
    ro_role_name name;
    current_owner_oid oid;
BEGIN
    FOR obj IN SELECT * FROM pg_event_trigger_ddl_commands()
    LOOP
        SELECT target_role, readonly_role INTO target_role_name, ro_role_name
        FROM public.schema_ownership_config
        WHERE schema_name = obj.schema_name;

        IF target_role_name IS NOT NULL THEN
            SELECT oid INTO target_role_oid
            FROM pg_roles
            WHERE rolname = target_role_name;

            IF target_role_oid IS NULL THEN
                CONTINUE;
            END IF;

            current_owner_oid := NULL;

            CASE obj.object_type
                WHEN 'table', 'sequence', 'view', 'materialized view' THEN
                    SELECT relowner INTO current_owner_oid
                    FROM pg_class
                    WHERE oid = obj.objid;

                WHEN 'function' THEN
                    SELECT proowner INTO current_owner_oid
                    FROM pg_proc
                    WHERE oid = obj.objid;

                WHEN 'type' THEN
                    SELECT typowner INTO current_owner_oid
                    FROM pg_type
                    WHERE oid = obj.objid;

                ELSE
                    -- Ignore other object types (index, trigger, etc.)
                    NULL;
            END CASE;

            IF current_owner_oid IS NOT NULL AND current_owner_oid != target_role_oid THEN
                CASE obj.object_type
                    WHEN 'table' THEN
                        EXECUTE format('ALTER TABLE %s OWNER TO %I',
                                     obj.object_identity, target_role_name);
                    WHEN 'sequence' THEN
                        -- Skip sequences owned by table columns (created by SERIAL/BIGSERIAL/IDENTITY)
                        -- ALTER TABLE automatically transfers ownership of dependent sequences
                        -- deptype 'a' = auto, 'i' = internal (both indicate column ownership)
                        IF NOT EXISTS (
                            SELECT 1 FROM pg_depend
                            WHERE objid = obj.objid
                              AND deptype IN ('a', 'i')
                              AND classid = 'pg_class'::regclass
                              AND refclassid = 'pg_class'::regclass
                        ) THEN
                            EXECUTE format('ALTER SEQUENCE %s OWNER TO %I',
                                         obj.object_identity, target_role_name);
                        END IF;
                    WHEN 'view' THEN
                        EXECUTE format('ALTER VIEW %s OWNER TO %I',
                                     obj.object_identity, target_role_name);
                    WHEN 'materialized view' THEN
                        EXECUTE format('ALTER MATERIALIZED VIEW %s OWNER TO %I',
                                     obj.object_identity, target_role_name);
                    WHEN 'function' THEN
                        EXECUTE format('ALTER FUNCTION %s OWNER TO %I',
                                     obj.object_identity, target_role_name);
                    WHEN 'type' THEN
                        EXECUTE format('ALTER TYPE %s OWNER TO %I',
                                     obj.object_identity, target_role_name);
                    ELSE
                        -- Ignore other object types (index, trigger, etc.)
                        NULL;
                END CASE;
            END IF;

            -- Grant the read-only role access. Default privileges cannot do this:
            -- they are keyed on the role that *creates* the object (often a login
            -- user that is a member of the target role), not on the eventual owner.
            IF ro_role_name IS NOT NULL
               AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = ro_role_name) THEN
                CASE obj.object_type
                    WHEN 'table', 'view', 'materialized view' THEN
                        EXECUTE format('GRANT SELECT ON TABLE %s TO %I',
                                     obj.object_identity, ro_role_name);
                    WHEN 'sequence' THEN
                        EXECUTE format('GRANT SELECT ON SEQUENCE %s TO %I',
                                     obj.object_identity, ro_role_name);
                    WHEN 'function' THEN
                        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %I',
                                     obj.object_identity, ro_role_name);
                    WHEN 'type' THEN
                        EXECUTE format('GRANT USAGE ON TYPE %s TO %I',
                                     obj.object_identity, ro_role_name);
                    ELSE
                        NULL;
                END CASE;
            END IF;
        END IF;
    END LOOP;
END;
$$;

-- Fires after every DDL command in this database.
CREATE EVENT TRIGGER auto_transfer_schema_ownership_trigger
ON ddl_command_end
EXECUTE FUNCTION public.auto_transfer_schema_ownership();

-- ── Mapping ─────────────────────────────────────────────────────────────────
-- target_role is immutable once set. readonly_role is filled in only when it
-- is NULL (rows created before the column existed).

INSERT INTO public.schema_ownership_config (schema_name, target_role, readonly_role)
VALUES ('app', 'foundation_manager', 'app_ro')
ON CONFLICT (schema_name) DO UPDATE
    SET readonly_role = EXCLUDED.readonly_role, updated_at = now()
    WHERE schema_ownership_config.readonly_role IS NULL;

-- ── Manual step (not performed by the tool) ─────────────────────────────────
-- Grant the app role to the login users that run migrations / own the app:
--   GRANT foundation_manager TO <login_user>;
-- Grant the read-only role to reporting / read-only logins:
--   GRANT app_ro TO <login_user>;
