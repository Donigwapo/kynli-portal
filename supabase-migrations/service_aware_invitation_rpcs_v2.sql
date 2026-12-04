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
  v_relkind "char";
  v_owner text;
  v_count int;
BEGIN
  -- portal_users
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_relkind, v_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relname='portal_users';
  IF NOT FOUND OR v_relkind <> 'r' OR v_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.portal_users must exist as postgres-owned ordinary table';
  END IF;

  -- portal_tenants
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_relkind, v_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relname='portal_tenants';
  IF NOT FOUND OR v_relkind <> 'r' OR v_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.portal_tenants must exist as postgres-owned ordinary table';
  END IF;

  -- portal_invites
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_relkind, v_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relname='portal_invites';
  IF NOT FOUND OR v_relkind <> 'r' OR v_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.portal_invites must exist as postgres-owned ordinary table';
  END IF;

  -- client_service_access
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_relkind, v_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relname='client_service_access';
  IF NOT FOUND OR v_relkind <> 'r' OR v_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.client_service_access must exist as postgres-owned ordinary table';
  END IF;

  -- tenant_service_assignments
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_relkind, v_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relname='tenant_service_assignments';
  IF NOT FOUND OR v_relkind <> 'r' OR v_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.tenant_service_assignments must exist as postgres-owned ordinary table';
  END IF;

  -- client_workspace_access
  SELECT c.relkind, pg_get_userbyid(c.relowner)
  INTO v_relkind, v_owner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relname='client_workspace_access';
  IF NOT FOUND OR v_relkind <> 'r' OR v_owner <> 'postgres' THEN
    RAISE EXCEPTION 'public.client_workspace_access must exist as postgres-owned ordinary table';
  END IF;

  -- Required portal_invites shape
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_invites' AND column_name='id' AND data_type='uuid' AND is_nullable='NO'
  ) THEN
    RAISE EXCEPTION 'portal_invites.id must be UUID NOT NULL';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_invites' AND column_name='invite_token' AND data_type='text' AND is_nullable='NO'
  ) THEN
    RAISE EXCEPTION 'portal_invites.invite_token must be TEXT NOT NULL';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_invites' AND column_name='supabase_link' AND data_type='text' AND is_nullable='NO'
  ) THEN
    RAISE EXCEPTION 'portal_invites.supabase_link must be TEXT NOT NULL';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_invites' AND column_name='created_by' AND data_type='uuid' AND is_nullable='YES'
  ) THEN
    RAISE EXCEPTION 'portal_invites.created_by must be UUID NULL';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_invites' AND column_name='service_type' AND data_type='text' AND is_nullable='YES'
  ) THEN
    RAISE EXCEPTION 'portal_invites.service_type must be TEXT NULL';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_invites' AND column_name='intended_portal_user_id' AND data_type='bigint' AND is_nullable='YES'
  ) THEN
    RAISE EXCEPTION 'portal_invites.intended_portal_user_id must be BIGINT NULL';
  END IF;

  -- Required portal_users shape
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_users' AND column_name='id' AND data_type='bigint' AND is_nullable='NO'
  ) THEN
    RAISE EXCEPTION 'portal_users.id must be BIGINT NOT NULL';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='portal_users' AND column_name='supabase_uid' AND data_type='uuid' AND is_nullable='YES'
  ) THEN
    RAISE EXCEPTION 'portal_users.supabase_uid must be UUID NULL';
  END IF;

  -- Required client_service_access scope revision shape
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='client_service_access' AND column_name='scope_revision' AND data_type='bigint' AND is_nullable='NO' AND column_default='1'
  ) THEN
    RAISE EXCEPTION 'client_service_access.scope_revision must be BIGINT NOT NULL DEFAULT 1';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.client_service_access'::regclass
      AND con.conname='chk_csa_scope_revision_positive'
      AND con.contype='c'
      AND con.convalidated
      AND pg_get_expr(con.conbin, con.conrelid, false)='(scope_revision >= 1)'
  ) THEN
    RAISE EXCEPTION 'Missing/invalid chk_csa_scope_revision_positive';
  END IF;

  -- portal_invites pre-activation safeguard must remain exact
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

  -- Reject any existing function/procedure with these new RPC names, including overloads.
  IF EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname IN (
      'authorize_client_service_access_admin_v2',
      'issue_client_service_invite_admin_v2',
      'accept_portal_invite_service_atomic_v2',
      'revoke_client_service_invite_admin_v2',
      'compensate_client_service_invite_delivery_failure_v2'
    )
  ) THEN
    RAISE EXCEPTION 'Collision: one or more new v2 RPC names already exist';
  END IF;
END
$$;

-- Stabilize empty foundations and invitation counts while permitting ordinary reads.
-- No data changes or DDL on existing tables: do not take exclusive table locks.
LOCK TABLE public.tenant_service_assignments IN SHARE MODE;
LOCK TABLE public.client_service_access IN SHARE MODE;
LOCK TABLE public.portal_invites IN SHARE MODE;
LOCK TABLE public.portal_users IN ACCESS SHARE MODE;
LOCK TABLE public.portal_tenants IN ACCESS SHARE MODE;
LOCK TABLE public.client_workspace_access IN ACCESS SHARE MODE;

CREATE TEMP TABLE _service_aware_rpcs_v2_baseline (
  legacy_invite_count bigint NOT NULL,
  csa_count bigint NOT NULL,
  tsa_count bigint NOT NULL,
  invites_service_nonnull bigint NOT NULL,
  invites_intended_nonnull bigint NOT NULL,

  pre_activation_def text NOT NULL,

  trigger_fn_md5 text NOT NULL,
  trigger_fn_owner text NOT NULL,
  trigger_fn_secdef boolean NOT NULL,
  trigger_fn_cfg text NOT NULL,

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
  fn_grant_acl text NOT NULL
) ON COMMIT DROP;

INSERT INTO pg_temp._service_aware_rpcs_v2_baseline
WITH
fn_accept AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.accept_portal_invite_atomic(text,bigint,text)')
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, tenant_slug text, reason text)'
),
fn_revoke AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.revoke_pending_portal_invites_except(text,text,text)')
    AND pg_get_function_result(p.oid)='integer'
),
fn_remove AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.remove_client_workspace_membership_atomic(bigint,text)')
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, reason text)'
),
fn_grant AS (
  SELECT p.oid
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.grant_client_workspace_access_admin_atomic(bigint,text)')
    AND pg_get_function_result(p.oid)='TABLE(applied boolean, reason text)'
)
SELECT
  (SELECT COUNT(*) FROM public.portal_invites),
  (SELECT COUNT(*) FROM public.client_service_access),
  (SELECT COUNT(*) FROM public.tenant_service_assignments),
  (SELECT COUNT(*) FROM public.portal_invites WHERE service_type IS NOT NULL),
  (SELECT COUNT(*) FROM public.portal_invites WHERE intended_portal_user_id IS NOT NULL),
  (
    SELECT pg_get_constraintdef(con.oid, true)
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
      AND con.contype='c'
      AND con.convalidated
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
  (SELECT COALESCE(proacl::text, 'NULL') FROM pg_proc WHERE oid=(SELECT oid FROM fn_grant));

DO $$
DECLARE
  v record;
BEGIN
  SELECT * INTO v FROM pg_temp._service_aware_rpcs_v2_baseline LIMIT 1;

  IF v.csa_count <> 0 OR v.tsa_count <> 0 THEN
    RAISE EXCEPTION 'Expected client_service_access and tenant_service_assignments to be empty pre-migration';
  END IF;

  IF v.invites_service_nonnull <> 0 OR v.invites_intended_nonnull <> 0 THEN
    RAISE EXCEPTION 'Expected zero explicit scoped invitations pre-migration';
  END IF;

  IF v.pre_activation_def IS DISTINCT FROM 'CHECK (service_type IS NULL)' THEN
    RAISE EXCEPTION 'portal_invites pre-activation safeguard changed pre-migration: %', v.pre_activation_def;
  END IF;

  IF v.trigger_fn_md5 IS DISTINCT FROM '0f58482c6ecd6c88714cfc5e4e67e2b4'
     OR v.trigger_fn_owner IS DISTINCT FROM 'postgres'
     OR v.trigger_fn_secdef IS DISTINCT FROM false
     OR v.trigger_fn_cfg IS DISTINCT FROM 'search_path=pg_catalog, pg_temp' THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() metadata/fingerprint mismatch pre-migration';
  END IF;

  IF v.fn_accept_oid IS NULL OR v.fn_revoke_oid IS NULL OR v.fn_remove_oid IS NULL OR v.fn_grant_oid IS NULL THEN
    RAISE EXCEPTION 'Required legacy RPC signatures missing pre-migration';
  END IF;

  IF v.fn_accept_md5 IS DISTINCT FROM 'b918ba2a723cea36ee7ae3eaa534001d'
     OR v.fn_revoke_md5 IS DISTINCT FROM '2439c2e79b1d2112c5039f21b53df483'
     OR v.fn_remove_md5 IS DISTINCT FROM '7c04d531da4ac0c6884cc6623e86a192'
     OR v.fn_grant_md5 IS DISTINCT FROM 'fc5652e766be31a3f381be7825c4b6fe' THEN
    RAISE EXCEPTION 'Legacy RPC fingerprint mismatch pre-migration';
  END IF;

  IF v.fn_accept_owner IS DISTINCT FROM 'postgres'
     OR v.fn_revoke_owner IS DISTINCT FROM 'postgres'
     OR v.fn_remove_owner IS DISTINCT FROM 'postgres'
     OR v.fn_grant_owner IS DISTINCT FROM 'postgres'
     OR v.fn_accept_secdef IS DISTINCT FROM true
     OR v.fn_revoke_secdef IS DISTINCT FROM true
     OR v.fn_remove_secdef IS DISTINCT FROM true
     OR v.fn_grant_secdef IS DISTINCT FROM true
     OR v.fn_accept_cfg IS DISTINCT FROM 'search_path=public, pg_temp'
     OR v.fn_revoke_cfg IS DISTINCT FROM 'search_path=public, pg_temp'
     OR v.fn_remove_cfg IS DISTINCT FROM 'search_path=public, pg_temp'
     OR v.fn_grant_cfg IS DISTINCT FROM 'search_path=public, pg_temp' THEN
    RAISE EXCEPTION 'Legacy RPC owner/security/search_path mismatch pre-migration';
  END IF;
END
$$;

DO $$
DECLARE
  v_signature text;
  v_oid oid;
  v_role text;
  v_priv text;
  v_expected boolean;
  v_acl text;
BEGIN
  FOREACH v_signature IN ARRAY ARRAY[
    'public.accept_portal_invite_atomic(text,bigint,text)',
    'public.revoke_pending_portal_invites_except(text,text,text)',
    'public.remove_client_workspace_membership_atomic(bigint,text)',
    'public.grant_client_workspace_access_admin_atomic(bigint,text)'
  ] LOOP
    v_oid := to_regprocedure(v_signature);
    IF v_oid IS NULL THEN RAISE EXCEPTION 'Missing legacy RPC: %', v_signature; END IF;
    SELECT p.proacl::text INTO v_acl FROM pg_proc p WHERE p.oid=v_oid;
    IF v_acl IS DISTINCT FROM '{postgres=X/postgres,service_role=X/postgres}' THEN
      RAISE EXCEPTION 'Unexpected legacy RPC ACL: %', v_signature;
    END IF;
    FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role','postgres'] LOOP
      FOREACH v_priv IN ARRAY ARRAY['EXECUTE','EXECUTE WITH GRANT OPTION'] LOOP
        v_expected := v_role='postgres' OR (v_role='service_role' AND v_priv='EXECUTE');
        IF has_function_privilege(v_role::name, v_oid, v_priv) IS DISTINCT FROM v_expected THEN
          RAISE EXCEPTION 'Legacy RPC privilege mismatch: % % %', v_signature, v_role, v_priv;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  v_oid := to_regprocedure('public.set_client_service_access_updated_at()');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'Missing CSA trigger function'; END IF;
  FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role'] LOOP
    FOREACH v_priv IN ARRAY ARRAY['EXECUTE','EXECUTE WITH GRANT OPTION'] LOOP
      IF has_function_privilege(v_role::name, v_oid, v_priv) IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'CSA trigger function privilege mismatch: % %', v_role, v_priv;
      END IF;
    END LOOP;
  END LOOP;
END
$$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint con
    JOIN pg_attribute a ON a.attrelid=con.conrelid AND a.attname='invite_token' AND NOT a.attisdropped
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_invite_token_key'
      AND con.contype='u' AND con.convalidated AND NOT con.condeferrable
      AND con.conkey=ARRAY[a.attnum]::smallint[]
  ) THEN RAISE EXCEPTION 'Expected unique invitation token constraint missing or altered'; END IF;
END
$$;

DO $$
DECLARE
  v_table text;
  v_oid oid;
  v_seq oid;
  v_role text;
  v_priv text;
  v_att smallint;
  v_expected boolean;
  v_meta record;
  v_expected_cols int;
  v_expected_cons int;
  v_expected_idx int;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role' AND rolbypassrls) THEN
    RAISE EXCEPTION 'service_role BYPASSRLS prerequisite is missing';
  END IF;
  IF has_schema_privilege('service_role','public','USAGE') IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'service_role public schema USAGE prerequisite is missing';
  END IF;
  FOREACH v_table IN ARRAY ARRAY['tenant_service_assignments','client_service_access'] LOOP
    v_oid := to_regclass('public.' || v_table);
    SELECT c.relrowsecurity, c.relforcerowsecurity, pg_get_userbyid(c.relowner) AS owner
      INTO v_meta FROM pg_class c WHERE c.oid=v_oid;
    IF v_meta.owner IS DISTINCT FROM 'postgres'
       OR v_meta.relrowsecurity IS DISTINCT FROM true
       OR v_meta.relforcerowsecurity IS DISTINCT FROM true
       OR EXISTS (SELECT 1 FROM pg_policy WHERE polrelid=v_oid) THEN
      RAISE EXCEPTION 'Foundation RLS/owner mismatch: %', v_table;
    END IF;
    v_expected_cols := CASE WHEN v_table='tenant_service_assignments' THEN 10 ELSE 13 END;
    v_expected_cons := CASE WHEN v_table='tenant_service_assignments' THEN 8 ELSE 15 END;
    v_expected_idx := CASE WHEN v_table='tenant_service_assignments' THEN 3 ELSE 5 END;
    IF (SELECT COUNT(*) FROM pg_attribute WHERE attrelid=v_oid AND attnum>0 AND NOT attisdropped) <> v_expected_cols
       OR (SELECT COUNT(*) FROM pg_constraint WHERE conrelid=v_oid) <> v_expected_cons
       OR (SELECT COUNT(*) FROM pg_constraint WHERE conrelid=v_oid AND convalidated) <> v_expected_cons
       OR (SELECT COUNT(*) FROM pg_index WHERE indrelid=v_oid) <> v_expected_idx
       OR (SELECT COUNT(*) FROM pg_index WHERE indrelid=v_oid AND indisvalid AND indisready) <> v_expected_idx THEN
      RAISE EXCEPTION 'Foundation structural count mismatch: %', v_table;
    END IF;
    v_seq := to_regclass(pg_get_serial_sequence('public.' || v_table, 'id'));
    IF v_seq IS NULL THEN RAISE EXCEPTION 'Missing foundation ID sequence: %', v_table; END IF;
    FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role'] LOOP
      FOREACH v_priv IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN',
        'SELECT WITH GRANT OPTION','INSERT WITH GRANT OPTION','UPDATE WITH GRANT OPTION','DELETE WITH GRANT OPTION',
        'TRUNCATE WITH GRANT OPTION','REFERENCES WITH GRANT OPTION','TRIGGER WITH GRANT OPTION','MAINTAIN WITH GRANT OPTION'] LOOP
        v_expected := v_role='service_role' AND v_priv IN ('SELECT','INSERT','UPDATE');
        IF has_table_privilege(v_role::name,v_oid,v_priv) IS DISTINCT FROM v_expected THEN
          RAISE EXCEPTION 'Foundation table privilege mismatch: % % %',v_table,v_role,v_priv;
        END IF;
      END LOOP;
      FOR v_att IN SELECT attnum FROM pg_attribute WHERE attrelid=v_oid AND attnum>0 AND NOT attisdropped LOOP
        FOREACH v_priv IN ARRAY ARRAY['SELECT','INSERT','UPDATE','REFERENCES','SELECT WITH GRANT OPTION',
          'INSERT WITH GRANT OPTION','UPDATE WITH GRANT OPTION','REFERENCES WITH GRANT OPTION'] LOOP
          v_expected := v_role='service_role' AND v_priv IN ('SELECT','INSERT','UPDATE');
          IF has_column_privilege(v_role::name,v_oid,v_att,v_priv) IS DISTINCT FROM v_expected THEN
            RAISE EXCEPTION 'Foundation column privilege mismatch: % % % %',v_table,v_att,v_role,v_priv;
          END IF;
        END LOOP;
      END LOOP;
      FOREACH v_priv IN ARRAY ARRAY['USAGE','SELECT','UPDATE','USAGE WITH GRANT OPTION','SELECT WITH GRANT OPTION','UPDATE WITH GRANT OPTION'] LOOP
        v_expected := v_role='service_role' AND v_priv='USAGE';
        IF has_sequence_privilege(v_role::name,v_seq,v_priv) IS DISTINCT FROM v_expected THEN
          RAISE EXCEPTION 'Foundation sequence privilege mismatch: % % %',v_table,v_role,v_priv;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  -- SECURITY INVOKER needs SELECT and UPDATE for row locks. These assertions
  -- do not grant additional rights or certify existing legacy table security.
  FOREACH v_table IN ARRAY ARRAY['portal_users','portal_tenants','portal_invites','client_workspace_access'] LOOP
    v_oid := to_regclass('public.' || v_table);
    IF has_table_privilege('service_role',v_oid,'SELECT') IS DISTINCT FROM true
       OR has_table_privilege('service_role',v_oid,'UPDATE') IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'Missing service_role read/lock prerequisite: %',v_table;
    END IF;
    IF v_table IN ('portal_invites','client_workspace_access')
       AND has_table_privilege('service_role',v_oid,'INSERT') IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'Missing service_role insert prerequisite: %',v_table;
    END IF;
  END LOOP;
END
$$;

CREATE FUNCTION public.authorize_client_service_access_admin_v2(
  p_actor_portal_user_id bigint,
  p_actor_supabase_uid uuid,
  p_recipient_portal_user_id bigint,
  p_tenant_slug text,
  p_service_type text,
  p_expected_access_status text,
  p_expected_scope_revision bigint
)
RETURNS TABLE(
  applied boolean,
  scope_revision bigint,
  access_status text,
  invalidated_invite_count integer,
  reason text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_now timestamptz;
  v_affected bigint;
  v_slug text := pg_catalog.btrim(COALESCE(p_tenant_slug, ''));
  v_service text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_service_type, '')));
  v_expected_status text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_expected_access_status, '')));

  v_lock_key bigint;

  v_actor record;
  v_rec record;
  v_tenant record;
  v_tsa record;
  v_csa record;

  v_new_revision bigint;
  v_invalidated int := 0;
BEGIN
  IF p_actor_portal_user_id IS NULL
     OR p_actor_supabase_uid IS NULL
     OR p_recipient_portal_user_id IS NULL
     OR v_slug = ''
     OR v_service NOT IN ('monthly','tax')
     OR v_expected_status NOT IN ('missing','pending_setup','granted','revoked') THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'invalid_input';
    RETURN;
  END IF;

  IF v_expected_status = 'missing' AND p_expected_scope_revision IS NOT NULL THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'expected_revision_must_be_null_for_missing';
    RETURN;
  END IF;

  IF v_expected_status <> 'missing' AND (p_expected_scope_revision IS NULL OR p_expected_scope_revision < 1) THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'expected_revision_required';
    RETURN;
  END IF;

  -- Hold a relation lock through the transaction; activation DDL must wait.
  LOCK TABLE public.portal_invites IN ACCESS SHARE MODE;
  IF EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
  ) THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'service_invites_not_activated';
    RETURN;
  END IF;

  v_lock_key := pg_catalog.hashtextextended(v_slug || ':' || p_recipient_portal_user_id::text, 0);
  PERFORM pg_catalog.pg_advisory_xact_lock(v_lock_key);

  IF p_actor_portal_user_id = p_recipient_portal_user_id THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'actor_recipient_identity_conflict';
    RETURN;
  ELSIF p_actor_portal_user_id < p_recipient_portal_user_id THEN
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = p_recipient_portal_user_id
    FOR UPDATE;
  ELSE
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = p_recipient_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;
  END IF;

  IF v_actor.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'actor_not_found';
    RETURN;
  END IF;

  IF v_actor.supabase_uid IS DISTINCT FROM p_actor_supabase_uid THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'actor_supabase_uid_mismatch';
    RETURN;
  END IF;

  IF COALESCE(v_actor.role, '') <> 'admin'
     OR COALESCE(v_actor.status, 'inactive') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'actor_not_active_admin';
    RETURN;
  END IF;

  IF v_rec.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'recipient_not_found';
    RETURN;
  END IF;

  IF COALESCE(v_rec.role, '') <> 'client'
     OR COALESCE(v_rec.status, 'inactive') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'recipient_not_active_client';
    RETURN;
  END IF;

  SELECT pt.slug, COALESCE(pt.is_active, true) AS is_active, COALESCE(pt.is_churned, false) AS is_churned
  INTO v_tenant
  FROM public.portal_tenants pt
  WHERE pt.slug = v_slug
  FOR UPDATE;

  IF v_tenant.slug IS NULL THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'tenant_not_found';
    RETURN;
  END IF;

  IF v_tenant.is_active IS DISTINCT FROM true THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'tenant_not_active';
    RETURN;
  END IF;

  SELECT tsa.id, tsa.service_status
  INTO v_tsa
  FROM public.tenant_service_assignments tsa
  WHERE tsa.tenant_slug = v_slug
    AND tsa.service_type = v_service
  FOR UPDATE;

  IF v_tsa.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'service_assignment_missing';
    RETURN;
  END IF;

  IF COALESCE(v_tsa.service_status, '') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'service_assignment_not_active';
    RETURN;
  END IF;

  SELECT csa.*
  INTO v_csa
  FROM public.client_service_access csa
  WHERE csa.portal_user_id = p_recipient_portal_user_id
    AND csa.tenant_slug = v_slug
    AND csa.service_type = v_service
  FOR UPDATE;

  IF v_expected_status = 'missing' THEN
    IF v_csa.id IS NOT NULL THEN
      RETURN QUERY SELECT false, v_csa.scope_revision, v_csa.access_status, 0, 'scope_already_exists';
      RETURN;
    END IF;

    -- A missing revision with historical invitations is an invariant violation.
    -- Do not reset the authorization lifecycle to revision 1 in that case.
    IF EXISTS (
      SELECT 1 FROM public.portal_invites pi
      WHERE pi.invite_type = 'client'
        AND pi.intended_portal_user_id = p_recipient_portal_user_id
        AND pi.tenant_slug = v_slug
        AND pi.service_type = v_service
    ) THEN
      RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'orphaned_scope_history';
      RETURN;
    END IF;

    v_now := pg_catalog.clock_timestamp();

    INSERT INTO public.client_service_access (
      portal_user_id,
      tenant_slug,
      service_type,
      access_status,
      access_grant_source,
      granted_at,
      revoked_at,
      granted_by_user_id,
      revoked_by_user_id,
      created_at,
      updated_at,
      scope_revision
    ) VALUES (
      p_recipient_portal_user_id,
      v_slug,
      v_service,
      'pending_setup',
      'admin_granted',
      NULL,
      NULL,
      NULL,
      NULL,
      v_now,
      v_now,
      1
    );

    GET DIAGNOSTICS v_affected = ROW_COUNT;
    IF v_affected IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'authorization_insert_failed';
    END IF;

    RETURN QUERY SELECT true, 1::bigint, 'pending_setup'::text, 0, NULL::text;
    RETURN;
  END IF;

  IF v_csa.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::bigint, NULL::text, 0, 'scope_missing';
    RETURN;
  END IF;

  IF v_csa.scope_revision IS DISTINCT FROM p_expected_scope_revision THEN
    RETURN QUERY SELECT false, v_csa.scope_revision, v_csa.access_status, 0, 'stale_scope_revision';
    RETURN;
  END IF;

  IF v_csa.access_status IS DISTINCT FROM v_expected_status THEN
    RETURN QUERY SELECT false, v_csa.scope_revision, v_csa.access_status, 0, 'access_status_mismatch';
    RETURN;
  END IF;

  IF v_expected_status <> 'revoked' THEN
    RETURN QUERY SELECT false, v_csa.scope_revision, v_csa.access_status, 0, 'no_mutation_for_expected_status';
    RETURN;
  END IF;

  IF v_csa.scope_revision >= 9223372036854775807::bigint THEN
    RETURN QUERY SELECT false, v_csa.scope_revision, v_csa.access_status, 0, 'scope_revision_overflow';
    RETURN;
  END IF;

  -- Serialize the scoped invitation set in a stable order before mutations.
  PERFORM pi.id
  FROM public.portal_invites pi
  WHERE pi.invite_type = 'client'
    AND pi.intended_portal_user_id = p_recipient_portal_user_id
    AND pi.tenant_slug = v_slug
    AND pi.service_type = v_service
    AND (pi.status = 'pending' AND pi.revoked_at IS NULL)
  ORDER BY pi.id
  FOR UPDATE;

  v_now := pg_catalog.clock_timestamp();

  v_new_revision := v_csa.scope_revision + 1;

  UPDATE public.client_service_access csa
  SET access_status = 'pending_setup',
      access_grant_source = 'admin_granted',
      granted_at = NULL,
      revoked_at = NULL,
      granted_by_user_id = NULL,
      revoked_by_user_id = NULL,
      scope_revision = v_new_revision,
      updated_at = v_now
  WHERE csa.id = v_csa.id;

  GET DIAGNOSTICS v_affected = ROW_COUNT;
  IF v_affected IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'authorization_transition_failed';
  END IF;

  UPDATE public.portal_invites pi
  SET status = 'revoked',
      revoked_at = v_now,
      updated_at = v_now
  WHERE pi.invite_type = 'client'
    AND pi.service_type = v_service
    AND pi.intended_portal_user_id = p_recipient_portal_user_id
    AND pi.tenant_slug = v_slug
    AND pi.status = 'pending'
    AND pi.revoked_at IS NULL;

  GET DIAGNOSTICS v_invalidated = ROW_COUNT;
  IF EXISTS (
    SELECT 1 FROM public.portal_invites pi
    WHERE pi.invite_type = 'client' AND pi.tenant_slug = v_slug
      AND pi.service_type = v_service
      AND pi.intended_portal_user_id = p_recipient_portal_user_id
      AND pi.status = 'pending' AND pi.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'pending_invite_invalidation_failed';
  END IF;

  RETURN QUERY SELECT true, v_new_revision, 'pending_setup'::text, v_invalidated, NULL::text;
END;
$$;

CREATE FUNCTION public.issue_client_service_invite_admin_v2(
  p_actor_portal_user_id bigint,
  p_actor_supabase_uid uuid,
  p_recipient_portal_user_id bigint,
  p_tenant_slug text,
  p_service_type text,
  p_invite_token text,
  p_supabase_link text,
  p_expected_email text,
  p_expires_at timestamptz,
  p_expected_scope_revision bigint
)
RETURNS TABLE(
  applied boolean,
  invite_id uuid,
  invite_token text,
  tenant_slug text,
  service_type text,
  scope_revision bigint,
  replaced_count integer,
  actionable_pending boolean,
  reason text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_now timestamptz;
  v_affected bigint;
  v_slug text := pg_catalog.btrim(COALESCE(p_tenant_slug, ''));
  v_service text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_service_type, '')));
  v_token text := pg_catalog.btrim(COALESCE(p_invite_token, ''));
  v_link text := pg_catalog.btrim(COALESCE(p_supabase_link, ''));
  v_expected_email text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_expected_email, '')));

  v_lock_key bigint;

  v_actor record;
  v_rec record;
  v_tenant record;
  v_tsa record;
  v_csa record;
  v_token_row record;
  v_discovered_token_id uuid;

  v_new_invite_id uuid;
  v_actionable boolean;
  v_error_constraint text;
  v_error_table text;
  v_error_schema text;
  v_replaced int := 0;
  v_new_revision bigint;
BEGIN
  IF p_actor_portal_user_id IS NULL
     OR p_actor_supabase_uid IS NULL
     OR p_recipient_portal_user_id IS NULL
     OR v_slug = ''
     OR v_service NOT IN ('monthly','tax')
     OR v_token = ''
     OR v_link = ''
     OR v_expected_email = ''
     OR p_expires_at IS NULL
     OR p_expected_scope_revision IS NULL
     OR p_expected_scope_revision < 1
     OR p_actor_portal_user_id = p_recipient_portal_user_id THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'invalid_input';
    RETURN;
  END IF;

  -- Hold a relation lock through the transaction; activation DDL must wait.
  LOCK TABLE public.portal_invites IN ACCESS SHARE MODE;
  IF EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
  ) THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'service_invites_not_activated';
    RETURN;
  END IF;

  v_lock_key := pg_catalog.hashtextextended(v_slug || ':' || p_recipient_portal_user_id::text, 0);
  PERFORM pg_catalog.pg_advisory_xact_lock(v_lock_key);

  IF p_actor_portal_user_id < p_recipient_portal_user_id THEN
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid, pg_catalog.lower(pg_catalog.btrim(COALESCE(pu.email, ''))) AS norm_email
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = p_recipient_portal_user_id
    FOR UPDATE;
  ELSE
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid, pg_catalog.lower(pg_catalog.btrim(COALESCE(pu.email, ''))) AS norm_email
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = p_recipient_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;
  END IF;

  IF v_actor.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'actor_not_found';
    RETURN;
  END IF;

  IF v_actor.supabase_uid IS DISTINCT FROM p_actor_supabase_uid THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'actor_supabase_uid_mismatch';
    RETURN;
  END IF;

  IF COALESCE(v_actor.role, '') <> 'admin' OR COALESCE(v_actor.status, 'inactive') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'actor_not_active_admin';
    RETURN;
  END IF;

  IF v_rec.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'recipient_not_found';
    RETURN;
  END IF;

  IF COALESCE(v_rec.role, '') <> 'client' OR COALESCE(v_rec.status, 'inactive') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'recipient_not_active_client';
    RETURN;
  END IF;

  IF v_rec.norm_email IS DISTINCT FROM v_expected_email THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'expected_email_mismatch';
    RETURN;
  END IF;

  SELECT pt.slug, COALESCE(pt.is_active, true) AS is_active, COALESCE(pt.is_churned, false) AS is_churned
  INTO v_tenant
  FROM public.portal_tenants pt
  WHERE pt.slug = v_slug
  FOR UPDATE;

  IF v_tenant.slug IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'tenant_not_found';
    RETURN;
  END IF;

  IF v_tenant.is_active IS DISTINCT FROM true THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'tenant_not_active';
    RETURN;
  END IF;

  SELECT tsa.id, tsa.service_status
  INTO v_tsa
  FROM public.tenant_service_assignments tsa
  WHERE tsa.tenant_slug = v_slug
    AND tsa.service_type = v_service
  FOR UPDATE;

  IF v_tsa.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'service_assignment_missing';
    RETURN;
  END IF;

  IF COALESCE(v_tsa.service_status, '') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'service_assignment_not_active';
    RETURN;
  END IF;

  SELECT csa.*
  INTO v_csa
  FROM public.client_service_access csa
  WHERE csa.portal_user_id = p_recipient_portal_user_id
    AND csa.tenant_slug = v_slug
    AND csa.service_type = v_service
  FOR UPDATE;

  IF v_csa.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, NULL::bigint, 0, false, 'authorization_missing';
    RETURN;
  END IF;

  IF v_csa.access_status NOT IN ('pending_setup','granted') THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'authorization_not_issuable';
    RETURN;
  END IF;

  -- Reject a token belonging to another scope without taking its row lock.
  SELECT pi.* INTO v_token_row
  FROM public.portal_invites pi
  WHERE pi.invite_token = v_token;

  v_discovered_token_id := v_token_row.id;

  IF v_token_row.id IS NOT NULL AND (
       v_token_row.invite_type IS DISTINCT FROM 'client'
       OR v_token_row.tenant_slug IS DISTINCT FROM v_slug
       OR v_token_row.service_type IS DISTINCT FROM v_service
       OR v_token_row.intended_portal_user_id IS DISTINCT FROM p_recipient_portal_user_id
  ) THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'token_conflict';
    RETURN;
  END IF;

  -- Serialize the scoped invitation set in a stable order before mutations.
  PERFORM pi.id
  FROM public.portal_invites pi
  WHERE pi.invite_type = 'client'
    AND pi.intended_portal_user_id = p_recipient_portal_user_id
    AND pi.tenant_slug = v_slug
    AND pi.service_type = v_service
    AND (pi.status = 'pending' AND pi.revoked_at IS NULL OR pi.invite_token = v_token)
  ORDER BY pi.id
  FOR UPDATE;

  SELECT pi.*
  INTO v_token_row
  FROM public.portal_invites pi
  WHERE pi.invite_token = v_token
    AND pi.invite_type = 'client'
    AND pi.tenant_slug = v_slug
    AND pi.service_type = v_service
    AND pi.intended_portal_user_id = p_recipient_portal_user_id
  FOR UPDATE;

  IF v_discovered_token_id IS NOT NULL AND v_token_row.id IS DISTINCT FROM v_discovered_token_id THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'token_conflict';
    RETURN;
  END IF;

  IF v_token_row.id IS NOT NULL THEN
    IF pg_catalog.lower(pg_catalog.btrim(COALESCE(v_token_row.email,''))) IS DISTINCT FROM v_expected_email
       OR v_token_row.supabase_link IS DISTINCT FROM v_link
       OR v_token_row.expires_at IS DISTINCT FROM p_expires_at
       OR v_token_row.created_by IS DISTINCT FROM p_actor_supabase_uid THEN
      RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'token_conflict';
      RETURN;
    END IF;

    v_now := pg_catalog.clock_timestamp();
    -- A retry is descriptive only, never authorization to send another email.
    v_actionable := v_token_row.status = 'pending'
      AND v_token_row.revoked_at IS NULL
      AND pg_catalog.isfinite(v_token_row.expires_at)
      AND v_token_row.expires_at > v_now
      AND NOT EXISTS (
        SELECT 1 FROM public.portal_invites pi
        WHERE pi.invite_type = 'client'
          AND pi.tenant_slug = v_slug
          AND pi.service_type = v_service
          AND pi.intended_portal_user_id = p_recipient_portal_user_id
          AND pi.id <> v_token_row.id
          AND pi.status = 'pending' AND pi.revoked_at IS NULL
      );
    RETURN QUERY SELECT false, v_token_row.id, v_token_row.invite_token,
      v_slug, v_service, v_csa.scope_revision, 0, v_actionable,
      CASE
        WHEN v_actionable THEN 'token_retry_pending'
        WHEN v_token_row.status = 'pending' AND v_token_row.revoked_at IS NULL
             AND v_token_row.expires_at <= v_now THEN 'token_retry_expired'
        ELSE 'token_retry_historical'
      END;
    RETURN;
  END IF;

  IF v_csa.scope_revision IS DISTINCT FROM p_expected_scope_revision THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'stale_scope_revision';
    RETURN;
  END IF;

  IF v_csa.scope_revision >= 9223372036854775807::bigint THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'scope_revision_overflow';
    RETURN;
  END IF;

  v_now := pg_catalog.clock_timestamp();
  IF NOT pg_catalog.isfinite(p_expires_at) OR p_expires_at <= v_now THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'expires_at_not_future';
    RETURN;
  END IF;

  BEGIN
    INSERT INTO public.portal_invites (
      invite_token,
      email,
      tenant_slug,
      supabase_link,
      invite_type,
      status,
      expires_at,
      created_by,
      created_at,
      updated_at,
      service_type,
      intended_portal_user_id
    ) VALUES (
      v_token,
      v_expected_email,
      v_slug,
      v_link,
      'client',
      'pending',
      p_expires_at,
      p_actor_supabase_uid,
      v_now,
      v_now,
      v_service,
      p_recipient_portal_user_id
    )
    RETURNING id INTO v_new_invite_id;
    GET DIAGNOSTICS v_affected = ROW_COUNT;
    IF v_affected IS DISTINCT FROM 1 OR v_new_invite_id IS NULL THEN
      RAISE EXCEPTION 'invite_insert_failed';
    END IF;
  EXCEPTION
    WHEN unique_violation THEN
      -- Only a violation of the authenticated invite-token constraint is a retry.
      GET STACKED DIAGNOSTICS v_error_constraint = CONSTRAINT_NAME,
        v_error_table = TABLE_NAME, v_error_schema = SCHEMA_NAME;
      IF v_error_constraint IS DISTINCT FROM 'portal_invites_invite_token_key'
         OR v_error_table IS DISTINCT FROM 'portal_invites'
         OR v_error_schema IS DISTINCT FROM 'public' THEN
        RAISE;
      END IF;

      SELECT pi.*
      INTO v_token_row
      FROM public.portal_invites pi
      WHERE pi.invite_token = v_token
        AND pi.invite_type = 'client'
        AND pi.tenant_slug = v_slug
        AND pi.service_type = v_service
        AND pi.intended_portal_user_id = p_recipient_portal_user_id
      FOR UPDATE;

      IF v_token_row.id IS NOT NULL THEN
        IF pg_catalog.lower(pg_catalog.btrim(COALESCE(v_token_row.email,''))) IS DISTINCT FROM v_expected_email
           OR v_token_row.supabase_link IS DISTINCT FROM v_link
           OR v_token_row.expires_at IS DISTINCT FROM p_expires_at
           OR v_token_row.created_by IS DISTINCT FROM p_actor_supabase_uid THEN
          RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'token_conflict';
          RETURN;
        END IF;

        v_now := pg_catalog.clock_timestamp();
        -- A retry is descriptive only, never authorization to send another email.
        v_actionable := v_token_row.status = 'pending'
          AND v_token_row.revoked_at IS NULL
          AND pg_catalog.isfinite(v_token_row.expires_at)
          AND v_token_row.expires_at > v_now
          AND NOT EXISTS (
            SELECT 1 FROM public.portal_invites pi
            WHERE pi.invite_type = 'client'
              AND pi.tenant_slug = v_slug
              AND pi.service_type = v_service
              AND pi.intended_portal_user_id = p_recipient_portal_user_id
              AND pi.id <> v_token_row.id
              AND pi.status = 'pending' AND pi.revoked_at IS NULL
          );
        RETURN QUERY SELECT false, v_token_row.id, v_token_row.invite_token,
          v_slug, v_service, v_csa.scope_revision, 0, v_actionable,
          CASE
            WHEN v_actionable THEN 'token_retry_pending'
            WHEN v_token_row.status = 'pending' AND v_token_row.revoked_at IS NULL
                 AND v_token_row.expires_at <= v_now THEN 'token_retry_expired'
            ELSE 'token_retry_historical'
          END;
        RETURN;
      END IF;
      -- The competing insert was not an exact scoped retry. Do not disclose it.
      RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::text, v_csa.scope_revision, 0, false, 'token_conflict';
      RETURN;
  END;

  -- A unique-index or other insert wait can consume the remaining lifetime.
  -- Once writes have begun, abort the transaction instead of returning a refusal.
  IF p_expires_at <= pg_catalog.clock_timestamp() THEN
    RAISE EXCEPTION 'invite_expired_during_issuance';
  END IF;

  UPDATE public.portal_invites pi
  SET status = 'revoked',
      revoked_at = v_now,
      updated_at = v_now
  WHERE pi.invite_type = 'client'
    AND pi.service_type = v_service
    AND pi.intended_portal_user_id = p_recipient_portal_user_id
    AND pi.tenant_slug = v_slug
    AND pi.status = 'pending'
    AND pi.revoked_at IS NULL
    AND pi.id <> v_new_invite_id;

  GET DIAGNOSTICS v_replaced = ROW_COUNT;
  IF EXISTS (
    SELECT 1 FROM public.portal_invites pi
    WHERE pi.invite_type = 'client' AND pi.tenant_slug = v_slug
      AND pi.service_type = v_service
      AND pi.intended_portal_user_id = p_recipient_portal_user_id
      AND pi.status = 'pending' AND pi.revoked_at IS NULL
      AND pi.id <> v_new_invite_id
  ) THEN
    RAISE EXCEPTION 'pending_invite_invalidation_failed';
  END IF;

  v_new_revision := v_csa.scope_revision + 1;

  UPDATE public.client_service_access csa
  SET scope_revision = v_new_revision,
      updated_at = v_now
  WHERE csa.id = v_csa.id;

  GET DIAGNOSTICS v_affected = ROW_COUNT;
  IF v_affected IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'scope_revision_advance_failed';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.portal_invites pi
    WHERE pi.id = v_new_invite_id AND pi.invite_token = v_token
      AND pi.tenant_slug = v_slug AND pi.service_type = v_service
      AND pi.invite_type = 'client' AND pi.intended_portal_user_id = p_recipient_portal_user_id
      AND pi.status = 'pending' AND pi.revoked_at IS NULL
      AND pi.expires_at = p_expires_at
  ) THEN
    RAISE EXCEPTION 'issued_invite_state_mismatch';
  END IF;
  IF p_expires_at <= pg_catalog.clock_timestamp() THEN
    RAISE EXCEPTION 'invite_expired_during_issuance';
  END IF;

  RETURN QUERY SELECT true, v_new_invite_id, v_token, v_slug, v_service, v_new_revision, v_replaced, true, NULL::text;
END;
$$;

CREATE FUNCTION public.accept_portal_invite_service_atomic_v2(
  p_invite_token text,
  p_portal_user_id bigint,
  p_supabase_uid uuid,
  p_user_email text
)
RETURNS TABLE(
  applied boolean,
  invite_id uuid,
  tenant_slug text,
  service_type text,
  scope_revision bigint,
  membership_applied boolean,
  access_applied boolean,
  invite_used boolean,
  reason text,
  current_access_status text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_now timestamptz;
  v_affected bigint;
  v_token text := pg_catalog.btrim(COALESCE(p_invite_token, ''));
  v_email text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_user_email, '')));

  v_scope_tenant_slug text;
  v_scope_service_type text;
  v_scope_intended_user_id bigint;
  v_scope_invite_type text;
  v_scope_invite_id uuid;

  v_pre_inv record;
  v_inv record;
  v_user record;
  v_tenant record;
  v_tsa record;
  v_csa record;
  v_cwa record;

  v_lock_key bigint;
  v_primary_lock_key bigint;

  v_has_primary boolean;
  v_membership_applied boolean := false;
  v_access_applied boolean := false;
  v_new_revision bigint;
BEGIN
  IF v_token = '' OR p_portal_user_id IS NULL OR p_supabase_uid IS NULL OR v_email = '' THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'invalid_input', NULL::text;
    RETURN;
  END IF;

  -- Hold a relation lock through the transaction; activation DDL must wait.
  LOCK TABLE public.portal_invites IN ACCESS SHARE MODE;
  IF EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
  ) THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'service_invites_not_activated', NULL::text;
    RETURN;
  END IF;

  -- non-locking scope discovery
  SELECT pi.id, pi.tenant_slug, pi.service_type, pi.intended_portal_user_id, pi.invite_type, pi.invite_token,
         pg_catalog.lower(pg_catalog.btrim(COALESCE(pi.email,''))) AS norm_email
  INTO v_pre_inv
  FROM public.portal_invites pi
  WHERE pi.invite_token = v_token;

  IF v_pre_inv.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'invite_not_found', NULL::text;
    RETURN;
  END IF;

  IF v_pre_inv.service_type IS NULL OR v_pre_inv.intended_portal_user_id IS NULL OR v_pre_inv.invite_type IS DISTINCT FROM 'client' THEN
    RETURN QUERY SELECT false, v_pre_inv.id, v_pre_inv.tenant_slug, v_pre_inv.service_type, NULL::bigint, false, false, false, 'legacy_or_unscoped_invite_not_supported', NULL::text;
    RETURN;
  END IF;

  v_scope_invite_id := v_pre_inv.id;
  v_scope_tenant_slug := v_pre_inv.tenant_slug;
  v_scope_service_type := v_pre_inv.service_type;
  v_scope_intended_user_id := v_pre_inv.intended_portal_user_id;
  v_scope_invite_type := v_pre_inv.invite_type;

  IF v_scope_intended_user_id IS DISTINCT FROM p_portal_user_id THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, NULL::bigint, false, false, false, 'intended_user_mismatch', NULL::text;
    RETURN;
  END IF;

  v_lock_key := pg_catalog.hashtextextended(v_scope_tenant_slug || ':' || v_scope_intended_user_id::text, 0);
  PERFORM pg_catalog.pg_advisory_xact_lock(v_lock_key);

  v_primary_lock_key := pg_catalog.hashtextextended('primary:' || p_portal_user_id::text, 0);
  PERFORM pg_catalog.pg_advisory_xact_lock(v_primary_lock_key);

  SELECT pu.id, pu.role, pu.status, pu.supabase_uid, pg_catalog.lower(pg_catalog.btrim(COALESCE(pu.email,''))) AS norm_email
  INTO v_user
  FROM public.portal_users pu
  WHERE pu.id = p_portal_user_id
  FOR UPDATE;

  IF v_user.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'portal_user_not_found', NULL::text;
    RETURN;
  END IF;

  IF v_user.supabase_uid IS DISTINCT FROM p_supabase_uid THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'supabase_uid_mismatch', NULL::text;
    RETURN;
  END IF;

  IF v_user.norm_email IS DISTINCT FROM v_email THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'email_mismatch', NULL::text;
    RETURN;
  END IF;

  IF COALESCE(v_user.role,'') <> 'client' OR COALESCE(v_user.status,'inactive') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'recipient_not_active_client', NULL::text;
    RETURN;
  END IF;

  SELECT pt.slug, COALESCE(pt.is_active, true) AS is_active
  INTO v_tenant
  FROM public.portal_tenants pt
  WHERE pt.slug = v_scope_tenant_slug
  FOR UPDATE;

  IF v_tenant.slug IS NULL THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, NULL::bigint, false, false, false, 'tenant_not_found', NULL::text;
    RETURN;
  END IF;

  IF v_tenant.is_active IS DISTINCT FROM true THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, NULL::bigint, false, false, false, 'tenant_not_active', NULL::text;
    RETURN;
  END IF;

  SELECT tsa.id, tsa.service_status
  INTO v_tsa
  FROM public.tenant_service_assignments tsa
  WHERE tsa.tenant_slug = v_scope_tenant_slug
    AND tsa.service_type = v_scope_service_type
  FOR UPDATE;

  IF v_tsa.id IS NULL THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, NULL::bigint, false, false, false, 'service_assignment_missing', NULL::text;
    RETURN;
  END IF;

  IF COALESCE(v_tsa.service_status,'') <> 'active' THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, NULL::bigint, false, false, false, 'service_assignment_not_active', NULL::text;
    RETURN;
  END IF;

  SELECT csa.*
  INTO v_csa
  FROM public.client_service_access csa
  WHERE csa.portal_user_id = p_portal_user_id
    AND csa.tenant_slug = v_scope_tenant_slug
    AND csa.service_type = v_scope_service_type
  FOR UPDATE;

  IF v_csa.id IS NULL THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, NULL::bigint, false, false, false, 'authorization_missing', NULL::text;
    RETURN;
  END IF;

  IF v_csa.access_status = 'revoked' THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, v_csa.scope_revision, false, false, false, 'authorization_revoked', v_csa.access_status;
    RETURN;
  END IF;

  IF v_csa.access_status NOT IN ('pending_setup','granted') THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, v_csa.scope_revision, false, false, false, 'authorization_invalid_state', v_csa.access_status;
    RETURN;
  END IF;

  IF v_csa.scope_revision >= 9223372036854775807::bigint THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, v_csa.scope_revision, false, false, false, 'scope_revision_overflow', v_csa.access_status;
    RETURN;
  END IF;

  -- Serialize the scoped invitation set in a stable order before mutations.
  PERFORM pi.id
  FROM public.portal_invites pi
  WHERE pi.invite_type = 'client'
    AND pi.intended_portal_user_id = p_portal_user_id
    AND pi.tenant_slug = v_scope_tenant_slug
    AND pi.service_type = v_scope_service_type
    AND (pi.status = 'pending' AND pi.revoked_at IS NULL OR pi.id = v_scope_invite_id)
  ORDER BY pi.id
  FOR UPDATE;

  SELECT pi.*
  INTO v_inv
  FROM public.portal_invites pi
  WHERE pi.id = v_scope_invite_id
    AND pi.invite_token = v_token
    AND pi.tenant_slug = v_scope_tenant_slug
    AND pi.service_type = v_scope_service_type
    AND pi.intended_portal_user_id = v_scope_intended_user_id
    AND pi.invite_type = 'client'
  FOR UPDATE;

  IF v_inv.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, false, false, false, 'invite_not_found', NULL::text;
    RETURN;
  END IF;

  IF v_inv.id IS DISTINCT FROM v_scope_invite_id
     OR v_inv.invite_token IS DISTINCT FROM v_pre_inv.invite_token
     OR v_inv.invite_token IS DISTINCT FROM v_token
     OR v_inv.tenant_slug IS DISTINCT FROM v_scope_tenant_slug
     OR v_inv.service_type IS DISTINCT FROM v_scope_service_type
     OR v_inv.intended_portal_user_id IS DISTINCT FROM v_scope_intended_user_id
     OR v_inv.invite_type IS DISTINCT FROM v_scope_invite_type
     OR pg_catalog.lower(pg_catalog.btrim(COALESCE(v_inv.email,''))) IS DISTINCT FROM v_pre_inv.norm_email
     OR pg_catalog.lower(pg_catalog.btrim(COALESCE(v_inv.email,''))) IS DISTINCT FROM v_email THEN
    RETURN QUERY SELECT false, v_scope_invite_id, v_scope_tenant_slug, v_scope_service_type, NULL::bigint, false, false, false, 'immutable_scope_mismatch', NULL::text;
    RETURN;
  END IF;

  IF v_inv.revoked_at IS NOT NULL OR v_inv.status = 'revoked' THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, NULL::bigint, false, false, false, 'invite_revoked', NULL::text;
    RETURN;
  END IF;

  IF v_inv.status = 'used' THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, NULL::bigint, false, false, false, 'invite_already_used_historical', NULL::text;
    RETURN;
  END IF;

  IF v_inv.status = 'expired' THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, NULL::bigint, false, false, false, 'invite_expired', NULL::text;
    RETURN;
  END IF;

  IF v_inv.status IS DISTINCT FROM 'pending' THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, NULL::bigint, false, false, false, 'invite_not_pending', NULL::text;
    RETURN;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.portal_invites pi
    WHERE pi.invite_type = 'client'
      AND pi.tenant_slug = v_scope_tenant_slug
      AND pi.service_type = v_scope_service_type
      AND pi.intended_portal_user_id = p_portal_user_id
      AND pi.id <> v_inv.id
      AND pi.status = 'pending' AND pi.revoked_at IS NULL
  ) THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_csa.scope_revision, false, false, false, 'another_pending_invite_exists', v_csa.access_status;
    RETURN;
  END IF;

  -- Primary repair may touch any active workspace belonging to this user.
  PERFORM cwa.id FROM public.client_workspace_access cwa
  WHERE cwa.portal_user_id = p_portal_user_id AND cwa.deleted_at IS NULL
  ORDER BY cwa.id FOR UPDATE;

  SELECT cwa.*
  INTO v_cwa
  FROM public.client_workspace_access cwa
  WHERE cwa.portal_user_id = p_portal_user_id
    AND cwa.tenant_slug = v_scope_tenant_slug
    AND cwa.deleted_at IS NULL
  FOR UPDATE;

  SELECT EXISTS (
    SELECT 1 FROM public.client_workspace_access cwa
    WHERE cwa.portal_user_id = p_portal_user_id
      AND cwa.deleted_at IS NULL AND cwa.is_primary = true
  ) INTO v_has_primary;

  v_now := pg_catalog.clock_timestamp();

  IF v_inv.expires_at IS NULL OR NOT pg_catalog.isfinite(v_inv.expires_at) OR v_inv.expires_at <= v_now THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_csa.scope_revision, false, false, false, 'invite_expired', v_csa.access_status;
    RETURN;
  END IF;

  IF v_cwa.id IS NULL THEN
    INSERT INTO public.client_workspace_access AS cwa (
      portal_user_id,
      tenant_slug,
      access_type,
      is_primary,
      access_grant_source,
      created_at,
      updated_at,
      deleted_at
    ) VALUES (
      p_portal_user_id,
      v_inv.tenant_slug,
      'member',
      CASE WHEN v_has_primary THEN false ELSE true END,
      'invite_accepted',
      v_now,
      v_now,
      NULL
    )
    ON CONFLICT (portal_user_id, tenant_slug)
    WHERE deleted_at IS NULL
    DO UPDATE SET
      deleted_at = NULL,
      updated_at = EXCLUDED.updated_at,
      access_type = CASE WHEN cwa.access_type = 'owner' THEN 'owner' ELSE 'member' END,
      access_grant_source = CASE
        WHEN cwa.access_type = 'owner' THEN cwa.access_grant_source
        WHEN cwa.access_grant_source IN ('invite_accepted','admin_granted') THEN cwa.access_grant_source
        ELSE 'invite_accepted'
      END;

    GET DIAGNOSTICS v_affected = ROW_COUNT;
    IF v_affected IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'membership_upsert_failed';
    END IF;
    v_membership_applied := true;
  END IF;

  -- Existing membership can also need primary repair; do not skip it.
  IF NOT EXISTS (
    SELECT 1 FROM public.client_workspace_access cwa
    WHERE cwa.portal_user_id = p_portal_user_id
      AND cwa.deleted_at IS NULL AND cwa.is_primary = true
  ) THEN
    UPDATE public.client_workspace_access cwa
    SET is_primary = true, updated_at = v_now
    WHERE cwa.id = (
      SELECT cwa2.id FROM public.client_workspace_access cwa2
      WHERE cwa2.portal_user_id = p_portal_user_id AND cwa2.deleted_at IS NULL
      ORDER BY cwa2.updated_at DESC, cwa2.id ASC
      LIMIT 1
    );
    GET DIAGNOSTICS v_affected = ROW_COUNT;
    IF v_affected IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'primary_workspace_repair_failed';
    END IF;
    v_membership_applied := true;
  END IF;

  -- If an unexpected write wait crosses expiry, undo the entire acceptance.
  IF v_inv.expires_at <= pg_catalog.clock_timestamp() THEN
    RAISE EXCEPTION 'invite_expired_during_acceptance';
  END IF;

  v_new_revision := v_csa.scope_revision + 1;

  IF v_csa.access_status = 'pending_setup' THEN
    UPDATE public.client_service_access csa
    SET access_status = 'granted',
        access_grant_source = 'invite_accepted',
        granted_at = v_now,
        revoked_at = NULL,
        granted_by_user_id = p_portal_user_id,
        revoked_by_user_id = NULL,
        scope_revision = v_new_revision,
        updated_at = v_now
    WHERE csa.id = v_csa.id;

    GET DIAGNOSTICS v_affected = ROW_COUNT;
    IF v_affected IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'access_transition_failed';
    END IF;

    v_access_applied := true;
  ELSE
    UPDATE public.client_service_access csa
    SET scope_revision = v_new_revision,
        updated_at = v_now
    WHERE csa.id = v_csa.id;

    GET DIAGNOSTICS v_affected = ROW_COUNT;
    IF v_affected IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'scope_revision_advance_failed';
    END IF;

    v_access_applied := false;
  END IF;

  IF v_inv.expires_at <= pg_catalog.clock_timestamp() THEN
    RAISE EXCEPTION 'invite_expired_during_acceptance';
  END IF;

  UPDATE public.portal_invites pi
  SET status = 'used',
      used_at = v_now,
      accepted_at = v_now,
      updated_at = v_now
  WHERE pi.id = v_inv.id
    AND pi.status = 'pending'
    AND pi.revoked_at IS NULL;

  GET DIAGNOSTICS v_affected = ROW_COUNT;
  IF v_affected IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'invite_status_race';
  END IF;

  RETURN QUERY SELECT true, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_new_revision, v_membership_applied, v_access_applied, true, NULL::text, CASE WHEN v_access_applied THEN 'granted' ELSE v_csa.access_status END;
END;
$$;

CREATE FUNCTION public.revoke_client_service_invite_admin_v2(
  p_actor_portal_user_id bigint,
  p_actor_supabase_uid uuid,
  p_invite_id uuid,
  p_expected_scope_revision bigint
)
RETURNS TABLE(
  applied boolean,
  invite_id uuid,
  tenant_slug text,
  service_type text,
  scope_revision bigint,
  reason text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_now timestamptz;
  v_affected bigint;

  v_pre_inv record;
  v_inv record;
  v_actor record;
  v_rec record;
  v_tenant record;
  v_tsa record;
  v_csa record;

  v_lock_key bigint;
  v_new_revision bigint;
BEGIN
  IF p_actor_portal_user_id IS NULL
     OR p_actor_supabase_uid IS NULL
     OR p_invite_id IS NULL
     OR p_expected_scope_revision IS NULL
     OR p_expected_scope_revision < 1 THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, 'invalid_input';
    RETURN;
  END IF;

  -- Hold a relation lock through the transaction; activation DDL must wait.
  LOCK TABLE public.portal_invites IN ACCESS SHARE MODE;
  IF EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
  ) THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, 'service_invites_not_activated';
    RETURN;
  END IF;

  SELECT pi.id, pi.invite_token, pi.tenant_slug, pi.service_type, pi.intended_portal_user_id, pi.invite_type,
         pg_catalog.lower(pg_catalog.btrim(COALESCE(pi.email,''))) AS norm_email
  INTO v_pre_inv
  FROM public.portal_invites pi
  WHERE pi.id = p_invite_id;

  IF v_pre_inv.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, 'invite_not_found';
    RETURN;
  END IF;

  IF v_pre_inv.invite_type IS DISTINCT FROM 'client'
     OR v_pre_inv.service_type IS NULL
     OR v_pre_inv.intended_portal_user_id IS NULL THEN
    RETURN QUERY SELECT false, v_pre_inv.id, v_pre_inv.tenant_slug, v_pre_inv.service_type, NULL::bigint, 'legacy_or_unscoped_invite_not_supported';
    RETURN;
  END IF;

  v_lock_key := pg_catalog.hashtextextended(v_pre_inv.tenant_slug || ':' || v_pre_inv.intended_portal_user_id::text, 0);
  PERFORM pg_catalog.pg_advisory_xact_lock(v_lock_key);

  IF p_actor_portal_user_id < v_pre_inv.intended_portal_user_id THEN
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = v_pre_inv.intended_portal_user_id
    FOR UPDATE;
  ELSIF p_actor_portal_user_id > v_pre_inv.intended_portal_user_id THEN
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = v_pre_inv.intended_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;
  ELSE
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;

    v_rec := v_actor;
  END IF;

  IF v_actor.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, 'actor_not_found';
    RETURN;
  END IF;

  IF v_actor.supabase_uid IS DISTINCT FROM p_actor_supabase_uid THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, 'actor_supabase_uid_mismatch';
    RETURN;
  END IF;

  IF COALESCE(v_actor.role,'') <> 'admin' OR COALESCE(v_actor.status,'inactive') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, 'actor_not_active_admin';
    RETURN;
  END IF;

  IF v_rec.id IS NULL OR COALESCE(v_rec.role,'') <> 'client' THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, NULL::bigint, 'recipient_not_client';
    RETURN;
  END IF;

  SELECT pt.slug
  INTO v_tenant
  FROM public.portal_tenants pt
  WHERE pt.slug = v_pre_inv.tenant_slug
  FOR UPDATE;

  IF v_tenant.slug IS NULL THEN
    RETURN QUERY SELECT false, v_pre_inv.id, v_pre_inv.tenant_slug, v_pre_inv.service_type, NULL::bigint, 'tenant_not_found';
    RETURN;
  END IF;

  SELECT tsa.id, tsa.service_status
  INTO v_tsa
  FROM public.tenant_service_assignments tsa
  WHERE tsa.tenant_slug = v_pre_inv.tenant_slug
    AND tsa.service_type = v_pre_inv.service_type
  FOR UPDATE;

  SELECT csa.*
  INTO v_csa
  FROM public.client_service_access csa
  WHERE csa.portal_user_id = v_pre_inv.intended_portal_user_id
    AND csa.tenant_slug = v_pre_inv.tenant_slug
    AND csa.service_type = v_pre_inv.service_type
  FOR UPDATE;

  IF v_csa.id IS NULL THEN
    RETURN QUERY SELECT false, v_pre_inv.id, v_pre_inv.tenant_slug, v_pre_inv.service_type, NULL::bigint, 'authorization_missing';
    RETURN;
  END IF;

  SELECT pi.*
  INTO v_inv
  FROM public.portal_invites pi
  WHERE pi.id = p_invite_id
    AND pi.invite_token = v_pre_inv.invite_token
    AND pi.tenant_slug = v_pre_inv.tenant_slug
    AND pi.service_type = v_pre_inv.service_type
    AND pi.intended_portal_user_id = v_pre_inv.intended_portal_user_id
    AND pi.invite_type = 'client'
  FOR UPDATE;

  IF v_inv.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::text, NULL::text, v_csa.scope_revision, 'invite_not_found';
    RETURN;
  END IF;

  IF v_inv.id IS DISTINCT FROM v_pre_inv.id
     OR v_inv.invite_token IS DISTINCT FROM v_pre_inv.invite_token
     OR pg_catalog.lower(pg_catalog.btrim(COALESCE(v_inv.email,''))) IS DISTINCT FROM v_pre_inv.norm_email
     OR v_inv.invite_type IS DISTINCT FROM 'client'
     OR v_inv.service_type IS DISTINCT FROM v_pre_inv.service_type
     OR v_inv.intended_portal_user_id IS DISTINCT FROM v_pre_inv.intended_portal_user_id
     OR v_inv.tenant_slug IS DISTINCT FROM v_pre_inv.tenant_slug THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_csa.scope_revision, 'immutable_scope_mismatch';
    RETURN;
  END IF;

  IF v_inv.status <> 'pending' OR v_inv.revoked_at IS NOT NULL THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_csa.scope_revision, 'invite_not_pending';
    RETURN;
  END IF;

  IF v_csa.scope_revision IS DISTINCT FROM p_expected_scope_revision THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_csa.scope_revision, 'stale_scope_revision';
    RETURN;
  END IF;

  IF v_csa.scope_revision >= 9223372036854775807::bigint THEN
    RETURN QUERY SELECT false, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_csa.scope_revision, 'scope_revision_overflow';
    RETURN;
  END IF;

  v_now := pg_catalog.clock_timestamp();

  UPDATE public.portal_invites pi
  SET status = 'revoked',
      revoked_at = v_now,
      updated_at = v_now
  WHERE pi.id = v_inv.id
    AND pi.status = 'pending'
    AND pi.revoked_at IS NULL;

  GET DIAGNOSTICS v_affected = ROW_COUNT;
  IF v_affected IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'invite_revocation_failed';
  END IF;

  v_new_revision := v_csa.scope_revision + 1;

  UPDATE public.client_service_access csa
  SET scope_revision = v_new_revision,
      updated_at = v_now
  WHERE csa.id = v_csa.id;

  GET DIAGNOSTICS v_affected = ROW_COUNT;
  IF v_affected IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'scope_revision_advance_failed';
  END IF;

  RETURN QUERY SELECT true, v_inv.id, v_inv.tenant_slug, v_inv.service_type, v_new_revision, NULL::text;
END;
$$;

CREATE FUNCTION public.compensate_client_service_invite_delivery_failure_v2(
  p_actor_portal_user_id bigint,
  p_actor_supabase_uid uuid,
  p_invite_id uuid,
  p_invite_token text,
  p_expected_scope_revision bigint,
  p_failure_class text
)
RETURNS TABLE(
  applied boolean,
  invite_id uuid,
  protected_newer_invite boolean,
  scope_revision bigint,
  reason text
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
  v_now timestamptz;
  v_affected bigint;
  v_token text := pg_catalog.btrim(COALESCE(p_invite_token, ''));
  v_failure_class text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_failure_class, '')));

  v_pre_inv record;
  v_inv record;
  v_actor record;
  v_rec record;
  v_tenant record;
  v_tsa record;
  v_csa record;

  v_lock_key bigint;
  v_new_revision bigint;
  v_has_newer_pending boolean := false;
BEGIN
  IF p_actor_portal_user_id IS NULL
     OR p_actor_supabase_uid IS NULL
     OR p_invite_id IS NULL
     OR v_token = ''
     OR p_expected_scope_revision IS NULL
     OR p_expected_scope_revision < 1 THEN
    RETURN QUERY SELECT false, NULL::uuid, false, NULL::bigint, 'invalid_input';
    RETURN;
  END IF;

  -- Hold a relation lock through the transaction; activation DDL must wait.
  LOCK TABLE public.portal_invites IN ACCESS SHARE MODE;
  IF EXISTS (
    SELECT 1
    FROM pg_constraint con
    WHERE con.conrelid='public.portal_invites'::regclass
      AND con.conname='portal_invites_service_type_pre_activation_check'
  ) THEN
    RETURN QUERY SELECT false, NULL::uuid, false, NULL::bigint, 'service_invites_not_activated';
    RETURN;
  END IF;

  SELECT pi.id, pi.invite_token, pi.tenant_slug, pi.service_type, pi.intended_portal_user_id, pi.invite_type,
         pg_catalog.lower(pg_catalog.btrim(COALESCE(pi.email,''))) AS norm_email
  INTO v_pre_inv
  FROM public.portal_invites pi
  WHERE pi.id = p_invite_id
    AND pi.invite_token = v_token;

  IF v_pre_inv.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, false, NULL::bigint, 'invite_not_found';
    RETURN;
  END IF;

  IF v_pre_inv.invite_type IS DISTINCT FROM 'client'
     OR v_pre_inv.service_type IS NULL
     OR v_pre_inv.intended_portal_user_id IS NULL THEN
    RETURN QUERY SELECT false, v_pre_inv.id, false, NULL::bigint, 'legacy_or_unscoped_invite_not_supported';
    RETURN;
  END IF;

  v_lock_key := pg_catalog.hashtextextended(v_pre_inv.tenant_slug || ':' || v_pre_inv.intended_portal_user_id::text, 0);
  PERFORM pg_catalog.pg_advisory_xact_lock(v_lock_key);

  IF p_actor_portal_user_id < v_pre_inv.intended_portal_user_id THEN
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = v_pre_inv.intended_portal_user_id
    FOR UPDATE;
  ELSIF p_actor_portal_user_id > v_pre_inv.intended_portal_user_id THEN
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_rec
    FROM public.portal_users pu
    WHERE pu.id = v_pre_inv.intended_portal_user_id
    FOR UPDATE;

    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;
  ELSE
    SELECT pu.id, pu.role, pu.status, pu.supabase_uid
    INTO v_actor
    FROM public.portal_users pu
    WHERE pu.id = p_actor_portal_user_id
    FOR UPDATE;

    v_rec := v_actor;
  END IF;

  IF v_actor.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, false, NULL::bigint, 'actor_not_found';
    RETURN;
  END IF;

  IF v_actor.supabase_uid IS DISTINCT FROM p_actor_supabase_uid THEN
    RETURN QUERY SELECT false, NULL::uuid, false, NULL::bigint, 'actor_supabase_uid_mismatch';
    RETURN;
  END IF;

  IF COALESCE(v_actor.role,'') <> 'admin' OR COALESCE(v_actor.status,'inactive') <> 'active' THEN
    RETURN QUERY SELECT false, NULL::uuid, false, NULL::bigint, 'actor_not_active_admin';
    RETURN;
  END IF;

  IF v_rec.id IS NULL OR COALESCE(v_rec.role,'') <> 'client' THEN
    RETURN QUERY SELECT false, NULL::uuid, false, NULL::bigint, 'recipient_not_client';
    RETURN;
  END IF;

  SELECT pt.slug
  INTO v_tenant
  FROM public.portal_tenants pt
  WHERE pt.slug = v_pre_inv.tenant_slug
  FOR UPDATE;

  IF v_tenant.slug IS NULL THEN
    RETURN QUERY SELECT false, v_pre_inv.id, false, NULL::bigint, 'tenant_not_found';
    RETURN;
  END IF;

  SELECT tsa.id, tsa.service_status
  INTO v_tsa
  FROM public.tenant_service_assignments tsa
  WHERE tsa.tenant_slug = v_pre_inv.tenant_slug
    AND tsa.service_type = v_pre_inv.service_type
  FOR UPDATE;

  SELECT csa.*
  INTO v_csa
  FROM public.client_service_access csa
  WHERE csa.portal_user_id = v_pre_inv.intended_portal_user_id
    AND csa.tenant_slug = v_pre_inv.tenant_slug
    AND csa.service_type = v_pre_inv.service_type
  FOR UPDATE;

  IF v_csa.id IS NULL THEN
    RETURN QUERY SELECT false, v_pre_inv.id, false, NULL::bigint, 'authorization_missing';
    RETURN;
  END IF;

  -- Serialize the scoped invitation set in a stable order before mutations.
  PERFORM pi.id
  FROM public.portal_invites pi
  WHERE pi.invite_type = 'client'
    AND pi.intended_portal_user_id = v_pre_inv.intended_portal_user_id
    AND pi.tenant_slug = v_pre_inv.tenant_slug
    AND pi.service_type = v_pre_inv.service_type
    AND (pi.status = 'pending' AND pi.revoked_at IS NULL OR pi.id = p_invite_id)
  ORDER BY pi.id
  FOR UPDATE;

  SELECT pi.*
  INTO v_inv
  FROM public.portal_invites pi
  WHERE pi.id = p_invite_id
    AND pi.invite_token = v_pre_inv.invite_token
    AND pi.tenant_slug = v_pre_inv.tenant_slug
    AND pi.service_type = v_pre_inv.service_type
    AND pi.intended_portal_user_id = v_pre_inv.intended_portal_user_id
    AND pi.invite_type = 'client'
  FOR UPDATE;

  IF v_inv.id IS NULL THEN
    RETURN QUERY SELECT false, NULL::uuid, false, v_csa.scope_revision, 'invite_not_found';
    RETURN;
  END IF;

  IF v_inv.id IS DISTINCT FROM v_pre_inv.id
     OR v_inv.invite_token IS DISTINCT FROM v_pre_inv.invite_token
     OR pg_catalog.lower(pg_catalog.btrim(COALESCE(v_inv.email,''))) IS DISTINCT FROM v_pre_inv.norm_email
     OR v_inv.invite_type IS DISTINCT FROM 'client'
     OR v_inv.service_type IS DISTINCT FROM v_pre_inv.service_type
     OR v_inv.intended_portal_user_id IS DISTINCT FROM v_pre_inv.intended_portal_user_id
     OR v_inv.tenant_slug IS DISTINCT FROM v_pre_inv.tenant_slug THEN
    RETURN QUERY SELECT false, v_inv.id, false, v_csa.scope_revision, 'immutable_scope_mismatch';
    RETURN;
  END IF;

  IF v_failure_class <> 'definitive_failure' THEN
    RETURN QUERY SELECT false, v_inv.id, false, v_csa.scope_revision, 'uncertain_delivery_no_auto_revoke';
    RETURN;
  END IF;

  IF v_inv.status <> 'pending' OR v_inv.revoked_at IS NOT NULL THEN
    RETURN QUERY SELECT false, v_inv.id, false, v_csa.scope_revision, 'invite_not_pending';
    RETURN;
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.portal_invites pi2
    WHERE pi2.invite_type='client'
      AND pi2.service_type = v_inv.service_type
      AND pi2.intended_portal_user_id = v_inv.intended_portal_user_id
      AND pi2.tenant_slug = v_inv.tenant_slug
      AND pi2.status='pending'
      AND pi2.revoked_at IS NULL
      AND pi2.id <> v_inv.id
  ) INTO v_has_newer_pending;

  IF v_has_newer_pending THEN
    RETURN QUERY SELECT false, v_inv.id, true, v_csa.scope_revision, 'another_pending_invite_exists';
    RETURN;
  END IF;

  IF v_csa.scope_revision IS DISTINCT FROM p_expected_scope_revision THEN
    RETURN QUERY SELECT false, v_inv.id, false, v_csa.scope_revision, 'stale_scope_revision';
    RETURN;
  END IF;

  IF v_csa.scope_revision >= 9223372036854775807::bigint THEN
    RETURN QUERY SELECT false, v_inv.id, false, v_csa.scope_revision, 'scope_revision_overflow';
    RETURN;
  END IF;

  v_now := pg_catalog.clock_timestamp();

  UPDATE public.portal_invites pi
  SET status = 'revoked',
      revoked_at = v_now,
      updated_at = v_now
  WHERE pi.id = v_inv.id
    AND pi.status='pending'
    AND pi.revoked_at IS NULL;

  GET DIAGNOSTICS v_affected = ROW_COUNT;
  IF v_affected IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'invite_revocation_failed';
  END IF;

  v_new_revision := v_csa.scope_revision + 1;

  UPDATE public.client_service_access csa
  SET scope_revision = v_new_revision,
      updated_at = v_now
  WHERE csa.id = v_csa.id;

  GET DIAGNOSTICS v_affected = ROW_COUNT;
  IF v_affected IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'scope_revision_advance_failed';
  END IF;

  RETURN QUERY SELECT true, v_inv.id, false, v_new_revision, NULL::text;
END;
$$;

REVOKE ALL ON FUNCTION public.authorize_client_service_access_admin_v2(bigint, uuid, bigint, text, text, text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.authorize_client_service_access_admin_v2(bigint, uuid, bigint, text, text, text, bigint) FROM anon;
REVOKE ALL ON FUNCTION public.authorize_client_service_access_admin_v2(bigint, uuid, bigint, text, text, text, bigint) FROM authenticated;
REVOKE ALL ON FUNCTION public.authorize_client_service_access_admin_v2(bigint, uuid, bigint, text, text, text, bigint) FROM service_role;
GRANT EXECUTE ON FUNCTION public.authorize_client_service_access_admin_v2(bigint, uuid, bigint, text, text, text, bigint) TO service_role;

REVOKE ALL ON FUNCTION public.issue_client_service_invite_admin_v2(bigint, uuid, bigint, text, text, text, text, text, timestamptz, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.issue_client_service_invite_admin_v2(bigint, uuid, bigint, text, text, text, text, text, timestamptz, bigint) FROM anon;
REVOKE ALL ON FUNCTION public.issue_client_service_invite_admin_v2(bigint, uuid, bigint, text, text, text, text, text, timestamptz, bigint) FROM authenticated;
REVOKE ALL ON FUNCTION public.issue_client_service_invite_admin_v2(bigint, uuid, bigint, text, text, text, text, text, timestamptz, bigint) FROM service_role;
GRANT EXECUTE ON FUNCTION public.issue_client_service_invite_admin_v2(bigint, uuid, bigint, text, text, text, text, text, timestamptz, bigint) TO service_role;

REVOKE ALL ON FUNCTION public.accept_portal_invite_service_atomic_v2(text, bigint, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.accept_portal_invite_service_atomic_v2(text, bigint, uuid, text) FROM anon;
REVOKE ALL ON FUNCTION public.accept_portal_invite_service_atomic_v2(text, bigint, uuid, text) FROM authenticated;
REVOKE ALL ON FUNCTION public.accept_portal_invite_service_atomic_v2(text, bigint, uuid, text) FROM service_role;
GRANT EXECUTE ON FUNCTION public.accept_portal_invite_service_atomic_v2(text, bigint, uuid, text) TO service_role;

REVOKE ALL ON FUNCTION public.revoke_client_service_invite_admin_v2(bigint, uuid, uuid, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.revoke_client_service_invite_admin_v2(bigint, uuid, uuid, bigint) FROM anon;
REVOKE ALL ON FUNCTION public.revoke_client_service_invite_admin_v2(bigint, uuid, uuid, bigint) FROM authenticated;
REVOKE ALL ON FUNCTION public.revoke_client_service_invite_admin_v2(bigint, uuid, uuid, bigint) FROM service_role;
GRANT EXECUTE ON FUNCTION public.revoke_client_service_invite_admin_v2(bigint, uuid, uuid, bigint) TO service_role;

REVOKE ALL ON FUNCTION public.compensate_client_service_invite_delivery_failure_v2(bigint, uuid, uuid, text, bigint, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.compensate_client_service_invite_delivery_failure_v2(bigint, uuid, uuid, text, bigint, text) FROM anon;
REVOKE ALL ON FUNCTION public.compensate_client_service_invite_delivery_failure_v2(bigint, uuid, uuid, text, bigint, text) FROM authenticated;
REVOKE ALL ON FUNCTION public.compensate_client_service_invite_delivery_failure_v2(bigint, uuid, uuid, text, bigint, text) FROM service_role;
GRANT EXECUTE ON FUNCTION public.compensate_client_service_invite_delivery_failure_v2(bigint, uuid, uuid, text, bigint, text) TO service_role;

DO $$
DECLARE
  v record;

  v_trigger_fn_md5 text;
  v_trigger_fn_owner text;
  v_trigger_fn_secdef boolean;
  v_trigger_fn_cfg text;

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

  v_pre_activation text;

  v_new_auth_oid oid;
  v_new_issue_oid oid;
  v_new_accept_oid oid;
  v_new_revoke_oid oid;
  v_new_comp_oid oid;

  v_new_auth_owner text;
  v_new_issue_owner text;
  v_new_accept_owner text;
  v_new_revoke_owner text;
  v_new_comp_owner text;

  v_new_auth_secdef boolean;
  v_new_issue_secdef boolean;
  v_new_accept_secdef boolean;
  v_new_revoke_secdef boolean;
  v_new_comp_secdef boolean;

  v_new_auth_cfg text;
  v_new_issue_cfg text;
  v_new_accept_cfg text;
  v_new_revoke_cfg text;
  v_new_comp_cfg text;

  v_new_auth_public_exec boolean;
  v_new_issue_public_exec boolean;
  v_new_accept_public_exec boolean;
  v_new_revoke_public_exec boolean;
  v_new_comp_public_exec boolean;

  v_new_auth_anon_exec boolean;
  v_new_issue_anon_exec boolean;
  v_new_accept_anon_exec boolean;
  v_new_revoke_anon_exec boolean;
  v_new_comp_anon_exec boolean;

  v_new_auth_auth_exec boolean;
  v_new_issue_auth_exec boolean;
  v_new_accept_auth_exec boolean;
  v_new_revoke_auth_exec boolean;
  v_new_comp_auth_exec boolean;

  v_new_auth_sr_exec boolean;
  v_new_issue_sr_exec boolean;
  v_new_accept_sr_exec boolean;
  v_new_revoke_sr_exec boolean;
  v_new_comp_sr_exec boolean;

  v_new_auth_sr_exec_go boolean;
  v_new_issue_sr_exec_go boolean;
  v_new_accept_sr_exec_go boolean;
  v_new_revoke_sr_exec_go boolean;
  v_new_comp_sr_exec_go boolean;

  v_new_auth_pg_exec boolean;
  v_new_issue_pg_exec boolean;
  v_new_accept_pg_exec boolean;
  v_new_revoke_pg_exec boolean;
  v_new_comp_pg_exec boolean;

  v_new_auth_pg_exec_go boolean;
  v_new_issue_pg_exec_go boolean;
  v_new_accept_pg_exec_go boolean;
  v_new_revoke_pg_exec_go boolean;
  v_new_comp_pg_exec_go boolean;
BEGIN
  SELECT * INTO v FROM pg_temp._service_aware_rpcs_v2_baseline LIMIT 1;

  IF (SELECT COUNT(*) FROM public.portal_invites) IS DISTINCT FROM v.legacy_invite_count THEN
    RAISE EXCEPTION 'Legacy invitation count changed unexpectedly';
  END IF;

  -- Foundation invariants remain
  IF (SELECT COUNT(*) FROM public.client_service_access) <> v.csa_count
     OR (SELECT COUNT(*) FROM public.tenant_service_assignments) <> v.tsa_count THEN
    RAISE EXCEPTION 'Foundation table row counts changed unexpectedly';
  END IF;

  IF (SELECT COUNT(*) FROM public.portal_invites WHERE service_type IS NOT NULL) <> v.invites_service_nonnull
     OR (SELECT COUNT(*) FROM public.portal_invites WHERE intended_portal_user_id IS NOT NULL) <> v.invites_intended_nonnull THEN
    RAISE EXCEPTION 'portal_invites scoped data changed unexpectedly during migration';
  END IF;

  SELECT pg_get_constraintdef(con.oid, true)
  INTO v_pre_activation
  FROM pg_constraint con
  WHERE con.conrelid='public.portal_invites'::regclass
    AND con.conname='portal_invites_service_type_pre_activation_check'
    AND con.contype='c'
    AND con.convalidated;

  IF v_pre_activation IS DISTINCT FROM 'CHECK (service_type IS NULL)' THEN
    RAISE EXCEPTION 'portal_invites pre-activation safeguard changed unexpectedly post-migration';
  END IF;

  -- Trigger function untouched
  SELECT md5(pg_get_functiondef(p.oid)),
         pg_get_userbyid(p.proowner),
         p.prosecdef,
         COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_trigger_fn_md5, v_trigger_fn_owner, v_trigger_fn_secdef, v_trigger_fn_cfg
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.proname='set_client_service_access_updated_at'
    AND pg_get_function_identity_arguments(p.oid)=''
    AND pg_get_function_result(p.oid)='trigger';

  IF v_trigger_fn_md5 IS DISTINCT FROM v.trigger_fn_md5
     OR v_trigger_fn_owner IS DISTINCT FROM v.trigger_fn_owner
     OR v_trigger_fn_secdef IS DISTINCT FROM v.trigger_fn_secdef
     OR v_trigger_fn_cfg IS DISTINCT FROM v.trigger_fn_cfg THEN
    RAISE EXCEPTION 'set_client_service_access_updated_at() changed unexpectedly';
  END IF;

  -- Legacy RPCs unchanged
  SELECT md5(pg_get_functiondef(v.fn_accept_oid)), pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL'), COALESCE(p.proacl::text, 'NULL')
  INTO v_accept_md5, v_accept_owner, v_accept_secdef, v_accept_cfg, v_accept_acl
  FROM pg_proc p WHERE p.oid=v.fn_accept_oid;

  SELECT md5(pg_get_functiondef(v.fn_revoke_oid)), pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL'), COALESCE(p.proacl::text, 'NULL')
  INTO v_revoke_md5, v_revoke_owner, v_revoke_secdef, v_revoke_cfg, v_revoke_acl
  FROM pg_proc p WHERE p.oid=v.fn_revoke_oid;

  SELECT md5(pg_get_functiondef(v.fn_remove_oid)), pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL'), COALESCE(p.proacl::text, 'NULL')
  INTO v_remove_md5, v_remove_owner, v_remove_secdef, v_remove_cfg, v_remove_acl
  FROM pg_proc p WHERE p.oid=v.fn_remove_oid;

  SELECT md5(pg_get_functiondef(v.fn_grant_oid)), pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL'), COALESCE(p.proacl::text, 'NULL')
  INTO v_grant_md5, v_grant_owner, v_grant_secdef, v_grant_cfg, v_grant_acl
  FROM pg_proc p WHERE p.oid=v.fn_grant_oid;

  IF v_accept_md5 IS DISTINCT FROM v.fn_accept_md5
     OR v_revoke_md5 IS DISTINCT FROM v.fn_revoke_md5
     OR v_remove_md5 IS DISTINCT FROM v.fn_remove_md5
     OR v_grant_md5 IS DISTINCT FROM v.fn_grant_md5
     OR v_accept_owner IS DISTINCT FROM v.fn_accept_owner
     OR v_revoke_owner IS DISTINCT FROM v.fn_revoke_owner
     OR v_remove_owner IS DISTINCT FROM v.fn_remove_owner
     OR v_grant_owner IS DISTINCT FROM v.fn_grant_owner
     OR v_accept_secdef IS DISTINCT FROM v.fn_accept_secdef
     OR v_revoke_secdef IS DISTINCT FROM v.fn_revoke_secdef
     OR v_remove_secdef IS DISTINCT FROM v.fn_remove_secdef
     OR v_grant_secdef IS DISTINCT FROM v.fn_grant_secdef
     OR v_accept_cfg IS DISTINCT FROM v.fn_accept_cfg
     OR v_revoke_cfg IS DISTINCT FROM v.fn_revoke_cfg
     OR v_remove_cfg IS DISTINCT FROM v.fn_remove_cfg
     OR v_grant_cfg IS DISTINCT FROM v.fn_grant_cfg
     OR v_accept_acl IS DISTINCT FROM v.fn_accept_acl
     OR v_revoke_acl IS DISTINCT FROM v.fn_revoke_acl
     OR v_remove_acl IS DISTINCT FROM v.fn_remove_acl
     OR v_grant_acl IS DISTINCT FROM v.fn_grant_acl THEN
    RAISE EXCEPTION 'Legacy RPC definitions/metadata changed unexpectedly';
  END IF;

  -- New RPC OIDs
  SELECT p.oid, pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_new_auth_oid, v_new_auth_owner, v_new_auth_secdef, v_new_auth_cfg
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.authorize_client_service_access_admin_v2(bigint,uuid,bigint,text,text,text,bigint)');

  SELECT p.oid, pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_new_issue_oid, v_new_issue_owner, v_new_issue_secdef, v_new_issue_cfg
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.issue_client_service_invite_admin_v2(bigint,uuid,bigint,text,text,text,text,text,timestamptz,bigint)');

  SELECT p.oid, pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_new_accept_oid, v_new_accept_owner, v_new_accept_secdef, v_new_accept_cfg
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.accept_portal_invite_service_atomic_v2(text,bigint,uuid,text)');

  SELECT p.oid, pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_new_revoke_oid, v_new_revoke_owner, v_new_revoke_secdef, v_new_revoke_cfg
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.revoke_client_service_invite_admin_v2(bigint,uuid,uuid,bigint)');

  SELECT p.oid, pg_get_userbyid(p.proowner), p.prosecdef, COALESCE(array_to_string(p.proconfig, ','), 'NULL')
  INTO v_new_comp_oid, v_new_comp_owner, v_new_comp_secdef, v_new_comp_cfg
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prokind='f'
    AND p.oid=to_regprocedure('public.compensate_client_service_invite_delivery_failure_v2(bigint,uuid,uuid,text,bigint,text)');

  IF v_new_auth_oid IS NULL OR v_new_issue_oid IS NULL OR v_new_accept_oid IS NULL OR v_new_revoke_oid IS NULL OR v_new_comp_oid IS NULL THEN
    RAISE EXCEPTION 'Missing one or more new v2 RPC signatures';
  END IF;

  IF v_new_auth_owner IS DISTINCT FROM 'postgres'
     OR v_new_issue_owner IS DISTINCT FROM 'postgres'
     OR v_new_accept_owner IS DISTINCT FROM 'postgres'
     OR v_new_revoke_owner IS DISTINCT FROM 'postgres'
     OR v_new_comp_owner IS DISTINCT FROM 'postgres' THEN
    RAISE EXCEPTION 'New v2 RPC owner mismatch';
  END IF;

  IF v_new_auth_secdef IS DISTINCT FROM false
     OR v_new_issue_secdef IS DISTINCT FROM false
     OR v_new_accept_secdef IS DISTINCT FROM false
     OR v_new_revoke_secdef IS DISTINCT FROM false
     OR v_new_comp_secdef IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'New v2 RPCs must be SECURITY INVOKER';
  END IF;

  IF v_new_auth_cfg IS DISTINCT FROM 'search_path=pg_catalog, pg_temp'
     OR v_new_issue_cfg IS DISTINCT FROM 'search_path=pg_catalog, pg_temp'
     OR v_new_accept_cfg IS DISTINCT FROM 'search_path=pg_catalog, pg_temp'
     OR v_new_revoke_cfg IS DISTINCT FROM 'search_path=pg_catalog, pg_temp'
     OR v_new_comp_cfg IS DISTINCT FROM 'search_path=pg_catalog, pg_temp' THEN
    RAISE EXCEPTION 'New v2 RPC search_path mismatch';
  END IF;

  -- Effective execute privileges (and grant options)
  SELECT has_function_privilege('public', v_new_auth_oid, 'EXECUTE'),
         has_function_privilege('public', v_new_issue_oid, 'EXECUTE'),
         has_function_privilege('public', v_new_accept_oid, 'EXECUTE'),
         has_function_privilege('public', v_new_revoke_oid, 'EXECUTE'),
         has_function_privilege('public', v_new_comp_oid, 'EXECUTE')
  INTO v_new_auth_public_exec, v_new_issue_public_exec, v_new_accept_public_exec, v_new_revoke_public_exec, v_new_comp_public_exec;

  SELECT has_function_privilege('anon', v_new_auth_oid, 'EXECUTE'),
         has_function_privilege('anon', v_new_issue_oid, 'EXECUTE'),
         has_function_privilege('anon', v_new_accept_oid, 'EXECUTE'),
         has_function_privilege('anon', v_new_revoke_oid, 'EXECUTE'),
         has_function_privilege('anon', v_new_comp_oid, 'EXECUTE')
  INTO v_new_auth_anon_exec, v_new_issue_anon_exec, v_new_accept_anon_exec, v_new_revoke_anon_exec, v_new_comp_anon_exec;

  SELECT has_function_privilege('authenticated', v_new_auth_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v_new_issue_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v_new_accept_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v_new_revoke_oid, 'EXECUTE'),
         has_function_privilege('authenticated', v_new_comp_oid, 'EXECUTE')
  INTO v_new_auth_auth_exec, v_new_issue_auth_exec, v_new_accept_auth_exec, v_new_revoke_auth_exec, v_new_comp_auth_exec;

  SELECT has_function_privilege('service_role', v_new_auth_oid, 'EXECUTE'),
         has_function_privilege('service_role', v_new_issue_oid, 'EXECUTE'),
         has_function_privilege('service_role', v_new_accept_oid, 'EXECUTE'),
         has_function_privilege('service_role', v_new_revoke_oid, 'EXECUTE'),
         has_function_privilege('service_role', v_new_comp_oid, 'EXECUTE')
  INTO v_new_auth_sr_exec, v_new_issue_sr_exec, v_new_accept_sr_exec, v_new_revoke_sr_exec, v_new_comp_sr_exec;

  SELECT has_function_privilege('service_role', v_new_auth_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v_new_issue_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v_new_accept_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v_new_revoke_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('service_role', v_new_comp_oid, 'EXECUTE WITH GRANT OPTION')
  INTO v_new_auth_sr_exec_go, v_new_issue_sr_exec_go, v_new_accept_sr_exec_go, v_new_revoke_sr_exec_go, v_new_comp_sr_exec_go;

  SELECT has_function_privilege('postgres', v_new_auth_oid, 'EXECUTE'),
         has_function_privilege('postgres', v_new_issue_oid, 'EXECUTE'),
         has_function_privilege('postgres', v_new_accept_oid, 'EXECUTE'),
         has_function_privilege('postgres', v_new_revoke_oid, 'EXECUTE'),
         has_function_privilege('postgres', v_new_comp_oid, 'EXECUTE')
  INTO v_new_auth_pg_exec, v_new_issue_pg_exec, v_new_accept_pg_exec, v_new_revoke_pg_exec, v_new_comp_pg_exec;

  SELECT has_function_privilege('postgres', v_new_auth_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v_new_issue_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v_new_accept_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v_new_revoke_oid, 'EXECUTE WITH GRANT OPTION'),
         has_function_privilege('postgres', v_new_comp_oid, 'EXECUTE WITH GRANT OPTION')
  INTO v_new_auth_pg_exec_go, v_new_issue_pg_exec_go, v_new_accept_pg_exec_go, v_new_revoke_pg_exec_go, v_new_comp_pg_exec_go;

  IF v_new_auth_public_exec OR v_new_issue_public_exec OR v_new_accept_public_exec OR v_new_revoke_public_exec OR v_new_comp_public_exec
     OR v_new_auth_anon_exec OR v_new_issue_anon_exec OR v_new_accept_anon_exec OR v_new_revoke_anon_exec OR v_new_comp_anon_exec
     OR v_new_auth_auth_exec OR v_new_issue_auth_exec OR v_new_accept_auth_exec OR v_new_revoke_auth_exec OR v_new_comp_auth_exec THEN
    RAISE EXCEPTION 'Unexpected PUBLIC/anon/authenticated execute privilege on new v2 RPCs';
  END IF;

  IF NOT v_new_auth_sr_exec OR NOT v_new_issue_sr_exec OR NOT v_new_accept_sr_exec OR NOT v_new_revoke_sr_exec OR NOT v_new_comp_sr_exec
     OR v_new_auth_sr_exec_go OR v_new_issue_sr_exec_go OR v_new_accept_sr_exec_go OR v_new_revoke_sr_exec_go OR v_new_comp_sr_exec_go THEN
    RAISE EXCEPTION 'service_role execute privilege/grant-option mismatch on new v2 RPCs';
  END IF;

  IF NOT v_new_auth_pg_exec OR NOT v_new_issue_pg_exec OR NOT v_new_accept_pg_exec OR NOT v_new_revoke_pg_exec OR NOT v_new_comp_pg_exec
     OR NOT v_new_auth_pg_exec_go OR NOT v_new_issue_pg_exec_go OR NOT v_new_accept_pg_exec_go OR NOT v_new_revoke_pg_exec_go OR NOT v_new_comp_pg_exec_go THEN
    RAISE EXCEPTION 'postgres effective execute privileges mismatch on new v2 RPCs';
  END IF;
END
$$;

DO $$
DECLARE
  v_signature text;
  v_oid oid;
  v_role text;
  v_priv text;
  v_expected boolean;
  v_acl text;
BEGIN
  FOREACH v_signature IN ARRAY ARRAY[
    'public.accept_portal_invite_atomic(text,bigint,text)',
    'public.revoke_pending_portal_invites_except(text,text,text)',
    'public.remove_client_workspace_membership_atomic(bigint,text)',
    'public.grant_client_workspace_access_admin_atomic(bigint,text)'
  ] LOOP
    v_oid := to_regprocedure(v_signature);
    IF v_oid IS NULL THEN RAISE EXCEPTION 'Missing legacy RPC: %', v_signature; END IF;
    SELECT p.proacl::text INTO v_acl FROM pg_proc p WHERE p.oid=v_oid;
    IF v_acl IS DISTINCT FROM '{postgres=X/postgres,service_role=X/postgres}' THEN
      RAISE EXCEPTION 'Unexpected legacy RPC ACL: %', v_signature;
    END IF;
    FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role','postgres'] LOOP
      FOREACH v_priv IN ARRAY ARRAY['EXECUTE','EXECUTE WITH GRANT OPTION'] LOOP
        v_expected := v_role='postgres' OR (v_role='service_role' AND v_priv='EXECUTE');
        IF has_function_privilege(v_role::name, v_oid, v_priv) IS DISTINCT FROM v_expected THEN
          RAISE EXCEPTION 'Legacy RPC privilege mismatch: % % %', v_signature, v_role, v_priv;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  v_oid := to_regprocedure('public.set_client_service_access_updated_at()');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'Missing CSA trigger function'; END IF;
  FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role'] LOOP
    FOREACH v_priv IN ARRAY ARRAY['EXECUTE','EXECUTE WITH GRANT OPTION'] LOOP
      IF has_function_privilege(v_role::name, v_oid, v_priv) IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'CSA trigger function privilege mismatch: % %', v_role, v_priv;
      END IF;
    END LOOP;
  END LOOP;
END
$$;

DO $$
DECLARE
  v_signature text;
  v_oid oid;
  v_role text;
  v_priv text;
  v_expected boolean;
  v_proc record;
BEGIN
  IF (SELECT COUNT(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
      WHERE n.nspname='public' AND p.proname IN (
        'authorize_client_service_access_admin_v2','issue_client_service_invite_admin_v2',
        'accept_portal_invite_service_atomic_v2','revoke_client_service_invite_admin_v2',
        'compensate_client_service_invite_delivery_failure_v2')) <> 5 THEN
    RAISE EXCEPTION 'Expected exactly five v2 RPC identities without overloads';
  END IF;
  FOREACH v_signature IN ARRAY ARRAY[
    'public.authorize_client_service_access_admin_v2(bigint,uuid,bigint,text,text,text,bigint)',
    'public.issue_client_service_invite_admin_v2(bigint,uuid,bigint,text,text,text,text,text,timestamptz,bigint)',
    'public.accept_portal_invite_service_atomic_v2(text,bigint,uuid,text)',
    'public.revoke_client_service_invite_admin_v2(bigint,uuid,uuid,bigint)',
    'public.compensate_client_service_invite_delivery_failure_v2(bigint,uuid,uuid,text,bigint,text)'
  ] LOOP
    v_oid := to_regprocedure(v_signature);
    IF v_oid IS NULL THEN RAISE EXCEPTION 'Missing v2 RPC: %', v_signature; END IF;
    SELECT p.prokind, p.prosecdef, p.proconfig, p.proacl::text AS acl,
           pg_get_userbyid(p.proowner) AS owner, p.provolatile, p.proretset
    INTO v_proc FROM pg_proc p WHERE p.oid=v_oid;
    IF v_proc.prokind IS DISTINCT FROM 'f' OR v_proc.owner IS DISTINCT FROM 'postgres'
       OR v_proc.prosecdef IS DISTINCT FROM false
       OR v_proc.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog, pg_temp']::text[]
       OR v_proc.provolatile IS DISTINCT FROM 'v' OR v_proc.proretset IS DISTINCT FROM true
       THEN
      RAISE EXCEPTION 'Unexpected v2 RPC metadata: %', v_signature;
    END IF;
    IF (SELECT COUNT(*) FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) x WHERE p.oid=v_oid) <> 2
       OR EXISTS (
         SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) x
         WHERE p.oid=v_oid AND (
           x.grantee NOT IN ('postgres'::regrole::oid,'service_role'::regrole::oid)
           OR x.grantor <> 'postgres'::regrole::oid
           OR x.privilege_type <> 'EXECUTE' OR x.is_grantable
         )
       ) THEN
      RAISE EXCEPTION 'Unexpected direct v2 RPC ACL: %', v_signature;
    END IF;
    FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role','postgres'] LOOP
      FOREACH v_priv IN ARRAY ARRAY['EXECUTE','EXECUTE WITH GRANT OPTION'] LOOP
        v_expected := v_role='postgres' OR (v_role='service_role' AND v_priv='EXECUTE');
        IF has_function_privilege(v_role::name, v_oid, v_priv) IS DISTINCT FROM v_expected THEN
          RAISE EXCEPTION 'V2 RPC privilege mismatch: % % %', v_signature, v_role, v_priv;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
END
$$;

DO $$
DECLARE
  v_table text;
  v_oid oid;
  v_seq oid;
  v_role text;
  v_priv text;
  v_att smallint;
  v_expected boolean;
  v_meta record;
  v_expected_cols int;
  v_expected_cons int;
  v_expected_idx int;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role' AND rolbypassrls) THEN
    RAISE EXCEPTION 'service_role BYPASSRLS prerequisite is missing';
  END IF;
  IF has_schema_privilege('service_role','public','USAGE') IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'service_role public schema USAGE prerequisite is missing';
  END IF;
  FOREACH v_table IN ARRAY ARRAY['tenant_service_assignments','client_service_access'] LOOP
    v_oid := to_regclass('public.' || v_table);
    SELECT c.relrowsecurity, c.relforcerowsecurity, pg_get_userbyid(c.relowner) AS owner
      INTO v_meta FROM pg_class c WHERE c.oid=v_oid;
    IF v_meta.owner IS DISTINCT FROM 'postgres'
       OR v_meta.relrowsecurity IS DISTINCT FROM true
       OR v_meta.relforcerowsecurity IS DISTINCT FROM true
       OR EXISTS (SELECT 1 FROM pg_policy WHERE polrelid=v_oid) THEN
      RAISE EXCEPTION 'Foundation RLS/owner mismatch: %', v_table;
    END IF;
    v_expected_cols := CASE WHEN v_table='tenant_service_assignments' THEN 10 ELSE 13 END;
    v_expected_cons := CASE WHEN v_table='tenant_service_assignments' THEN 8 ELSE 15 END;
    v_expected_idx := CASE WHEN v_table='tenant_service_assignments' THEN 3 ELSE 5 END;
    IF (SELECT COUNT(*) FROM pg_attribute WHERE attrelid=v_oid AND attnum>0 AND NOT attisdropped) <> v_expected_cols
       OR (SELECT COUNT(*) FROM pg_constraint WHERE conrelid=v_oid) <> v_expected_cons
       OR (SELECT COUNT(*) FROM pg_constraint WHERE conrelid=v_oid AND convalidated) <> v_expected_cons
       OR (SELECT COUNT(*) FROM pg_index WHERE indrelid=v_oid) <> v_expected_idx
       OR (SELECT COUNT(*) FROM pg_index WHERE indrelid=v_oid AND indisvalid AND indisready) <> v_expected_idx THEN
      RAISE EXCEPTION 'Foundation structural count mismatch: %', v_table;
    END IF;
    v_seq := to_regclass(pg_get_serial_sequence('public.' || v_table, 'id'));
    IF v_seq IS NULL THEN RAISE EXCEPTION 'Missing foundation ID sequence: %', v_table; END IF;
    FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role'] LOOP
      FOREACH v_priv IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN',
        'SELECT WITH GRANT OPTION','INSERT WITH GRANT OPTION','UPDATE WITH GRANT OPTION','DELETE WITH GRANT OPTION',
        'TRUNCATE WITH GRANT OPTION','REFERENCES WITH GRANT OPTION','TRIGGER WITH GRANT OPTION','MAINTAIN WITH GRANT OPTION'] LOOP
        v_expected := v_role='service_role' AND v_priv IN ('SELECT','INSERT','UPDATE');
        IF has_table_privilege(v_role::name,v_oid,v_priv) IS DISTINCT FROM v_expected THEN
          RAISE EXCEPTION 'Foundation table privilege mismatch: % % %',v_table,v_role,v_priv;
        END IF;
      END LOOP;
      FOR v_att IN SELECT attnum FROM pg_attribute WHERE attrelid=v_oid AND attnum>0 AND NOT attisdropped LOOP
        FOREACH v_priv IN ARRAY ARRAY['SELECT','INSERT','UPDATE','REFERENCES','SELECT WITH GRANT OPTION',
          'INSERT WITH GRANT OPTION','UPDATE WITH GRANT OPTION','REFERENCES WITH GRANT OPTION'] LOOP
          v_expected := v_role='service_role' AND v_priv IN ('SELECT','INSERT','UPDATE');
          IF has_column_privilege(v_role::name,v_oid,v_att,v_priv) IS DISTINCT FROM v_expected THEN
            RAISE EXCEPTION 'Foundation column privilege mismatch: % % % %',v_table,v_att,v_role,v_priv;
          END IF;
        END LOOP;
      END LOOP;
      FOREACH v_priv IN ARRAY ARRAY['USAGE','SELECT','UPDATE','USAGE WITH GRANT OPTION','SELECT WITH GRANT OPTION','UPDATE WITH GRANT OPTION'] LOOP
        v_expected := v_role='service_role' AND v_priv='USAGE';
        IF has_sequence_privilege(v_role::name,v_seq,v_priv) IS DISTINCT FROM v_expected THEN
          RAISE EXCEPTION 'Foundation sequence privilege mismatch: % % %',v_table,v_role,v_priv;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  -- SECURITY INVOKER needs SELECT and UPDATE for row locks. These assertions
  -- do not grant additional rights or certify existing legacy table security.
  FOREACH v_table IN ARRAY ARRAY['portal_users','portal_tenants','portal_invites','client_workspace_access'] LOOP
    v_oid := to_regclass('public.' || v_table);
    IF has_table_privilege('service_role',v_oid,'SELECT') IS DISTINCT FROM true
       OR has_table_privilege('service_role',v_oid,'UPDATE') IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'Missing service_role read/lock prerequisite: %',v_table;
    END IF;
    IF v_table IN ('portal_invites','client_workspace_access')
       AND has_table_privilege('service_role',v_oid,'INSERT') IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'Missing service_role insert prerequisite: %',v_table;
    END IF;
  END LOOP;
END
$$;

COMMIT;
