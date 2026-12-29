-- pgTAP tests executed as app_user.
-- app_user has no EXECUTE on drop_exclusion_if_exists.

BEGIN;

SELECT plan(1);

SELECT throws_ok(
    $sql$ SELECT app.drop_exclusion_if_exists('test.some_table', 'some_exclusion') $sql$,
    '42501',
    NULL,
    'app_user cannot call drop_exclusion_if_exists'
);

SELECT * FROM finish();

ROLLBACK;
