-- The queue service writes its own intake rows as app.
-- 001800 moved those grants to queue_user. Put them back.
-- Journal, ledger, subledger, widget instance, and batch lines stay with queue_user.

CREATE OR REPLACE FUNCTION app.apply_table_acl (
    p_table_name text,
    p_insertable_columns text[],
    p_updatable_columns text[],
    root_schema boolean DEFAULT false
)
    RETURNS VOID
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalogue, test, app, mae
    AS $$
DECLARE
    v_schema name;
    v_table name;
    v_regclass regclass;
    owner_role text := 'app_owner';
    user_role text := 'app_user';
    queue_role text := 'queue_user';

    default_insertable text[] := ARRAY['status', 'comment', 'tags', 'sys_detail', 'created_by', 'updated_by'];
    default_updatable text[] := ARRAY['status', 'comment', 'tags', 'sys_detail', 'updated_by'];

    final_insertable text[];
    final_updatable text[];
    app_updatable text[];
    insert_list text;
    update_list text;
    queue_update_list text;
    v_seq_name text;
    immutable_cols text[] := ARRAY[]::text[];

    posting_tables text[] := ARRAY[
        'journal', 'general_ledger', 'paystub', 'invoice', 'purchase', 'inventory_balance',
        'operation_instance', 'widget_instance', 'widget_inventory',
        'batch_ready_line'
    ];
    balance_cols text[] := ARRAY[
        'balance_details', 'opening_balance_details', 'opening_balance_set'
    ];
    is_posting boolean;
    is_account boolean;
BEGIN
    SELECT o_schema, o_table
    INTO v_schema, v_table
    FROM app.parse_validate_table_name (p_table_name);

    v_regclass := format('%I.%I', v_schema, v_table)::regclass;
    is_posting := v_schema = 'app' AND v_table = ANY (posting_tables);
    is_account := v_schema = 'app' AND v_table = 'account';

    IF NOT root_schema THEN
        default_insertable := ARRAY['sys_client'] || default_insertable;
    END IF;

    final_insertable := COALESCE(p_insertable_columns, ARRAY[]::text[]) || default_insertable;
    final_updatable := COALESCE(p_updatable_columns, ARRAY[]::text[]) || default_updatable;

    SELECT array_agg(DISTINCT c ORDER BY c) INTO final_insertable
    FROM unnest(final_insertable) AS t (c);

    SELECT array_agg(DISTINCT c ORDER BY c) INTO final_updatable
    FROM unnest(final_updatable) AS t (c);

    EXECUTE format('ALTER TABLE %s OWNER TO %I;', v_regclass, owner_role);

    EXECUTE format('REVOKE ALL ON TABLE %s FROM PUBLIC;', v_regclass);
    EXECUTE format('REVOKE ALL ON TABLE %s FROM %I;', v_regclass, user_role);

    EXECUTE format('GRANT SELECT ON TABLE %s TO %I;', v_regclass, user_role);
    EXECUTE format('GRANT DELETE ON TABLE %s TO %I;', v_regclass, user_role);

    SELECT string_agg(format('%I', c), ', ') INTO insert_list
    FROM unnest(final_insertable) AS t (c);

    -- Balance columns stay out of app_user's UPDATE grant only. They remain in
    -- final_updatable so the immutable-column trigger does not block queue.
    app_updatable := final_updatable;
    IF is_account THEN
        SELECT COALESCE(array_agg(c ORDER BY c), ARRAY[]::text[])
        INTO app_updatable
        FROM unnest(final_updatable) AS t (c)
        WHERE NOT (c = ANY (balance_cols));
    END IF;

    SELECT string_agg(format('%I', c), ', ') INTO update_list
    FROM unnest(app_updatable) AS t (c);

    IF NOT is_posting THEN
        IF insert_list IS NOT NULL THEN
            EXECUTE format('GRANT INSERT (%s) ON TABLE %s TO %I;', insert_list, v_regclass, user_role);
        END IF;
        IF update_list IS NOT NULL THEN
            EXECUTE format('GRANT UPDATE (%s) ON TABLE %s TO %I;', update_list, v_regclass, user_role);
        END IF;
    END IF;

    SELECT pg_get_serial_sequence(v_regclass::text, 'id') INTO v_seq_name;
    IF v_seq_name IS NOT NULL AND NOT is_posting THEN
        EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO %I;', v_seq_name, user_role);
    END IF;

    BEGIN
        PERFORM app.apply_delete_guard(format('%I.%I', v_schema, v_table));
    EXCEPTION
        WHEN undefined_function THEN
            NULL;
    END;

    IF is_posting OR is_account THEN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = queue_role) THEN
            RAISE EXCEPTION 'queue_user role does not exist';
        END IF;

        EXECUTE format('REVOKE ALL ON TABLE %s FROM %I;', v_regclass, queue_role);
        EXECUTE format('GRANT SELECT ON TABLE %s TO %I;', v_regclass, queue_role);

        IF is_posting THEN
            EXECUTE format('GRANT DELETE ON TABLE %s TO %I;', v_regclass, queue_role);
            IF insert_list IS NOT NULL THEN
                EXECUTE format('GRANT INSERT (%s) ON TABLE %s TO %I;', insert_list, v_regclass, queue_role);
            END IF;

            SELECT string_agg(format('%I', c), ', ') INTO queue_update_list
            FROM unnest(final_updatable) AS t (c);

            IF queue_update_list IS NOT NULL THEN
                EXECUTE format('GRANT UPDATE (%s) ON TABLE %s TO %I;', queue_update_list, v_regclass, queue_role);
            END IF;

            IF v_seq_name IS NOT NULL THEN
                EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO %I;', v_seq_name, queue_role);
            END IF;
        END IF;

        IF is_account THEN
            SELECT string_agg(format('%I', c), ', ' ORDER BY c) INTO queue_update_list
            FROM unnest(balance_cols) AS t (c)
            WHERE EXISTS (
                SELECT 1
                FROM pg_attribute a
                WHERE a.attrelid = v_regclass
                  AND a.attname = c
                  AND a.attnum > 0
                  AND NOT a.attisdropped
            );

            IF queue_update_list IS NOT NULL THEN
                EXECUTE format('GRANT UPDATE (%s) ON TABLE %s TO %I;', queue_update_list, v_regclass, queue_role);
            END IF;
        END IF;
    END IF;

    SELECT COALESCE(array_agg(c ORDER BY c), ARRAY[]::text[]) INTO immutable_cols
    FROM (
        SELECT DISTINCT c FROM unnest(final_insertable) AS t (c)
        EXCEPT
        SELECT DISTINCT c FROM unnest(final_updatable) AS t (c)
    ) s;

    immutable_cols := (
        SELECT array_agg(DISTINCT c ORDER BY c)
        FROM unnest(
            immutable_cols
            || ARRAY['id', 'created_at', 'created_by', 'status', 'sys_detail', 'tags']
            || CASE WHEN NOT root_schema THEN ARRAY['sys_client'] ELSE ARRAY[]::text[] END
        ) AS t (c)
    );

    PERFORM app.upsert_table_column_policy(
        format('%I.%I', v_schema, v_table),
        immutable_cols
    );
END;
$$;


-- Tables that already ran 001800 hold the column list on queue_user.
-- apply_table_acl now treats them as ordinary tables, so this call grants app_user.
DO $$
DECLARE
    intake text;
    reg regclass;
    ins text[];
    upd text[];
    seq text;
BEGIN
    FOREACH intake IN ARRAY ARRAY[
        'paystub_intake', 'invoice_intake', 'purchase_intake', 'journal_entry_intake'
    ]
    LOOP
        reg := to_regclass(format('app.%I', intake));
        IF reg IS NULL THEN
            CONTINUE;
        END IF;

        SELECT COALESCE(array_agg(DISTINCT a.attname::text), ARRAY[]::text[])
        INTO ins
        FROM pg_attribute a
        WHERE a.attrelid = reg
          AND a.attnum > 0
          AND NOT a.attisdropped
          AND EXISTS (
              SELECT 1
              FROM aclexplode(a.attacl) x
              JOIN pg_roles r ON r.oid = x.grantee
              WHERE r.rolname IN ('app_user', 'queue_user')
                AND x.privilege_type = 'INSERT'
          );

        SELECT COALESCE(array_agg(DISTINCT a.attname::text), ARRAY[]::text[])
        INTO upd
        FROM pg_attribute a
        WHERE a.attrelid = reg
          AND a.attnum > 0
          AND NOT a.attisdropped
          AND EXISTS (
              SELECT 1
              FROM aclexplode(a.attacl) x
              JOIN pg_roles r ON r.oid = x.grantee
              WHERE r.rolname IN ('app_user', 'queue_user')
                AND x.privilege_type = 'UPDATE'
          );

        IF ins = ARRAY[]::text[] AND upd = ARRAY[]::text[] THEN
            CONTINUE;
        END IF;

        PERFORM app.apply_table_acl(format('app.%I', intake), ins, upd, false);
        EXECUTE format('REVOKE ALL ON TABLE app.%I FROM queue_user', intake);
        SELECT pg_get_serial_sequence(format('app.%I', intake), 'id') INTO seq;
        IF seq IS NOT NULL THEN
            EXECUTE format('REVOKE ALL ON SEQUENCE %s FROM queue_user', seq);
        END IF;
    END LOOP;
END
$$;

CREATE OR REPLACE FUNCTION app.reapply_posting_acl (p_table_name text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, test, app, mae
    AS $$
DECLARE
    v_schema name;
    v_table name;
    v_regclass regclass;
    ins text[];
    upd text[];
BEGIN
    IF to_regclass(p_table_name) IS NULL THEN
        RETURN;
    END IF;

    SELECT o_schema, o_table
    INTO v_schema, v_table
    FROM app.parse_validate_table_name(p_table_name);

    IF v_schema <> 'app' OR v_table NOT IN (
        'journal', 'general_ledger', 'paystub', 'invoice', 'purchase', 'inventory_balance',
        'operation_instance', 'widget_instance', 'widget_inventory',
        'batch_ready_line', 'account'
    ) THEN
        RETURN;
    END IF;

    v_regclass := format('%I.%I', v_schema, v_table)::regclass;

    SELECT COALESCE(array_agg(DISTINCT a.attname::text), ARRAY[]::text[])
    INTO ins
    FROM pg_attribute a
    WHERE a.attrelid = v_regclass
      AND a.attnum > 0
      AND NOT a.attisdropped
      AND EXISTS (
          SELECT 1
          FROM aclexplode(a.attacl) x
          JOIN pg_roles r ON r.oid = x.grantee
          WHERE r.rolname IN ('app_user', 'queue_user')
            AND x.privilege_type = 'INSERT'
      );

    SELECT COALESCE(array_agg(DISTINCT a.attname::text), ARRAY[]::text[])
    INTO upd
    FROM pg_attribute a
    WHERE a.attrelid = v_regclass
      AND a.attnum > 0
      AND NOT a.attisdropped
      AND EXISTS (
          SELECT 1
          FROM aclexplode(a.attacl) x
          JOIN pg_roles r ON r.oid = x.grantee
          WHERE r.rolname IN ('app_user', 'queue_user')
            AND x.privilege_type = 'UPDATE'
      );

    IF ins = ARRAY[]::text[] AND upd = ARRAY[]::text[] THEN
        RETURN;
    END IF;

    PERFORM app.apply_table_acl(format('%I.%I', v_schema, v_table), ins, upd, false);
END;
$$;

