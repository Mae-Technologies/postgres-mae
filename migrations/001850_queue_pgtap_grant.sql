-- queue is not a member of app_user, so mae._block_disallowed_grants rejects
-- the GRANT pgTAP's plan() runs on its temp bookkeeping tables. GRANT has an
-- empty object identity, including at ddl_command_end. Allow only the script
-- plan() executes. GRANT on application tables stays denied.

CREATE OR REPLACE FUNCTION mae._block_disallowed_grants ()
    RETURNS event_trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_user text := CURRENT_USER;
    invoker_role text := SESSION_USER;
    ctx text;
    sql_text text;
    norm text;
    -- pgTAP 1.3.4 plan() body. Whitespace is collapsed before compare.
    pgtap_plan text := $plan$
            CREATE TEMP SEQUENCE __tcache___id_seq;
            CREATE TEMP TABLE __tcache__ (
                id    INTEGER NOT NULL DEFAULT nextval('__tcache___id_seq'),
                label TEXT    NOT NULL,
                value INTEGER NOT NULL,
                note  TEXT    NOT NULL DEFAULT ''
            );
            CREATE UNIQUE INDEX __tcache___key ON __tcache__(id);
            GRANT ALL ON TABLE __tcache__ TO PUBLIC;
            GRANT ALL ON TABLE __tcache___id_seq TO PUBLIC;

            CREATE TEMP SEQUENCE __tresults___numb_seq;
            GRANT ALL ON TABLE __tresults___numb_seq TO PUBLIC;
        $plan$;
BEGIN
    IF v_user IN ('app_owner', 'postgres') THEN
        RETURN;
    END IF;

    -- Allow PGTap tests DDL for all role memberships (robust: uses object identity)
    IF pg_has_role(invoker_role, 'app_migrator', 'member') OR pg_has_role(invoker_role, 'app_user', 'member') OR pg_has_role(invoker_role, 'table_creator', 'member') AND EXISTS (
        SELECT
            1
        FROM
            pg_event_trigger_ddl_commands () c
        WHERE
        c.object_identity LIKE '__tresults___' OR c.object_identity LIKE '__tcache___') THEN
        RETURN;
    END IF;

    IF TG_TAG = 'GRANT' THEN
        GET DIAGNOSTICS ctx = PG_CONTEXT;
        sql_text := substring(
            ctx
            FROM 'SQL statement "([^"]*)"[[:space:]]+PL/pgSQL function plan\(integer\) line [0-9]+ at EXECUTE'
        );
        IF sql_text IS NOT NULL THEN
            norm := btrim(lower(regexp_replace(sql_text, '\s+', ' ', 'g')));
            IF norm = btrim(lower(regexp_replace(pgtap_plan, '\s+', ' ', 'g'))) THEN
                RETURN;
            END IF;
        END IF;
    END IF;

    IF TG_TAG IN ('GRANT', 'REVOKE', 'ALTER DEFAULT PRIVILEGES') THEN
        RAISE EXCEPTION 'Privilege changes ("%") not allowed for role "%".app', TG_TAG, v_user;
    END IF;
END;
$$;
