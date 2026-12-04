-- Phase 1C.6C.2 and 1C.6C.3-R1: local migration history synchronization.
-- Run only after legacy_invitation_scope_isolation.sql, before lifecycle integration.
-- Both objects absent: install. Both present and exact: verify without changing them.
-- Mixed state or later lifecycle revisions: refuse. Not for production replay today.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
SET LOCAL row_security = off;
SET LOCAL check_function_bodies = on;
SET LOCAL search_path = public, pg_temp;

LOCK TABLE public.portal_invites, public.tenant_service_assignments,
    public.client_service_access IN SHARE MODE;

DO $sync$
DECLARE
    v_table oid;
    v_function oid;
    v_expected record;
    v_role name;
    v_priv text;
    v_column text;
    v_pattern constant text := '^(user:[1-9][0-9]{0,18}|tenant:[1-9][0-9]{0,18}|membership:[1-9][0-9]{0,18}:[1-9][0-9]{0,18}|assignment:[1-9][0-9]{0,18}:(monthly|tax)|access:[1-9][0-9]{0,18}:[1-9][0-9]{0,18}:(monthly|tax))$';
BEGIN
    IF current_user <> 'postgres' OR current_setting('server_version_num')::int < 170000 THEN
        RAISE EXCEPTION 'Expected postgres on PostgreSQL 17 or later';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = current_user AND rolbypassrls) THEN
        RAISE EXCEPTION 'Expected BYPASSRLS';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_constraint c
        WHERE c.conrelid = 'public.portal_invites'::regclass
          AND c.conname = 'portal_invites_service_type_pre_activation_check'
          AND c.contype = 'c' AND c.convalidated
          AND pg_catalog.pg_get_constraintdef(c.oid, true) = 'CHECK (service_type IS NULL)'
    ) THEN RAISE EXCEPTION 'Pre-activation safeguard mismatch'; END IF;
    IF EXISTS (SELECT 1 FROM public.client_service_access)
        OR EXISTS (SELECT 1 FROM public.tenant_service_assignments)
        OR EXISTS (SELECT 1 FROM public.portal_invites WHERE service_type IS NOT NULL OR intended_portal_user_id IS NOT NULL)
    THEN RAISE EXCEPTION 'Expected inactive service foundations'; END IF;

    FOR v_expected IN SELECT * FROM (VALUES
        ('public.accept_portal_invite_atomic(text,bigint,text)', '82a4369a2975eb56103dbf15e842f765', false),
        ('public.revoke_pending_portal_invites_except(text,text,text)', '14b00e8fdd33186130763da70646031f', false),
        ('public.remove_client_workspace_membership_atomic(bigint,text)', '7c04d531da4ac0c6884cc6623e86a192', false),
        ('public.grant_client_workspace_access_admin_atomic(bigint,text)', 'fc5652e766be31a3f381be7825c4b6fe', false),
        ('public.authorize_client_service_access_admin_v2(bigint,uuid,bigint,text,text,text,bigint)', '4e1fe3469e42a336701659c190fc2832', true),
        ('public.issue_client_service_invite_admin_v2(bigint,uuid,bigint,text,text,text,text,text,timestamptz,bigint)', '43a8f1868f52a9c61660708b7e10d2f8', true),
        ('public.accept_portal_invite_service_atomic_v2(text,bigint,uuid,text)', '4b155a7e1198eff70c20441ec546b6ca', true),
        ('public.revoke_client_service_invite_admin_v2(bigint,uuid,uuid,bigint)', 'f28cab53e60ce95fa80fa4a00867ab79', true),
        ('public.compensate_client_service_invite_delivery_failure_v2(bigint,uuid,uuid,text,bigint,text)', '402772d40076090b502f9347e627cce6', true),
        ('public.deactivate_staff_member(bigint,bigint)', '157616f104071d7dbbcbb2ed15e42bb5', false),
        ('public.reactivate_staff_member(bigint,bigint)', 'ebfd717eb9812ba434b7e3604f98cc30', false)
    ) e(signature, fingerprint, is_body) LOOP
        IF NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_proc p
            JOIN pg_catalog.pg_language l ON l.oid = p.prolang
            WHERE p.oid = pg_catalog.to_regprocedure(v_expected.signature)
              AND pg_catalog.pg_get_userbyid(p.proowner) = 'postgres'
              AND p.proacl::text = '{postgres=X/postgres,service_role=X/postgres}'
              AND p.prokind = 'f' AND p.provolatile = 'v' AND l.lanname = 'plpgsql'
              AND p.prosecdef = (NOT v_expected.is_body)
              AND p.proconfig = (CASE WHEN v_expected.is_body THEN ARRAY['search_path=pg_catalog, pg_temp'] ELSE ARRAY['search_path=public, pg_temp'] END)
              AND (CASE WHEN v_expected.is_body THEN pg_catalog.md5(p.prosrc) ELSE pg_catalog.md5(pg_catalog.pg_get_functiondef(p.oid)) END) = v_expected.fingerprint
        ) THEN RAISE EXCEPTION 'Protected RPC mismatch: %', v_expected.signature; END IF;
    END LOOP;

    v_table := pg_catalog.to_regclass('public.service_lifecycle_generations');
    v_function := pg_catalog.to_regprocedure('public.service_lifecycle_generations_atomic(text[],text[])');
    IF (v_table IS NULL) <> (v_function IS NULL) THEN
        RAISE EXCEPTION 'Mixed generation foundation state';
    END IF;
    IF v_table IS NULL THEN
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname='service_lifecycle_generations_atomic') THEN
            RAISE EXCEPTION 'Unexpected generation function overload';
        END IF;
        CREATE TABLE public.service_lifecycle_generations (
            generation_key text NOT NULL,
            generation bigint NOT NULL,
            CONSTRAINT service_lifecycle_generations_pkey PRIMARY KEY (generation_key),
            CONSTRAINT chk_slg_generation_positive CHECK (generation >= 1),
            CONSTRAINT chk_slg_generation_key CHECK (generation_key ~ '^(user:[1-9][0-9]{0,18}|tenant:[1-9][0-9]{0,18}|membership:[1-9][0-9]{0,18}:[1-9][0-9]{0,18}|assignment:[1-9][0-9]{0,18}:(monthly|tax)|access:[1-9][0-9]{0,18}:[1-9][0-9]{0,18}:(monthly|tax))$')
        );
        COMMENT ON TABLE public.service_lifecycle_generations IS 'Durable lifecycle generation counters for service-aware authorization. Missing keys represent generation zero. Existing keys must never be deleted or reset through normal application operations.';
        COMMENT ON COLUMN public.service_lifecycle_generations.generation_key IS 'Canonical scope key derived from immutable portal user and tenant IDs, and explicit service type where applicable.';
        COMMENT ON COLUMN public.service_lifecycle_generations.generation IS 'Positive monotonic generation counter. Future lifecycle operations must increment it atomically and refuse overflow.';
        ALTER TABLE public.service_lifecycle_generations ENABLE ROW LEVEL SECURITY;
        ALTER TABLE public.service_lifecycle_generations FORCE ROW LEVEL SECURITY;
        REVOKE ALL PRIVILEGES ON TABLE public.service_lifecycle_generations FROM PUBLIC, anon, authenticated, service_role;
        EXECUTE $ddl$CREATE FUNCTION public.service_lifecycle_generations_atomic(p_keys text[], p_advance_keys text[])
RETURNS TABLE(generation_key text, generation bigint)
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path TO pg_catalog, pg_temp
AS $function$
#variable_conflict error
DECLARE
    v_key text;
    v_part text;
    v_affected bigint;

    v_max_generation constant bigint :=
        9223372036854775807;

    v_key_pattern constant text :=
        '^(user:[1-9][0-9]{0,18}|tenant:[1-9][0-9]{0,18}|membership:[1-9][0-9]{0,18}:[1-9][0-9]{0,18}|assignment:[1-9][0-9]{0,18}:(monthly|tax)|access:[1-9][0-9]{0,18}:[1-9][0-9]{0,18}:(monthly|tax))$';

BEGIN

    -- Owner-only internal operation.

    IF current_user <> 'postgres' THEN
        RAISE EXCEPTION
            'lifecycle_generation_not_authorized';
    END IF;

    -- Require READ COMMITTED transaction isolation.

    IF current_setting('transaction_isolation')
        <> 'read committed' THEN
        RAISE EXCEPTION
            'lifecycle_generation_requires_read_committed';
    END IF;

    -- Validate the requested key sets.

    IF p_keys IS NULL
       OR p_advance_keys IS NULL THEN
        RAISE EXCEPTION
            'lifecycle_generation_null_key_set';
    END IF;

    IF pg_catalog.cardinality(p_keys) < 1
       OR pg_catalog.cardinality(p_keys) > 256
       OR pg_catalog.cardinality(p_advance_keys) > 256
    THEN
        RAISE EXCEPTION
            'lifecycle_generation_invalid_key_count';
    END IF;

    IF pg_catalog.array_ndims(p_keys)
        IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION
            'lifecycle_generation_invalid_key_dimensions';
    END IF;

    IF pg_catalog.cardinality(p_advance_keys) > 0 THEN
        IF pg_catalog.array_ndims(p_advance_keys)
            IS DISTINCT FROM 1 THEN
            RAISE EXCEPTION
                'lifecycle_generation_invalid_advance_dimensions';
        END IF;
    END IF;

    -- Validate canonical key formats and BIGINT ranges.

    FOREACH v_key IN ARRAY p_keys LOOP

        IF v_key IS NULL THEN
            RAISE EXCEPTION
                'lifecycle_generation_null_key';
        END IF;

        IF (v_key COLLATE "C") !~ v_key_pattern THEN
            RAISE EXCEPTION
                'lifecycle_generation_invalid_key';
        END IF;

        FOREACH v_part IN ARRAY
            pg_catalog.string_to_array(v_key, ':')
        LOOP
            IF v_part ~ '^[0-9]+$' THEN
                IF v_part::numeric >
                    v_max_generation::numeric THEN
                    RAISE EXCEPTION
                        'lifecycle_generation_identifier_overflow';
                END IF;
            END IF;
        END LOOP;

    END LOOP;

    -- Prevent duplicate keys and double advancement.

    IF (
        SELECT COUNT(DISTINCT k.key)
        FROM pg_catalog.unnest(p_keys) AS k(key)
    ) <> pg_catalog.cardinality(p_keys) THEN
        RAISE EXCEPTION
            'lifecycle_generation_duplicate_keys';
    END IF;

    IF (
        SELECT COUNT(DISTINCT k.key)
        FROM pg_catalog.unnest(p_advance_keys) AS k(key)
    ) <> pg_catalog.cardinality(p_advance_keys) THEN
        RAISE EXCEPTION
            'lifecycle_generation_duplicate_advance_keys';
    END IF;

    -- Advancement must be an explicit requested subset.

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.unnest(p_advance_keys) AS a(key)
        WHERE a.key IS NULL
           OR NOT EXISTS (
               SELECT 1
               FROM pg_catalog.unnest(p_keys) AS k(key)
               WHERE k.key = a.key
           )
    ) THEN
        RAISE EXCEPTION
            'lifecycle_generation_invalid_advance_subset';
    END IF;

    -- Dedicated transaction-level lifecycle lock.

    PERFORM pg_catalog.pg_advisory_xact_lock(
        1936484145,
        1
    );

    -- Refuse overflow before modifying any generation.

    IF EXISTS (
        SELECT 1
        FROM public.service_lifecycle_generations slg
        WHERE slg.generation_key = ANY(p_advance_keys)
          AND slg.generation >= v_max_generation
    ) THEN
        RAISE EXCEPTION
            'lifecycle_generation_overflow';
    END IF;

    -- Empty advance set means snapshot reading only.

    IF pg_catalog.cardinality(p_advance_keys) > 0 THEN

        INSERT INTO public.service_lifecycle_generations
            AS slg (
                generation_key,
                generation
            )
        SELECT
            a.key,
            1::bigint
        FROM pg_catalog.unnest(p_advance_keys) AS a(key)

        ON CONFLICT ON CONSTRAINT
            service_lifecycle_generations_pkey

        DO UPDATE SET
            generation = slg.generation + 1;

        GET DIAGNOSTICS
            v_affected = ROW_COUNT;

        IF v_affected IS DISTINCT FROM
            pg_catalog.cardinality(p_advance_keys)::bigint
        THEN
            RAISE EXCEPTION
                'lifecycle_generation_advancement_failed';
        END IF;

    END IF;

    -- Missing generation keys return zero.

    RETURN QUERY
    SELECT
        k.key,
        COALESCE(slg.generation, 0::bigint)
    FROM pg_catalog.unnest(p_keys) AS k(key)
    LEFT JOIN public.service_lifecycle_generations slg
      ON slg.generation_key = k.key
    ORDER BY k.key COLLATE "C";

END;
$function$;$ddl$;
        COMMENT ON FUNCTION public.service_lifecycle_generations_atomic(text[],text[]) IS 'Owner-only lifecycle primitive. Acquires the dedicated transaction advisory lock, reads canonical generation keys, and optionally advances an explicit subset. Missing keys represent zero. Must be composed within the same transaction as authorized lifecycle operations.';
        REVOKE ALL PRIVILEGES ON FUNCTION public.service_lifecycle_generations_atomic(text[],text[]) FROM PUBLIC, anon, authenticated, service_role;
    END IF;
    LOCK TABLE public.service_lifecycle_generations IN SHARE MODE;
    v_table := 'public.service_lifecycle_generations'::regclass;
    v_function := 'public.service_lifecycle_generations_atomic(text[],text[])'::regprocedure;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c WHERE c.oid=v_table AND c.relkind='r' AND c.relrowsecurity AND c.relforcerowsecurity AND pg_catalog.pg_get_userbyid(c.relowner)='postgres' AND c.relacl::text='{postgres=arwdDxtm/postgres}') THEN
        RAISE EXCEPTION 'Generation table metadata mismatch';
    END IF;
    IF (SELECT count(*) FROM pg_catalog.pg_attribute a WHERE a.attrelid=v_table AND a.attnum>0 AND NOT a.attisdropped) <> 2
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid=v_table AND a.attnum=1 AND a.attname='generation_key' AND a.atttypid='text'::regtype AND a.attnotnull AND NOT a.atthasdef AND a.attidentity='' AND a.attgenerated='' AND NOT a.attisdropped)
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid=v_table AND a.attnum=2 AND a.attname='generation' AND a.atttypid='bigint'::regtype AND a.attnotnull AND NOT a.atthasdef AND a.attidentity='' AND a.attgenerated='' AND NOT a.attisdropped) THEN
        RAISE EXCEPTION 'Generation columns mismatch';
    END IF;
    IF (SELECT count(*) FROM pg_catalog.pg_constraint c WHERE c.conrelid=v_table) <> 3
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint c WHERE c.conrelid=v_table AND c.conname='service_lifecycle_generations_pkey' AND c.contype='p' AND c.convalidated AND NOT c.condeferrable AND pg_catalog.pg_get_constraintdef(c.oid,true)='PRIMARY KEY (generation_key)')
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint c WHERE c.conrelid=v_table AND c.conname='chk_slg_generation_positive' AND c.contype='c' AND c.convalidated AND pg_catalog.pg_get_constraintdef(c.oid,true)='CHECK (generation >= 1)')
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint c WHERE c.conrelid=v_table AND c.conname='chk_slg_generation_key' AND c.contype='c' AND c.convalidated AND pg_catalog.pg_get_constraintdef(c.oid,true)='CHECK (generation_key ~ ' || pg_catalog.quote_literal(v_pattern) || '::text)') THEN
        RAISE EXCEPTION 'Generation constraints mismatch';
    END IF;
    IF (SELECT count(*) FROM pg_catalog.pg_index i WHERE i.indrelid=v_table) <> 1
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i WHERE i.indrelid=v_table AND i.indisprimary AND i.indisunique AND i.indisvalid AND i.indisready)
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_policy WHERE polrelid=v_table)
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid=v_table)
       OR EXISTS (SELECT 1 FROM public.service_lifecycle_generations) THEN
        RAISE EXCEPTION 'Unexpected generation index, policy, trigger or data';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_language l ON l.oid=p.prolang WHERE p.oid=v_function AND pg_catalog.md5(p.prosrc)='f604cb98b6aab2901c15df5be7e97988' AND pg_catalog.md5(pg_catalog.pg_get_functiondef(p.oid))='43b192228111196d7bb3660b1818cb77' AND pg_catalog.pg_get_userbyid(p.proowner)='postgres' AND p.proacl::text='{postgres=X/postgres}' AND NOT p.prosecdef AND p.provolatile='v' AND p.prokind='f' AND p.proretset AND l.lanname='plpgsql' AND p.proconfig=ARRAY['search_path=pg_catalog, pg_temp'] AND pg_catalog.pg_get_function_identity_arguments(p.oid)='p_keys text[], p_advance_keys text[]' AND pg_catalog.pg_get_function_result(p.oid)='TABLE(generation_key text, generation bigint)') THEN
        RAISE EXCEPTION 'Generation function fingerprint or metadata mismatch';
    END IF;
    IF (SELECT count(*) FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname='service_lifecycle_generations_atomic') <> 1 THEN
        RAISE EXCEPTION 'Unexpected generation function overload';
    END IF;
    FOREACH v_role IN ARRAY ARRAY['public','anon','authenticated','service_role']::name[] LOOP
        IF pg_catalog.has_function_privilege(v_role,v_function,'EXECUTE') OR pg_catalog.has_function_privilege(v_role,v_function,'EXECUTE WITH GRANT OPTION') THEN RAISE EXCEPTION 'Unexpected generation execute privilege: %',v_role; END IF;
        FOREACH v_priv IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN'] LOOP
            IF pg_catalog.has_table_privilege(v_role,v_table,v_priv) OR pg_catalog.has_table_privilege(v_role,v_table,v_priv || ' WITH GRANT OPTION') THEN RAISE EXCEPTION 'Unexpected generation table privilege: % %',v_role,v_priv; END IF;
        END LOOP;
        FOREACH v_column IN ARRAY ARRAY['generation_key','generation'] LOOP
            FOREACH v_priv IN ARRAY ARRAY['SELECT','INSERT','UPDATE','REFERENCES'] LOOP
                IF pg_catalog.has_column_privilege(v_role,v_table,v_column,v_priv) OR pg_catalog.has_column_privilege(v_role,v_table,v_column,v_priv || ' WITH GRANT OPTION') THEN RAISE EXCEPTION 'Unexpected generation column privilege: % % %',v_role,v_column,v_priv; END IF;
            END LOOP;
        END LOOP;
    END LOOP;
    IF NOT pg_catalog.has_function_privilege('postgres',v_function,'EXECUTE WITH GRANT OPTION') THEN RAISE EXCEPTION 'Missing owner privilege'; END IF;
    RAISE NOTICE 'PASS: lifecycle generation foundation and exact private function synchronized';
END;
$sync$;
COMMIT;
