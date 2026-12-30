/* ============================================================================
   99 Verify Installation - diagnostic reference only
   ----------------------------------------------------------------------------
   This reports rows for the wider scheduled framework. It does not abort on
   FAIL or validate the on-demand DEV pilot. Use P9-P10 of the playbook for
   scoped acceptance. Recent results alone never prove a scheduled run.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);

SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;

/* ===========================================================================
   Collect results into a temp table so we can run a final summary at the end.
   =========================================================================== */
CREATE OR REPLACE TEMPORARY TABLE ZZ_VERIFY_RESULTS (
    check_area  VARCHAR,
    check_name  VARCHAR,
    result      VARCHAR COMMENT 'PASS | WARN | FAIL',
    detail      VARCHAR
);

/* ---------------------------------------------------------------------------
   1. Schema structure — every expected table and view must exist.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
WITH expected AS (
    SELECT * FROM VALUES
        ('TABLE', 'DQ_SETTINGS'),       ('TABLE', 'DOMAIN_REGISTRY'),
        ('TABLE', 'LAYER_REGISTRY'),    ('TABLE', 'NAMING_CONVENTION'),
        ('TABLE', 'MONITORED_SCOPE'),   ('TABLE', 'FIELD_POLICY'),
        ('TABLE', 'STEWARD'),           ('TABLE', 'RULE_LIBRARY'),
        ('TABLE', 'MONITOR_CONFIG'),    ('TABLE', 'DMF_RESULT_HISTORY'),
        ('TABLE', 'ISSUE_LOG'),         ('TABLE', 'REMEDIATION_LOG'),
        ('TABLE', 'OPS_MONITOR_CONFIG'),('TABLE', 'OPS_HEALTH_LOG'),
        ('TABLE', 'ALERT_CONFIG'),      ('TABLE', 'NOTIFICATION_LOG'),
        ('TABLE', 'SCORECARD_SNAPSHOT'),
        ('VIEW', 'V_MONITOR_LATEST_RESULT'), ('VIEW', 'V_ISSUES_OPEN'),
        ('VIEW', 'V_HEALTH_BY_DOMAIN'),     ('VIEW', 'V_HEALTH_BY_OBJECT'),
        ('VIEW', 'V_OPS_HEALTH_CURRENT'),   ('VIEW', 'V_MONITORING_COVERAGE'),
        ('VIEW', 'V_ISSUE_TREND'),          ('VIEW', 'V_STEWARD_WORKLOAD'),
        ('VIEW', 'V_FIELD_POLICY_EFFECTIVE')
    AS t(obj_type, obj_name)
)
SELECT
    'Schema structure'  AS check_area,
    e.obj_type || ' ' || e.obj_name AS check_name,
    IFF(t.table_name IS NOT NULL, 'PASS', 'FAIL') AS result,
    IFF(t.table_name IS NOT NULL, 'Present',
        e.obj_type || ' is missing — re-run 10_dq_control_plane.sql') AS detail
FROM expected e
LEFT JOIN INFORMATION_SCHEMA.TABLES t
       ON t.table_name = e.obj_name
      AND t.table_schema = CURRENT_SCHEMA();


/* ---------------------------------------------------------------------------
   2. Procedure inventory — key procedures must exist.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
WITH expected AS (
    SELECT * FROM VALUES
        ('SP_REGISTER_MONITOR'), ('SP_ATTACH_MONITOR'), ('SP_DETACH_MONITOR'),
        ('SP_SYNC_ATTACHMENTS'), ('SP_SNAPSHOT_DMF_RESULTS'),
        ('SP_EVALUATE_MONITORS'), ('SP_RECORD_REMEDIATION'),
        ('SP_REVALIDATE_ISSUE'), ('SP_COLLECT_OPS_HEALTH'),
        ('SP_SEND_DQ_DIGEST'), ('SP_DEPLOY_ALERT'), ('SP_SET_ALERT_ENABLED'),
        ('SP_SNAPSHOT_SCORECARD'), ('SP_RUN_DQ_CYCLE'),
        ('SP_EVALUATE_INLINE'), ('SP_RUN_INLINE_CYCLE')
    AS t(proc_name)
)
SELECT
    'Procedures'   AS check_area,
    e.proc_name    AS check_name,
    IFF(p.procedure_name IS NOT NULL, 'PASS', 'FAIL') AS result,
    IFF(p.procedure_name IS NOT NULL, 'Present',
        'Missing — check the corresponding sql/ file deployed without error') AS detail
FROM expected e
LEFT JOIN INFORMATION_SCHEMA.PROCEDURES p
       ON p.procedure_name = e.proc_name
      AND p.procedure_schema = CURRENT_SCHEMA();


/* ---------------------------------------------------------------------------
   3. DMF library — portable metrics must exist.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
WITH expected AS (
    SELECT * FROM VALUES
        ('DMF_INVALID_EMAIL_COUNT'), ('DMF_AMOUNT_RECONCILIATION_COUNT'),
        ('DMF_MAX_RECORD_AGE_DAYS'), ('DMF_POSITIVE_VARIANCE_COUNT')
    AS t(dmf_name)
)
SELECT
    'DMF library' AS check_area,
    e.dmf_name    AS check_name,
    IFF(f.function_name IS NOT NULL, 'PASS', 'FAIL') AS result,
    IFF(f.function_name IS NOT NULL, 'Present',
        'Missing — re-run 11_dmf_library.sql') AS detail
FROM expected e
LEFT JOIN INFORMATION_SCHEMA.FUNCTIONS f
       ON f.function_name = e.dmf_name
      AND f.function_schema = CURRENT_SCHEMA();


/* ---------------------------------------------------------------------------
   4. Settings — control plane must know what environment it is in.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
WITH expected AS (
    SELECT * FROM VALUES
        ('ENV_LABEL'), ('CONTROL_PLANE_DATABASE'), ('CONTROL_PLANE_SCHEMA'),
        ('OWNER_ROLE'), ('FIELD_POLICY_DEFAULT')
    AS t(k)
)
SELECT
    'Settings'    AS check_area,
    'DQ_SETTINGS.' || e.k AS check_name,
    IFF(s.setting_key IS NOT NULL AND NULLIF(TRIM(s.setting_value), '') IS NOT NULL,
        'PASS', 'FAIL') AS result,
    COALESCE(s.setting_value, 'NOT SET — re-run 10_dq_control_plane.sql') AS detail
FROM expected e
LEFT JOIN DQ_SETTINGS s ON s.setting_key = e.k;


/* ---------------------------------------------------------------------------
   5. Tasks — orchestration must exist (suspended or running).
   INFORMATION_SCHEMA has no TASKS view; ACCOUNT_USAGE.TASKS is the queryable
   alternative. IMPORTED PRIVILEGES on SNOWFLAKE (granted in 01a) is required.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
WITH task_list AS (
    SELECT task_name, state AS task_state
    FROM SNOWFLAKE.ACCOUNT_USAGE.TASKS
    WHERE UPPER(task_database) = UPPER($DQ_DB)
      AND UPPER(task_schema)   = UPPER($DQ_SCHEMA_NAME)
      AND deleted IS NULL
)
SELECT
    'Orchestration'             AS check_area,
    t.task_name                 AS check_name,
    CASE
      WHEN tl.task_state IS NULL          THEN 'FAIL'
      WHEN UPPER(tl.task_state) = 'SUSPENDED' THEN 'WARN'
      ELSE                                     'PASS'
    END                         AS result,
    CASE
      WHEN tl.task_state IS NULL
        THEN 'Missing — re-run 16_orchestration.sql'
      WHEN UPPER(tl.task_state) = 'SUSPENDED'
        THEN 'SUSPENDED (expected on fresh deploy) — resume when ready: ALTER TASK '
             || $DQ_SCHEMA_FQN || '.' || t.task_name || ' RESUME'
      ELSE 'State: ' || tl.task_state
    END                         AS detail
FROM (VALUES ('TASK_DQ_CYCLE'), ('TASK_DQ_SCORECARD')) t(task_name)
LEFT JOIN task_list tl ON UPPER(tl.task_name) = t.task_name;


/* ---------------------------------------------------------------------------
   6. MONITOR_CONFIG health — if monitors exist, check their attachment state.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
SELECT
    'Monitor config'          AS check_area,
    'Monitors present'        AS check_name,
    CASE
      WHEN COUNT(*) = 0     THEN 'WARN'
      ELSE                       'PASS'
    END                       AS result,
    COUNT(*) || ' monitors configured ('
      || COUNT_IF(is_enabled)  || ' enabled, '
      || COUNT_IF(is_attached) || ' attached)'
      || IFF(COUNT(*) = 0, ' - no monitor bindings found', '')
      AS detail
FROM MONITOR_CONFIG;

INSERT INTO ZZ_VERIFY_RESULTS
SELECT
    'Monitor config'         AS check_area,
    'Enabled but unattached' AS check_name,
    CASE
      WHEN COUNT(*) = 0    THEN 'PASS'
      WHEN COUNT(*) <= 5   THEN 'WARN'
      ELSE                      'FAIL'
    END                      AS result,
    IFF(COUNT(*) = 0,
        'None',
        COUNT(*) || ' monitor(s) are enabled but marked unattached; compare actual target references')
      AS detail
FROM MONITOR_CONFIG
WHERE is_enabled AND NOT is_attached;

INSERT INTO ZZ_VERIFY_RESULTS
SELECT
    'Monitor config'    AS check_area,
    'Monitors without a steward' AS check_name,
    CASE
      WHEN COUNT(*) = 0  THEN 'PASS'
      ELSE                    'WARN'
    END                 AS result,
    IFF(COUNT(*) = 0,
        'All monitors have a steward assigned',
        COUNT(*) || ' monitor(s) have no steward — issues they raise will be unassigned')
      AS detail
FROM MONITOR_CONFIG
WHERE is_enabled AND steward_id IS NULL;


/* ---------------------------------------------------------------------------
   7. RULE_LIBRARY references — every MONITOR_CONFIG rule_id must resolve.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
SELECT
    'Referential integrity' AS check_area,
    'Dangling rule references' AS check_name,
    IFF(COUNT(*) = 0, 'PASS', 'FAIL') AS result,
    IFF(COUNT(*) = 0,
        'All MONITOR_CONFIG.rule_id values resolve in RULE_LIBRARY',
        COUNT(*) || ' MONITOR_CONFIG row(s) reference a rule_id not in RULE_LIBRARY: '
          || LISTAGG(DISTINCT m.rule_id, ', ') WITHIN GROUP (ORDER BY m.rule_id))
      AS detail
FROM MONITOR_CONFIG m
LEFT JOIN RULE_LIBRARY rl ON rl.rule_id = m.rule_id
WHERE rl.rule_id IS NULL;


/* ---------------------------------------------------------------------------
   8. DMF execution — are results actually landing?
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
SELECT
    'Measurements'        AS check_area,
    'History entries in last 7 days' AS check_name,
    CASE
      WHEN COUNT(*) = 0   THEN 'WARN'
      WHEN COUNT(*) < 10  THEN 'WARN'
      ELSE                     'PASS'
    END                   AS result,
    COUNT(*) || ' history entries (may include INLINE) in the last 7 days' AS detail
FROM DMF_RESULT_HISTORY
WHERE snapshotted_at >= DATEADD('day', -7, CURRENT_TIMESTAMP());


/* ---------------------------------------------------------------------------
   9. MONITORED_SCOPE — coverage analysis requires at least one entry.
   --------------------------------------------------------------------------- */
INSERT INTO ZZ_VERIFY_RESULTS
SELECT
    'Coverage'       AS check_area,
    'MONITORED_SCOPE populated' AS check_name,
    IFF(COUNT(*) > 0, 'PASS', 'WARN') AS result,
    IFF(COUNT(*) > 0,
        COUNT(*) || ' scope entry/entries — coverage gap analysis is active',
        'MONITORED_SCOPE is empty. V_MONITORING_COVERAGE returns zero rows. '
          || 'Insert at least one row: (scope_id, scope_database, scope_schema).')
      AS detail
FROM MONITORED_SCOPE
WHERE is_active;


/* ---------------------------------------------------------------------------
   Final summary
   --------------------------------------------------------------------------- */
SELECT
    check_area,
    check_name,
    result,
    detail
FROM ZZ_VERIFY_RESULTS
ORDER BY
    CASE result WHEN 'FAIL' THEN 1 WHEN 'WARN' THEN 2 ELSE 3 END,
    check_area, check_name;

SELECT
    COUNT(*)                             AS total_checks,
    COUNT_IF(result = 'PASS')            AS passed,
    COUNT_IF(result = 'WARN')            AS warnings,
    COUNT_IF(result = 'FAIL')            AS failures,
    CASE
      WHEN COUNT_IF(result = 'FAIL') > 0
        THEN '*** INSTALLATION HAS FAILURES — fix before use ***'
      WHEN COUNT_IF(result = 'WARN') > 0
        THEN 'Diagnostic report has ' || COUNT_IF(result = 'WARN')
             || ' warning(s) — see details above'
      ELSE  'No warnings or failures in this diagnostic report; runtime still unverified'
    END AS summary
FROM ZZ_VERIFY_RESULTS;

DROP TABLE IF EXISTS ZZ_VERIFY_RESULTS;
