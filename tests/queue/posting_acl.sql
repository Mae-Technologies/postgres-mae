-- Connected as the queue login (inherits queue_user), not as superuser.
BEGIN;
SELECT plan(10);

SELECT is(current_user, 'queue', 'connected as queue');

SELECT ok(
    pg_has_role(current_user, 'queue_user', 'member'),
    'queue inherits queue_user'
);

SELECT lives_ok(
    $q$ INSERT INTO app.journal (sys_client, status, created_by, updated_by, doc_ref)
        VALUES (1, 'active', 1, 1, 'J-queue') $q$,
    'queue can INSERT journal'
);

SELECT lives_ok(
    $q$ UPDATE app.journal SET doc_ref = 'J-queue-2', updated_by = 1 WHERE doc_ref = 'J-queue' $q$,
    'queue can UPDATE journal'
);

SELECT lives_ok(
    $q$ UPDATE app.account
        SET balance_details = '{"cad":1}'::jsonb,
            opening_balance_details = '{"cad":2}'::jsonb,
            opening_balance_set = true
        WHERE sys_client = 1 $q$,
    'queue can UPDATE the three account balance columns'
);

SELECT throws_like(
    $q$ DELETE FROM app.journal WHERE doc_ref = 'J-queue-2' $q$,
    '%Direct DELETE is not permitted%',
    'queue DELETE is denied'
);

SELECT throws_matching(
    $q$ CREATE TABLE app.queue_must_not_create (id int) $q$,
    'permission denied|not allowed',
    'queue CREATE is denied'
);

SELECT throws_matching(
    $q$ UPDATE app.account SET name = 'nope', updated_by = 1 WHERE sys_client = 1 $q$,
    'permission denied',
    'queue cannot UPDATE account name'
);

SELECT lives_ok(
    $q$ SELECT doc_ref FROM app.journal WHERE sys_client = 1 $q$,
    'queue can SELECT journal'
);

SELECT throws_ok(
    $q$ GRANT SELECT ON TABLE app.journal TO PUBLIC $q$,
    'P0001',
    'Privilege changes ("GRANT") not allowed for role "queue".app',
    'queue cannot GRANT on journal'
);

SELECT * FROM finish();
ROLLBACK;
