BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- ============================================================
-- Phase 1B.3: client_service_access foundation
-- Additive-only migration. No backfill. No runtime behavior changes.
-- ============================================================

-- ------------------------------------------------------------
-- 0) Preconditions
-- ------------------------------------------------------------
DO $$
DECLARE
  v_has_service_role boolean;
  v_service_role_bypassrls boolean;

  v_users_id_type text;
  v_users_id_nullable text;
  v_users_id_pk boolean;

  v_tsa_slug_type text;
  v_tsa_slug_nullable text;
  v_tsa_service_type_type text;
  v_tsa_service_type_nullable text;
  v_tsa_has_unique_nondeferrable boolean;
BEGIN
  IF to_regclass('public.portal_users') IS NULL THEN
    RAISE EXCEPTION 'Missing required table: public.portal_users';
  END IF;

  IF to_regclass('public.tenant_service_assignments') IS NULL THEN
    RAISE EXCEPTION 'Missing required table: public.tenant_service_assignments';
  END IF;

  -- portal_users.id compatibility
  SELECT data_type, is_nullable
    INTO v_users_id_type, v_users_id_nullable
  FROM information_schema.columns
  WHERE table_schema='public'
    AND table_name='portal_users'
    AND column_name='id';

  IF v_users_id_type IS NULL OR v_users_id_type <> 'bigint' THEN
    RAISE EXCEPTION 'portal_users.id must exist as bigint';
  END IF;

  IF v_users_id_nullable <> 'NO' THEN
    RAISE EXCEPTION 'portal_users.id must be NOT NULL';
  END IF;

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
  ) INTO v_users_id_pk;

  IF NOT v_users_id_pk THEN
    RAISE EXCEPTION 'portal_users.id must be a single-column primary key';
  END IF;

  -- tenant_service_assignments key compatibility
  SELECT data_type, is_nullable
    INTO v_tsa_slug_type, v_tsa_slug_nullable
  FROM information_schema.columns
  WHERE table_schema='public'
    AND table_name='tenant_service_assignments'
    AND column_name='tenant_slug';

  SELECT data_type, is_nullable
    INTO v_tsa_service_type_type, v_tsa_service_type_nullable
  FROM information_schema.columns
  WHERE table_schema='public'
    AND table_name='tenant_service_assignments'
    AND column_name='service_type';

  IF v_tsa_slug_type IS NULL OR v_tsa_slug_type <> 'text' THEN
    RAISE EXCEPTION 'tenant_service_assignments.tenant_slug must exist as text';
  END IF;

  IF v_tsa_slug_nullable <> 'NO' THEN
    RAISE EXCEPTION 'tenant_service_assignments.tenant_slug must be NOT NULL';
  END IF;

  IF v_tsa_service_type_type IS NULL OR v_tsa_service_type_type <> 'text' THEN
    RAISE EXCEPTION 'tenant_service_assignments.service_type must exist as text';
  END IF;

  IF v_tsa_service_type_nullable <> 'NO' THEN
    RAISE EXCEPTION 'tenant_service_assignments.service_type must be NOT NULL';
  END IF;

  -- Ensure parent UNIQUE(tenant_slug, service_type) exists and is NOT DEFERRABLE
  SELECT EXISTS (
    SELECT 1
    FROM pg_constraint c
    JOIN pg_class t ON t.oid = c.conrelid
    JOIN pg_namespace n ON n.oid = t.relnamespace
    JOIN unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
    JOIN pg_attribute a ON a.attrelid=t.oid AND a.attnum=k.attnum
    WHERE n.nspname='public'
      AND t.relname='tenant_service_assignments'
      AND c.contype='u'
      AND c.condeferrable = false
    GROUP BY c.oid
    HAVING array_agg(a.attname::text ORDER BY k.ord) = ARRAY['tenant_slug','service_type']::text[]
  ) INTO v_tsa_has_unique_nondeferrable;

  IF NOT v_tsa_has_unique_nondeferrable THEN
    RAISE EXCEPTION 'tenant_service_assignments must have non-deferrable UNIQUE (tenant_slug, service_type)';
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
  IF to_regclass('public.client_service_access') IS NOT NULL THEN
    RAISE EXCEPTION 'public.client_service_access already exists';
  END IF;

  IF to_regclass('public.client_service_access_id_seq') IS NOT NULL THEN
    RAISE EXCEPTION 'public.client_service_access_id_seq already exists';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname='public'
      AND p.proname='set_client_service_access_updated_at'
      AND pg_get_function_identity_arguments(p.oid) = ''
  ) THEN
    RAISE EXCEPTION 'public.set_client_service_access_updated_at() already exists';
  END IF;

  IF to_regclass('public.idx_csa_service_status_tenant_user') IS NOT NULL THEN
    RAISE EXCEPTION 'Index name conflict: public.idx_csa_service_status_tenant_user';
  END IF;

  IF to_regclass('public.idx_csa_user_service_status_tenant') IS NOT NULL THEN
    RAISE EXCEPTION 'Index name conflict: public.idx_csa_user_service_status_tenant';
  END IF;

  IF to_regclass('public.idx_csa_tenant_service_lookup') IS NOT NULL THEN
    RAISE EXCEPTION 'Index name conflict: public.idx_csa_tenant_service_lookup';
  END IF;

  IF to_regclass('public.client_service_access_pkey') IS NOT NULL THEN
    RAISE EXCEPTION 'Object name conflict: public.client_service_access_pkey';
  END IF;

  IF to_regclass('public.uq_csa_user_tenant_service') IS NOT NULL THEN
    RAISE EXCEPTION 'Object name conflict: public.uq_csa_user_tenant_service';
  END IF;
END
$$;

-- ------------------------------------------------------------
-- 2) Create table
-- ------------------------------------------------------------
CREATE TABLE public.client_service_access (
  id BIGSERIAL PRIMARY KEY,

  portal_user_id BIGINT NOT NULL,
  tenant_slug TEXT NOT NULL,
  service_type TEXT NOT NULL,

  access_status TEXT NOT NULL,
  access_grant_source TEXT NOT NULL,

  granted_at TIMESTAMPTZ NULL,
  revoked_at TIMESTAMPTZ NULL,

  granted_by_user_id BIGINT NULL,
  revoked_by_user_id BIGINT NULL,

  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_csa_user_tenant_service
    UNIQUE (portal_user_id, tenant_slug, service_type),

  CONSTRAINT chk_csa_service_type
    CHECK (service_type IN ('monthly', 'tax')),

  CONSTRAINT chk_csa_access_status
    CHECK (access_status IN ('pending_setup', 'granted', 'revoked')),

  CONSTRAINT chk_csa_access_grant_source
    CHECK (access_grant_source IN ('legacy', 'admin_granted', 'invite_sent', 'invite_accepted')),

  -- State/timestamp integrity
  CONSTRAINT chk_csa_status_timestamps
    CHECK (
      (access_status = 'pending_setup' AND granted_at IS NULL AND revoked_at IS NULL)
      OR
      (access_status = 'granted' AND granted_at IS NOT NULL AND revoked_at IS NULL)
      OR
      (access_status = 'revoked' AND revoked_at IS NOT NULL)
    ),

  -- Explicitly prevent invite_sent from granting access
  CONSTRAINT chk_csa_invite_sent_never_granted
    CHECK (NOT (access_grant_source = 'invite_sent' AND access_status = 'granted')),

  -- Legacy source is only valid for monthly migration semantics
  CONSTRAINT chk_csa_legacy_monthly_only
    CHECK (NOT (access_grant_source = 'legacy' AND service_type <> 'monthly')),

  -- If both timestamps exist, revocation cannot predate grant
  CONSTRAINT chk_csa_revoked_not_before_granted
    CHECK (granted_at IS NULL OR revoked_at IS NULL OR revoked_at >= granted_at),

  -- Actor/timestamp consistency (allow null actors due to ON DELETE SET NULL)
  CONSTRAINT chk_csa_actor_timestamp_consistency
    CHECK (
      (granted_by_user_id IS NULL OR granted_at IS NOT NULL)
      AND
      (revoked_by_user_id IS NULL OR revoked_at IS NOT NULL)
    ),

  CONSTRAINT fk_csa_portal_user
    FOREIGN KEY (portal_user_id)
    REFERENCES public.portal_users(id)
    ON DELETE RESTRICT,

  CONSTRAINT fk_csa_tenant_service
    FOREIGN KEY (tenant_slug, service_type)
    REFERENCES public.tenant_service_assignments(tenant_slug, service_type)
    ON DELETE RESTRICT,

  CONSTRAINT fk_csa_granted_by_user
    FOREIGN KEY (granted_by_user_id)
    REFERENCES public.portal_users(id)
    ON DELETE SET NULL,

  CONSTRAINT fk_csa_revoked_by_user
    FOREIGN KEY (revoked_by_user_id)
    REFERENCES public.portal_users(id)
    ON DELETE SET NULL
);

-- ------------------------------------------------------------
-- 3) Indexes
-- ------------------------------------------------------------
-- Tenant/service-centric lookup for admin list and FK-adjacent checks
CREATE INDEX idx_csa_tenant_service_lookup
  ON public.client_service_access(tenant_slug, service_type, access_status, portal_user_id);

-- User-centric lookup for service resolution and scope checks
CREATE INDEX idx_csa_user_service_status_tenant
  ON public.client_service_access(portal_user_id, service_type, access_status, tenant_slug);

-- Service-centric listing and segmentation
CREATE INDEX idx_csa_service_status_tenant_user
  ON public.client_service_access(service_type, access_status, tenant_slug, portal_user_id);

-- ------------------------------------------------------------
-- 4) updated_at trigger function and trigger
-- ------------------------------------------------------------
CREATE FUNCTION public.set_client_service_access_updated_at()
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

CREATE TRIGGER trg_client_service_access_updated_at
BEFORE UPDATE ON public.client_service_access
FOR EACH ROW
EXECUTE FUNCTION public.set_client_service_access_updated_at();

REVOKE ALL ON FUNCTION public.set_client_service_access_updated_at() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_client_service_access_updated_at() FROM anon;
REVOKE ALL ON FUNCTION public.set_client_service_access_updated_at() FROM authenticated;
REVOKE ALL ON FUNCTION public.set_client_service_access_updated_at() FROM service_role;

-- ------------------------------------------------------------
-- 5) Security hardening
-- ------------------------------------------------------------
ALTER TABLE public.client_service_access ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.client_service_access FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.client_service_access FROM PUBLIC;
REVOKE ALL ON TABLE public.client_service_access FROM anon;
REVOKE ALL ON TABLE public.client_service_access FROM authenticated;
REVOKE ALL ON TABLE public.client_service_access FROM service_role;

GRANT SELECT, INSERT, UPDATE
  ON TABLE public.client_service_access
  TO service_role;

REVOKE ALL ON SEQUENCE public.client_service_access_id_seq FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.client_service_access_id_seq FROM anon;
REVOKE ALL ON SEQUENCE public.client_service_access_id_seq FROM authenticated;
REVOKE ALL ON SEQUENCE public.client_service_access_id_seq FROM service_role;

GRANT USAGE
  ON SEQUENCE public.client_service_access_id_seq
  TO service_role;

-- ------------------------------------------------------------
-- 6) In-transaction effective security assertions
-- ------------------------------------------------------------
DO $$
DECLARE
  v_server_version_num integer := current_setting('server_version_num')::integer;
BEGIN
  -- RLS + FORCE RLS must be active
  IF NOT EXISTS (
    SELECT 1
    FROM pg_class c
    JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public'
      AND c.relname='client_service_access'
      AND c.relrowsecurity = true
      AND c.relforcerowsecurity = true
  ) THEN
    RAISE EXCEPTION 'RLS/FORCE RLS not enabled on client_service_access';
  END IF;

  -- No policies should exist in this phase
  IF EXISTS (
    SELECT 1
    FROM pg_policy p
    JOIN pg_class c ON c.oid = p.polrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname='public'
      AND c.relname='client_service_access'
  ) THEN
    RAISE EXCEPTION 'Unexpected RLS policies found on client_service_access';
  END IF;

  -- Table privileges: anon/authenticated must have none
  IF has_table_privilege('anon', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('anon', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('anon', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('anon', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('anon', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRIGGER') THEN
    RAISE EXCEPTION 'anon has unexpected table privileges on client_service_access';
  END IF;

  IF has_table_privilege('authenticated', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRIGGER') THEN
    RAISE EXCEPTION 'authenticated has unexpected table privileges on client_service_access';
  END IF;

  -- PostgreSQL 17+: MAINTAIN privilege checks
  IF v_server_version_num >= 170000 THEN
    IF has_table_privilege('anon', 'public.client_service_access', 'MAINTAIN')
       OR has_table_privilege('authenticated', 'public.client_service_access', 'MAINTAIN')
       OR has_table_privilege('service_role', 'public.client_service_access', 'MAINTAIN') THEN
      RAISE EXCEPTION 'Unexpected MAINTAIN privilege found on client_service_access';
    END IF;
  END IF;

  -- service_role must have only expected table privileges
  IF NOT has_table_privilege('service_role', 'public.client_service_access', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.client_service_access', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.client_service_access', 'UPDATE') THEN
    RAISE EXCEPTION 'service_role missing required table privileges on client_service_access';
  END IF;

  IF has_table_privilege('service_role', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRIGGER') THEN
    RAISE EXCEPTION 'service_role has unexpected elevated table privileges on client_service_access';
  END IF;

  -- No table grant options
  IF has_table_privilege('anon', 'public.client_service_access', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.client_service_access', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.client_service_access', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.client_service_access', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRUNCATE WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.client_service_access', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRIGGER WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'anon has unexpected table grant options on client_service_access';
  END IF;

  IF has_table_privilege('authenticated', 'public.client_service_access', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRUNCATE WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRIGGER WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'authenticated has unexpected table grant options on client_service_access';
  END IF;

  IF has_table_privilege('service_role', 'public.client_service_access', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRUNCATE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRIGGER WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role has unexpected table grant options on client_service_access';
  END IF;

  IF v_server_version_num >= 170000 THEN
    IF has_table_privilege('anon', 'public.client_service_access', 'MAINTAIN WITH GRANT OPTION')
       OR has_table_privilege('authenticated', 'public.client_service_access', 'MAINTAIN WITH GRANT OPTION')
       OR has_table_privilege('service_role', 'public.client_service_access', 'MAINTAIN WITH GRANT OPTION') THEN
      RAISE EXCEPTION 'Unexpected MAINTAIN grant option found on client_service_access';
    END IF;
  END IF;

  -- Column privileges
  IF has_any_column_privilege('anon', 'public.client_service_access', 'SELECT')
     OR has_any_column_privilege('anon', 'public.client_service_access', 'INSERT')
     OR has_any_column_privilege('anon', 'public.client_service_access', 'UPDATE')
     OR has_any_column_privilege('anon', 'public.client_service_access', 'REFERENCES') THEN
    RAISE EXCEPTION 'anon has unexpected column privileges on client_service_access';
  END IF;

  IF has_any_column_privilege('authenticated', 'public.client_service_access', 'SELECT')
     OR has_any_column_privilege('authenticated', 'public.client_service_access', 'INSERT')
     OR has_any_column_privilege('authenticated', 'public.client_service_access', 'UPDATE')
     OR has_any_column_privilege('authenticated', 'public.client_service_access', 'REFERENCES') THEN
    RAISE EXCEPTION 'authenticated has unexpected column privileges on client_service_access';
  END IF;

  IF NOT has_any_column_privilege('service_role', 'public.client_service_access', 'SELECT')
     OR NOT has_any_column_privilege('service_role', 'public.client_service_access', 'INSERT')
     OR NOT has_any_column_privilege('service_role', 'public.client_service_access', 'UPDATE') THEN
    RAISE EXCEPTION 'service_role missing required column privileges on client_service_access';
  END IF;

  IF has_any_column_privilege('service_role', 'public.client_service_access', 'REFERENCES') THEN
    RAISE EXCEPTION 'service_role has unexpected REFERENCES column privilege on client_service_access';
  END IF;

  -- No effective column grant options
  IF EXISTS (
      SELECT 1
      FROM unnest(ARRAY[
          'anon',
          'authenticated',
          'service_role'
      ]) AS r(role_name)
      CROSS JOIN unnest(ARRAY[
          'SELECT',
          'INSERT',
          'UPDATE',
          'REFERENCES'
      ]) AS p(privilege_name)
      WHERE has_any_column_privilege(
          role_name,
          'public.client_service_access',
          privilege_name || ' WITH GRANT OPTION'
      )
  ) THEN
      RAISE EXCEPTION
          'Unexpected column grant options on client_service_access';
  END IF;

  -- Sequence privileges
  IF has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'UPDATE') THEN
    RAISE EXCEPTION 'anon has unexpected sequence privileges on client_service_access_id_seq';
  END IF;

  IF has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'UPDATE') THEN
    RAISE EXCEPTION 'authenticated has unexpected sequence privileges on client_service_access_id_seq';
  END IF;

  IF NOT has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'USAGE') THEN
    RAISE EXCEPTION 'service_role missing required sequence USAGE on client_service_access_id_seq';
  END IF;

  IF has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'UPDATE') THEN
    RAISE EXCEPTION 'service_role has unexpected sequence SELECT/UPDATE on client_service_access_id_seq';
  END IF;

  -- Sequence grant options
  IF has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'anon has unexpected sequence grant options on client_service_access_id_seq';
  END IF;

  IF has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'authenticated has unexpected sequence grant options on client_service_access_id_seq';
  END IF;

  IF has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role has unexpected sequence grant options on client_service_access_id_seq';
  END IF;

  -- Trigger function direct execution must be denied
  IF has_function_privilege('public', 'public.set_client_service_access_updated_at()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.set_client_service_access_updated_at()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.set_client_service_access_updated_at()', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.set_client_service_access_updated_at()', 'EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected direct EXECUTE privilege on set_client_service_access_updated_at()';
  END IF;
END
$$;

COMMIT;
