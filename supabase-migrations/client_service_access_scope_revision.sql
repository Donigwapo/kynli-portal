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

  SELECT r.rolbypassrls
  INTO v_bypass
  FROM pg_roles r
  WHERE r.rolname = current_user;

  IF v_bypass IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Execution role % must have BYPASSRLS=true', current_user;
  END IF;
END
$$;

DO $$
DECLARE
  v_csa_relkind "char";
  v_csa_owner text;
  v_tsa_relkind "char";
  v_tsa_owner text;
  v_inv_relkind "char";
  v_inv_owner text;
BEGIN
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_csa_relkind, v_csa_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname='public'
    AND c.relname='client_service_access';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Required table public.client_service_access does not exist';
  END IF;

  IF v_csa_relkind <> 'r' THEN
    RAISE EXCEPTION 'public.client_service_access must be ordinary table, found relkind=%', v_csa_relkind;
  END IF;

  IF v_csa_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.client_service_access owner mismatch, expected postgres found %', v_csa_owner;
  END IF;

  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_tsa_relkind, v_tsa_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname='public'
    AND c.relname='tenant_service_assignments';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Required table public.tenant_service_assignments does not exist';
  END IF;

  IF v_tsa_relkind <> 'r' THEN
    RAISE EXCEPTION 'public.tenant_service_assignments must be ordinary table, found relkind=%', v_tsa_relkind;
  END IF;

  IF v_tsa_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.tenant_service_assignments owner mismatch, expected postgres found %', v_tsa_owner;
  END IF;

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
END
$$;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND column_name='scope_revision'
  ) THEN
    RAISE EXCEPTION 'Collision: client_service_access.scope_revision already exists';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.client_service_access'::regclass
      AND con.conname='chk_csa_scope_revision_positive'
  ) THEN
    RAISE EXCEPTION 'Collision: chk_csa_scope_revision_positive already exists';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger t
    WHERE t.tgrelid='public.client_service_access'::regclass
      AND t.tgname='trg_client_service_access_updated_at'
      AND NOT t.tgisinternal
      AND t.tgenabled='O'
      AND t.tgfoid='public.set_client_service_access_updated_at'::regproc
  ) THEN
    RAISE EXCEPTION 'Expected trigger trg_client_service_access_updated_at not found or altered';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
      AND con.contype='c'
      AND con.convalidated
      AND pg_get_constraintdef(con.oid, true)='CHECK (service_type IS NULL)'
  ) THEN
    RAISE EXCEPTION 'portal_invites pre-activation safeguard missing or changed';
  END IF;
END
$$;

LOCK TABLE public.tenant_service_assignments IN SHARE MODE;
LOCK TABLE public.client_service_access IN ACCESS EXCLUSIVE MODE;
LOCK TABLE public.portal_invites IN ACCESS SHARE MODE;

CREATE TEMP TABLE _csa_scope_revision_baseline (
  csa_count bigint NOT NULL,
  tsa_count bigint NOT NULL,

  csa_columns jsonb NOT NULL,
  csa_constraints jsonb NOT NULL,
  csa_indexes jsonb NOT NULL,

  csa_column_count bigint NOT NULL,
  csa_constraint_count bigint NOT NULL,
  csa_constraint_validated_count bigint NOT NULL,
  csa_index_valid_ready_count bigint NOT NULL,

  csa_trigger_enabled "char" NOT NULL,
  csa_trigger_def text NOT NULL,

  csa_rls_enabled boolean NOT NULL,
  csa_force_rls boolean NOT NULL,
  csa_policy_count bigint NOT NULL,
  csa_relacl_text text NOT NULL,
  csa_table_privs_hash text NOT NULL,
  csa_column_privs_hash_ex_newcol text NOT NULL,

  csa_seq_acl text NOT NULL,

  csa_trigger_fn_owner text NOT NULL,
  csa_trigger_fn_secdef boolean NOT NULL,
  csa_trigger_fn_cfg text NOT NULL,
  csa_trigger_fn_acl text NOT NULL,
  csa_trigger_fn_md5 text NOT NULL,

  inv_columns jsonb NOT NULL,
  inv_constraints jsonb NOT NULL,
  inv_indexes jsonb NOT NULL,
  inv_pre_activation_def text NOT NULL
) ON COMMIT DROP;

INSERT INTO _csa_scope_revision_baseline
SELECT
  (SELECT COUNT(*) FROM public.client_service_access),
  (SELECT COUNT(*) FROM public.tenant_service_assignments),

  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'ordinal', c.ordinal_position,
      'name', c.column_name,
      'data_type', c.data_type,
      'is_nullable', c.is_nullable,
      'column_default', c.column_default
    ) ORDER BY c.ordinal_position), '[]'::jsonb)
    FROM information_schema.columns c
    WHERE c.table_schema='public'
      AND c.table_name='client_service_access'
  ),
  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'name', con.conname,
      'type', con.contype,
      'validated', con.convalidated,
      'def', pg_get_constraintdef(con.oid, true)
    ) ORDER BY con.conname), '[]'::jsonb)
    FROM pg_constraint con
    WHERE con.conrelid='public.client_service_access'::regclass
  ),
  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'name', i.indexname,
      'def', i.indexdef
    ) ORDER BY i.indexname), '[]'::jsonb)
    FROM pg_indexes i
    WHERE i.schemaname='public'
      AND i.tablename='client_service_access'
  ),

  (SELECT COUNT(*) FROM information_schema.columns c WHERE c.table_schema='public' AND c.table_name='client_service_access'),
  (SELECT COUNT(*) FROM pg_constraint con WHERE con.conrelid='public.client_service_access'::regclass),
  (SELECT COUNT(*) FROM pg_constraint con WHERE con.conrelid='public.client_service_access'::regclass AND con.convalidated),
  (SELECT COUNT(*) FROM pg_index i WHERE i.indrelid='public.client_service_access'::regclass AND i.indisvalid AND i.indisready),

  (
    SELECT t.tgenabled
    FROM pg_trigger t
    WHERE t.tgrelid='public.client_service_access'::regclass
      AND t.tgname='trg_client_service_access_updated_at'
      AND NOT t.tgisinternal
  ),
  (
    SELECT pg_get_triggerdef(t.oid, true)
    FROM pg_trigger t
    WHERE t.tgrelid='public.client_service_access'::regclass
      AND t.tgname='trg_client_service_access_updated_at'
      AND NOT t.tgisinternal
  ),

  (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid='public.client_service_access'::regclass),
  (SELECT c.relforcerowsecurity FROM pg_class c WHERE c.oid='public.client_service_access'::regclass),
  (SELECT COUNT(*) FROM pg_policies p WHERE p.schemaname='public' AND p.tablename='client_service_access'),
  (SELECT COALESCE(c.relacl::text, 'NULL') FROM pg_class c WHERE c.oid='public.client_service_access'::regclass),
  (
    SELECT md5(COALESCE(string_agg(
      format('%s|%s|%s|%s', grantee, privilege_type, is_grantable, grantor),
      ',' ORDER BY grantee, privilege_type, is_grantable, grantor
    ), ''))
    FROM information_schema.role_table_grants
    WHERE table_schema='public'
      AND table_name='client_service_access'
  ),
  (
    SELECT md5(COALESCE(string_agg(
      format('%s|%s|%s|%s|%s', grantee, column_name, privilege_type, is_grantable, grantor),
      ',' ORDER BY grantee, column_name, privilege_type, is_grantable, grantor
    ), ''))
    FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND column_name <> 'scope_revision'
  ),

  (SELECT COALESCE(c.relacl::text, 'NULL') FROM pg_class c WHERE c.oid='public.client_service_access_id_seq'::regclass),

  (
    SELECT pg_get_userbyid(p.proowner)
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.prokind='f'
      AND p.proname='set_client_service_access_updated_at'
      AND pg_get_function_identity_arguments(p.oid)=''
      AND pg_get_function_result(p.oid)='trigger'
  ),
  (
    SELECT p.prosecdef
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.prokind='f'
      AND p.proname='set_client_service_access_updated_at'
      AND pg_get_function_identity_arguments(p.oid)=''
      AND pg_get_function_result(p.oid)='trigger'
  ),
  (
    SELECT COALESCE(array_to_string(p.proconfig, ','), 'NULL')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.prokind='f'
      AND p.proname='set_client_service_access_updated_at'
      AND pg_get_function_identity_arguments(p.oid)=''
      AND pg_get_function_result(p.oid)='trigger'
  ),
  (
    SELECT COALESCE(p.proacl::text, 'NULL')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.prokind='f'
      AND p.proname='set_client_service_access_updated_at'
      AND pg_get_function_identity_arguments(p.oid)=''
      AND pg_get_function_result(p.oid)='trigger'
  ),
  (
    SELECT md5(pg_get_functiondef(p.oid))
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.prokind='f'
      AND p.proname='set_client_service_access_updated_at'
      AND pg_get_function_identity_arguments(p.oid)=''
      AND pg_get_function_result(p.oid)='trigger'
  ),

  (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'ordinal', c.ordinal_position,
      'name', c.column_name,
      'data_type', c.data_type,
      'is_nullable', c.is_nullable,
      'column_default', c.column_default
    ) ORDER BY c.ordinal_position), '[]'::jsonb)
    FROM information_schema.columns c
    WHERE c.table_schema='public'
      AND c.table_name='portal_invites'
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
    WHERE i.schemaname='public'
      AND i.tablename='portal_invites'
  ),
  (
    SELECT pg_get_constraintdef(con.oid, true)
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
      AND con.contype='c'
      AND con.convalidated
  );

DO $$
DECLARE
  v record;

  v_fn_oid oid;
BEGIN
  SELECT * INTO v FROM _csa_scope_revision_baseline LIMIT 1;

  IF v.csa_count <> 0 THEN
    RAISE EXCEPTION 'Expected public.client_service_access to be empty pre-migration';
  END IF;

  IF v.tsa_count <> 0 THEN
    RAISE EXCEPTION 'Expected public.tenant_service_assignments to remain empty pre-migration';
  END IF;

  IF v.csa_column_count <> 12 THEN
    RAISE EXCEPTION 'Expected 12 client_service_access columns pre-migration; found %', v.csa_column_count;
  END IF;

  IF v.csa_constraint_count <> 14 OR v.csa_constraint_validated_count <> 14 THEN
    RAISE EXCEPTION 'Expected 14 validated client_service_access constraints pre-migration; found total=% validated=%', v.csa_constraint_count, v.csa_constraint_validated_count;
  END IF;

  IF v.csa_index_valid_ready_count <> 5 THEN
    RAISE EXCEPTION 'Expected 5 valid/ready client_service_access indexes pre-migration; found %', v.csa_index_valid_ready_count;
  END IF;

  IF v.inv_pre_activation_def IS DISTINCT FROM 'CHECK (service_type IS NULL)' THEN
    RAISE EXCEPTION 'portal_invites pre-activation safeguard definition mismatch pre-migration: %', v.inv_pre_activation_def;
  END IF;

  IF v.csa_trigger_enabled IS DISTINCT FROM 'O' THEN
    RAISE EXCEPTION 'trg_client_service_access_updated_at must be enabled (O) pre-migration';
  END IF;

  IF v.csa_rls_enabled IS DISTINCT FROM true OR v.csa_force_rls IS DISTINCT FROM true OR v.csa_policy_count <> 0 THEN
    RAISE EXCEPTION 'client_service_access must have RLS enabled, FORCE RLS enabled, and zero policies pre-migration';
  END IF;

  IF v.csa_trigger_fn_owner IS DISTINCT FROM 'postgres' THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() owner mismatch pre-migration: %', v.csa_trigger_fn_owner;
  END IF;

  IF v.csa_trigger_fn_secdef IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() must remain SECURITY INVOKER pre-migration';
  END IF;

  IF position('search_path=pg_catalog, pg_temp' in v.csa_trigger_fn_cfg) = 0 THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() search_path mismatch pre-migration: %', v.csa_trigger_fn_cfg;
  END IF;

  SELECT p.oid
  INTO v_fn_oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='set_client_service_access_updated_at'
    AND pg_get_function_identity_arguments(p.oid)=''
    AND pg_get_function_result(p.oid)='trigger';

  IF v_fn_oid IS NULL THEN
    RAISE EXCEPTION 'Required function public.set_client_service_access_updated_at() missing pre-migration';
  END IF;

  IF has_table_privilege('public', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('public', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('public', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('public', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('public', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('public', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('public', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('public', 'public.client_service_access', 'MAINTAIN') THEN
    RAISE EXCEPTION 'PUBLIC must have no effective table privileges on client_service_access pre-migration';
  END IF;

  IF has_table_privilege('anon', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('anon', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('anon', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('anon', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('anon', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('anon', 'public.client_service_access', 'MAINTAIN') THEN
    RAISE EXCEPTION 'anon must have no effective table privileges on client_service_access pre-migration';
  END IF;

  IF has_table_privilege('authenticated', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'MAINTAIN') THEN
    RAISE EXCEPTION 'authenticated must have no effective table privileges on client_service_access pre-migration';
  END IF;

  IF NOT has_table_privilege('service_role', 'public.client_service_access', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.client_service_access', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('service_role', 'public.client_service_access', 'MAINTAIN')
     OR has_table_privilege('service_role', 'public.client_service_access', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRUNCATE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRIGGER WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'MAINTAIN WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role effective table privileges/grant-options on client_service_access mismatch pre-migration';
  END IF;

  IF has_sequence_privilege('public', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'PUBLIC sequence privileges on client_service_access_id_seq mismatch pre-migration';
  END IF;

  IF has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'anon sequence privileges on client_service_access_id_seq mismatch pre-migration';
  END IF;

  IF has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'authenticated sequence privileges on client_service_access_id_seq mismatch pre-migration';
  END IF;

  IF NOT has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role sequence privileges/grant-options on client_service_access_id_seq mismatch pre-migration';
  END IF;

  IF has_function_privilege('public', v_fn_oid, 'EXECUTE')
     OR has_function_privilege('anon', v_fn_oid, 'EXECUTE')
     OR has_function_privilege('authenticated', v_fn_oid, 'EXECUTE')
     OR has_function_privilege('service_role', v_fn_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'Trigger function execute privileges must not be granted to PUBLIC/anon/authenticated/service_role pre-migration';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND grantee IN ('PUBLIC', 'anon', 'authenticated')
  ) THEN
    RAISE EXCEPTION 'PUBLIC/anon/authenticated must have no effective column privileges on client_service_access pre-migration';
  END IF;
END
$$;

ALTER TABLE public.client_service_access
  ADD COLUMN scope_revision BIGINT NOT NULL DEFAULT 1;

ALTER TABLE public.client_service_access
  ADD CONSTRAINT chk_csa_scope_revision_positive
  CHECK (scope_revision >= 1);

DO $$
DECLARE
  v record;

  v_cols_now jsonb;
  v_cons_now jsonb;
  v_idx_now jsonb;

  v_count_now bigint;
  v_tsa_now bigint;

  v_scope_attacl aclitem[];
  v_scope_check_expr text;

  v_rls boolean;
  v_force_rls boolean;
  v_policy_count bigint;
  v_relacl text;
  v_table_privs_hash text;
  v_col_privs_hash_ex_new text;

  v_seq_acl text;

  v_trigger_enabled "char";
  v_trigger_def text;

  v_trigger_fn_owner text;
  v_trigger_fn_secdef boolean;
  v_trigger_fn_cfg text;
  v_trigger_fn_acl text;
  v_trigger_fn_md5 text;
  v_fn_oid oid;

  v_inv_cols_now jsonb;
  v_inv_cons_now jsonb;
  v_inv_idx_now jsonb;
  v_inv_pre_activation_def text;
BEGIN
  SELECT * INTO v FROM _csa_scope_revision_baseline LIMIT 1;

  IF (SELECT COUNT(*) FROM information_schema.columns c WHERE c.table_schema='public' AND c.table_name='client_service_access') <> 13 THEN
    RAISE EXCEPTION 'Expected 13 client_service_access columns post-migration';
  END IF;

  IF (SELECT COUNT(*) FROM pg_constraint con WHERE con.conrelid='public.client_service_access'::regclass) <> 15
     OR (SELECT COUNT(*) FROM pg_constraint con WHERE con.conrelid='public.client_service_access'::regclass AND con.convalidated) <> 15 THEN
    RAISE EXCEPTION 'Expected 15 validated client_service_access constraints post-migration';
  END IF;

  IF (SELECT COUNT(*) FROM pg_index i WHERE i.indrelid='public.client_service_access'::regclass AND i.indisvalid AND i.indisready) <> 5 THEN
    RAISE EXCEPTION 'Expected 5 valid/ready client_service_access indexes post-migration';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns c
    WHERE c.table_schema='public'
      AND c.table_name='client_service_access'
      AND c.column_name='scope_revision'
      AND c.data_type='bigint'
      AND c.is_nullable='NO'
      AND c.column_default='1'
  ) THEN
    RAISE EXCEPTION 'scope_revision column definition mismatch';
  END IF;

  SELECT pg_get_expr(con.conbin, con.conrelid, false)
  INTO v_scope_check_expr
  FROM pg_constraint con
  WHERE con.conrelid='public.client_service_access'::regclass
    AND con.conname='chk_csa_scope_revision_positive'
    AND con.contype='c'
    AND con.convalidated;

  IF v_scope_check_expr IS NULL THEN
    RAISE EXCEPTION 'chk_csa_scope_revision_positive missing or not validated';
  END IF;

  IF v_scope_check_expr <> '(scope_revision >= 1)' THEN
    RAISE EXCEPTION 'chk_csa_scope_revision_positive expression mismatch: %', v_scope_check_expr;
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
    AND c.table_name='client_service_access'
    AND c.column_name <> 'scope_revision';

  IF v_cols_now IS DISTINCT FROM v.csa_columns THEN
    RAISE EXCEPTION 'Existing client_service_access column definitions changed unexpectedly';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', con.conname,
    'type', con.contype,
    'validated', con.convalidated,
    'def', pg_get_constraintdef(con.oid, true)
  ) ORDER BY con.conname), '[]'::jsonb)
  INTO v_cons_now
  FROM pg_constraint con
  WHERE con.conrelid='public.client_service_access'::regclass
    AND con.conname <> 'chk_csa_scope_revision_positive';

  IF v_cons_now IS DISTINCT FROM v.csa_constraints THEN
    RAISE EXCEPTION 'Existing client_service_access constraints changed unexpectedly';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', i.indexname,
    'def', i.indexdef
  ) ORDER BY i.indexname), '[]'::jsonb)
  INTO v_idx_now
  FROM pg_indexes i
  WHERE i.schemaname='public'
    AND i.tablename='client_service_access';

  IF v_idx_now IS DISTINCT FROM v.csa_indexes THEN
    RAISE EXCEPTION 'client_service_access index set changed unexpectedly';
  END IF;

  SELECT COUNT(*) INTO v_count_now FROM public.client_service_access;
  SELECT COUNT(*) INTO v_tsa_now FROM public.tenant_service_assignments;

  IF v_count_now <> 0 OR v_count_now IS DISTINCT FROM v.csa_count THEN
    RAISE EXCEPTION 'client_service_access row count changed unexpectedly';
  END IF;

  IF v_tsa_now <> 0 OR v_tsa_now IS DISTINCT FROM v.tsa_count THEN
    RAISE EXCEPTION 'tenant_service_assignments row count changed unexpectedly';
  END IF;

  SELECT a.attacl
  INTO v_scope_attacl
  FROM pg_attribute a
  WHERE a.attrelid='public.client_service_access'::regclass
    AND a.attname='scope_revision'
    AND NOT a.attisdropped;

  IF v_scope_attacl IS NOT NULL AND COALESCE(array_length(v_scope_attacl, 1), 0) > 0 THEN
    RAISE EXCEPTION 'Unexpected explicit column ACL on scope_revision';
  END IF;

  SELECT c.relrowsecurity, c.relforcerowsecurity, COALESCE(c.relacl::text, 'NULL')
  INTO v_rls, v_force_rls, v_relacl
  FROM pg_class c
  WHERE c.oid='public.client_service_access'::regclass;

  SELECT COUNT(*)
  INTO v_policy_count
  FROM pg_policies p
  WHERE p.schemaname='public'
    AND p.tablename='client_service_access';

  IF v_rls IS DISTINCT FROM v.csa_rls_enabled
     OR v_force_rls IS DISTINCT FROM v.csa_force_rls
     OR v_policy_count IS DISTINCT FROM v.csa_policy_count
     OR v_relacl IS DISTINCT FROM v.csa_relacl_text THEN
    RAISE EXCEPTION 'client_service_access RLS/policy/relacl changed unexpectedly';
  END IF;

  SELECT md5(COALESCE(string_agg(
    format('%s|%s|%s|%s', grantee, privilege_type, is_grantable, grantor),
    ',' ORDER BY grantee, privilege_type, is_grantable, grantor
  ), ''))
  INTO v_table_privs_hash
  FROM information_schema.role_table_grants
  WHERE table_schema='public'
    AND table_name='client_service_access';

  IF v_table_privs_hash IS DISTINCT FROM v.csa_table_privs_hash THEN
    RAISE EXCEPTION 'client_service_access table privileges changed unexpectedly';
  END IF;

  SELECT md5(COALESCE(string_agg(
    format('%s|%s|%s|%s|%s', grantee, column_name, privilege_type, is_grantable, grantor),
    ',' ORDER BY grantee, column_name, privilege_type, is_grantable, grantor
  ), ''))
  INTO v_col_privs_hash_ex_new
  FROM information_schema.column_privileges
  WHERE table_schema='public'
    AND table_name='client_service_access'
    AND column_name <> 'scope_revision';

  IF v_col_privs_hash_ex_new IS DISTINCT FROM v.csa_column_privs_hash_ex_newcol THEN
    RAISE EXCEPTION 'Existing column privilege surface changed unexpectedly';
  END IF;

  SELECT COALESCE(c.relacl::text, 'NULL')
  INTO v_seq_acl
  FROM pg_class c
  WHERE c.oid='public.client_service_access_id_seq'::regclass;

  IF v_seq_acl IS DISTINCT FROM v.csa_seq_acl THEN
    RAISE EXCEPTION 'client_service_access_id_seq ACL changed unexpectedly';
  END IF;

  SELECT t.tgenabled, pg_get_triggerdef(t.oid, true)
  INTO v_trigger_enabled, v_trigger_def
  FROM pg_trigger t
  WHERE t.tgrelid='public.client_service_access'::regclass
    AND t.tgname='trg_client_service_access_updated_at'
    AND NOT t.tgisinternal;

  IF v_trigger_enabled IS DISTINCT FROM v.csa_trigger_enabled
     OR v_trigger_def IS DISTINCT FROM v.csa_trigger_def THEN
    RAISE EXCEPTION 'trg_client_service_access_updated_at changed unexpectedly';
  END IF;

  SELECT pg_get_userbyid(p.proowner),
         p.prosecdef,
         COALESCE(array_to_string(p.proconfig, ','), 'NULL'),
         COALESCE(p.proacl::text, 'NULL'),
         md5(pg_get_functiondef(p.oid))
  INTO v_trigger_fn_owner,
       v_trigger_fn_secdef,
       v_trigger_fn_cfg,
       v_trigger_fn_acl,
       v_trigger_fn_md5
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='set_client_service_access_updated_at'
    AND pg_get_function_identity_arguments(p.oid)=''
    AND pg_get_function_result(p.oid)='trigger';

  IF v_trigger_fn_owner IS DISTINCT FROM v.csa_trigger_fn_owner
     OR v_trigger_fn_secdef IS DISTINCT FROM v.csa_trigger_fn_secdef
     OR v_trigger_fn_cfg IS DISTINCT FROM v.csa_trigger_fn_cfg
     OR v_trigger_fn_acl IS DISTINCT FROM v.csa_trigger_fn_acl
     OR v_trigger_fn_md5 IS DISTINCT FROM v.csa_trigger_fn_md5 THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() changed unexpectedly';
  END IF;

  IF v_trigger_fn_owner IS DISTINCT FROM 'postgres' THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() owner mismatch post-migration: %', v_trigger_fn_owner;
  END IF;

  IF v_trigger_fn_secdef IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() must remain SECURITY INVOKER post-migration';
  END IF;

  IF position('search_path=pg_catalog, pg_temp' in v_trigger_fn_cfg) = 0 THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() search_path mismatch post-migration: %', v_trigger_fn_cfg;
  END IF;

  SELECT p.oid
  INTO v_fn_oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='set_client_service_access_updated_at'
    AND pg_get_function_identity_arguments(p.oid)=''
    AND pg_get_function_result(p.oid)='trigger';

  IF v_fn_oid IS NULL THEN
    RAISE EXCEPTION 'Required function public.set_client_service_access_updated_at() missing post-migration';
  END IF;

  IF has_function_privilege('public', v_fn_oid, 'EXECUTE')
     OR has_function_privilege('anon', v_fn_oid, 'EXECUTE')
     OR has_function_privilege('authenticated', v_fn_oid, 'EXECUTE')
     OR has_function_privilege('service_role', v_fn_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'Trigger function execute privileges must not be granted to PUBLIC/anon/authenticated/service_role post-migration';
  END IF;

  IF has_table_privilege('public', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('public', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('public', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('public', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('public', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('public', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('public', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('public', 'public.client_service_access', 'MAINTAIN') THEN
    RAISE EXCEPTION 'PUBLIC must have no effective table privileges on client_service_access post-migration';
  END IF;

  IF has_table_privilege('anon', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('anon', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('anon', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('anon', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('anon', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('anon', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('anon', 'public.client_service_access', 'MAINTAIN') THEN
    RAISE EXCEPTION 'anon must have no effective table privileges on client_service_access post-migration';
  END IF;

  IF has_table_privilege('authenticated', 'public.client_service_access', 'SELECT')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'INSERT')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('authenticated', 'public.client_service_access', 'MAINTAIN') THEN
    RAISE EXCEPTION 'authenticated must have no effective table privileges on client_service_access post-migration';
  END IF;

  IF NOT has_table_privilege('service_role', 'public.client_service_access', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.client_service_access', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.client_service_access', 'UPDATE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'DELETE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRUNCATE')
     OR has_table_privilege('service_role', 'public.client_service_access', 'REFERENCES')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRIGGER')
     OR has_table_privilege('service_role', 'public.client_service_access', 'MAINTAIN')
     OR has_table_privilege('service_role', 'public.client_service_access', 'SELECT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'INSERT WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'UPDATE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'DELETE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRUNCATE WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'REFERENCES WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'TRIGGER WITH GRANT OPTION')
     OR has_table_privilege('service_role', 'public.client_service_access', 'MAINTAIN WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role effective table privileges/grant-options on client_service_access mismatch post-migration';
  END IF;

  IF has_sequence_privilege('public', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('public', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'PUBLIC sequence privileges on client_service_access_id_seq mismatch post-migration';
  END IF;

  IF has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('anon', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'anon sequence privileges on client_service_access_id_seq mismatch post-migration';
  END IF;

  IF has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('authenticated', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'authenticated sequence privileges on client_service_access_id_seq mismatch post-migration';
  END IF;

  IF NOT has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'USAGE')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'SELECT')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'UPDATE')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'USAGE WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'SELECT WITH GRANT OPTION')
     OR has_sequence_privilege('service_role', 'public.client_service_access_id_seq', 'UPDATE WITH GRANT OPTION') THEN
    RAISE EXCEPTION 'service_role sequence privileges/grant-options on client_service_access_id_seq mismatch post-migration';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND grantee IN ('PUBLIC', 'anon', 'authenticated')
  ) THEN
    RAISE EXCEPTION 'PUBLIC/anon/authenticated must have no effective column privileges on client_service_access post-migration';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND column_name='scope_revision'
      AND grantee='service_role'
      AND privilege_type='SELECT'
      AND is_grantable='NO'
  )
  OR NOT EXISTS (
    SELECT 1 FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND column_name='scope_revision'
      AND grantee='service_role'
      AND privilege_type='INSERT'
      AND is_grantable='NO'
  )
  OR NOT EXISTS (
    SELECT 1 FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND column_name='scope_revision'
      AND grantee='service_role'
      AND privilege_type='UPDATE'
      AND is_grantable='NO'
  ) THEN
    RAISE EXCEPTION 'service_role must inherit SELECT/INSERT/UPDATE on scope_revision without grant options';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND column_name='scope_revision'
      AND grantee='service_role'
      AND privilege_type='REFERENCES'
  ) OR EXISTS (
    SELECT 1 FROM information_schema.column_privileges
    WHERE table_schema='public'
      AND table_name='client_service_access'
      AND column_name='scope_revision'
      AND grantee='service_role'
      AND is_grantable='YES'
  ) THEN
    RAISE EXCEPTION 'service_role must not have REFERENCES or grant options on scope_revision';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'ordinal', c.ordinal_position,
    'name', c.column_name,
    'data_type', c.data_type,
    'is_nullable', c.is_nullable,
    'column_default', c.column_default
  ) ORDER BY c.ordinal_position), '[]'::jsonb)
  INTO v_inv_cols_now
  FROM information_schema.columns c
  WHERE c.table_schema='public'
    AND c.table_name='portal_invites';

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', con.conname,
    'type', con.contype,
    'validated', con.convalidated,
    'def', pg_get_constraintdef(con.oid, true)
  ) ORDER BY con.conname), '[]'::jsonb)
  INTO v_inv_cons_now
  FROM pg_constraint con
  WHERE con.conrelid='public.portal_invites'::regclass;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'name', i.indexname,
    'def', i.indexdef
  ) ORDER BY i.indexname), '[]'::jsonb)
  INTO v_inv_idx_now
  FROM pg_indexes i
  WHERE i.schemaname='public'
    AND i.tablename='portal_invites';

  SELECT pg_get_constraintdef(con.oid, true)
  INTO v_inv_pre_activation_def
  FROM pg_constraint con
  WHERE con.conrelid='public.portal_invites'::regclass
    AND con.conname='portal_invites_service_type_pre_activation_check'
    AND con.contype='c'
    AND con.convalidated;

  IF v_inv_cols_now IS DISTINCT FROM v.inv_columns
     OR v_inv_cons_now IS DISTINCT FROM v.inv_constraints
     OR v_inv_idx_now IS DISTINCT FROM v.inv_indexes
     OR v_inv_pre_activation_def IS DISTINCT FROM v.inv_pre_activation_def
     OR v_inv_pre_activation_def IS DISTINCT FROM 'CHECK (service_type IS NULL)' THEN
    RAISE EXCEPTION 'portal_invites schema/pre-activation safeguard changed unexpectedly';
  END IF;
END
$$;

COMMIT;
