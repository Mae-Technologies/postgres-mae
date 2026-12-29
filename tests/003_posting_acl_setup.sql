-- Setup (runs as SUPERUSER): committed journal and account rows for the
-- app and queue pgTAP files. Uses COMMIT so the tables survive across files.

BEGIN;
SELECT plan(6);

SELECT has_role('queue_user', 'NOLOGIN role queue_user exists');
SELECT has_role('queue', 'LOGIN role queue exists');
SELECT ok(
    pg_has_role('queue', 'queue_user', 'member'),
    'queue inherits queue_user'
);
SELECT ok(
    NOT pg_has_role('app', 'queue_user', 'member'),
    'app does not inherit queue_user'
);

SELECT app.create_table_from_spec(
    '{"table_name":"app.journal","columns":[{"name":"doc_ref","type":"TEXT","nullable":true}]}'::jsonb
);
SELECT app.reapply_posting_acl('app.journal');

SELECT app.create_table_from_spec($spec$
{
  "table_name": "app.account",
  "columns": [
    {"name": "type_id", "type": "INTEGER", "nullable": false},
    {"name": "code", "type": "INTEGER", "nullable": false},
    {"name": "name", "type": "TEXT", "nullable": false},
    {"name": "balance_details", "type": "JSONB", "nullable": false, "default": "{}"},
    {"name": "opening_balance_details", "type": "JSONB", "nullable": false, "default": "{}"},
    {"name": "gifi", "type": "INTEGER", "nullable": true},
    {"name": "opening_balance_set", "type": "BOOLEAN", "nullable": false, "default": false}
  ]
}
$spec$::jsonb);
SELECT app.reapply_posting_acl('app.account');

SELECT app.create_table_from_spec(
    '{"table_name":"app.paystub_intake","columns":[{"name":"note","type":"TEXT","nullable":true}]}'::jsonb
);
SELECT app.reapply_posting_acl('app.paystub_intake');

INSERT INTO app.journal (sys_client, status, created_by, updated_by, doc_ref)
VALUES (1, 'active', 1, 1, 'J-1');

INSERT INTO app.account (
    sys_client, status, created_by, updated_by,
    type_id, code, name, balance_details, opening_balance_details, gifi, opening_balance_set
) VALUES (
    1, 'active', 1, 1,
    1, 1000, 'Cash', '{}'::jsonb, '{}'::jsonb, 1000, false
);

SELECT app.create_table_from_spec(
    '{"table_name":"app.staff_contractor","columns":[{"name":"name","type":"TEXT","nullable":true}]}'::jsonb
);
SELECT app.create_table_from_spec(
    '{"table_name":"app.client","columns":[{"name":"name","type":"TEXT","nullable":true}]}'::jsonb
);
SELECT app.create_table_from_spec(
    '{"table_name":"app.vendor","columns":[{"name":"name","type":"TEXT","nullable":true}]}'::jsonb
);
SELECT app.create_table_from_spec(
    '{"table_name":"app.operation_model","columns":[{"name":"name","type":"TEXT","nullable":true}]}'::jsonb
);
SELECT app.create_table_from_spec(
    '{"table_name":"app.journal_number_counter","columns":[{"name":"last_number","type":"INTEGER","nullable":false,"default":0}]}'::jsonb
);

INSERT INTO app.journal_number_counter (sys_client, status, created_by, updated_by, last_number)
VALUES (1, 'active', 1, 1, 6);

SELECT has_table('app', 'journal', 'journal exists for posting ACL tests');
SELECT has_table('app', 'account', 'account exists for posting ACL tests');

SELECT * FROM finish();
COMMIT;
