-- A post reads the party or operation it is posting, then writes the books.
-- queue_user can SELECT those templates and can allocate journal and invoice
-- numbers. It can stamp account.updated_by, because every balance patch does.
-- It cannot insert or update a vendor, client, staff, or operation template.
-- Missing tables are skipped, so this runs on every service database.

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
    lookup_tables text[] := ARRAY[
        'staff_contractor', 'client', 'vendor', 'vendor_division',
        'widget_abstract', 'widget_model', 'operation_model'
    ];
    counter_tables text[] := ARRAY[
        'journal_number_counter', 'invoice_number_counter'
    ];
    balance_cols text[] := ARRAY[
        'balance_details', 'opening_balance_details', 'opening_balance_set'
    ];
    is_posting boolean;
    is_account boolean;
    is_lookup boolean;
    is_counter boolean;
BEGIN
    SELECT o_schema, o_table
    INTO v_schema, v_table
    FROM app.parse_validate_table_name (p_table_name);

    v_regclass := format('%I.%I', v_schema, v_table)::regclass;
    is_posting := v_schema = 'app' AND v_table = ANY (posting_tables);
    is_account := v_schema = 'app' AND v_table = 'account';
    is_lookup := v_schema = 'app' AND v_table = ANY (lookup_tables);
    is_counter := v_schema = 'app' AND v_table = ANY (counter_tables);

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

    IF is_posting OR is_account OR is_lookup OR is_counter THEN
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
            -- The repo stamps updated_by on every balance patch.
            EXECUTE format('GRANT UPDATE (updated_by) ON TABLE %s TO %I;', v_regclass, queue_role);
        END IF;

        IF is_counter THEN
            IF insert_list IS NOT NULL THEN
                EXECUTE format('GRANT INSERT (%s) ON TABLE %s TO %I;', insert_list, v_regclass, queue_role);
            END IF;
            IF update_list IS NOT NULL THEN
                EXECUTE format('GRANT UPDATE (%s) ON TABLE %s TO %I;', update_list, v_regclass, queue_role);
            END IF;
            IF v_seq_name IS NOT NULL THEN
                EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO %I;', v_seq_name, queue_role);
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


-- Existing volumes already created these tables under app_user only.
DO $$
DECLARE
    rel text;
    reg regclass;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'queue_user') THEN
        RAISE EXCEPTION 'queue_user role does not exist';
    END IF;

    FOREACH rel IN ARRAY ARRAY[
        'staff_contractor', 'client', 'vendor', 'vendor_division',
        'widget_abstract', 'widget_model', 'operation_model'
    ]
    LOOP
        reg := to_regclass(format('app.%I', rel));
        IF reg IS NULL THEN
            CONTINUE;
        END IF;
        EXECUTE format('GRANT SELECT ON TABLE app.%I TO queue_user', rel);
    END LOOP;
END
$$;

DO $$
DECLARE
    counter text;
    reg regclass;
    ins text[];
    upd text[];
BEGIN
    FOREACH counter IN ARRAY ARRAY['journal_number_counter', 'invoice_number_counter']
    LOOP
        reg := to_regclass(format('app.%I', counter));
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

        ins := COALESCE(ins, ARRAY[]::text[]) || ARRAY['last_number'];
        upd := COALESCE(upd, ARRAY[]::text[]) || ARRAY['last_number', 'status'];
        PERFORM app.apply_table_acl(format('app.%I', counter), ins, upd, false);
    END LOOP;
END
$$;

DO $$
BEGIN
    IF to_regclass('app.account') IS NULL THEN
        RETURN;
    END IF;
    EXECUTE 'GRANT UPDATE (updated_by) ON TABLE app.account TO queue_user';
    PERFORM app.reapply_posting_acl('app.account');
END
$$;
