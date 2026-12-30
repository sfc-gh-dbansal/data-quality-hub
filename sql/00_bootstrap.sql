/* ============================================================================
   00 Bootstrap - preflight reference only
   ----------------------------------------------------------------------------
   Do not run for the DEV pilot. This reports invalid settings as rows and
   reads shared monitoring results. Use the fail-closed scoped guard in P1-P3
   of docs/COCO_PLAYBOOK.html instead.
   ============================================================================ */


/* ---------------------------------------------------------------------------
   1. Is the owner role usable by whoever is deploying?
   Deliberately the first executable statement. The framework does not create
   roles, so if this name is wrong, or exists but is not granted to the
   deploying user, we want to know before any object is created. Snowflake's
   own error here is clearer than anything we could synthesise.

   The engineer and steward roles are not checked here — a deploying user may
   legitimately not hold them. They are validated by the GRANT statements in
   01_foundation.sql, which fail just as immediately if the role is absent.
   --------------------------------------------------------------------------- */
USE ROLE IDENTIFIER($DQ_OWNER_ROLE);


/* ---------------------------------------------------------------------------
   2. Are the required variables populated?
   Referencing an unset session variable raises "Session variable '$X' does not
   exist", which is clear enough on its own. This catches the subtler cases: a
   variable that is set but empty, or one still holding a template placeholder.
   --------------------------------------------------------------------------- */
WITH required AS (
    SELECT 'DQ_ENV_LABEL'              AS var, $DQ_ENV_LABEL              AS val
    UNION ALL SELECT 'DQ_DB',                   $DQ_DB
    UNION ALL SELECT 'DQ_SCHEMA_NAME',          $DQ_SCHEMA_NAME
    UNION ALL SELECT 'DQ_WH',                   $DQ_WH
    UNION ALL SELECT 'DQ_CYCLE_SCHEDULE',        $DQ_CYCLE_SCHEDULE
    UNION ALL SELECT 'DQ_SCORECARD_SCHEDULE',    $DQ_SCORECARD_SCHEDULE
    UNION ALL SELECT 'DQ_OWNER_ROLE',           $DQ_OWNER_ROLE
    UNION ALL SELECT 'DQ_ENGINEER_ROLE',        $DQ_ENGINEER_ROLE
    UNION ALL SELECT 'DQ_STEWARD_ROLE',         $DQ_STEWARD_ROLE
    UNION ALL SELECT 'DQ_FIELD_POLICY_DEFAULT', $DQ_FIELD_POLICY_DEFAULT
), problems AS (
    SELECT var,
           CASE
             WHEN val IS NULL OR TRIM(val) = '' THEN var || ' (not set)'
             WHEN CONTAINS(val, '<<')           THEN var || ' (still a template placeholder)'
           END AS problem
    FROM required
)
SELECT
    COALESCE(
      '*** CONFIGURATION INCOMPLETE *** '
        /* LISTAGG returns an empty string, not NULL, when every input is NULL.
           Without NULLIF the COALESCE below never fires and this check reports
           a failure every single time. */
        || NULLIF(LISTAGG(problem, '; ') WITHIN GROUP (ORDER BY problem), ''),
      'OK — all required variables are set'
    ) AS variable_check
FROM problems;


/* ---------------------------------------------------------------------------
   3. Is DQ_FIELD_POLICY_DEFAULT one of the three legal values?
   There is no default for this on purpose: where the line falls between
   app-editable and git-controlled configuration is an organisational decision,
   not something the framework should decide.
   --------------------------------------------------------------------------- */
SELECT
    CASE
      WHEN UPPER($DQ_FIELD_POLICY_DEFAULT) IN ('GIT', 'APP', 'EITHER')
        THEN 'OK — change control posture is ' || UPPER($DQ_FIELD_POLICY_DEFAULT)
      ELSE '*** INVALID *** DQ_FIELD_POLICY_DEFAULT must be GIT, APP or EITHER, got: '
           || COALESCE(NULLIF($DQ_FIELD_POLICY_DEFAULT, ''), '<empty>')
    END AS field_policy_check;


/* ---------------------------------------------------------------------------
   4. Is shared DMF history visible? This is not evidence that the role can
   attach a DMF or that any specific monitor ran.
   --------------------------------------------------------------------------- */
SELECT
    CASE
      WHEN COUNT(*) > 0
        THEN 'INFO: ' || COUNT(*) || ' DMF measurement(s) visible in the last 7 days'
      ELSE 'INFO: no shared DMF measurements visible in the last 7 days'
    END AS dmf_execution_check
FROM SNOWFLAKE.LOCAL.DATA_QUALITY_MONITORING_RESULTS
WHERE measurement_time >= DATEADD('day', -7, CURRENT_TIMESTAMP());


/* ---------------------------------------------------------------------------
   5. Echo the resolved configuration, so it lands in the deployment log and
   nobody has to guess afterwards which environment was targeted.
   --------------------------------------------------------------------------- */
SELECT
    $DQ_ENV_LABEL                          AS environment,
    $DQ_DB || '.' || $DQ_SCHEMA_NAME       AS control_plane,
    $DQ_WH                                 AS warehouse,
    $DQ_CYCLE_SCHEDULE                     AS cycle_schedule,
    $DQ_SCORECARD_SCHEDULE                 AS scorecard_schedule,
    $DQ_OWNER_ROLE                         AS owner_role,
    $DQ_ENGINEER_ROLE                      AS engineer_role,
    $DQ_STEWARD_ROLE                       AS steward_role,
    IFF(NULLIF(TRIM($DQ_NOTIFICATION_INTEGRATION), '') IS NULL,
        'No integration named in this config',
        $DQ_NOTIFICATION_INTEGRATION)      AS notification,
    UPPER($DQ_FIELD_POLICY_DEFAULT)        AS change_control_default,
    CURRENT_ACCOUNT()                      AS account,
    CURRENT_REGION()                       AS region,
    CURRENT_USER()                         AS deploying_user;
