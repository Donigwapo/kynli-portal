BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
SET LOCAL row_security = off;

-- Phase 1B.4A
-- Additive portal_invites service scope scaffold (pre-activation guarded)
-- This migration is intentionally additive and non-activating.

DO $$
DECLARE
  v_version_num int;
  v_role_bypassrls boolean;
BEGIN
  v_version_num := current_setting('server_version_num')::int;
  IF v_version_num < 170000 THEN
    RAISE EXCEPTION 'PostgreSQL 17+ required. Found server_version_num=%', v_version_num;
  END IF;

  IF current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Expected execution role postgres; found %', current_user;
  END IF;

  SELECT r.rolbypassrls INTO v_role_bypassrls
  FROM pg_roles r
  WHERE r.rolname = current_user;

  IF v_role_bypassrls IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Execution role % must have BYPASSRLS=true', current_user;
  END IF;
END $$;

DO $$
DECLARE
  v_relkind "char";
  v_owner text;
BEGIN
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_relkind, v_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'portal_invites';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Required table public.portal_invites does not exist';
  END IF;

  IF v_relkind <> 'r' THEN
    RAISE EXCEPTION 'public.portal_invites must be an ordinary table (relkind=r). Found relkind=%', v_relkind;
  END IF;

  IF v_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.portal_invites owner mismatch. Expected postgres, found %', v_owner;
  END IF;
END $$;

DO $$
BEGIN
  IF NOT has_schema_privilege(current_user, 'public', 'USAGE') THEN
    RAISE EXCEPTION 'Current role % lacks USAGE on schema public', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'SELECT') THEN
    RAISE EXCEPTION 'Current role % lacks SELECT on public.portal_invites', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'INSERT') THEN
    RAISE EXCEPTION 'Current role % lacks INSERT on public.portal_invites', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'UPDATE') THEN
    RAISE EXCEPTION 'Current role % lacks UPDATE on public.portal_invites', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'DELETE') THEN
    RAISE EXCEPTION 'Current role % lacks DELETE on public.portal_invites', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Current role % lacks TRUNCATE on public.portal_invites', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'REFERENCES') THEN
    RAISE EXCEPTION 'Current role % lacks REFERENCES on public.portal_invites', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'TRIGGER') THEN
    RAISE EXCEPTION 'Current role % lacks TRIGGER on public.portal_invites', current_user;
  END IF;

  IF NOT has_table_privilege(current_user, 'public.portal_invites', 'MAINTAIN') THEN
    RAISE EXCEPTION 'Current role % lacks MAINTAIN on public.portal_invites', current_user;
  END IF;
END $$;

-- Collision checks (must abort, never silently skip)
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'portal_invites'
      AND column_name = 'service_type'
  ) THEN
    RAISE EXCEPTION 'Collision: column public.portal_invites.service_type already exists';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.portal_invites'::regclass
      AND conname = 'portal_invites_service_type_check'
  ) THEN
    RAISE EXCEPTION 'Collision: constraint portal_invites_service_type_check already exists';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.portal_invites'::regclass
      AND conname = 'portal_invites_service_type_client_only_check'
  ) THEN
    RAISE EXCEPTION 'Collision: constraint portal_invites_service_type_client_only_check already exists';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.portal_invites'::regclass
      AND conname = 'portal_invites_service_type_pre_activation_check'
  ) THEN
    RAISE EXCEPTION 'Collision: constraint portal_invites_service_type_pre_activation_check already exists';
  END IF;

  IF to_regclass('public.idx_portal_invites_scope_pending_created') IS NOT NULL THEN
    RAISE EXCEPTION 'Collision: relation public.idx_portal_invites_scope_pending_created already exists';
  END IF;
END $$;

-- Baseline table lock before capturing mutable record-state baseline
LOCK TABLE public.portal_invites IN ACCESS EXCLUSIVE MODE;

CREATE TEMP TABLE _portal_invites_service_scope_baseline (
  invite_count bigint NOT NULL,
  invite_fingerprint text NOT NULL,
  existing_columns jsonb NOT NULL,
  existing_constraints jsonb NOT NULL,
  existing_indexes jsonb NOT NULL,
  rls_enabled boolean NOT NULL,
  force_rls boolean NOT NULL,
  policy_count bigint NOT NULL,
  relacl_text text NOT NULL,
  table_privs_hash text NOT NULL,
  column_privs_hash_ex_service_type text NOT NULL,
  accept_fn_hash text NOT NULL,
  revoke_fn_hash text NOT NULL,
  accept_fn_owner text NOT NULL,
  revoke_fn_owner text NOT NULL,
  accept_fn_secdef boolean NOT NULL,
  revoke_fn_secdef boolean NOT NULL,
  accept_fn_search_path text NOT NULL,
  revoke_fn_search_path text NOT NULL,
  accept_fn_proacl text NOT NULL,
  revoke_fn_proacl text NOT NULL,
  accept_public_execute boolean NOT NULL,
  revoke_public_execute boolean NOT NULL,
  foundation_tsa_count bigint NOT NULL,
  foundation_csa_count bigint NOT NULL
) ON COMMIT DROP;

INSERT INTO _portal_invites_service_scope_baseline (
  invite_count,
  invite_fingerprint,
  existing_columns,
  existing_constraints,
  existing_indexes,
  rls_enabled,
  force_rls,
  policy_count,
  relacl_text,
  table_privs_hash,
  column_privs_hash_ex_service_type,
  accept_fn_hash,
  revoke_fn_hash,
  accept_fn_owner,
  revoke_fn_owner,
  accept_fn_secdef,
  revoke_fn_secdef,
  accept_fn_search_path,
  revoke_fn_search_path,
  accept_fn_proacl,
  revoke_fn_proacl,
  accept_public_execute,
  revoke_public_execute,
  foundation_tsa_count,
  foundation_csa_count
)
SELECT
  (SELECT COUNT(*) FROM public.portal_invites) AS invite_count,
  (
    SELECT md5(
      COALESCE(
        string_agg(
          md5(to_jsonb(pi)::text),
          ',' ORDER BY pi.id
        ),
        ''
      )
    )
    FROM public.portal_invites pi
  ) AS invite_fingerprint,
  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'ordinal', c.ordinal_position,
      'name', c.column_name,
      'data_type', c.data_type,
      'is_nullable', c.is_nullable,
      'column_default', c.column_default
    ) ORDER BY c.ordinal_position), '[]'::jsonb)
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'portal_invites'
  ) AS existing_columns,
  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'name', con.conname,
      'type', con.contype,
      'validated', con.convalidated,
      'def', pg_get_constraintdef(con.oid, true)
    ) ORDER BY con.conname), '[]'::jsonb)
    FROM pg_constraint con
    WHERE con.conrelid = 'public.portal_invites'::regclass
  ) AS existing_constraints,
  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'name', i.indexname,
      'def', i.indexdef
    ) ORDER BY i.indexname), '[]'::jsonb)
    FROM pg_indexes i
    WHERE i.schemaname = 'public'
      AND i.tablename = 'portal_invites'
  ) AS existing_indexes,
  (
    SELECT c.relrowsecurity
    FROM pg_class c
    WHERE c.oid = 'public.portal_invites'::regclass
  ) AS rls_enabled,
  (
    SELECT c.relforcerowsecurity
    FROM pg_class c
    WHERE c.oid = 'public.portal_invites'::regclass
  ) AS force_rls,
  (
    SELECT COUNT(*)
    FROM pg_policies p
    WHERE p.schemaname = 'public'
      AND p.tablename = 'portal_invites'
  ) AS policy_count,
  (
    SELECT COALESCE(c.relacl::text, 'NULL')
    FROM pg_class c
    WHERE c.oid = 'public.portal_invites'::regclass
  ) AS relacl_text,
  (
    SELECT md5(COALESCE(string_agg(
      format('%s|%s|%s|%s', grantee, privilege_type, is_grantable, grantor),
      ',' ORDER BY grantee, privilege_type, is_grantable, grantor
    ), ''))
    FROM information_schema.role_table_grants
    WHERE table_schema = 'public'
      AND table_name = 'portal_invites'
  ) AS table_privs_hash,
  (
    SELECT md5(COALESCE(string_agg(
      format('%s|%s|%s|%s|%s', grantee, column_name, privilege_type, is_grantable, grantor),
      ',' ORDER BY grantee, column_name, privilege_type, is_grantable, grantor
    ), ''))
    FROM information_schema.column_privileges
    WHERE table_schema = 'public'
      AND table_name = 'portal_invites'
      AND column_name <> 'service_type'
  ) AS column_privs_hash_ex_service_type,
  (
    SELECT md5(pg_get_functiondef(p.oid))
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'accept_portal_invite_atomic'
      AND pg_get_function_identity_arguments(p.oid) = 'p_invite_token text, p_portal_user_id bigint, p_user_email text'
      AND pg_get_function_result(p.oid) = 'TABLE(applied boolean, tenant_slug text, reason text)'
  ) AS accept_fn_hash,
  (
    SELECT md5(pg_get_functiondef(p.oid))
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'revoke_pending_portal_invites_except'
      AND pg_get_function_identity_arguments(p.oid) = 'p_email text, p_tenant_slug text, p_keep_invite_token text'
      AND pg_get_function_result(p.oid) = 'integer'
  ) AS revoke_fn_hash,
  (
    SELECT pg_get_userbyid(p.proowner)
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'accept_portal_invite_atomic'
      AND pg_get_function_identity_arguments(p.oid) = 'p_invite_token text, p_portal_user_id bigint, p_user_email text'
      AND pg_get_function_result(p.oid) = 'TABLE(applied boolean, tenant_slug text, reason text)'
  ) AS accept_fn_owner,
  (
    SELECT pg_get_userbyid(p.proowner)
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'revoke_pending_portal_invites_except'
      AND pg_get_function_identity_arguments(p.oid) = 'p_email text, p_tenant_slug text, p_keep_invite_token text'
      AND pg_get_function_result(p.oid) = 'integer'
  ) AS revoke_fn_owner,
  (
    SELECT p.prosecdef
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'accept_portal_invite_atomic'
      AND pg_get_function_identity_arguments(p.oid) = 'p_invite_token text, p_portal_user_id bigint, p_user_email text'
      AND pg_get_function_result(p.oid) = 'TABLE(applied boolean, tenant_slug text, reason text)'
  ) AS accept_fn_secdef,
  (
    SELECT p.prosecdef
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'revoke_pending_portal_invites_except'
      AND pg_get_function_identity_arguments(p.oid) = 'p_email text, p_tenant_slug text, p_keep_invite_token text'
      AND pg_get_function_result(p.oid) = 'integer'
  ) AS revoke_fn_secdef,
  (
    SELECT COALESCE(array_to_string(p.proconfig, ','), 'NULL')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'accept_portal_invite_atomic'
      AND pg_get_function_identity_arguments(p.oid) = 'p_invite_token text, p_portal_user_id bigint, p_user_email text'
      AND pg_get_function_result(p.oid) = 'TABLE(applied boolean, tenant_slug text, reason text)'
  ) AS accept_fn_search_path,
  (
    SELECT COALESCE(array_to_string(p.proconfig, ','), 'NULL')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'revoke_pending_portal_invites_except'
      AND pg_get_function_identity_arguments(p.oid) = 'p_email text, p_tenant_slug text, p_keep_invite_token text'
      AND pg_get_function_result(p.oid) = 'integer'
  ) AS revoke_fn_search_path,
  (
    SELECT COALESCE(p.proacl::text, 'NULL')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'accept_portal_invite_atomic'
      AND pg_get_function_identity_arguments(p.oid) = 'p_invite_token text, p_portal_user_id bigint, p_user_email text'
      AND pg_get_function_result(p.oid) = 'TABLE(applied boolean, tenant_slug text, reason text)'
  ) AS accept_fn_proacl,
  (
    SELECT COALESCE(p.proacl::text, 'NULL')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'revoke_pending_portal_invites_except'
      AND pg_get_function_identity_arguments(p.oid) = 'p_email text, p_tenant_slug text, p_keep_invite_token text'
      AND pg_get_function_result(p.oid) = 'integer'
  ) AS revoke_fn_proacl,
  has_function_privilege('public', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE') AS accept_public_execute,
  has_function_privilege('public', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE') AS revoke_public_execute,
  (SELECT COUNT(*) FROM public.tenant_service_assignments) AS foundation_tsa_count,
  (SELECT COUNT(*) FROM public.client_service_access) AS foundation_csa_count;

-- Preconditions: expected existing schema baseline
DO $$
DECLARE
  v_missing_cols int;
  v_extra_cols int;
  v_col_count int;
  v_con_count int;
  v_idx_count int;
  v_status_check text;
  v_accept_hash text;
  v_revoke_hash text;
  v_accept_owner text;
  v_revoke_owner text;
  v_accept_secdef boolean;
  v_revoke_secdef boolean;
  v_accept_cfg text;
  v_revoke_cfg text;
  v_accept_public_execute boolean;
  v_revoke_public_execute boolean;
BEGIN
  -- Expected portal_invites columns (14)
  WITH expected(column_name, data_type, is_nullable) AS (
    VALUES
      ('id', 'uuid', 'NO'),
      ('invite_token', 'text', 'NO'),
      ('email', 'text', 'NO'),
      ('tenant_slug', 'text', 'NO'),
      ('supabase_link', 'text', 'NO'),
      ('invite_type', 'text', 'NO'),
      ('status', 'text', 'NO'),
      ('expires_at', 'timestamp with time zone', 'NO'),
      ('used_at', 'timestamp with time zone', 'YES'),
      ('revoked_at', 'timestamp with time zone', 'YES'),
      ('created_by', 'uuid', 'YES'),
      ('created_at', 'timestamp with time zone', 'NO'),
      ('updated_at', 'timestamp with time zone', 'NO'),
      ('accepted_at', 'timestamp with time zone', 'YES')
  ), actual AS (
    SELECT c.column_name, c.data_type, c.is_nullable
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'portal_invites'
  )
  SELECT
    (SELECT COUNT(*) FROM expected e LEFT JOIN actual a USING (column_name, data_type, is_nullable) WHERE a.column_name IS NULL),
    (SELECT COUNT(*) FROM actual a LEFT JOIN expected e USING (column_name, data_type, is_nullable) WHERE e.column_name IS NULL),
    (SELECT COUNT(*) FROM actual)
  INTO v_missing_cols, v_extra_cols, v_col_count;

  IF v_col_count <> 14 OR v_missing_cols <> 0 OR v_extra_cols <> 0 THEN
    RAISE EXCEPTION 'portal_invites column definition mismatch (count %, missing %, extra %)', v_col_count, v_missing_cols, v_extra_cols;
  END IF;

  -- Expected baseline constraints (3)
  SELECT COUNT(*)
  INTO v_con_count
  FROM pg_constraint con
  WHERE con.conrelid = 'public.portal_invites'::regclass;

  IF v_con_count <> 3 THEN
    RAISE EXCEPTION 'portal_invites baseline constraint count mismatch. Expected 3, found %', v_con_count;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.portal_invites'::regclass
      AND conname = 'portal_invites_pkey'
      AND contype = 'p'
      AND convalidated
  ) THEN
    RAISE EXCEPTION 'Missing/invalid baseline constraint portal_invites_pkey';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.portal_invites'::regclass
      AND conname = 'portal_invites_invite_token_key'
      AND contype = 'u'
      AND convalidated
  ) THEN
    RAISE EXCEPTION 'Missing/invalid baseline constraint portal_invites_invite_token_key';
  END IF;

  SELECT pg_get_constraintdef(oid, true)
  INTO v_status_check
  FROM pg_constraint
  WHERE conrelid = 'public.portal_invites'::regclass
    AND conname = 'portal_invites_status_check'
    AND contype = 'c'
    AND convalidated;

  IF v_status_check IS NULL THEN
    RAISE EXCEPTION 'Missing/invalid baseline constraint portal_invites_status_check';
  END IF;

  IF v_status_check NOT ILIKE '%pending%' OR v_status_check NOT ILIKE '%used%' OR v_status_check NOT ILIKE '%expired%' OR v_status_check NOT ILIKE '%revoked%' THEN
    RAISE EXCEPTION 'Unexpected portal_invites_status_check definition: %', v_status_check;
  END IF;

  -- Expected baseline indexes (9)
  SELECT COUNT(*)
  INTO v_idx_count
  FROM pg_indexes
  WHERE schemaname = 'public'
    AND tablename = 'portal_invites';

  IF v_idx_count <> 9 THEN
    RAISE EXCEPTION 'portal_invites baseline index count mismatch. Expected 9, found %', v_idx_count;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='idx_portal_invites_email') THEN
    RAISE EXCEPTION 'Missing baseline index idx_portal_invites_email';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='idx_portal_invites_email_status') THEN
    RAISE EXCEPTION 'Missing baseline index idx_portal_invites_email_status';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='idx_portal_invites_email_tenant_status') THEN
    RAISE EXCEPTION 'Missing baseline index idx_portal_invites_email_tenant_status';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='idx_portal_invites_invite_token') THEN
    RAISE EXCEPTION 'Missing baseline index idx_portal_invites_invite_token';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='idx_portal_invites_status') THEN
    RAISE EXCEPTION 'Missing baseline index idx_portal_invites_status';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='idx_portal_invites_tenant_slug') THEN
    RAISE EXCEPTION 'Missing baseline index idx_portal_invites_tenant_slug';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='idx_portal_invites_token') THEN
    RAISE EXCEPTION 'Missing baseline index idx_portal_invites_token';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='portal_invites_invite_token_key') THEN
    RAISE EXCEPTION 'Missing baseline index portal_invites_invite_token_key';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites' AND indexname='portal_invites_pkey') THEN
    RAISE EXCEPTION 'Missing baseline index portal_invites_pkey';
  END IF;

  -- Foundation tables exist
  IF to_regclass('public.tenant_service_assignments') IS NULL THEN
    RAISE EXCEPTION 'Required foundation table public.tenant_service_assignments does not exist';
  END IF;

  IF to_regclass('public.client_service_access') IS NULL THEN
    RAISE EXCEPTION 'Required foundation table public.client_service_access does not exist';
  END IF;

  -- Required RPC signatures + fingerprints baseline
  SELECT
    md5(pg_get_functiondef(p.oid)),
    pg_get_userbyid(p.proowner),
    p.prosecdef,
    COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_accept_hash, v_accept_owner, v_accept_secdef, v_accept_cfg
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.proname='accept_portal_invite_atomic'
    AND pg_get_function_identity_arguments(p.oid)='p_invite_token text, p_portal_user_id bigint, p_user_email text'
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, tenant_slug text, reason text)';

  IF v_accept_hash IS NULL THEN
    RAISE EXCEPTION 'Required RPC signature missing: public.accept_portal_invite_atomic(text,bigint,text)';
  END IF;

  IF v_accept_hash <> 'b918ba2a723cea36ee7ae3eaa534001d' THEN
    RAISE EXCEPTION 'accept_portal_invite_atomic fingerprint mismatch. Expected %, found %', 'b918ba2a723cea36ee7ae3eaa534001d', v_accept_hash;
  END IF;

  IF v_accept_owner IS DISTINCT FROM 'postgres'
     OR v_accept_secdef IS DISTINCT FROM true
     OR position('search_path=public, pg_temp' in v_accept_cfg) = 0 THEN
    RAISE EXCEPTION 'accept_portal_invite_atomic security/owner/search_path mismatch';
  END IF;

  SELECT
    md5(pg_get_functiondef(p.oid)),
    pg_get_userbyid(p.proowner),
    p.prosecdef,
    COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_revoke_hash, v_revoke_owner, v_revoke_secdef, v_revoke_cfg
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.proname='revoke_pending_portal_invites_except'
    AND pg_get_function_identity_arguments(p.oid)='p_email text, p_tenant_slug text, p_keep_invite_token text'
    AND pg_get_function_result(p.oid)='integer';

  IF v_revoke_hash IS NULL THEN
    RAISE EXCEPTION 'Required RPC signature missing: public.revoke_pending_portal_invites_except(text,text,text)';
  END IF;

  IF v_revoke_hash <> '2439c2e79b1d2112c5039f21b53df483' THEN
    RAISE EXCEPTION 'revoke_pending_portal_invites_except fingerprint mismatch. Expected %, found %', '2439c2e79b1d2112c5039f21b53df483', v_revoke_hash;
  END IF;

  IF v_revoke_owner IS DISTINCT FROM 'postgres'
     OR v_revoke_secdef IS DISTINCT FROM true
     OR position('search_path=public, pg_temp' in v_revoke_cfg) = 0 THEN
    RAISE EXCEPTION 'revoke_pending_portal_invites_except security/owner/search_path mismatch';
  END IF;

  v_accept_public_execute := has_function_privilege('public', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE');
  v_revoke_public_execute := has_function_privilege('public', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE');

  IF v_accept_public_execute THEN
    RAISE EXCEPTION 'Unexpected PUBLIC execute privilege on accept_portal_invite_atomic';
  END IF;

  IF v_revoke_public_execute THEN
    RAISE EXCEPTION 'Unexpected PUBLIC execute privilege on revoke_pending_portal_invites_except';
  END IF;

  IF has_function_privilege('anon', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE')
     OR NOT has_function_privilege('postgres', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected execute privilege state on accept_portal_invite_atomic';
  END IF;

  IF has_function_privilege('anon', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('postgres', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected execute privilege state on revoke_pending_portal_invites_except';
  END IF;
END $$;

-- Approved additive schema extension
ALTER TABLE public.portal_invites
ADD COLUMN service_type TEXT NULL;

ALTER TABLE public.portal_invites
ADD CONSTRAINT portal_invites_service_type_check
CHECK (
  service_type IS NULL
  OR service_type IN ('monthly', 'tax')
);

ALTER TABLE public.portal_invites
ADD CONSTRAINT portal_invites_service_type_client_only_check
CHECK (
  service_type IS NULL
  OR invite_type = 'client'
);

-- Temporary pre-activation safeguard: prevent premature scoped invite writes
ALTER TABLE public.portal_invites
ADD CONSTRAINT portal_invites_service_type_pre_activation_check
CHECK (service_type IS NULL);

CREATE INDEX idx_portal_invites_scope_pending_created
ON public.portal_invites (
  email,
  tenant_slug,
  invite_type,
  service_type,
  status,
  created_at DESC
)
WHERE revoked_at IS NULL;

-- Post-change assertions
DO $$
DECLARE
  v_service_col_data_type text;
  v_service_col_nullable text;
  v_service_col_default text;
  v_service_col_attacl aclitem[];
  v_col_count int;
  v_con_count int;
  v_idx_count int;
  v_new_index_def text;
  v_new_index_valid boolean;
  v_new_index_unique boolean;
  v_invite_count_now bigint;
  v_invite_fp_now text;
  v_service_nonnull bigint;
  v_service_null bigint;
  v_rls_enabled boolean;
  v_force_rls boolean;
  v_policy_count bigint;
  v_relacl_text text;
  v_table_privs_hash text;
  v_column_privs_hash_ex_service_type text;
  v_accept_hash text;
  v_revoke_hash text;
  v_accept_owner text;
  v_revoke_owner text;
  v_accept_secdef boolean;
  v_revoke_secdef boolean;
  v_accept_cfg text;
  v_revoke_cfg text;
  v_accept_proacl text;
  v_revoke_proacl text;
  v_accept_public_execute boolean;
  v_revoke_public_execute boolean;
  v_tsa_count bigint;
  v_csa_count bigint;
  v_existing_columns_now jsonb;
  v_existing_constraints_now jsonb;
  v_existing_constraints_baseline jsonb;
  v_existing_indexes_now jsonb;
  v_baseline record;
BEGIN
  SELECT * INTO v_baseline FROM _portal_invites_service_scope_baseline LIMIT 1;

  SELECT c.data_type, c.is_nullable, c.column_default
  INTO v_service_col_data_type, v_service_col_nullable, v_service_col_default
  FROM information_schema.columns c
  WHERE c.table_schema='public'
    AND c.table_name='portal_invites'
    AND c.column_name='service_type';

  IF v_service_col_data_type IS NULL THEN
    RAISE EXCEPTION 'service_type column missing after migration';
  END IF;

  IF v_service_col_data_type <> 'text'
     OR v_service_col_nullable <> 'YES'
     OR v_service_col_default IS NOT NULL THEN
    RAISE EXCEPTION 'service_type column definition mismatch (type %, nullable %, default %)', v_service_col_data_type, v_service_col_nullable, v_service_col_default;
  END IF;

  SELECT a.attacl
  INTO v_service_col_attacl
  FROM pg_attribute a
  WHERE a.attrelid = 'public.portal_invites'::regclass
    AND a.attname = 'service_type'
    AND NOT a.attisdropped;

  IF v_service_col_attacl IS NOT NULL AND COALESCE(array_length(v_service_col_attacl, 1), 0) > 0 THEN
    RAISE EXCEPTION 'service_type column has explicit column ACL entries; expected inherited-only privileges';
  END IF;

  SELECT COUNT(*) INTO v_col_count
  FROM information_schema.columns
  WHERE table_schema='public' AND table_name='portal_invites';

  IF v_col_count <> 15 THEN
    RAISE EXCEPTION 'portal_invites final column count mismatch. Expected 15, found %', v_col_count;
  END IF;

  -- Existing 14 columns unchanged (including defaults)
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'ordinal', c.ordinal_position,
    'name', c.column_name,
    'data_type', c.data_type,
    'is_nullable', c.is_nullable,
    'column_default', c.column_default
  ) ORDER BY c.ordinal_position), '[]'::jsonb)
  INTO v_existing_columns_now
  FROM information_schema.columns c
  WHERE c.table_schema='public'
    AND c.table_name='portal_invites'
    AND c.column_name <> 'service_type';

  IF v_existing_columns_now IS DISTINCT FROM v_baseline.existing_columns THEN
    RAISE EXCEPTION 'Baseline portal_invites 14-column definitions changed unexpectedly';
  END IF;

  SELECT COUNT(*) INTO v_con_count
  FROM pg_constraint
  WHERE conrelid='public.portal_invites'::regclass;

  IF v_con_count <> 6 THEN
    RAISE EXCEPTION 'portal_invites final constraint count mismatch. Expected 6, found %', v_con_count;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid='public.portal_invites'::regclass
      AND conname='portal_invites_service_type_check'
      AND convalidated
      AND pg_get_constraintdef(oid, true) ILIKE '%service_type IS NULL%'
      AND pg_get_constraintdef(oid, true) ILIKE '%monthly%'
      AND pg_get_constraintdef(oid, true) ILIKE '%tax%'
  ) THEN
    RAISE EXCEPTION 'portal_invites_service_type_check missing or definition mismatch';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid='public.portal_invites'::regclass
      AND conname='portal_invites_service_type_client_only_check'
      AND convalidated
      AND pg_get_constraintdef(oid, true) ILIKE '%service_type IS NULL%'
      AND pg_get_constraintdef(oid, true) ILIKE '%invite_type = ''client''%'
  ) THEN
    RAISE EXCEPTION 'portal_invites_service_type_client_only_check missing or definition mismatch';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid='public.portal_invites'::regclass
      AND conname='portal_invites_service_type_pre_activation_check'
      AND convalidated
      AND pg_get_constraintdef(oid, true) ILIKE '%service_type IS NULL%'
  ) THEN
    RAISE EXCEPTION 'portal_invites_service_type_pre_activation_check missing or definition mismatch';
  END IF;

  -- Existing baseline constraints unchanged
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', con.conname,
    'type', con.contype,
    'validated', con.convalidated,
    'def', pg_get_constraintdef(con.oid, true)
  ) ORDER BY con.conname), '[]'::jsonb)
  INTO v_existing_constraints_now
  FROM pg_constraint con
  WHERE con.conrelid='public.portal_invites'::regclass
    AND con.conname IN ('portal_invites_pkey', 'portal_invites_invite_token_key', 'portal_invites_status_check');

  SELECT COALESCE(jsonb_agg(item ORDER BY item->>'name'), '[]'::jsonb)
  INTO v_existing_constraints_baseline
  FROM jsonb_array_elements(v_baseline.existing_constraints) AS t(item)
  WHERE item->>'name' IN ('portal_invites_pkey', 'portal_invites_invite_token_key', 'portal_invites_status_check');

  IF v_existing_constraints_now IS DISTINCT FROM v_existing_constraints_baseline THEN
    RAISE EXCEPTION 'Baseline portal_invites constraints changed unexpectedly';
  END IF;

  SELECT COUNT(*) INTO v_idx_count
  FROM pg_indexes
  WHERE schemaname='public' AND tablename='portal_invites';

  IF v_idx_count <> 10 THEN
    RAISE EXCEPTION 'portal_invites final index count mismatch. Expected 10, found %', v_idx_count;
  END IF;

  SELECT i.indisvalid, i.indisunique, pg_get_indexdef(i.indexrelid)
  INTO v_new_index_valid, v_new_index_unique, v_new_index_def
  FROM pg_index i
  JOIN pg_class c ON c.oid = i.indexrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname='public'
    AND c.relname='idx_portal_invites_scope_pending_created';

  IF v_new_index_def IS NULL THEN
    RAISE EXCEPTION 'idx_portal_invites_scope_pending_created missing after migration';
  END IF;

  IF v_new_index_valid IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'idx_portal_invites_scope_pending_created is not valid';
  END IF;

  IF v_new_index_unique IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'idx_portal_invites_scope_pending_created must be non-unique';
  END IF;

  IF v_new_index_def NOT ILIKE '%(email, tenant_slug, invite_type, service_type, status, created_at DESC)%'
     OR v_new_index_def NOT ILIKE '%WHERE (revoked_at IS NULL)%' THEN
    RAISE EXCEPTION 'idx_portal_invites_scope_pending_created definition mismatch: %', v_new_index_def;
  END IF;

  -- Existing baseline indexes unchanged
  SELECT COALESCE(jsonb_agg(jsonb_build_object('name', i.indexname, 'def', i.indexdef) ORDER BY i.indexname), '[]'::jsonb)
  INTO v_existing_indexes_now
  FROM pg_indexes i
  WHERE i.schemaname='public'
    AND i.tablename='portal_invites'
    AND i.indexname <> 'idx_portal_invites_scope_pending_created';

  IF v_existing_indexes_now IS DISTINCT FROM v_baseline.existing_indexes THEN
    RAISE EXCEPTION 'Baseline portal_invites indexes changed unexpectedly';
  END IF;

  SELECT COUNT(*), COUNT(*) FILTER (WHERE service_type IS NULL), COUNT(*) FILTER (WHERE service_type IS NOT NULL)
  INTO v_invite_count_now, v_service_null, v_service_nonnull
  FROM public.portal_invites;

  IF v_invite_count_now IS DISTINCT FROM v_baseline.invite_count THEN
    RAISE EXCEPTION 'portal_invites row count changed unexpectedly (baseline %, now %)', v_baseline.invite_count, v_invite_count_now;
  END IF;

  IF v_service_nonnull <> 0 THEN
    RAISE EXCEPTION 'Pre-activation safeguard violated: found % non-null service_type rows', v_service_nonnull;
  END IF;

  IF v_service_null IS DISTINCT FROM v_invite_count_now THEN
    RAISE EXCEPTION 'Expected all service_type values to be NULL';
  END IF;

  SELECT md5(
    COALESCE(
      string_agg(
        md5((to_jsonb(pi) - 'service_type')::text),
        ',' ORDER BY pi.id
      ),
      ''
    )
  )
  INTO v_invite_fp_now
  FROM public.portal_invites pi;

  IF v_invite_fp_now IS DISTINCT FROM v_baseline.invite_fingerprint THEN
    RAISE EXCEPTION 'portal_invites row content changed unexpectedly during migration';
  END IF;

  -- RLS / policy / ACL must remain unchanged
  SELECT c.relrowsecurity, c.relforcerowsecurity, COALESCE(c.relacl::text, 'NULL')
  INTO v_rls_enabled, v_force_rls, v_relacl_text
  FROM pg_class c
  WHERE c.oid='public.portal_invites'::regclass;

  SELECT COUNT(*)
  INTO v_policy_count
  FROM pg_policies p
  WHERE p.schemaname='public'
    AND p.tablename='portal_invites';

  IF v_rls_enabled IS DISTINCT FROM v_baseline.rls_enabled
     OR v_force_rls IS DISTINCT FROM v_baseline.force_rls
     OR v_policy_count IS DISTINCT FROM v_baseline.policy_count THEN
    RAISE EXCEPTION 'portal_invites RLS/policy state changed unexpectedly';
  END IF;

  IF v_relacl_text IS DISTINCT FROM v_baseline.relacl_text THEN
    RAISE EXCEPTION 'portal_invites relacl changed unexpectedly';
  END IF;

  SELECT md5(COALESCE(string_agg(
    format('%s|%s|%s|%s', grantee, privilege_type, is_grantable, grantor),
    ',' ORDER BY grantee, privilege_type, is_grantable, grantor
  ), ''))
  INTO v_table_privs_hash
  FROM information_schema.role_table_grants
  WHERE table_schema='public'
    AND table_name='portal_invites';

  IF v_table_privs_hash IS DISTINCT FROM v_baseline.table_privs_hash THEN
    RAISE EXCEPTION 'portal_invites table privileges changed unexpectedly';
  END IF;

  SELECT md5(COALESCE(string_agg(
    format('%s|%s|%s|%s|%s', grantee, column_name, privilege_type, is_grantable, grantor),
    ',' ORDER BY grantee, column_name, privilege_type, is_grantable, grantor
  ), ''))
  INTO v_column_privs_hash_ex_service_type
  FROM information_schema.column_privileges
  WHERE table_schema='public'
    AND table_name='portal_invites'
    AND column_name <> 'service_type';

  IF v_column_privs_hash_ex_service_type IS DISTINCT FROM v_baseline.column_privs_hash_ex_service_type THEN
    RAISE EXCEPTION 'portal_invites column privileges (legacy columns) changed unexpectedly';
  END IF;

  -- RPCs must remain unchanged
  SELECT
    md5(pg_get_functiondef(p.oid)),
    pg_get_userbyid(p.proowner),
    p.prosecdef,
    COALESCE(array_to_string(p.proconfig, ','), 'NULL'),
    COALESCE(p.proacl::text, 'NULL')
  INTO v_accept_hash, v_accept_owner, v_accept_secdef, v_accept_cfg, v_accept_proacl
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.proname='accept_portal_invite_atomic'
    AND pg_get_function_identity_arguments(p.oid)='p_invite_token text, p_portal_user_id bigint, p_user_email text'
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, tenant_slug text, reason text)';

  SELECT
    md5(pg_get_functiondef(p.oid)),
    pg_get_userbyid(p.proowner),
    p.prosecdef,
    COALESCE(array_to_string(p.proconfig, ','), 'NULL'),
    COALESCE(p.proacl::text, 'NULL')
  INTO v_revoke_hash, v_revoke_owner, v_revoke_secdef, v_revoke_cfg, v_revoke_proacl
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.proname='revoke_pending_portal_invites_except'
    AND pg_get_function_identity_arguments(p.oid)='p_email text, p_tenant_slug text, p_keep_invite_token text'
    AND pg_get_function_result(p.oid)='integer';

  v_accept_public_execute := has_function_privilege('public', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE');
  v_revoke_public_execute := has_function_privilege('public', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE');

  IF v_accept_hash IS DISTINCT FROM v_baseline.accept_fn_hash
     OR v_revoke_hash IS DISTINCT FROM v_baseline.revoke_fn_hash THEN
    RAISE EXCEPTION 'Invitation RPC definition fingerprint changed unexpectedly';
  END IF;

  IF v_accept_owner IS DISTINCT FROM v_baseline.accept_fn_owner
     OR v_revoke_owner IS DISTINCT FROM v_baseline.revoke_fn_owner THEN
    RAISE EXCEPTION 'Invitation RPC owner changed unexpectedly';
  END IF;

  IF v_accept_secdef IS DISTINCT FROM v_baseline.accept_fn_secdef
     OR v_revoke_secdef IS DISTINCT FROM v_baseline.revoke_fn_secdef THEN
    RAISE EXCEPTION 'Invitation RPC SECURITY DEFINER state changed unexpectedly';
  END IF;

  IF v_accept_cfg IS DISTINCT FROM v_baseline.accept_fn_search_path
     OR v_revoke_cfg IS DISTINCT FROM v_baseline.revoke_fn_search_path THEN
    RAISE EXCEPTION 'Invitation RPC search_path configuration changed unexpectedly';
  END IF;

  IF v_accept_proacl IS DISTINCT FROM v_baseline.accept_fn_proacl
     OR v_revoke_proacl IS DISTINCT FROM v_baseline.revoke_fn_proacl THEN
    RAISE EXCEPTION 'Invitation RPC ACL changed unexpectedly';
  END IF;

  IF v_accept_public_execute IS DISTINCT FROM v_baseline.accept_public_execute
     OR v_revoke_public_execute IS DISTINCT FROM v_baseline.revoke_public_execute THEN
    RAISE EXCEPTION 'Invitation RPC PUBLIC execute privilege changed unexpectedly';
  END IF;

  IF v_accept_public_execute OR v_revoke_public_execute THEN
    RAISE EXCEPTION 'Unexpected PUBLIC execute privilege on invitation RPCs';
  END IF;

  IF has_function_privilege('anon', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE')
     OR NOT has_function_privilege('postgres', 'public.accept_portal_invite_atomic(text,bigint,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'accept_portal_invite_atomic execute privileges changed unexpectedly';
  END IF;

  IF has_function_privilege('anon', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('postgres', 'public.revoke_pending_portal_invites_except(text,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'revoke_pending_portal_invites_except execute privileges changed unexpectedly';
  END IF;

  -- Foundation tables untouched by migration
  SELECT COUNT(*) INTO v_tsa_count FROM public.tenant_service_assignments;
  SELECT COUNT(*) INTO v_csa_count FROM public.client_service_access;

  IF v_tsa_count IS DISTINCT FROM v_baseline.foundation_tsa_count
     OR v_csa_count IS DISTINCT FROM v_baseline.foundation_csa_count THEN
    RAISE EXCEPTION 'Foundation table row counts changed unexpectedly during migration';
  END IF;
END $$;

COMMIT;
