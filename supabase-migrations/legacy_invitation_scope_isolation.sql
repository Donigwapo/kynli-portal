-- Phase 1C.5B-R1 / 1C.6B: forward-only local migration history synchronization.
-- Run only AFTER service_aware_invitation_rpcs_v2.sql in the migration sequence.
-- Fresh installations: require the authenticated original pair and inactive foundations.
-- Already synchronized installations: verify the corrected pair and return without DDL.
-- Mixed or unknown definitions: refuse. Do not replay over later lifecycle revisions.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
SET LOCAL row_security = off;
SET LOCAL check_function_bodies = on;
SET LOCAL search_path = public, pg_temp;

DO $sync$
DECLARE
  v_accept_oid oid;
  v_revoke_oid oid;
  v_accept text;
  v_revoke text;
  v_accept_hash text;
  v_revoke_hash text;
  v_a_old constant text := 'b918ba2a723cea36ee7ae3eaa534001d';
  v_r_old constant text := '2439c2e79b1d2112c5039f21b53df483';
  v_a_new constant text := '82a4369a2975eb56103dbf15e842f765';
  v_r_new constant text := '14b00e8fdd33186130763da70646031f';
  v_stage integer;
  v_expected record;
  v_actual record;
  v_count bigint;
BEGIN
  IF current_user <> 'postgres' OR current_setting('server_version_num')::integer < 170000 THEN
    RAISE EXCEPTION 'Expected postgres on PostgreSQL 17 or later';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = current_user AND rolbypassrls) THEN
    RAISE EXCEPTION 'Execution role must have BYPASSRLS';
  END IF;

  v_accept_oid := pg_catalog.to_regprocedure('public.accept_portal_invite_atomic(text,bigint,text)');
  v_revoke_oid := pg_catalog.to_regprocedure('public.revoke_pending_portal_invites_except(text,text,text)');
  IF v_accept_oid IS NULL OR v_revoke_oid IS NULL THEN
    RAISE EXCEPTION 'Required legacy RPC missing';
  END IF;
  v_accept := pg_catalog.pg_get_functiondef(v_accept_oid);
  v_revoke := pg_catalog.pg_get_functiondef(v_revoke_oid);
  v_accept_hash := pg_catalog.md5(v_accept);
  v_revoke_hash := pg_catalog.md5(v_revoke);

  -- Both states must retain the verified security contract. No permission edits.
  FOR v_expected IN SELECT unnest(ARRAY[v_accept_oid,v_revoke_oid]) AS fn_oid LOOP
    SELECT p.oid, pg_catalog.pg_get_userbyid(p.proowner) AS owner,
           p.prosecdef, p.proconfig, p.proacl::text AS acl,
           p.provolatile, p.prokind, l.lanname
      INTO STRICT v_actual
      FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_language l ON l.oid=p.prolang
      WHERE p.oid=v_expected.fn_oid;
    IF v_actual.owner IS DISTINCT FROM 'postgres'
      OR v_actual.prosecdef IS DISTINCT FROM true
      OR v_actual.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp']
      OR v_actual.acl IS DISTINCT FROM '{postgres=X/postgres,service_role=X/postgres}'
      OR v_actual.provolatile IS DISTINCT FROM 'v'
      OR v_actual.prokind IS DISTINCT FROM 'f'
      OR v_actual.lanname IS DISTINCT FROM 'plpgsql'
      OR pg_catalog.has_function_privilege('public',v_actual.oid,'EXECUTE') IS DISTINCT FROM false
      OR pg_catalog.has_function_privilege('anon',v_actual.oid,'EXECUTE') IS DISTINCT FROM false
      OR pg_catalog.has_function_privilege('authenticated',v_actual.oid,'EXECUTE') IS DISTINCT FROM false
      OR pg_catalog.has_function_privilege('service_role',v_actual.oid,'EXECUTE') IS DISTINCT FROM true
      OR pg_catalog.has_function_privilege('service_role',v_actual.oid,'EXECUTE WITH GRANT OPTION') IS DISTINCT FROM false
      OR pg_catalog.has_function_privilege('postgres',v_actual.oid,'EXECUTE WITH GRANT OPTION') IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'Legacy RPC security contract mismatch: %', v_actual.oid;
    END IF;
  END LOOP;

  IF v_accept_hash = v_a_new AND v_revoke_hash = v_r_new THEN
    RAISE NOTICE 'Already synchronized: exact production definitions present; no DDL performed';
    RETURN;
  END IF;
  IF v_accept_hash IS DISTINCT FROM v_a_old OR v_revoke_hash IS DISTINCT FROM v_r_old THEN
    RAISE EXCEPTION 'Unexpected or mixed legacy RPC fingerprints; do not replay this migration';
  END IF;

  LOCK TABLE public.portal_invites, public.tenant_service_assignments, public.client_service_access IN SHARE MODE;
  SELECT count(*) INTO v_count FROM public.portal_invites;

  FOR v_stage IN 1..2 LOOP
    IF EXISTS (SELECT 1 FROM public.tenant_service_assignments)
      OR EXISTS (SELECT 1 FROM public.client_service_access)
      OR EXISTS (SELECT 1 FROM public.portal_invites WHERE service_type IS NOT NULL OR intended_portal_user_id IS NOT NULL)
      OR (SELECT count(*) FROM public.portal_invites) <> v_count THEN
      RAISE EXCEPTION 'Inactive foundation invariant failed';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_constraint c
      WHERE c.conrelid='public.portal_invites'::regclass
        AND c.conname='portal_invites_service_type_pre_activation_check'
        AND c.contype='c' AND c.convalidated
        AND pg_catalog.pg_get_constraintdef(c.oid,true)='CHECK (service_type IS NULL)'
    ) THEN RAISE EXCEPTION 'Pre-activation safeguard missing or changed'; END IF;

    -- Preserve the existing v2 dependency and adjacent legacy functions.
    -- OIDs are deliberately resolved per database, not copied from production.
    FOR v_expected IN SELECT * FROM (VALUES
      ('public.remove_client_workspace_membership_atomic(bigint,text)','7c04d531da4ac0c6884cc6623e86a192',false),
      ('public.grant_client_workspace_access_admin_atomic(bigint,text)','fc5652e766be31a3f381be7825c4b6fe',false),
      ('public.set_client_service_access_updated_at()','0f58482c6ecd6c88714cfc5e4e67e2b4',false),
      ('public.authorize_client_service_access_admin_v2(bigint,uuid,bigint,text,text,text,bigint)','4e1fe3469e42a336701659c190fc2832',true),
      ('public.issue_client_service_invite_admin_v2(bigint,uuid,bigint,text,text,text,text,text,timestamptz,bigint)','43a8f1868f52a9c61660708b7e10d2f8',true),
      ('public.accept_portal_invite_service_atomic_v2(text,bigint,uuid,text)','4b155a7e1198eff70c20441ec546b6ca',true),
      ('public.revoke_client_service_invite_admin_v2(bigint,uuid,uuid,bigint)','f28cab53e60ce95fa80fa4a00867ab79',true),
      ('public.compensate_client_service_invite_delivery_failure_v2(bigint,uuid,uuid,text,bigint,text)','402772d40076090b502f9347e627cce6',true)
    ) AS e(signature, expected_md5, body_only) LOOP
      SELECT CASE WHEN v_expected.body_only THEN pg_catalog.md5(p.prosrc)
                  ELSE pg_catalog.md5(pg_catalog.pg_get_functiondef(p.oid)) END AS actual_md5
      INTO v_actual FROM pg_catalog.pg_proc p
      WHERE p.oid=pg_catalog.to_regprocedure(v_expected.signature);
      IF NOT FOUND OR v_actual.actual_md5 IS DISTINCT FROM v_expected.expected_md5 THEN
        RAISE EXCEPTION 'Protected dependency missing or changed: %', v_expected.signature;
      END IF;
    END LOOP;

    IF v_stage = 1 THEN
      -- Re-read exact originals after acquiring table locks.
      v_accept := pg_catalog.pg_get_functiondef(v_accept_oid);
      v_revoke := pg_catalog.pg_get_functiondef(v_revoke_oid);
      IF pg_catalog.md5(v_accept) IS DISTINCT FROM v_a_old OR pg_catalog.md5(v_revoke) IS DISTINCT FROM v_r_old THEN
        RAISE EXCEPTION 'Legacy RPC changed during preflight';
      END IF;
      v_accept := pg_catalog.replace(v_accept,
$old$WHERE pi.invite_token = p_invite_token$old$,
$new$WHERE pi.invite_token = p_invite_token
    AND pi.invite_type = 'client'
    AND pi.service_type IS NULL
    AND pi.intended_portal_user_id IS NULL$new$);
      v_accept := pg_catalog.replace(v_accept,
$old$      AND pi.tenant_slug = v_invite.tenant_slug
      AND pi.revoked_at IS NOT NULL$old$,
$new$      AND pi.tenant_slug = v_invite.tenant_slug
      AND pi.invite_type = 'client'
      AND pi.service_type IS NULL
      AND pi.intended_portal_user_id IS NULL
      AND pi.revoked_at IS NOT NULL$new$);
      v_revoke := pg_catalog.replace(v_revoke,
$old$    AND tenant_slug = v_slug
    AND status = 'pending'$old$,
$new$    AND tenant_slug = v_slug
    AND invite_type = 'client'
    AND service_type IS NULL
    AND intended_portal_user_id IS NULL
    AND status = 'pending'$new$);
      IF pg_catalog.md5(v_accept) IS DISTINCT FROM v_a_new OR pg_catalog.md5(v_revoke) IS DISTINCT FROM v_r_new THEN
        RAISE EXCEPTION 'Generated corrected definition fingerprint mismatch';
      END IF;
      EXECUTE v_accept;
      EXECUTE v_revoke;
    ELSE
      IF pg_catalog.to_regprocedure('public.accept_portal_invite_atomic(text,bigint,text)')::oid IS DISTINCT FROM v_accept_oid
        OR pg_catalog.to_regprocedure('public.revoke_pending_portal_invites_except(text,text,text)')::oid IS DISTINCT FROM v_revoke_oid
        OR pg_catalog.md5(pg_catalog.pg_get_functiondef(v_accept_oid)) IS DISTINCT FROM v_a_new
        OR pg_catalog.md5(pg_catalog.pg_get_functiondef(v_revoke_oid)) IS DISTINCT FROM v_r_new THEN
        RAISE EXCEPTION 'Installed definition or OID mismatch';
      END IF;
      FOR v_expected IN SELECT unnest(ARRAY[v_accept_oid,v_revoke_oid]) AS fn_oid LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid=v_expected.fn_oid
            AND pg_catalog.pg_get_userbyid(p.proowner)='postgres'
            AND p.prosecdef AND p.proconfig=ARRAY['search_path=public, pg_temp']
            AND p.proacl::text='{postgres=X/postgres,service_role=X/postgres}')
          OR pg_catalog.has_function_privilege('public',v_expected.fn_oid,'EXECUTE') IS DISTINCT FROM false
          OR pg_catalog.has_function_privilege('anon',v_expected.fn_oid,'EXECUTE') IS DISTINCT FROM false
          OR pg_catalog.has_function_privilege('authenticated',v_expected.fn_oid,'EXECUTE') IS DISTINCT FROM false
          OR pg_catalog.has_function_privilege('service_role',v_expected.fn_oid,'EXECUTE') IS DISTINCT FROM true
          OR pg_catalog.has_function_privilege('service_role',v_expected.fn_oid,'EXECUTE WITH GRANT OPTION') IS DISTINCT FROM false
          OR pg_catalog.has_function_privilege('postgres',v_expected.fn_oid,'EXECUTE WITH GRANT OPTION') IS DISTINCT FROM true THEN
          RAISE EXCEPTION 'Post-install legacy security contract mismatch';
        END IF;
      END LOOP;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS: Legacy invitation scope isolation synchronized';
END;
$sync$;
COMMIT;
