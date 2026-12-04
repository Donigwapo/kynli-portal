BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- ============================================================
-- Phase 1B.2: tenant_service_assignments foundation
-- Additive-only migration. No backfill. No runtime behavior changes.
-- ============================================================

-- ------------------------------------------------------------
-- 0) Preconditions: required parent tables/columns/keys/roles
-- ------------------------------------------------------------
DO $$
DECLARE
  v_slug_data_type text;
  v_slug_is_nullable text;
  v_users_id_data_type text;
  v_users_id_nullable text;
  v_has_tenants_slug_unique boolean;
  v_has_users_id_pk boolean;
  v_has_service_role boolean;
  v_service_role_bypassrls boolean;
BEGIN
  IF to_regclass('public.portal_tenants') IS NULL THEN
    RAISE EXCEPTION 'Missing required table: public.portal_tenants';
  END IF;

  IF to_regclass('public.portal_users') IS NULL THEN
    RAISE EXCEPTION 'Missing required table: public.portal_users';
  END IF;

  SELECT data_type, is_nullable
    INTO v_slug_data_type, v_slug_is_nullable
  FROM information_schema.columns
  WHERE table_schema='public'
    AND table_name='portal_tenants'
    AND column_name='slug';

  IF v_slug_data_type IS NULL THEN
    RAISE EXCEPTION 'Missing required column: public.portal_tenants.slug';
  END IF;

  IF v_slug_data_type <> 'text' THEN
    RAISE EXCEPTION 'Incompatible type for portal_tenants.slug. Expected text, got %', v_slug_data_type;
  END IF;

  IF v_slug_is_nullable <> 'NO' THEN
    RAISE EXCEPTION 'portal_tenants.slug must be NOT NULL';
  END IF;

  SELECT data_type, is_nullable
    INTO v_users_id_data_type, v_users_id_nullable
  FROM information_schema.columns
  WHERE table_schema='public'
    AND table_name='portal_users'
    AND column_name='id';

  IF v_users_id_data_type IS NULL THEN
    RAISE EXCEPTION 'Missing required column: public.portal_users.id';
  END IF;

  IF v_users_id_data_type <> 'bigint' THEN
    RAISE EXCEPTION 'Incompatible type for portal_users.id. Expected bigint, got %', v_users_id_data_type;
  END IF;

  IF v_users_id_nullable <> 'NO' THEN
    RAISE EXCEPTION 'portal_users.id must be NOT NULL';
  END IF;

  -- portal_tenants.slug must be uniquely constrained
  SELECT EXISTS (
    SELECT 1
    FROM pg_constraint c
    JOIN pg_class t ON t.oid = c.conrelid
    JOIN pg_namespace n ON n.oid = t.relnamespace
    JOIN unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
    JOIN pg_attribute a ON a.attrelid=t.oid AND a.attnum=k.attnum
    WHERE n.nspname='public'
      AND t.relname='portal_tenants'
      AND c.contype IN ('u','p')
    GROUP BY c.oid
    HAVING count(*)=1
       AND bool_and(a.attname='slug')
  ) INTO v_has_tenants_slug_unique;

  IF NOT v_has_tenants_slug_unique THEN
    RAISE EXCEPTION 'portal_tenants.slug must be uniquely constrained (UNIQUE or PK)';
  END IF;

  -- portal_users.id must be a single-column PK
  SELECT EXISTS (
    SELECT 1
    FROM pg_constraint c
    JOIN pg_class t ON t.oid = c.conrelid
    JOIN pg_namespace n ON n.oid = t.relnamespace
    JOIN unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
    JOIN pg_attribute a ON a.attrelid=t.oid AND a.attnum=k.attnum
    WHERE n.nspname='public'
      AND t.relname='portal_users'
      AND c.contype='p'
    GROUP BY c.oid
    HAVING count(*)=1
       AND bool_and(a.attname='id')
  ) INTO v_has_users_id_pk;

  IF NOT v_has_users_id_pk THEN
    RAISE EXCEPTION 'portal_users.id must be a single-column primary key';
  END IF;

  -- service_role must exist and bypass RLS
  SELECT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='service_role'),
         COALESCE((SELECT rolbypassrls FROM pg_roles WHERE rolname='service_role'), false)
    INTO v_has_service_role, v_service_role_bypassrls;

  IF NOT v_has_service_role THEN
    RAISE EXCEPTION 'Missing required role: service_role';
  END IF;

  IF NOT v_service_role_bypassrls THEN
    RAISE EXCEPTION 'service_role must have BYPASSRLS=true';
  END IF;
END
$$;

-- ------------------------------------------------------------
-- 1) Collision checks (fail fast)
-- ------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.tenant_service_assignments') IS NOT NULL THEN
    RAISE EXCEPTION 'public.tenant_service_assignments already exists';
  END IF;

  IF to_regclass('public.tenant_service_assignments_id_seq') IS NOT NULL THEN
    RAISE EXCEPTION 'public.tenant_service_assignments_id_seq already exists';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname='public'
      AND p.proname='set_tenant_service_assignments_updated_at'
      AND pg_get_function_identity_arguments(p.oid) = ''
  ) THEN
    RAISE EXCEPTION 'public.set_tenant_service_assignments_updated_at() already exists';
  END IF;

  IF to_regclass('public.idx_tsa_service_status_tenant') IS NOT NULL THEN
    RAISE EXCEPTION 'Index name conflict: public.idx_tsa_service_status_tenant';
  END IF;

  -- Also guard against collisions on auto/generated index object names
  IF to_regclass('public.tenant_service_assignments_pkey') IS NOT NULL THEN
    RAISE EXCEPTION 'Object name conflict: public.tenant_service_assignments_pkey';
  END IF;

  IF to_regclass('public.uq_tsa_tenant_service') IS NOT NULL THEN
    RAISE EXCEPTION 'Object name conflict: public.uq_tsa_tenant_service';
  END IF;
END
$$;

-- ------------------------------------------------------------
-- 2) Create table
-- ------------------------------------------------------------
CREATE TABLE public.tenant_service_assignments (
  id BIGSERIAL PRIMARY KEY,

  tenant_slug TEXT NOT NULL,
  service_type TEXT NOT NULL,
  service_status TEXT NOT NULL, -- explicit required value (no default)

  started_at TIMESTAMPTZ NULL,
  ended_at TIMESTAMPTZ NULL,

  created_by_user_id BIGINT NULL,
  updated_by_user_id BIGINT NULL,

  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_tsa_tenant_service
    UNIQUE (tenant_slug, service_type),

  CONSTRAINT chk_tsa_service_type
    CHECK (service_type IN ('monthly', 'tax')),

  CONSTRAINT chk_tsa_service_status
    CHECK (service_status IN ('active', 'inactive', 'churned')),

  CONSTRAINT chk_tsa_dates
    CHECK (
      ended_at IS NULL
      OR started_at IS NULL
      OR ended_at >= started_at
    ),

  CONSTRAINT fk_tsa_tenant_slug
    FOREIGN KEY (tenant_slug)
    REFERENCES public.portal_tenants(slug)
    ON DELETE RESTRICT,

  CONSTRAINT fk_tsa_created_by
    FOREIGN KEY (created_by_user_id)
    REFERENCES public.portal_users(id)
    ON DELETE SET NULL,

  CONSTRAINT fk_tsa_updated_by
    FOREIGN KEY (updated_by_user_id)
    REFERENCES public.portal_users(id)
    ON DELETE SET NULL
);

-- ------------------------------------------------------------
-- 3) Indexes
-- ------------------------------------------------------------
CREATE INDEX idx_tsa_service_status_tenant
  ON public.tenant_service_assignments(service_type, service_status, tenant_slug);

-- ------------------------------------------------------------
-- 4) updated_at trigger function and trigger
-- ------------------------------------------------------------
CREATE FUNCTION public.set_tenant_service_assignments_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_tenant_service_assignments_updated_at
BEFORE UPDATE ON public.tenant_service_assignments
FOR EACH ROW
EXECUTE FUNCTION public.set_tenant_service_assignments_updated_at();

-- Restrict direct trigger-function execution
REVOKE ALL ON FUNCTION public.set_tenant_service_assignments_updated_at() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_tenant_service_assignments_updated_at() FROM anon;
REVOKE ALL ON FUNCTION public.set_tenant_service_assignments_updated_at() FROM authenticated;
REVOKE ALL ON FUNCTION public.set_tenant_service_assignments_updated_at() FROM service_role;

-- ------------------------------------------------------------
-- 5) Security hardening: RLS + ACL restrictions
-- ------------------------------------------------------------
ALTER TABLE public.tenant_service_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tenant_service_assignments FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.tenant_service_assignments FROM PUBLIC;
REVOKE ALL ON TABLE public.tenant_service_assignments FROM anon;
REVOKE ALL ON TABLE public.tenant_service_assignments FROM authenticated;
REVOKE ALL ON TABLE public.tenant_service_assignments FROM service_role;

-- Minimal service_role operations for server-side procedures
GRANT SELECT, INSERT, UPDATE
  ON TABLE public.tenant_service_assignments
  TO service_role;

REVOKE ALL ON SEQUENCE public.tenant_service_assignments_id_seq FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.tenant_service_assignments_id_seq FROM anon;
REVOKE ALL ON SEQUENCE public.tenant_service_assignments_id_seq FROM authenticated;
REVOKE ALL ON SEQUENCE public.tenant_service_assignments_id_seq FROM service_role;

-- Least privilege for nextval()
GRANT USAGE
  ON SEQUENCE public.tenant_service_assignments_id_seq
  TO service_role;

-- ------------------------------------------------------------
-- 6) In-transaction effective security assertions
-- ------------------------------------------------------------
DO $$
DECLARE
  v_server_version_num integer := current_setting('server_version_num')::integer;
BEGIN
  -- RLS and FORCE RLS must both be active
  IF NOT EXISTS (
    SELECT 1
    FROM pg_class c
    JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public'
      AND c.relname='tenant_service_assignments'
      AND c.relrowsecurity = true
      AND c.relforcerowsecurity = true
  ) THEN
    RAISE EXCEPTION 'RLS/FORCE RLS not enabled on tenant_service_assignments';
  END IF;

  -- No policies should exist in this phase
  IF EXISTS (
    SELECT 1
    FROM pg_policy p
    JOIN pg_class c ON c.oid = p.polrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname='public'
      AND c.relname='tenant_service_assignments'
  ) THEN
    RAISE EXCEPTION 'Unexpected RLS policies found on tenant_service_assignments';
  END IF;

  -- Table-level effective privileges: anon/authenticated must have none
  IF has_table_privilege('anon', 'public.tenant_service_assignments', 'SELECT')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'INSERT')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'UPDATE')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'DELETE')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'TRUNCATE')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'REFERENCES')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'TRIGGER') THEN
    RAISE EXCEPTION 'anon has unexpected table privileges on tenant_service_assignments';
  END IF;

  IF has_table_privilege('authenticated', 'public.tenant_service_assignments', 'SELECT')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'INSERT')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'DELETE')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'TRUNCATE')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'REFERENCES')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'TRIGGER') THEN
    RAISE EXCEPTION 'authenticated has unexpected table privileges on tenant_service_assignments';
  END IF;

  -- PostgreSQL 17+: MAINTAIN privilege check
  IF v_server_version_num >= 170000 THEN
    IF has_table_privilege('anon', 'public.tenant_service_assignments', 'MAINTAIN') THEN
      RAISE EXCEPTION 'anon has unexpected MAINTAIN privilege';
    END IF;

    IF has_table_privilege('authenticated', 'public.tenant_service_assignments', 'MAINTAIN') THEN
      RAISE EXCEPTION 'authenticated has unexpected MAINTAIN privilege';
    END IF;

    IF has_table_privilege('service_role', 'public.tenant_service_assignments', 'MAINTAIN') THEN
      RAISE EXCEPTION 'service_role has unexpected MAINTAIN privilege';
    END IF;
  END IF;

  -- service_role must have only expected table privileges
  IF NOT has_table_privilege('service_role', 'public.tenant_service_assignments', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.tenant_service_assignments', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.tenant_service_assignments', 'UPDATE') THEN
    RAISE EXCEPTION 'service_role missing required table privileges on tenant_service_assignments';
  END IF;

  IF has_table_privilege('service_role', 'public.tenant_service_assignments', 'DELETE')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'TRUNCATE')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'REFERENCES')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'TRIGGER') THEN
    RAISE EXCEPTION 'service_role has unexpected elevated table privileges on tenant_service_assignments';
  END IF;

  -- No grant options
  IF has_table_privilege('anon', 'public.tenant_service_assignments', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.tenant_service_assignments', 'TRIGGER WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'anon has unexpected grant option on tenant_service_assignments';
  END IF;

  IF has_table_privilege('authenticated', 'public.tenant_service_assignments', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.tenant_service_assignments', 'TRIGGER WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'authenticated has unexpected grant option on tenant_service_assignments';
  END IF;

  IF has_table_privilege('service_role', 'public.tenant_service_assignments', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.tenant_service_assignments', 'TRIGGER WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role has unexpected grant option on tenant_service_assignments';
  END IF;

  -- Column-level effective privileges: anon/authenticated must have none
  IF has_any_column_privilege('anon', 'public.tenant_service_assignments', 'SELECT')
     OR has_any_column_privilege('anon', 'public.tenant_service_assignments', 'INSERT')
     OR has_any_column_privilege('anon', 'public.tenant_service_assignments', 'UPDATE')
     OR has_any_column_privilege('anon', 'public.tenant_service_assignments', 'REFERENCES') THEN
    RAISE EXCEPTION 'anon has unexpected column privileges on tenant_service_assignments';
  END IF;

  IF has_any_column_privilege('authenticated', 'public.tenant_service_assignments', 'SELECT')
     OR has_any_column_privilege('authenticated', 'public.tenant_service_assignments', 'INSERT')
     OR has_any_column_privilege('authenticated', 'public.tenant_service_assignments', 'UPDATE')
     OR has_any_column_privilege('authenticated', 'public.tenant_service_assignments', 'REFERENCES') THEN
    RAISE EXCEPTION 'authenticated has unexpected column privileges on tenant_service_assignments';
  END IF;

  -- service_role expected column-level operations and no REFERENCES grant
  IF NOT has_any_column_privilege('service_role', 'public.tenant_service_assignments', 'SELECT')
     OR NOT has_any_column_privilege('service_role', 'public.tenant_service_assignments', 'INSERT')
     OR NOT has_any_column_privilege('service_role', 'public.tenant_service_assignments', 'UPDATE') THEN
    RAISE EXCEPTION 'service_role missing expected column privileges on tenant_service_assignments';
  END IF;

  IF has_any_column_privilege('service_role', 'public.tenant_service_assignments', 'REFERENCES') THEN
    RAISE EXCEPTION 'service_role has unexpected REFERENCES column privilege on tenant_service_assignments';
  END IF;

  -- Sequence effective privileges
  IF has_sequence_privilege('anon', 'public.tenant_service_assignments_id_seq', 'USAGE')
     OR has_sequence_privilege('anon', 'public.tenant_service_assignments_id_seq', 'SELECT')
     OR has_sequence_privilege('anon', 'public.tenant_service_assignments_id_seq', 'UPDATE') THEN
    RAISE EXCEPTION 'anon has unexpected sequence privileges';
  END IF;

  IF has_sequence_privilege('authenticated', 'public.tenant_service_assignments_id_seq', 'USAGE')
     OR has_sequence_privilege('authenticated', 'public.tenant_service_assignments_id_seq', 'SELECT')
     OR has_sequence_privilege('authenticated', 'public.tenant_service_assignments_id_seq', 'UPDATE') THEN
    RAISE EXCEPTION 'authenticated has unexpected sequence privileges';
  END IF;

  IF NOT has_sequence_privilege('service_role', 'public.tenant_service_assignments_id_seq', 'USAGE') THEN
    RAISE EXCEPTION 'service_role missing required sequence USAGE privilege';
  END IF;

  IF has_sequence_privilege('service_role', 'public.tenant_service_assignments_id_seq', 'SELECT')
     OR has_sequence_privilege('service_role', 'public.tenant_service_assignments_id_seq', 'UPDATE') THEN
    RAISE EXCEPTION 'service_role has unexpected sequence privileges (SELECT/UPDATE)';
  END IF;

  -- No sequence grant options should exist
  IF has_sequence_privilege('anon', 'public.tenant_service_assignments_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.tenant_service_assignments_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.tenant_service_assignments_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'anon has unexpected sequence grant options';
  END IF;

  IF has_sequence_privilege('authenticated', 'public.tenant_service_assignments_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.tenant_service_assignments_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.tenant_service_assignments_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'authenticated has unexpected sequence grant options';
  END IF;

  IF has_sequence_privilege('service_role', 'public.tenant_service_assignments_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.tenant_service_assignments_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.tenant_service_assignments_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role has unexpected sequence grant options';
  END IF;

  -- Trigger function should not be directly executable by app roles/public
  IF has_function_privilege('anon', 'public.set_tenant_service_assignments_updated_at()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.set_tenant_service_assignments_updated_at()', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.set_tenant_service_assignments_updated_at()', 'EXECUTE')
     OR has_function_privilege('public', 'public.set_tenant_service_assignments_updated_at()', 'EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected direct EXECUTE privilege on trigger function';
  END IF;
END
$$;

COMMIT;
