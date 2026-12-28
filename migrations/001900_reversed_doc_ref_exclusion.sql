-- Active doc_ref exclusions ignore status = deleted and posting_status = reversed.
-- Service specs only mention deleted. The helper adds the reversed predicate when
-- the table has posting_status. Paystub, invoice, and purchase are rewritten
-- here when they already exist; otherwise add_column_from_spec rewrites them
-- once posting_status is added. Image boot does not require those tables.

CREATE OR REPLACE FUNCTION app.exclusion_predicate (
    p_where text,
    p_table regclass,
    p_columns text[]
)
    RETURNS text
    LANGUAGE plpgsql
    STABLE
    AS $$
BEGIN
    IF p_where IS NULL THEN
        RETURN NULL;
    END IF;

    IF p_where ~* '\mposting_status\M' THEN
        RETURN p_where;
    END IF;

    IF p_columns IS NULL OR NOT ('doc_ref' = ANY (p_columns)) THEN
        RETURN p_where;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute a
        WHERE a.attrelid = p_table
          AND a.attname = 'posting_status'
          AND a.attnum > 0
          AND NOT a.attisdropped
    ) THEN
        RETURN p_where;
    END IF;

    RETURN '(' || p_where || ') AND posting_status IS DISTINCT FROM ''reversed''';
END;
$$;

ALTER FUNCTION app.exclusion_predicate (text, regclass, text[]) OWNER TO app_owner;

REVOKE ALL ON FUNCTION app.exclusion_predicate (text, regclass, text[]) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION app.exclusion_predicate (text, regclass, text[]) TO app_owner;

GRANT EXECUTE ON FUNCTION app.exclusion_predicate (text, regclass, text[]) TO app_migrator;

GRANT EXECUTE ON FUNCTION app.exclusion_predicate (text, regclass, text[]) TO table_creator;

CREATE OR REPLACE FUNCTION app.refresh_doc_ref_exclusions (p_table_name text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, test, app, mae
    AS $$
DECLARE
    v_schema name;
    v_table name;
    v_regclass regclass;
    con_name name;
    def text;
    new_def text;
BEGIN
    IF to_regclass(p_table_name) IS NULL THEN
        RETURN;
    END IF;

    SELECT o_schema, o_table
    INTO v_schema, v_table
    FROM app.parse_validate_table_name(p_table_name);

    v_regclass := format('%I.%I', v_schema, v_table)::regclass;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute a
        WHERE a.attrelid = v_regclass
          AND a.attname = 'posting_status'
          AND a.attnum > 0
          AND NOT a.attisdropped
    ) THEN
        RETURN;
    END IF;

    FOR con_name, def IN
        SELECT c.conname, pg_get_constraintdef(c.oid)
        FROM pg_constraint c
        WHERE c.conrelid = v_regclass
          AND c.contype = 'x'
          AND pg_get_constraintdef(c.oid) ~* '\mdoc_ref\M'
          AND pg_get_constraintdef(c.oid) !~* '\mposting_status\M'
    LOOP
        IF def ~* '\mWHERE\M' THEN
            new_def := regexp_replace(
                def,
                '\)\s*$',
                ' AND posting_status IS DISTINCT FROM ''reversed'')'
            );
            IF new_def = def THEN
                RAISE EXCEPTION 'could not extend doc_ref exclusion % on %', con_name, p_table_name;
            END IF;
        ELSE
            new_def := def || ' WHERE (posting_status IS DISTINCT FROM ''reversed'')';
        END IF;

        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', v_regclass, con_name);
        EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s', v_regclass, con_name, new_def);
    END LOOP;
END;
$$;

ALTER FUNCTION app.refresh_doc_ref_exclusions (text) OWNER TO app_owner;

REVOKE ALL ON FUNCTION app.refresh_doc_ref_exclusions (text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION app.refresh_doc_ref_exclusions (text) TO app_owner;

GRANT EXECUTE ON FUNCTION app.refresh_doc_ref_exclusions (text) TO app_migrator;

GRANT EXECUTE ON FUNCTION app.refresh_doc_ref_exclusions (text) TO table_creator;

CREATE OR REPLACE FUNCTION app.add_exclusions_from_spec (
    p_table_name text,
    p_exclusions jsonb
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
    table_columns text[];

    ex jsonb;
    ex_name text;
    ex_using text;
    ex_elements jsonb;
    ex_elem jsonb;
    ex_column text;
    ex_op_class text;
    ex_with text;
    ex_where text;
    caller_where text;
    ex_columns text[];
    existing_def text;
    ex_sql text;
    ex_elem_sql text;
    ex_sep text;
BEGIN
    IF NOT pg_has_role(SESSION_USER, 'table_creator', 'member')
       AND NOT pg_has_role(SESSION_USER, 'app_migrator', 'member')
       AND SESSION_USER NOT IN ('app_owner', 'postgres') THEN
        RAISE EXCEPTION 'add_exclusions_from_spec may only be invoked by app_migrator or table_creator (or app_owner). session_user=%', SESSION_USER;
    END IF;

    IF p_exclusions IS NULL OR jsonb_typeof(p_exclusions) <> 'array' THEN
        RAISE EXCEPTION 'p_exclusions must be a JSON array';
    END IF;

    SELECT o_schema, o_table
    INTO v_schema, v_table
    FROM app.parse_validate_table_name(p_table_name, TRUE);

    v_regclass := format('%I.%I', v_schema, v_table)::regclass;

    SELECT COALESCE(array_agg(a.attname::text ORDER BY a.attname), ARRAY[]::text[])
    INTO table_columns
    FROM pg_attribute a
    WHERE a.attrelid = v_regclass
      AND a.attnum > 0
      AND NOT a.attisdropped;

    FOR ex IN
    SELECT value
    FROM jsonb_array_elements(p_exclusions) AS t (value)
    LOOP
        IF jsonb_typeof(ex) <> 'object' THEN
            RAISE EXCEPTION 'each item in p_exclusions must be an object';
        END IF;

        ex_name := ex ->> 'name';
        ex_using := ex ->> 'using';
        ex_elements := ex -> 'elements';
        ex_where := ex ->> 'where';

        IF ex_name IS NULL OR ex_using IS NULL OR ex_elements IS NULL THEN
            RAISE EXCEPTION 'each exclusion requires "name", "using", and "elements"';
        END IF;

        IF ex_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
            RAISE EXCEPTION 'invalid exclusion name: %', ex_name;
        END IF;

        IF upper(ex_using) NOT IN ('GIST', 'SPGIST') THEN
            RAISE EXCEPTION 'invalid exclusion using method: %', ex_using;
        END IF;

        IF jsonb_typeof(ex_elements) <> 'array' OR jsonb_array_length(ex_elements) = 0 THEN
            RAISE EXCEPTION 'exclusion elements must be a non-empty array';
        END IF;

        ex_elem_sql := '';
        ex_sep := '';
        ex_columns := ARRAY[]::text[];

        FOR ex_elem IN
        SELECT value
        FROM jsonb_array_elements(ex_elements) AS t2 (value)
        LOOP
            IF jsonb_typeof(ex_elem) <> 'object' THEN
                RAISE EXCEPTION 'each exclusion element must be an object';
            END IF;

            ex_column := ex_elem ->> 'column';
            ex_op_class := ex_elem ->> 'op_class';
            ex_with := ex_elem ->> 'with';

            IF ex_column IS NULL OR ex_op_class IS NULL OR ex_with IS NULL THEN
                RAISE EXCEPTION 'each exclusion element requires "column", "op_class", and "with"';
            END IF;

            IF NOT ex_column = ANY(table_columns) THEN
                RAISE EXCEPTION 'exclusion column not found in table: %', ex_column;
            END IF;

            IF ex_op_class NOT IN (
                'int4_ops', 'range_ops', 'text_ops', 'bool_ops',
                'gist_int4_ops', 'gist_text_ops'
            ) THEN
                RAISE EXCEPTION 'invalid exclusion op_class: %', ex_op_class;
            END IF;

            IF ex_with NOT IN ('=','&&','<<','>>','-|-') THEN
                RAISE EXCEPTION 'invalid exclusion operator: %', ex_with;
            END IF;

            ex_columns := ex_columns || ex_column;
            ex_elem_sql := ex_elem_sql || ex_sep || format('%I %s WITH %s', ex_column, ex_op_class, ex_with);
            ex_sep := ', ';
        END LOOP;

        caller_where := ex_where;
        IF caller_where IS NOT NULL THEN
            IF caller_where !~ '^[a-zA-Z0-9_\. ''()<>!=]*$' THEN
                RAISE EXCEPTION 'invalid characters in exclusion WHERE predicate';
            END IF;
        END IF;

        ex_where := app.exclusion_predicate(caller_where, v_regclass, ex_columns);

        existing_def := NULL;
        SELECT pg_get_constraintdef(c.oid)
        INTO existing_def
        FROM pg_constraint c
        WHERE c.conrelid = v_regclass
          AND c.conname = ex_name;

        IF existing_def IS NOT NULL THEN
            IF ex_where IS NOT DISTINCT FROM caller_where
               OR existing_def ~* '\mposting_status\M' THEN
                CONTINUE;
            END IF;
            EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', v_regclass, ex_name);
        END IF;

        ex_sql := format(
            'ALTER TABLE %s ADD CONSTRAINT %I EXCLUDE USING %s (%s',
            v_regclass::text,
            ex_name,
            upper(ex_using),
            ex_elem_sql
        );

        IF ex_where IS NOT NULL THEN
            ex_sql := ex_sql || format(') WHERE (%s)', ex_where);
        ELSE
            ex_sql := ex_sql || ')';
        END IF;

        EXECUTE ex_sql;
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION app.create_table_from_spec (
    p_spec jsonb,
    root_schema boolean DEFAULT false
)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, test, app, mae
    AS $$
DECLARE
    v_schema name;
    v_table name;
    v_regclass_str text;
    v_regclass regclass;

    v_cols jsonb;
    v_exclusions jsonb;

    -- DDL assembly
    v_sql text;

    -- Per-column fields
    c jsonb;
    c_name text;
    c_type_text text;
    c_type regtype;
    c_nullable boolean;
    c_unique boolean;
    c_has_default boolean;
    c_default jsonb;
    v_kind text;

    -- Rendered extra column definitions
    col_defs text := '';
    sep text := '';

    -- Exclusion constraint assembly

    -- Columns from spec, used to auto-apply ACL.
    insertable_extras text[] := ARRAY[]::text[];
    updatable_extras text[] := ARRAY[]::text[];
BEGIN
    -- Allow any LOGIN role that is a member of table_creator or app_migrator.
    IF NOT pg_has_role(SESSION_USER, 'table_creator', 'member') 
       AND NOT pg_has_role(SESSION_USER, 'app_migrator', 'member') 
       AND SESSION_USER NOT IN ('app_owner', 'postgres') THEN
        RAISE EXCEPTION 'create_table_from_spec may only be invoked by app_migrator or table_creator (or app_owner). session_user=%', SESSION_USER;
    END IF;

    ---------------------------------------------------------------------------
    -- 1) Validate presence and type of required keys
    ---------------------------------------------------------------------------
    IF p_spec IS NULL THEN
        RAISE EXCEPTION 'spec must not be null';
    END IF;

    -- QUALIFYING SCHEMA <-> TABLE
    SELECT o_schema, o_table 
    INTO v_schema, v_table
    FROM app.parse_validate_table_name (p_spec ->> 'table_name', FALSE);

    v_regclass_str := format('%I.%I', v_schema, v_table)::text;

    v_cols := p_spec -> 'columns';
    IF v_cols IS NULL OR jsonb_typeof(v_cols) <> 'array' THEN
        RAISE EXCEPTION 'spec.columns must be an array';
    END IF;

    ---------------------------------------------------------------------------
    -- 2) Build safe column definitions from JSON spec
    ---------------------------------------------------------------------------
    FOR c IN SELECT value FROM jsonb_array_elements(v_cols) AS t (value)
    LOOP
        -- ... (validation and column building logic unchanged) ...

        c_name := c ->> 'name';
        c_type_text := c ->> 'type';

        IF c_name IS NULL OR c_type_text IS NULL THEN
            RAISE EXCEPTION 'each column requires "name" and "type"';
        END IF;

        IF c_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
            RAISE EXCEPTION 'invalid column name: %', c_name;
        END IF;

        c_type := to_regtype(c_type_text);
        IF c_type IS NULL THEN
            RAISE EXCEPTION 'unknown or invalid type: %', c_type_text;
        END IF;

        c_nullable := COALESCE((c ->> 'nullable')::boolean, TRUE);
        c_unique := COALESCE((c ->> 'unique')::boolean, FALSE);
        c_has_default := c ? 'default';

        IF c_has_default THEN
            c_default := c -> 'default';
            v_kind := jsonb_typeof(c_default);
            IF v_kind NOT IN ('string', 'number', 'boolean', 'null') THEN
                RAISE EXCEPTION 'default for column % must be a JSON scalar', c_name;
            END IF;
        END IF;

        -- Track spec columns for ACL auto-application
        insertable_extras := insertable_extras || c_name;
        updatable_extras := updatable_extras || c_name;

        -- Emit column definition
        col_defs := col_defs || sep || format('%I %s', c_name, c_type::text);
        IF NOT c_nullable THEN
            col_defs := col_defs || ' NOT NULL';
        END IF;
        IF c_has_default THEN
            IF jsonb_typeof(c_default) = 'null' THEN
                col_defs := col_defs || ' DEFAULT NULL';
            ELSIF jsonb_typeof(c_default) = 'string' THEN
                col_defs := col_defs || format(' DEFAULT %s', quote_literal(c_default #>> '{}'));
            ELSE
                col_defs := col_defs || format(' DEFAULT %s', quote_literal(c_default::text));
            END IF;
        END IF;
        IF c_unique THEN
            col_defs := col_defs || ' UNIQUE';
        END IF;

        sep := ', ';
    END LOOP;

    ---------------------------------------------------------------------------
    -- 3) Create the table — conditionally include sys_client
    ---------------------------------------------------------------------------
    v_sql := format($fmt$
        CREATE TABLE IF NOT EXISTS %I.%I (
            id integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
            %s
            status app.status NOT NULL,
            %s
            comment text,
            tags jsonb NOT NULL DEFAULT '{}'::jsonb,
            sys_detail jsonb NOT NULL DEFAULT '{}'::jsonb,
            created_by int NOT NULL,
            updated_by int NOT NULL,
            created_at timestamptz NOT NULL DEFAULT now(),
            updated_at timestamptz NOT NULL DEFAULT now()
        );
    $fmt$,
        v_schema,
        v_table,
        CASE WHEN NOT root_schema 
             THEN 'sys_client int NOT NULL, ' 
             ELSE '' 
        END,
        CASE WHEN length(col_defs) > 0 THEN col_defs || ', ' ELSE '' END
    );

    EXECUTE v_sql;

    ---------------------------------------------------------------------------
    -- Re-resolve regclass after creation
    ---------------------------------------------------------------------------
    SELECT o_schema, o_table 
    INTO v_schema, v_table
    FROM app.parse_validate_table_name (p_spec ->> 'table_name');

    v_regclass := format('%I.%I', v_schema, v_table)::regclass;

    ---------------------------------------------------------------------------
    -- 3.1) Optional EXCLUSION constraints from spec.exclusions.
    -- add_exclusions_from_spec treats posting_status = reversed as not an
    -- active doc_ref when the exclusion elements include doc_ref.
    ---------------------------------------------------------------------------
    v_exclusions := p_spec -> 'exclusions';
    IF v_exclusions IS NOT NULL THEN
        PERFORM app.add_exclusions_from_spec(
            format('%I.%I', v_schema, v_table),
            v_exclusions
        );
    END IF;

    ---------------------------------------------------------------------------
    -- 4) Attach audit trigger
    ---------------------------------------------------------------------------
    EXECUTE format($fmt$ 
        DO $do$
        BEGIN
            IF NOT EXISTS (
                SELECT 1 FROM pg_trigger 
                WHERE tgname = %L AND tgrelid = %L::regclass
            ) THEN
                CREATE TRIGGER %I
                    BEFORE INSERT OR UPDATE ON %I
                    FOR EACH ROW
                    EXECUTE FUNCTION mae._audit_enforce_timestamps_and_immutables();
            END IF;
        END $do$;
    $fmt$,
        v_regclass || '_audit_biu_trg',
        v_regclass,
        v_regclass || '_audit_biu_trg',
        v_regclass
    );

    ---------------------------------------------------------------------------
    -- 4.1) Immutable columns + ACLs (unchanged)
    ---------------------------------------------------------------------------
    DECLARE 
        immutable_cols text[] := ARRAY[]::text[];
    BEGIN
        SELECT COALESCE(array_agg(diff.col_name ORDER BY diff.col_name), ARRAY[]::text[]) 
        INTO immutable_cols
        FROM (
            SELECT DISTINCT ins.col_name 
            FROM unnest(COALESCE(insertable_extras, ARRAY[]::text[])) AS ins (col_name)
            EXCEPT
            SELECT DISTINCT upd.col_name 
            FROM unnest(COALESCE(updatable_extras, ARRAY[]::text[])) AS upd (col_name)
        ) AS diff (col_name);

        PERFORM app.upsert_table_column_policy(
            format('%I.%I', v_schema, v_table), 
            immutable_cols
        );

        IF array_length(immutable_cols, 1) IS NOT NULL THEN
            EXECUTE format($fmt$ 
                DO $do$
                BEGIN
                    IF NOT EXISTS (
                        SELECT 1 FROM pg_trigger 
                        WHERE tgname = %L AND tgrelid = %L::regclass
                    ) THEN
                        CREATE TRIGGER %I
                            BEFORE UPDATE ON %I
                            FOR EACH ROW
                            EXECUTE FUNCTION mae._enforce_immutable_columns();
                    END IF;
                END $do$;
            $fmt$,
                v_regclass || '_immutable_bu_trg',
                v_regclass,
                v_regclass || '_immutable_bu_trg',
                v_regclass
            );
        END IF;
    END;

    ---------------------------------------------------------------------------
    -- 5) Auto-apply default ACLs
    ---------------------------------------------------------------------------
    PERFORM app.apply_table_acl(
        format('%I.%I', v_schema, v_table), 
        insertable_extras, 
        updatable_extras,
        root_schema
    );

END;
$$;

CREATE OR REPLACE FUNCTION app.add_column_from_spec (p_spec jsonb)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalogue, test, app, mae
    AS $$
DECLARE
    v_schema name;
    v_table name;
    v_regclass regclass;
    c jsonb;
    c_name text;
    c_type_text text;
    c_type regtype;
    c_nullable boolean;
    c_unique boolean;
    c_has_default boolean;
    c_default jsonb;
    v_kind text;
    v_sql text;
    invoker_role text := SESSION_USER;
BEGIN
    -- Role gate: same as create_table_from_spec
    IF NOT pg_has_role(invoker_role, 'table_creator', 'member') AND NOT pg_has_role(invoker_role, 'app_migrator', 'member') AND invoker_role NOT IN ('app_owner', 'postgres') THEN
        RAISE EXCEPTION 'add_column_from_spec may only be invoked by app_migrator or table_creator (or app_owner). session_user=%', invoker_role
            USING ERRCODE = '42501';
        END IF;
        IF p_spec IS NULL THEN
            RAISE EXCEPTION 'spec must not be null';
        END IF;
        -- QUALIFYING SCHEMA <-> TABLE
        SELECT
            o_schema,
            o_table INTO v_schema,
            v_table
        FROM
            app.parse_validate_table_name (p_spec ->> 'table_name');
        v_regclass := format('%I.%I', v_schema, v_table)::regclass;
        -- SCHEMA <-> TABLE QUALIFIED
        c := p_spec -> 'column';
        IF c IS NULL OR jsonb_typeof(c) <> 'object' THEN
            RAISE EXCEPTION 'spec.column must be an object';
        END IF;
        c_name := c ->> 'name';
        c_type_text := c ->> 'type';
        IF c_name IS NULL OR c_type_text IS NULL THEN
            RAISE EXCEPTION 'spec.column requires "name" and "type"';
        END IF;
        IF c_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
            RAISE EXCEPTION 'invalid column name: %', c_name;
        END IF;
        -- Resolve type safely
        c_type := to_regtype(c_type_text);
        IF c_type IS NULL THEN
            RAISE EXCEPTION 'unknown or invalid type: %', c_type_text;
        END IF;
        -- Disallow adding protected columns (reuse your list)
        IF lower(c_name) = ANY (ARRAY['id', 'sys_client', 'created_at', 'created_by', 'updated_at', 'updated_by', 'status', 'sys_detail', 'tags']::text[]) THEN
            RAISE EXCEPTION 'Protected column "%" cannot be added.', c_name;
        END IF;
        c_nullable := COALESCE((c ->> 'nullable')::boolean, TRUE);
        c_unique := COALESCE((c ->> 'unique')::boolean, FALSE);
        c_has_default := c ? 'default';
        IF c_has_default THEN
            c_default := c -> 'default';
            v_kind := jsonb_typeof(c_default);
            -- Only allow JSON scalar defaults (no SQL expressions).
            IF v_kind NOT IN ('string', 'number', 'boolean', 'null') THEN
                RAISE EXCEPTION 'default for column % must be a JSON scalar', c_name;
            END IF;
        END IF;
        -- Build: ALTER TABLE app.<tbl> ADD COLUMN <col> <type> [NOT NULL] [DEFAULT ...] [UNIQUE]
        v_sql := format('ALTER TABLE %I ADD COLUMN %I %s', v_regclass, c_name, c_type::text);
        IF NOT c_nullable THEN
            v_sql := v_sql || ' NOT NULL';
        END IF;
        IF c_has_default THEN
            IF jsonb_typeof(c_default) = 'null' THEN
                v_sql := v_sql || ' DEFAULT NULL';
            ELSIF jsonb_typeof(c_default) = 'string' THEN
                v_sql := v_sql || format(' DEFAULT %s', quote_literal(c_default #>> '{}'));
            ELSE
                v_sql := v_sql || format(' DEFAULT %s', quote_literal(c_default::text));
            END IF;
        END IF;
        IF c_unique THEN
            v_sql := v_sql || ' UNIQUE';
        END IF;
        EXECUTE v_sql;
        -- Update ACL/policy: by default, new spec column is insertable+updatable.
        -- WARN: we're not passing a regclass, we're passing a string becuase that is what this function expects
        -- NOTE: running v_regclass::text JUST returns the table, not the schema...
        PERFORM
            app.apply_table_acl (format('%I.%I', v_schema, v_table), ARRAY[c_name], ARRAY[c_name]);
        IF c_name = 'posting_status' THEN
            PERFORM app.refresh_doc_ref_exclusions(format('%I.%I', v_schema, v_table));
        END IF;
END;
$$;


SELECT app.refresh_doc_ref_exclusions('app.paystub');
SELECT app.refresh_doc_ref_exclusions('app.invoice');
SELECT app.refresh_doc_ref_exclusions('app.purchase');
