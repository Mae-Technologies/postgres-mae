-- add_exclusions_from_spec keeps an exclusion when its predicate already names
-- posting_status. A migrator that must replace that predicate drops it first.
-- Missing exclusions are left alone. A primary key or a unique constraint is
-- not an exclusion, so this function does not drop it.

CREATE FUNCTION app.drop_exclusion_if_exists (
    p_table_name text,
    p_constraint_name text
)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, test, app, mae
    AS $$
DECLARE
    v_schema name;
    v_table name;
    v_regclass regclass;
BEGIN
    IF NOT pg_has_role(SESSION_USER, 'table_creator', 'member')
       AND NOT pg_has_role(SESSION_USER, 'app_migrator', 'member')
       AND SESSION_USER NOT IN ('app_owner', 'postgres') THEN
        RAISE EXCEPTION 'drop_exclusion_if_exists may only be invoked by app_migrator or table_creator (or app_owner). session_user=%', SESSION_USER;
    END IF;

    IF p_constraint_name IS NULL OR p_constraint_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid exclusion name: %', p_constraint_name;
    END IF;

    SELECT o_schema, o_table
    INTO v_schema, v_table
    FROM app.parse_validate_table_name(p_table_name, TRUE);

    v_regclass := format('%I.%I', v_schema, v_table)::regclass;

    IF EXISTS (
        SELECT 1
        FROM pg_constraint c
        WHERE c.conrelid = v_regclass
          AND c.conname = p_constraint_name
          AND c.contype = 'x'
    ) THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', v_regclass::text, p_constraint_name);
    END IF;
END;
$$;

ALTER FUNCTION app.drop_exclusion_if_exists (text, text) OWNER TO app_owner;

REVOKE ALL ON FUNCTION app.drop_exclusion_if_exists (text, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION app.drop_exclusion_if_exists (text, text) TO app_owner;

GRANT EXECUTE ON FUNCTION app.drop_exclusion_if_exists (text, text) TO app_migrator;

GRANT EXECUTE ON FUNCTION app.drop_exclusion_if_exists (text, text) TO table_creator;
