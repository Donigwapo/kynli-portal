BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
SET LOCAL row_security = off;

DO $$
DECLARE
  v_ver int;
  v_bypass boolean;
BEGIN
  v_ver := current_setting('server_version_num')::int;
  IF v_ver < 170000 THEN
    RAISE EXCEPTION 'PostgreSQL 17+ required. Found %', v_ver;
  END IF;

  IF current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Expected execution role postgres; found %', current_user;
  END IF;

  SELECT r.rolbypassrls INTO v_bypass
  FROM pg_roles r
  WHERE r.rolname = current_user;

  IF v_bypass IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Execution role % must have BYPASSRLS=true', current_user;
  END IF;
END $$;

DO $$
DECLARE
  v_inv_relkind "char";
  v_inv_owner text;
  v_users_relkind "char";
  v_users_owner text;
  v_users_id_attnum int2;
BEGIN
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_inv_relkind, v_inv_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname='public'
    AND c.relname='portal_invites';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Required table public.portal_invites does not exist';
  END IF;
  IF v_inv_relkind <> 'r' THEN
    RAISE EXCEPTION 'public.portal_invites must be ordinary table, found relkind=%', v_inv_relkind;
  END IF;
  IF v_inv_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.portal_invites owner mismatch, expected postgres found %', v_inv_owner;
  END IF;

  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_users_relkind, v_users_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname='public'
    AND c.relname='portal_users';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Required table public.portal_users does not exist';
  END IF;
  IF v_users_relkind <> 'r' THEN
    RAISE EXCEPTION 'public.portal_users must be ordinary table, found relkind=%', v_users_relkind;
  END IF;
  IF v_users_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.portal_users owner mismatch, expected postgres found %', v_users_owner;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='portal_users'
      AND column_name='id'
      AND data_type='bigint'
      AND is_nullable='NO'
  ) THEN
    RAISE EXCEPTION 'public.portal_users.id must be BIGINT NOT NULL';
  END IF;

  SELECT a.attnum
  INTO v_users_id_attnum
  FROM pg_attribute a
  WHERE a.attrelid='public.portal_users'::regclass
    AND a.attname='id'
    AND NOT a.attisdropped;

  IF v_users_id_attnum IS NULL THEN
    RAISE EXCEPTION 'portal_users.id attribute not found';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_users'::regclass
      AND con.contype='p'
      AND con.convalidated
      AND con.conkey = ARRAY[v_users_id_attnum]::int2[]
  ) THEN
    RAISE EXCEPTION 'portal_users validated PK must cover exactly id';
  END IF;

  IF NOT has_column_privilege(current_user, 'public.portal_users', 'id', 'REFERENCES') THEN
    RAISE EXCEPTION 'Current role % lacks REFERENCES on public.portal_users(id)', current_user;
  END IF;

  IF to_regclass('public.tenant_service_assignments') IS NULL
     OR to_regclass('public.client_service_access') IS NULL THEN
    RAISE EXCEPTION 'Foundation tables missing';
  END IF;
END $$;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='portal_invites'
      AND column_name='intended_portal_user_id'
  ) THEN
    RAISE EXCEPTION 'Collision: portal_invites.intended_portal_user_id already exists';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.portal_invites'::regclass
      AND conname='portal_invites_intended_portal_user_id_fkey'
  ) THEN
    RAISE EXCEPTION 'Collision: portal_invites_intended_portal_user_id_fkey already exists';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.portal_invites'::regclass
      AND conname='portal_invites_service_type_intended_user_consistency_check'
  ) THEN
    RAISE EXCEPTION 'Collision: portal_invites_service_type_intended_user_consistency_check already exists';
  END IF;

  IF to_regclass('public.idx_portal_invites_intended_scope_status') IS NOT NULL THEN
    RAISE EXCEPTION 'Collision: relation public.idx_portal_invites_intended_scope_status already exists';
  END IF;
END $$;

-- Lock referenced table first (FK creation requires lock on referenced table).
LOCK TABLE public.portal_users IN SHARE ROW EXCLUSIVE MODE;
LOCK TABLE public.portal_invites IN ACCESS EXCLUSIVE MODE;

CREATE TEMP TABLE _portal_invites_intended_user_baseline (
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
  column_privs_hash_ex_newcol text NOT NULL,

  app_triggers_json jsonb NOT NULL,
  internal_trigger_count bigint NOT NULL,

  fn_accept_oid oid NOT NULL,
  fn_revoke_oid oid NOT NULL,
  fn_remove_oid oid NOT NULL,
  fn_grant_oid oid NOT NULL,

  fn_accept_md5 text NOT NULL,
  fn_revoke_md5 text NOT NULL,
  fn_remove_md5 text NOT NULL,
  fn_grant_md5 text NOT NULL,

  fn_accept_owner text NOT NULL,
  fn_revoke_owner text NOT NULL,
  fn_remove_owner text NOT NULL,
  fn_grant_owner text NOT NULL,

  fn_accept_secdef boolean NOT NULL,
  fn_revoke_secdef boolean NOT NULL,
  fn_remove_secdef boolean NOT NULL,
  fn_grant_secdef boolean NOT NULL,

  fn_accept_cfg text NOT NULL,
  fn_revoke_cfg text NOT NULL,
  fn_remove_cfg text NOT NULL,
  fn_grant_cfg text NOT NULL,

  fn_accept_acl text NOT NULL,
  fn_revoke_acl text NOT NULL,
  fn_remove_acl text NOT NULL,
  fn_grant_acl text NOT NULL,

  fn_accept_public_exec boolean NOT NULL,
  fn_revoke_public_exec boolean NOT NULL,
  fn_remove_public_exec boolean NOT NULL,
  fn_grant_public_exec boolean NOT NULL,

  fn_accept_public_exec_go boolean NOT NULL,
  fn_revoke_public_exec_go boolean NOT NULL,
  fn_remove_public_exec_go boolean NOT NULL,
  fn_grant_public_exec_go boolean NOT NULL,

  fn_accept_anon_exec boolean NOT NULL,
  fn_revoke_anon_exec boolean NOT NULL,
  fn_remove_anon_exec boolean NOT NULL,
  fn_grant_anon_exec boolean NOT NULL,

  fn_accept_anon_exec_go boolean NOT NULL,
  fn_revoke_anon_exec_go boolean NOT NULL,
  fn_remove_anon_exec_go boolean NOT NULL,
  fn_grant_anon_exec_go boolean NOT NULL,

  fn_accept_auth_exec boolean NOT NULL,
  fn_revoke_auth_exec boolean NOT NULL,
  fn_remove_auth_exec boolean NOT NULL,
  fn_grant_auth_exec boolean NOT NULL,

  fn_accept_auth_exec_go boolean NOT NULL,
  fn_revoke_auth_exec_go boolean NOT NULL,
  fn_remove_auth_exec_go boolean NOT NULL,
  fn_grant_auth_exec_go boolean NOT NULL,

  fn_accept_sr_exec boolean NOT NULL,
  fn_revoke_sr_exec boolean NOT NULL,
  fn_remove_sr_exec boolean NOT NULL,
  fn_grant_sr_exec boolean NOT NULL,

  fn_accept_sr_exec_go boolean NOT NULL,
  fn_revoke_sr_exec_go boolean NOT NULL,
  fn_remove_sr_exec_go boolean NOT NULL,
  fn_grant_sr_exec_go boolean NOT NULL,

  fn_accept_pg_exec boolean NOT NULL,
  fn_revoke_pg_exec boolean NOT NULL,
  fn_remove_pg_exec boolean NOT NULL,
  fn_grant_pg_exec boolean NOT NULL,

  fn_accept_pg_exec_go boolean NOT NULL,
  fn_revoke_pg_exec_go boolean NOT NULL,
  fn_remove_pg_exec_go boolean NOT NULL,
  fn_grant_pg_exec_go boolean NOT NULL,

  tsa_count bigint NOT NULL,
  csa_count bigint NOT NULL
) ON COMMIT DROP;

INSERT INTO _portal_invites_intended_user_baseline
WITH
fn_accept AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='accept_portal_invite_atomic'
    AND pg_get_function_identity_arguments(p.oid)='p_invite_token text, p_portal_user_id bigint, p_user_email text'
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, tenant_slug text, reason text)'
),
fn_revoke AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='revoke_pending_portal_invites_except'
    AND pg_get_function_identity_arguments(p.oid)='p_email text, p_tenant_slug text, p_keep_invite_token text'
    AND pg_get_function_result(p.oid)='integer'
),
fn_remove AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='remove_client_workspace_membership_atomic'
    AND pg_get_function_identity_arguments(p.oid)='p_portal_user_id bigint, p_tenant_slug text'
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, reason text)'
),
fn_grant AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='grant_client_workspace_access_admin_atomic'
    AND pg_get_function_identity_arguments(p.oid)='p_portal_user_id bigint, p_tenant_slug text'
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, reason text)'
)
SELECT
  (SELECT COUNT(*) FROM public.portal_invites),
  (SELECT md5(COALESCE(string_agg(md5(to_jsonb(pi)::text), ',' ORDER BY pi.id), '')) FROM public.portal_invites pi),

  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'ordinal', c.ordinal_position,
      'name', c.column_name,
      'data_type', c.data_type,
      'is_nullable', c.is_nullable,
      'column_default', c.column_default
    ) ORDER BY c.ordinal_position), '[]'::jsonb)
    FROM information_schema.columns c
    WHERE c.table_schema='public' AND c.table_name='portal_invites'
  ),
  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'name', con.conname,
      'type', con.contype,
      'validated', con.convalidated,
      'def', pg_get_constraintdef(con.oid, true)
    ) ORDER BY con.conname), '[]'::jsonb)
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
  ),
  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'name', i.indexname,
      'def', i.indexdef
    ) ORDER BY i.indexname), '[]'::jsonb)
    FROM pg_indexes i
    WHERE i.schemaname='public' AND i.tablename='portal_invites'
  ),

  (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid='public.portal_invites'::regclass),
  (SELECT c.relforcerowsecurity FROM pg_class c WHERE c.oid='public.portal_invites'::regclass),
  (SELECT COUNT(*) FROM pg_policies p WHERE p.schemaname='public' AND p.tablename='portal_invites'),
  (SELECT COALESCE(c.relacl::text, 'NULL') FROM pg_class c WHERE c.oid='public.portal_invites'::regclass),
  (
    SELECT md5(COALESCE(string_agg(
      format('%s|%s|%s|%s', grantee, privilege_type, is_grantable, grantor),
      ',' ORDER BY grantee, privilege_type, is_grantable, grantor
    ), ''))
    FROM information_schema.role_table_grants
    WHERE table_schema='public' AND table_name='portal_invites'
  ),
  (
    SELECT md5(COALESCE(string_agg(
      format('%s|%s|%s|%s|%s', grantee, column_name, privilege_type, is_grantable, grantor),
      ',' ORDER BY grantee, column_name, privilege_type, is_grantable, grantor
    ), ''))
    FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='portal_invites'
      AND column_name <> 'intended_portal_user_id'
  ),

  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'table', format('%I.%I', n.nspname, c.relname),
      'name', t.tgname,
      'enabled', t.tgenabled,
      'definition', pg_get_triggerdef(t.oid, true)
    ) ORDER BY n.nspname, c.relname, t.tgname), '[]'::jsonb)
    FROM pg_trigger t
    JOIN pg_class c ON c.oid=t.tgrelid
    JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public'
      AND c.relname IN ('portal_invites','portal_users')
      AND NOT t.tgisinternal
  ),
  (
    SELECT COUNT(*)
    FROM pg_trigger t
    JOIN pg_class c ON c.oid=t.tgrelid
    JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public'
      AND c.relname IN ('portal_invites','portal_users')
      AND t.tgisinternal
  ),

  (SELECT oid FROM fn_accept),
  (SELECT oid FROM fn_revoke),
  (SELECT oid FROM fn_remove),
  (SELECT oid FROM fn_grant),

  (SELECT md5(pg_get_functiondef(oid)) FROM pg_proc WHERE oid=(SELECT oid FROM fn_accept)),
  (SELECT md5(pg_get_functiondef(oid)) FROM pg_proc WHERE oid=(SELECT oid FROM fn_revoke)),
  (SELECT md5(pg_get_functiondef(oid)) FROM pg_proc WHERE oid=(SELECT oid FROM fn_remove)),
  (SELECT md5(pg_get_functiondef(oid)) FROM pg_proc WHERE oid=(SELECT oid FROM fn_grant)),

  (SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE oid=(SELECT oid FROM fn_accept)),
  (SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE oid=(SELECT oid FROM fn_revoke)),
  (SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE oid=(SELECT oid FROM fn_remove)),
  (SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE oid=(SELECT oid FROM fn_grant)),

  (SELECT prosecdef FROM pg_proc WHERE oid=(SELECT oid FROM fn_accept)),
  (SELECT prosecdef FROM pg_proc WHERE oid=(SELECT oid FROM fn_revoke)),
  (SELECT prosecdef FROM pg_proc WHERE oid=(SELECT oid FROM fn_remove)),
  (SELECT prosecdef FROM pg_proc WHERE oid=(SELECT oid FROM fn_grant)),

  (SELECT COALESCE(array_to_string(proconfig, ','), 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_accept)),
  (SELECT COALESCE(array_to_string(proconfig, ','), 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_revoke)),
  (SELECT COALESCE(array_to_string(proconfig, ','), 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_remove)),
  (SELECT COALESCE(array_to_string(proconfig, ','), 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_grant)),

  (SELECT COALESCE(proacl::text, 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_accept)),
  (SELECT COALESCE(proacl::text, 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_revoke)),
  (SELECT COALESCE(proacl::text, 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_remove)),
  (SELECT COALESCE(proacl::text, 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_grant)),

  (SELECT has_function_privilege('public', (SELECT oid FROM fn_accept), 'EXECUTE')),
  (SELECT has_function_privilege('public', (SELECT oid FROM fn_revoke), 'EXECUTE')),
  (SELECT has_function_privilege('public', (SELECT oid FROM fn_remove), 'EXECUTE')),
  (SELECT has_function_privilege('public', (SELECT oid FROM fn_grant), 'EXECUTE')),

  (SELECT has_function_privilege('public', (SELECT oid FROM fn_accept), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('public', (SELECT oid FROM fn_revoke), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('public', (SELECT oid FROM fn_remove), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('public', (SELECT oid FROM fn_grant), 'EXECUTE WITH GRANT OPTION')),

  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_accept), 'EXECUTE')),
  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_revoke), 'EXECUTE')),
  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_remove), 'EXECUTE')),
  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_grant), 'EXECUTE')),

  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_accept), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_revoke), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_remove), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('anon', (SELECT oid FROM fn_grant), 'EXECUTE WITH GRANT OPTION')),

  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_accept), 'EXECUTE')),
  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_revoke), 'EXECUTE')),
  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_remove), 'EXECUTE')),
  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_grant), 'EXECUTE')),

  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_accept), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_revoke), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_remove), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('authenticated', (SELECT oid FROM fn_grant), 'EXECUTE WITH GRANT OPTION')),

  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_accept), 'EXECUTE')),
  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_revoke), 'EXECUTE')),
  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_remove), 'EXECUTE')),
  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_grant), 'EXECUTE')),

  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_accept), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_revoke), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_remove), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('service_role', (SELECT oid FROM fn_grant), 'EXECUTE WITH GRANT OPTION')),

  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_accept), 'EXECUTE')),
  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_revoke), 'EXECUTE')),
  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_remove), 'EXECUTE')),
  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_grant), 'EXECUTE')),

  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_accept), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_revoke), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_remove), 'EXECUTE WITH GRANT OPTION')),
  (SELECT has_function_privilege('postgres', (SELECT oid FROM fn_grant), 'EXECUTE WITH GRANT OPTION')),

  (SELECT COUNT(*) FROM public.tenant_service_assignments),
  (SELECT COUNT(*) FROM public.client_service_access);

DO $$
DECLARE
  v record;
BEGIN
  SELECT * INTO v FROM _portal_invites_intended_user_baseline LIMIT 1;

  IF v.fn_accept_oid IS NULL OR v.fn_revoke_oid IS NULL OR v.fn_remove_oid IS NULL OR v.fn_grant_oid IS NULL THEN
    RAISE EXCEPTION 'One or more required legacy RPCs missing';
  END IF;

  IF v.fn_accept_md5 IS DISTINCT FROM 'b918ba2a723cea36ee7ae3eaa534001d'
     OR v.fn_revoke_md5 IS DISTINCT FROM '2439c2e79b1d2112c5039f21b53df483'
     OR v.fn_remove_md5 IS DISTINCT FROM '7c04d531da4ac0c6884cc6623e86a192'
     OR v.fn_grant_md5 IS DISTINCT FROM 'fc5652e766be31a3f381be7825c4b6fe' THEN
    RAISE EXCEPTION 'Legacy RPC fingerprint mismatch';
  END IF;

  IF v.fn_accept_owner IS DISTINCT FROM 'postgres'
     OR v.fn_revoke_owner IS DISTINCT FROM 'postgres'
     OR v.fn_remove_owner IS DISTINCT FROM 'postgres'
     OR v.fn_grant_owner IS DISTINCT FROM 'postgres' THEN
    RAISE EXCEPTION 'Legacy RPC owner mismatch';
  END IF;

  IF v.fn_accept_secdef IS DISTINCT FROM true
     OR v.fn_revoke_secdef IS DISTINCT FROM true
     OR v.fn_remove_secdef IS DISTINCT FROM true
     OR v.fn_grant_secdef IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Legacy RPC SECURITY DEFINER mismatch';
  END IF;

  IF position('search_path=public, pg_temp' in v.fn_accept_cfg) = 0
     OR position('search_path=public, pg_temp' in v.fn_revoke_cfg) = 0
     OR position('search_path=public, pg_temp' in v.fn_remove_cfg) = 0
     OR position('search_path=public, pg_temp' in v.fn_grant_cfg) = 0 THEN
    RAISE EXCEPTION 'Legacy RPC search_path mismatch';
  END IF;

  IF v.fn_accept_public_exec OR v.fn_revoke_public_exec OR v.fn_remove_public_exec OR v.fn_grant_public_exec
     OR v.fn_accept_public_exec_go OR v.fn_revoke_public_exec_go OR v.fn_remove_public_exec_go OR v.fn_grant_public_exec_go THEN
    RAISE EXCEPTION 'Unexpected PUBLIC function privileges';
  END IF;

  IF v.fn_accept_anon_exec OR v.fn_revoke_anon_exec OR v.fn_remove_anon_exec OR v.fn_grant_anon_exec
     OR v.fn_accept_anon_exec_go OR v.fn_revoke_anon_exec_go OR v.fn_remove_anon_exec_go OR v.fn_grant_anon_exec_go THEN
    RAISE EXCEPTION 'Unexpected anon function privileges';
  END IF;

  IF v.fn_accept_auth_exec OR v.fn_revoke_auth_exec OR v.fn_remove_auth_exec OR v.fn_grant_auth_exec
     OR v.fn_accept_auth_exec_go OR v.fn_revoke_auth_exec_go OR v.fn_remove_auth_exec_go OR v.fn_grant_auth_exec_go THEN
    RAISE EXCEPTION 'Unexpected authenticated function privileges';
  END IF;

  IF NOT v.fn_accept_sr_exec OR NOT v.fn_revoke_sr_exec OR NOT v.fn_remove_sr_exec OR NOT v.fn_grant_sr_exec THEN
    RAISE EXCEPTION 'Missing service_role EXECUTE privilege';
  END IF;

  IF v.fn_accept_sr_exec_go OR v.fn_revoke_sr_exec_go OR v.fn_remove_sr_exec_go OR v.fn_grant_sr_exec_go THEN
    RAISE EXCEPTION 'Unexpected service_role grant option';
  END IF;

  IF NOT v.fn_accept_pg_exec OR NOT v.fn_revoke_pg_exec OR NOT v.fn_remove_pg_exec OR NOT v.fn_grant_pg_exec THEN
    RAISE EXCEPTION 'Missing postgres effective EXECUTE privilege';
  END IF;

  IF NOT v.fn_accept_pg_exec_go OR NOT v.fn_revoke_pg_exec_go OR NOT v.fn_remove_pg_exec_go OR NOT v.fn_grant_pg_exec_go THEN
    RAISE EXCEPTION 'Missing postgres EXECUTE WITH GRANT OPTION effective privilege';
  END IF;

  IF (SELECT COUNT(*) FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites') <> 10 THEN
    RAISE EXCEPTION 'Expected 10 portal_invites indexes pre-migration';
  END IF;

  IF (SELECT COUNT(*) FROM pg_constraint WHERE conrelid='public.portal_invites'::regclass) <> 6 THEN
    RAISE EXCEPTION 'Expected 6 portal_invites constraints pre-migration';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
      AND con.contype='c'
      AND con.convalidated
      AND pg_get_constraintdef(con.oid, true) = 'CHECK (service_type IS NULL)'
  ) THEN
    RAISE EXCEPTION 'Pre-activation safeguard missing or changed';
  END IF;

  IF EXISTS (SELECT 1 FROM public.portal_invites WHERE service_type IS NOT NULL) THEN
    RAISE EXCEPTION 'Expected zero explicitly scoped invitations pre-migration';
  END IF;

  IF v.tsa_count <> 0 OR v.csa_count <> 0 THEN
    RAISE EXCEPTION 'Foundation tables must be empty pre-migration';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger t
    WHERE t.tgrelid='public.portal_invites'::regclass
      AND t.tgname='trg_portal_invites_set_updated_at'
      AND NOT t.tgisinternal
      AND t.tgenabled='O'
      AND t.tgfoid='public.set_portal_invites_updated_at'::regproc
      AND (t.tgtype & 1) = 1   -- row-level
      AND (t.tgtype & 2) = 2   -- BEFORE
      AND (t.tgtype & 16) = 16 -- UPDATE
      AND (t.tgtype & 4) = 0   -- not INSERT
      AND (t.tgtype & 8) = 0   -- not DELETE
      AND (t.tgtype & 32) = 0  -- not TRUNCATE
  ) THEN
    RAISE EXCEPTION 'Expected application trigger trg_portal_invites_set_updated_at with BEFORE UPDATE ROW semantics';
  END IF;
END $$;

ALTER TABLE public.portal_invites
  ADD COLUMN intended_portal_user_id BIGINT NULL;

ALTER TABLE public.portal_invites
  ADD CONSTRAINT portal_invites_intended_portal_user_id_fkey
  FOREIGN KEY (intended_portal_user_id)
  REFERENCES public.portal_users(id)
  ON DELETE RESTRICT;

ALTER TABLE public.portal_invites
  ADD CONSTRAINT portal_invites_service_type_intended_user_consistency_check
  CHECK (
    (service_type IS NULL AND intended_portal_user_id IS NULL)
    OR
    (service_type IS NOT NULL AND intended_portal_user_id IS NOT NULL)
  );

CREATE INDEX idx_portal_invites_intended_scope_status
  ON public.portal_invites (
    intended_portal_user_id,
    tenant_slug,
    invite_type,
    service_type,
    status
  )
  WHERE intended_portal_user_id IS NOT NULL
    AND revoked_at IS NULL;

DO $$
DECLARE
  v record;

  v_cols_now jsonb;
  v_cons_now jsonb;
  v_idx_now jsonb;

  v_count_now bigint;
  v_fp_now text;

  v_intended_nonnull bigint;
  v_service_nonnull bigint;

  v_intended_attnum int2;
  v_users_id_attnum int2;
  v_fk_oid oid;

  v_fk_conrelid oid;
  v_fk_confrelid oid;
  v_fk_contype "char";
  v_fk_valid boolean;
  v_fk_del "char";
  v_fk_upd "char";
  v_fk_deferrable boolean;
  v_fk_deferred boolean;
  v_fk_conkey int2[];
  v_fk_confkey int2[];

  v_rls boolean;
  v_forcerls boolean;
  v_policy_count bigint;
  v_relacl text;
  v_table_privs_hash text;
  v_col_privs_hash_ex_new text;

  v_attacl aclitem[];

  v_app_triggers_now jsonb;
  v_internal_trigger_count_now bigint;
  v_fk_internal_trigger_count bigint;
  v_fk_check_ins_count bigint;
  v_fk_check_upd_count bigint;
  v_fk_restrict_del_count bigint;
  v_fk_noaction_upd_count bigint;

  v_accept_md5 text;
  v_revoke_md5 text;
  v_remove_md5 text;
  v_grant_md5 text;

  v_accept_owner text;
  v_revoke_owner text;
  v_remove_owner text;
  v_grant_owner text;

  v_accept_secdef boolean;
  v_revoke_secdef boolean;
  v_remove_secdef boolean;
  v_grant_secdef boolean;

  v_accept_cfg text;
  v_revoke_cfg text;
  v_remove_cfg text;
  v_grant_cfg text;

  v_accept_acl text;
  v_revoke_acl text;
  v_remove_acl text;
  v_grant_acl text;

  v_accept_public_exec boolean;
  v_revoke_public_exec boolean;
  v_remove_public_exec boolean;
  v_grant_public_exec boolean;

  v_accept_public_exec_go boolean;
  v_revoke_public_exec_go boolean;
  v_remove_public_exec_go boolean;
  v_grant_public_exec_go boolean;

  v_accept_anon_exec boolean;
  v_revoke_anon_exec boolean;
  v_remove_anon_exec boolean;
  v_grant_anon_exec boolean;

  v_accept_anon_exec_go boolean;
  v_revoke_anon_exec_go boolean;
  v_remove_anon_exec_go boolean;
  v_grant_anon_exec_go boolean;

  v_accept_auth_exec boolean;
  v_revoke_auth_exec boolean;
  v_remove_auth_exec boolean;
  v_grant_auth_exec boolean;

  v_accept_auth_exec_go boolean;
  v_revoke_auth_exec_go boolean;
  v_remove_auth_exec_go boolean;
  v_grant_auth_exec_go boolean;

  v_accept_sr_exec boolean;
  v_revoke_sr_exec boolean;
  v_remove_sr_exec boolean;
  v_grant_sr_exec boolean;

  v_accept_sr_exec_go boolean;
  v_revoke_sr_exec_go boolean;
  v_remove_sr_exec_go boolean;
  v_grant_sr_exec_go boolean;

  v_accept_pg_exec boolean;
  v_revoke_pg_exec boolean;
  v_remove_pg_exec boolean;
  v_grant_pg_exec boolean;

  v_accept_pg_exec_go boolean;
  v_revoke_pg_exec_go boolean;
  v_remove_pg_exec_go boolean;
  v_grant_pg_exec_go boolean;

  v_tsa_now bigint;
  v_csa_now bigint;

  v_idx_def text;
  v_idx_valid boolean;
  v_idx_ready boolean;
  v_idx_unique boolean;

  v_consistency_def text;
BEGIN
  SELECT * INTO v FROM _portal_invites_intended_user_baseline LIMIT 1;

  IF (SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='portal_invites') <> 16 THEN
    RAISE EXCEPTION 'Final column count mismatch (expected 16)';
  END IF;

  IF (SELECT COUNT(*) FROM pg_constraint WHERE conrelid='public.portal_invites'::regclass) <> 8 THEN
    RAISE EXCEPTION 'Final constraint count mismatch (expected 8)';
  END IF;

  IF (SELECT COUNT(*) FROM pg_constraint WHERE conrelid='public.portal_invites'::regclass AND convalidated) <> 8 THEN
    RAISE EXCEPTION 'Final validated constraint count mismatch (expected 8 validated)';
  END IF;

  IF (SELECT COUNT(*) FROM pg_indexes WHERE schemaname='public' AND tablename='portal_invites') <> 11 THEN
    RAISE EXCEPTION 'Final index count mismatch (expected 11)';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='portal_invites'
      AND column_name='intended_portal_user_id'
      AND data_type='bigint'
      AND is_nullable='YES'
      AND column_default IS NULL
  ) THEN
    RAISE EXCEPTION 'intended_portal_user_id definition mismatch';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'ordinal', c.ordinal_position,
    'name', c.column_name,
    'data_type', c.data_type,
    'is_nullable', c.is_nullable,
    'column_default', c.column_default
  ) ORDER BY c.ordinal_position), '[]'::jsonb)
  INTO v_cols_now
  FROM information_schema.columns c
  WHERE c.table_schema='public'
    AND c.table_name='portal_invites'
    AND c.column_name <> 'intended_portal_user_id';

  IF v_cols_now IS DISTINCT FROM v.existing_columns THEN
    RAISE EXCEPTION 'Existing column definitions changed unexpectedly';
  END IF;

  SELECT a.attnum
  INTO v_intended_attnum
  FROM pg_attribute a
  WHERE a.attrelid='public.portal_invites'::regclass
    AND a.attname='intended_portal_user_id'
    AND NOT a.attisdropped;

  SELECT a.attnum
  INTO v_users_id_attnum
  FROM pg_attribute a
  WHERE a.attrelid='public.portal_users'::regclass
    AND a.attname='id'
    AND NOT a.attisdropped;

  SELECT con.oid, con.conrelid, con.confrelid, con.contype, con.convalidated,
         con.confdeltype, con.confupdtype, con.condeferrable, con.condeferred,
         con.conkey, con.confkey
  INTO v_fk_oid, v_fk_conrelid, v_fk_confrelid, v_fk_contype, v_fk_valid,
       v_fk_del, v_fk_upd, v_fk_deferrable, v_fk_deferred,
       v_fk_conkey, v_fk_confkey
  FROM pg_constraint con
  WHERE con.conrelid='public.portal_invites'::regclass
    AND con.conname='portal_invites_intended_portal_user_id_fkey';

  IF v_fk_oid IS NULL THEN
    RAISE EXCEPTION 'FK constraint missing';
  END IF;

  IF v_fk_conrelid <> 'public.portal_invites'::regclass
     OR v_fk_confrelid <> 'public.portal_users'::regclass
     OR v_fk_contype <> 'f'
     OR v_fk_valid IS DISTINCT FROM true
     OR v_fk_del <> 'r'
     OR v_fk_upd <> 'a'
     OR v_fk_deferrable IS DISTINCT FROM false
     OR v_fk_deferred IS DISTINCT FROM false
     OR v_fk_conkey IS DISTINCT FROM ARRAY[v_intended_attnum]::int2[]
     OR v_fk_confkey IS DISTINCT FROM ARRAY[v_users_id_attnum]::int2[] THEN
    RAISE EXCEPTION 'FK structural verification failed';
  END IF;

  SELECT pg_get_expr(con.conbin, con.conrelid, false)
  INTO v_consistency_def
  FROM pg_constraint con
  WHERE con.conrelid='public.portal_invites'::regclass
    AND con.conname='portal_invites_service_type_intended_user_consistency_check'
    AND con.contype='c'
    AND con.convalidated;

  IF v_consistency_def IS NULL THEN
    RAISE EXCEPTION 'Consistency check constraint missing/invalid';
  END IF;

  IF v_consistency_def
     <> '(((service_type IS NULL) AND (intended_portal_user_id IS NULL)) OR ((service_type IS NOT NULL) AND (intended_portal_user_id IS NOT NULL)))' THEN
    RAISE EXCEPTION 'Consistency check definition mismatch: %', v_consistency_def;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
      AND con.contype='c'
      AND con.convalidated
      AND pg_get_constraintdef(con.oid, true) = 'CHECK (service_type IS NULL)'
  ) THEN
    RAISE EXCEPTION 'Pre-activation safeguard changed unexpectedly';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', con.conname,
    'type', con.contype,
    'validated', con.convalidated,
    'def', pg_get_constraintdef(con.oid, true)
  ) ORDER BY con.conname), '[]'::jsonb)
  INTO v_cons_now
  FROM pg_constraint con
  WHERE con.conrelid='public.portal_invites'::regclass
    AND con.conname NOT IN (
      'portal_invites_intended_portal_user_id_fkey',
      'portal_invites_service_type_intended_user_consistency_check'
    );

  IF v_cons_now IS DISTINCT FROM v.existing_constraints THEN
    RAISE EXCEPTION 'Existing constraints changed unexpectedly';
  END IF;

  SELECT i.indisvalid, i.indisready, i.indisunique, pg_get_indexdef(i.indexrelid)
  INTO v_idx_valid, v_idx_ready, v_idx_unique, v_idx_def
  FROM pg_index i
  JOIN pg_class c ON c.oid=i.indexrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public'
    AND c.relname='idx_portal_invites_intended_scope_status'
    AND i.indrelid='public.portal_invites'::regclass;

  IF v_idx_def IS NULL
     OR v_idx_valid IS DISTINCT FROM true
     OR v_idx_ready IS DISTINCT FROM true
     OR v_idx_unique IS DISTINCT FROM false
     OR v_idx_def NOT ILIKE '%(intended_portal_user_id, tenant_slug, invite_type, service_type, status)%'
     OR v_idx_def NOT ILIKE '%WHERE ((intended_portal_user_id IS NOT NULL) AND (revoked_at IS NULL))%' THEN
    RAISE EXCEPTION 'New index verification failed';
  END IF;

  IF (SELECT COUNT(*) FROM pg_index i WHERE i.indrelid='public.portal_invites'::regclass AND i.indisvalid AND i.indisready) <> 11 THEN
    RAISE EXCEPTION 'Expected all 11 portal_invites indexes to be valid and ready';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('name', i.indexname, 'def', i.indexdef) ORDER BY i.indexname), '[]'::jsonb)
  INTO v_idx_now
  FROM pg_indexes i
  WHERE i.schemaname='public'
    AND i.tablename='portal_invites'
    AND i.indexname <> 'idx_portal_invites_intended_scope_status';

  IF v_idx_now IS DISTINCT FROM v.existing_indexes THEN
    RAISE EXCEPTION 'Existing indexes changed unexpectedly';
  END IF;

  SELECT COUNT(*) INTO v_count_now FROM public.portal_invites;
  IF v_count_now IS DISTINCT FROM v.invite_count THEN
    RAISE EXCEPTION 'Row count changed unexpectedly';
  END IF;

  SELECT md5(COALESCE(string_agg(md5((to_jsonb(pi) - 'intended_portal_user_id')::text), ',' ORDER BY pi.id), ''))
  INTO v_fp_now
  FROM public.portal_invites pi;

  IF v_fp_now IS DISTINCT FROM v.invite_fingerprint THEN
    RAISE EXCEPTION 'Row fingerprint changed unexpectedly';
  END IF;

  SELECT COUNT(*) INTO v_intended_nonnull
  FROM public.portal_invites
  WHERE intended_portal_user_id IS NOT NULL;

  SELECT COUNT(*) INTO v_service_nonnull
  FROM public.portal_invites
  WHERE service_type IS NOT NULL;

  IF v_intended_nonnull <> 0 OR v_service_nonnull <> 0 THEN
    RAISE EXCEPTION 'Expected zero non-null service_type and intended_portal_user_id values';
  END IF;

  SELECT a.attacl
  INTO v_attacl
  FROM pg_attribute a
  WHERE a.attrelid='public.portal_invites'::regclass
    AND a.attname='intended_portal_user_id'
    AND NOT a.attisdropped;

  IF v_attacl IS NOT NULL AND COALESCE(array_length(v_attacl, 1), 0) > 0 THEN
    RAISE EXCEPTION 'Unexpected explicit column ACL on intended_portal_user_id';
  END IF;

  SELECT c.relrowsecurity, c.relforcerowsecurity, COALESCE(c.relacl::text, 'NULL')
  INTO v_rls, v_forcerls, v_relacl
  FROM pg_class c
  WHERE c.oid='public.portal_invites'::regclass;

  SELECT COUNT(*)
  INTO v_policy_count
  FROM pg_policies p
  WHERE p.schemaname='public' AND p.tablename='portal_invites';

  IF v_rls IS DISTINCT FROM v.rls_enabled
     OR v_forcerls IS DISTINCT FROM v.force_rls
     OR v_policy_count IS DISTINCT FROM v.policy_count
     OR v_relacl IS DISTINCT FROM v.relacl_text THEN
    RAISE EXCEPTION 'RLS/policy/relacl changed unexpectedly';
  END IF;

  SELECT md5(COALESCE(string_agg(
    format('%s|%s|%s|%s', grantee, privilege_type, is_grantable, grantor),
    ',' ORDER BY grantee, privilege_type, is_grantable, grantor
  ), ''))
  INTO v_table_privs_hash
  FROM information_schema.role_table_grants
  WHERE table_schema='public'
    AND table_name='portal_invites';

  IF v_table_privs_hash IS DISTINCT FROM v.table_privs_hash THEN
    RAISE EXCEPTION 'Table privileges changed unexpectedly';
  END IF;

  SELECT md5(COALESCE(string_agg(
    format('%s|%s|%s|%s|%s', grantee, column_name, privilege_type, is_grantable, grantor),
    ',' ORDER BY grantee, column_name, privilege_type, is_grantable, grantor
  ), ''))
  INTO v_col_privs_hash_ex_new
  FROM information_schema.column_privileges
  WHERE table_schema='public'
    AND table_name='portal_invites'
    AND column_name <> 'intended_portal_user_id';

  IF v_col_privs_hash_ex_new IS DISTINCT FROM v.column_privs_hash_ex_newcol THEN
    RAISE EXCEPTION 'Legacy-column privilege surface changed unexpectedly';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'table', format('%I.%I', n.nspname, c.relname),
    'name', t.tgname,
    'enabled', t.tgenabled,
    'definition', pg_get_triggerdef(t.oid, true)
  ) ORDER BY n.nspname, c.relname, t.tgname), '[]'::jsonb)
  INTO v_app_triggers_now
  FROM pg_trigger t
  JOIN pg_class c ON c.oid=t.tgrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public'
    AND c.relname IN ('portal_invites','portal_users')
    AND NOT t.tgisinternal;

  IF v_app_triggers_now IS DISTINCT FROM v.app_triggers_json THEN
    RAISE EXCEPTION 'Application triggers changed unexpectedly';
  END IF;

  SELECT COUNT(*)
  INTO v_internal_trigger_count_now
  FROM pg_trigger t
  JOIN pg_class c ON c.oid=t.tgrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public'
    AND c.relname IN ('portal_invites','portal_users')
    AND t.tgisinternal;

  SELECT COUNT(*)
  INTO v_fk_internal_trigger_count
  FROM pg_trigger t
  WHERE t.tgisinternal
    AND t.tgconstraint = v_fk_oid
    AND t.tgrelid IN ('public.portal_invites'::regclass, 'public.portal_users'::regclass)
    AND t.tgenabled = 'O'
    AND t.tgfoid IN (
      'pg_catalog."RI_FKey_check_ins"'::regproc,
      'pg_catalog."RI_FKey_check_upd"'::regproc,
      'pg_catalog."RI_FKey_restrict_del"'::regproc,
      'pg_catalog."RI_FKey_noaction_upd"'::regproc
    );

  IF v_fk_internal_trigger_count <> 4 THEN
    RAISE EXCEPTION 'Expected 4 enabled internal FK triggers for new constraint';
  END IF;

  SELECT COUNT(*) INTO v_fk_check_ins_count
  FROM pg_trigger t
  WHERE t.tgisinternal
    AND t.tgconstraint = v_fk_oid
    AND t.tgrelid = 'public.portal_invites'::regclass
    AND t.tgenabled = 'O'
    AND t.tgfoid = 'pg_catalog."RI_FKey_check_ins"'::regproc;

  SELECT COUNT(*) INTO v_fk_check_upd_count
  FROM pg_trigger t
  WHERE t.tgisinternal
    AND t.tgconstraint = v_fk_oid
    AND t.tgrelid = 'public.portal_invites'::regclass
    AND t.tgenabled = 'O'
    AND t.tgfoid = 'pg_catalog."RI_FKey_check_upd"'::regproc;

  SELECT COUNT(*) INTO v_fk_restrict_del_count
  FROM pg_trigger t
  WHERE t.tgisinternal
    AND t.tgconstraint = v_fk_oid
    AND t.tgrelid = 'public.portal_users'::regclass
    AND t.tgenabled = 'O'
    AND t.tgfoid = 'pg_catalog."RI_FKey_restrict_del"'::regproc;

  SELECT COUNT(*) INTO v_fk_noaction_upd_count
  FROM pg_trigger t
  WHERE t.tgisinternal
    AND t.tgconstraint = v_fk_oid
    AND t.tgrelid = 'public.portal_users'::regclass
    AND t.tgenabled = 'O'
    AND t.tgfoid = 'pg_catalog."RI_FKey_noaction_upd"'::regproc;

  IF v_fk_check_ins_count <> 1
     OR v_fk_check_upd_count <> 1
     OR v_fk_restrict_del_count <> 1
     OR v_fk_noaction_upd_count <> 1 THEN
    RAISE EXCEPTION 'FK trigger relation/function/state verification failed';
  END IF;

  IF v_internal_trigger_count_now IS DISTINCT FROM (v.internal_trigger_count + 4) THEN
    RAISE EXCEPTION 'Unexpected internal trigger count change (expected baseline + 4)';
  END IF;

  -- legacy RPC verification post-DDL
  SELECT md5(pg_get_functiondef(v.fn_accept_oid)),
         pg_get_userbyid(p.proowner),
         p.prosecdef,
         COALESCE(array_to_string(p.proconfig, ','), 'NULL'),
         COALESCE(p.proacl::text, 'NULL'),
         has_function_privilege('public', v.fn_accept_oid, 'EXECUTE'),
         has_function_privilege('public', v.fn_accept_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('anon', v.fn_accept_oid, 'EXECUTE'),
         has_function_privilege('anon', v.fn_accept_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('authenticated', v.fn_accept_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v.fn_accept_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v.fn_accept_oid, 'EXECUTE'),
         has_function_privilege('service_role', v.fn_accept_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v.fn_accept_oid, 'EXECUTE'),
         has_function_privilege('postgres', v.fn_accept_oid, 'EXECUTE WITH GRANT OPTION')
  INTO v_accept_md5, v_accept_owner, v_accept_secdef, v_accept_cfg, v_accept_acl,
       v_accept_public_exec, v_accept_public_exec_go,
       v_accept_anon_exec, v_accept_anon_exec_go,
       v_accept_auth_exec, v_accept_auth_exec_go,
       v_accept_sr_exec, v_accept_sr_exec_go,
       v_accept_pg_exec, v_accept_pg_exec_go
  FROM pg_proc p WHERE p.oid=v.fn_accept_oid;

  SELECT md5(pg_get_functiondef(v.fn_revoke_oid)),
         pg_get_userbyid(p.proowner),
         p.prosecdef,
         COALESCE(array_to_string(p.proconfig, ','), 'NULL'),
         COALESCE(p.proacl::text, 'NULL'),
         has_function_privilege('public', v.fn_revoke_oid, 'EXECUTE'),
         has_function_privilege('public', v.fn_revoke_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('anon', v.fn_revoke_oid, 'EXECUTE'),
         has_function_privilege('anon', v.fn_revoke_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('authenticated', v.fn_revoke_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v.fn_revoke_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v.fn_revoke_oid, 'EXECUTE'),
         has_function_privilege('service_role', v.fn_revoke_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v.fn_revoke_oid, 'EXECUTE'),
         has_function_privilege('postgres', v.fn_revoke_oid, 'EXECUTE WITH GRANT OPTION')
  INTO v_revoke_md5, v_revoke_owner, v_revoke_secdef, v_revoke_cfg, v_revoke_acl,
       v_revoke_public_exec, v_revoke_public_exec_go,
       v_revoke_anon_exec, v_revoke_anon_exec_go,
       v_revoke_auth_exec, v_revoke_auth_exec_go,
       v_revoke_sr_exec, v_revoke_sr_exec_go,
       v_revoke_pg_exec, v_revoke_pg_exec_go
  FROM pg_proc p WHERE p.oid=v.fn_revoke_oid;

  SELECT md5(pg_get_functiondef(v.fn_remove_oid)),
         pg_get_userbyid(p.proowner),
         p.prosecdef,
         COALESCE(array_to_string(p.proconfig, ','), 'NULL'),
         COALESCE(p.proacl::text, 'NULL'),
         has_function_privilege('public', v.fn_remove_oid, 'EXECUTE'),
         has_function_privilege('public', v.fn_remove_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('anon', v.fn_remove_oid, 'EXECUTE'),
         has_function_privilege('anon', v.fn_remove_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('authenticated', v.fn_remove_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v.fn_remove_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v.fn_remove_oid, 'EXECUTE'),
         has_function_privilege('service_role', v.fn_remove_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v.fn_remove_oid, 'EXECUTE'),
         has_function_privilege('postgres', v.fn_remove_oid, 'EXECUTE WITH GRANT OPTION')
  INTO v_remove_md5, v_remove_owner, v_remove_secdef, v_remove_cfg, v_remove_acl,
       v_remove_public_exec, v_remove_public_exec_go,
       v_remove_anon_exec, v_remove_anon_exec_go,
       v_remove_auth_exec, v_remove_auth_exec_go,
       v_remove_sr_exec, v_remove_sr_exec_go,
       v_remove_pg_exec, v_remove_pg_exec_go
  FROM pg_proc p WHERE p.oid=v.fn_remove_oid;

  SELECT md5(pg_get_functiondef(v.fn_grant_oid)),
         pg_get_userbyid(p.proowner),
         p.prosecdef,
         COALESCE(array_to_string(p.proconfig, ','), 'NULL'),
         COALESCE(p.proacl::text, 'NULL'),
         has_function_privilege('public', v.fn_grant_oid, 'EXECUTE'),
         has_function_privilege('public', v.fn_grant_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('anon', v.fn_grant_oid, 'EXECUTE'),
         has_function_privilege('anon', v.fn_grant_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('authenticated', v.fn_grant_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v.fn_grant_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v.fn_grant_oid, 'EXECUTE'),
         has_function_privilege('service_role', v.fn_grant_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v.fn_grant_oid, 'EXECUTE'),
         has_function_privilege('postgres', v.fn_grant_oid, 'EXECUTE WITH GRANT OPTION')
  INTO v_grant_md5, v_grant_owner, v_grant_secdef, v_grant_cfg, v_grant_acl,
       v_grant_public_exec, v_grant_public_exec_go,
       v_grant_anon_exec, v_grant_anon_exec_go,
       v_grant_auth_exec, v_grant_auth_exec_go,
       v_grant_sr_exec, v_grant_sr_exec_go,
       v_grant_pg_exec, v_grant_pg_exec_go
  FROM pg_proc p WHERE p.oid=v.fn_grant_oid;

  IF v_accept_md5 IS DISTINCT FROM v.fn_accept_md5
     OR v_revoke_md5 IS DISTINCT FROM v.fn_revoke_md5
     OR v_remove_md5 IS DISTINCT FROM v.fn_remove_md5
     OR v_grant_md5 IS DISTINCT FROM v.fn_grant_md5 THEN
    RAISE EXCEPTION 'Legacy RPC definitions changed unexpectedly';
  END IF;

  IF v_accept_owner IS DISTINCT FROM v.fn_accept_owner
     OR v_revoke_owner IS DISTINCT FROM v.fn_revoke_owner
     OR v_remove_owner IS DISTINCT FROM v.fn_remove_owner
     OR v_grant_owner IS DISTINCT FROM v.fn_grant_owner THEN
    RAISE EXCEPTION 'Legacy RPC owners changed unexpectedly';
  END IF;

  IF v_accept_secdef IS DISTINCT FROM v.fn_accept_secdef
     OR v_revoke_secdef IS DISTINCT FROM v.fn_revoke_secdef
     OR v_remove_secdef IS DISTINCT FROM v.fn_remove_secdef
     OR v_grant_secdef IS DISTINCT FROM v.fn_grant_secdef THEN
    RAISE EXCEPTION 'Legacy RPC SECURITY DEFINER changed unexpectedly';
  END IF;

  IF v_accept_cfg IS DISTINCT FROM v.fn_accept_cfg
     OR v_revoke_cfg IS DISTINCT FROM v.fn_revoke_cfg
     OR v_remove_cfg IS DISTINCT FROM v.fn_remove_cfg
     OR v_grant_cfg IS DISTINCT FROM v.fn_grant_cfg THEN
    RAISE EXCEPTION 'Legacy RPC search_path changed unexpectedly';
  END IF;

  IF v_accept_acl IS DISTINCT FROM v.fn_accept_acl
     OR v_revoke_acl IS DISTINCT FROM v.fn_revoke_acl
     OR v_remove_acl IS DISTINCT FROM v.fn_remove_acl
     OR v_grant_acl IS DISTINCT FROM v.fn_grant_acl THEN
    RAISE EXCEPTION 'Legacy RPC ACL changed unexpectedly';
  END IF;

  IF v_accept_public_exec OR v_revoke_public_exec OR v_remove_public_exec OR v_grant_public_exec
     OR v_accept_public_exec_go OR v_revoke_public_exec_go OR v_remove_public_exec_go OR v_grant_public_exec_go THEN
    RAISE EXCEPTION 'Unexpected PUBLIC effective privileges on legacy RPCs';
  END IF;

  IF v_accept_anon_exec OR v_revoke_anon_exec OR v_remove_anon_exec OR v_grant_anon_exec
     OR v_accept_anon_exec_go OR v_revoke_anon_exec_go OR v_remove_anon_exec_go OR v_grant_anon_exec_go THEN
    RAISE EXCEPTION 'Unexpected anon effective privileges on legacy RPCs';
  END IF;

  IF v_accept_auth_exec OR v_revoke_auth_exec OR v_remove_auth_exec OR v_grant_auth_exec
     OR v_accept_auth_exec_go OR v_revoke_auth_exec_go OR v_remove_auth_exec_go OR v_grant_auth_exec_go THEN
    RAISE EXCEPTION 'Unexpected authenticated effective privileges on legacy RPCs';
  END IF;

  IF NOT v_accept_sr_exec OR NOT v_revoke_sr_exec OR NOT v_remove_sr_exec OR NOT v_grant_sr_exec THEN
    RAISE EXCEPTION 'Missing service_role EXECUTE effective privilege on legacy RPCs';
  END IF;

  IF v_accept_sr_exec_go OR v_revoke_sr_exec_go OR v_remove_sr_exec_go OR v_grant_sr_exec_go THEN
    RAISE EXCEPTION 'Unexpected service_role EXECUTE WITH GRANT OPTION on legacy RPCs';
  END IF;

  IF NOT v_accept_pg_exec OR NOT v_revoke_pg_exec OR NOT v_remove_pg_exec OR NOT v_grant_pg_exec THEN
    RAISE EXCEPTION 'Missing postgres EXECUTE effective privilege on legacy RPCs';
  END IF;

  IF NOT v_accept_pg_exec_go OR NOT v_revoke_pg_exec_go OR NOT v_remove_pg_exec_go OR NOT v_grant_pg_exec_go THEN
    RAISE EXCEPTION 'Missing postgres EXECUTE WITH GRANT OPTION effective privilege on legacy RPCs';
  END IF;

  SELECT COUNT(*) INTO v_tsa_now FROM public.tenant_service_assignments;
  SELECT COUNT(*) INTO v_csa_now FROM public.client_service_access;

  IF v_tsa_now IS DISTINCT FROM v.tsa_count
     OR v_csa_now IS DISTINCT FROM v.csa_count THEN
    RAISE EXCEPTION 'Foundation table row counts changed unexpectedly';
  END IF;
END $$;

COMMIT;
