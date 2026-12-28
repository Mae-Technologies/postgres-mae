-- Connected as the app login (inherits app_user), not as superuser.
BEGIN;
SELECT plan(8);

SELECT throws_ok(
    $q$ INSERT INTO app.journal (sys_client, status, created_by, updated_by, doc_ref)
        VALUES (1, 'active', 1, 1, 'J-app') $q$,
    '42501',
    'permission denied for table journal',
    'app INSERT into journal is permission denied'
);

SELECT throws_ok(
    $q$ UPDATE app.account SET balance_details = '{"x":1}'::jsonb WHERE sys_client = 1 $q$,
    '42501',
    'permission denied for table account',
    'app UPDATE of balance_details is permission denied'
);

SELECT throws_ok(
    $q$ UPDATE app.account SET opening_balance_details = '{"x":1}'::jsonb WHERE sys_client = 1 $q$,
    '42501',
    'permission denied for table account',
    'app UPDATE of opening_balance_details is permission denied'
);

SELECT throws_ok(
    $q$ UPDATE app.account SET opening_balance_set = true WHERE sys_client = 1 $q$,
    '42501',
    'permission denied for table account',
    'app UPDATE of opening_balance_set is permission denied'
);

SELECT lives_ok(
    $q$ SELECT doc_ref FROM app.journal WHERE sys_client = 1 $q$,
    'app SELECT on journal succeeds'
);

SELECT throws_like(
    $q$ DELETE FROM app.journal WHERE sys_client = 1 $q$,
    '%Direct DELETE is not permitted%',
    'app DELETE on journal is denied'
);

SELECT lives_ok(
    $q$ UPDATE app.account
        SET name = 'Cash on hand', code = 1001, type_id = 2, gifi = 1001, updated_by = 1
        WHERE sys_client = 1 $q$,
    'app can still update account name, code, type, and gifi'
);

SELECT lives_ok(
    $q$ INSERT INTO app.paystub_intake (sys_client, status, created_by, updated_by, note)
        VALUES (1, 'active', 1, 1, 'intake') $q$,
    'app can insert the queue service intake'
);

SELECT * FROM finish();
ROLLBACK;
