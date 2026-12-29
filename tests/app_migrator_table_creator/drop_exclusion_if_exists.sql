CREATE OR REPLACE FUNCTION app.test_drop_exclusion_if_exists()
RETURNS SETOF text
LANGUAGE plpgsql
AS $$
DECLARE
    tname text;
    full_table text;
    excl_spec jsonb;
BEGIN
    RETURN NEXT plan(10);

    excl_spec := '[
      {
        "name": "drop_me_active",
        "using": "GIST",
        "where": "status <> ''deleted'' AND posting_status = ''active''",
        "elements": [
          {"column": "sys_client", "op_class": "gist_int4_ops", "with": "="},
          {"column": "doc_ref", "op_class": "gist_text_ops", "with": "="}
        ]
      }
    ]'::jsonb;

    SELECT 'tmp_drop_excl_' || substring(md5(gen_random_uuid()::text), 1, 8) INTO tname;
    full_table := format('test.%I', tname);

    PERFORM app.create_table_from_spec(format('{
      "table_name": "test.%s",
      "columns": [
        {"name": "doc_ref", "type": "TEXT", "nullable": false}
      ]
    }', tname)::jsonb);

    PERFORM app.add_column_from_spec(format(
        '{"table_name":"test.%s","column":{"name":"posting_status","type":"TEXT","nullable":false,"default":"active"}}',
        tname
    )::jsonb);

    PERFORM app.apply_table_acl(
        format('test.%s', tname),
        ARRAY['doc_ref', 'posting_status'],
        ARRAY['doc_ref', 'posting_status'],
        false
    );

    RETURN NEXT has_table('test', tname, 'base table created');

    RETURN NEXT lives_ok(
        format('SELECT app.add_exclusions_from_spec(''test.%s'', %L::jsonb);', tname, excl_spec::text),
        'exclusion is installed'
    );

    RETURN NEXT ok(EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class r ON r.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = r.relnamespace
        WHERE c.contype = 'x'
          AND c.conname = 'drop_me_active'
          AND n.nspname = 'test'
          AND r.relname = tname
    ), 'exclusion constraint is present');

    RETURN NEXT lives_ok(
        format('INSERT INTO %s (sys_client, status, comment, tags, sys_detail, created_by, updated_by, doc_ref, posting_status)
                VALUES (9, ''active'', NULL, ''{}''::jsonb, ''{}''::jsonb, 1, 1, ''DD-T1'', ''active'');', full_table),
        'first open row inserts'
    );

    RETURN NEXT throws_like(
        format('INSERT INTO %s (sys_client, status, comment, tags, sys_detail, created_by, updated_by, doc_ref, posting_status)
                VALUES (9, ''active'', NULL, ''{}''::jsonb, ''{}''::jsonb, 1, 1, ''DD-T1'', ''active'');', full_table),
        '%exclusion%',
        'a second open row with the same source is rejected'
    );

    RETURN NEXT lives_ok(
        format('SELECT app.drop_exclusion_if_exists(''test.%s'', ''drop_me_active'');', tname),
        'drop removes the named exclusion'
    );

    RETURN NEXT ok(NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class r ON r.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = r.relnamespace
        WHERE c.conname = 'drop_me_active'
          AND n.nspname = 'test'
          AND r.relname = tname
    ), 'the exclusion is gone');

    RETURN NEXT lives_ok(
        format('INSERT INTO %s (sys_client, status, comment, tags, sys_detail, created_by, updated_by, doc_ref, posting_status)
                VALUES (9, ''active'', NULL, ''{}''::jsonb, ''{}''::jsonb, 1, 1, ''DD-T1'', ''active'');', full_table),
        'the same source can be inserted again after the drop'
    );

    RETURN NEXT lives_ok(
        format('SELECT app.drop_exclusion_if_exists(''test.%s'', ''drop_me_active'');', tname),
        'dropping a missing exclusion is a no-op'
    );

    RETURN NEXT throws_like(
        format('SELECT app.drop_exclusion_if_exists(''test.%s'', ''bad-name'');', tname),
        '%invalid exclusion name%',
        'a constraint name that is not an identifier is rejected'
    );

    RETURN QUERY SELECT * FROM finish();
END;
$$;

\set ON_ERROR_STOP off
BEGIN;
SELECT * FROM app.test_drop_exclusion_if_exists();
ROLLBACK;

DROP FUNCTION app.test_drop_exclusion_if_exists();
