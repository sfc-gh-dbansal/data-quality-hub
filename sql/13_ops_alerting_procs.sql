/* ============================================================================
   13 Ops Monitoring, Alerting, Reporting - reference only
   ----------------------------------------------------------------------------
   Do not install for the DEV pilot. These procedures include pipeline health
   checks, broad procedure grants, and an outbound notification path.

   All checks read INFORMATION_SCHEMA table functions rather than ACCOUNT_USAGE
   views, because ACCOUNT_USAGE has up to ~2h latency and an operational alert
   two hours late is not an operational alert.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);

SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;

/* ===========================================================================
   OPS HEALTH COLLECTION
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_COLLECT_OPS_HEALTH()
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Evaluates every enabled ops monitor (tasks, dynamic tables, procedures) and appends to OPS_HEALTH_LOG'
EXECUTE AS OWNER
AS
$$
DECLARE
    v_rows NUMBER DEFAULT 0;
BEGIN
    /* ---- Dynamic tables: last refresh state, lag, and refresh mode -------
       One pass over refresh history, reduced to the latest refresh per object,
       then joined to config so each configured check_type is evaluated. */
    INSERT INTO OPS_HEALTH_LOG
        (ops_monitor_id, object_fqn, object_type, check_type, status,
         observed_value, threshold_value, detail)
    WITH latest_refresh AS (
        SELECT *
        FROM (
            SELECT DATABASE_NAME, SCHEMA_NAME, NAME, STATE, REFRESH_ACTION,
                   REFRESH_START_TIME, REFRESH_END_TIME, DATA_TIMESTAMP,
                   ROW_NUMBER() OVER (
                     PARTITION BY DATABASE_NAME, SCHEMA_NAME, NAME
                     ORDER BY REFRESH_START_TIME DESC
                   ) AS rn
            /* INFORMATION_SCHEMA.DYNAMIC_TABLE_REFRESH_HISTORY() returns
               ACCOUNT-WIDE rows regardless of which database's
               INFORMATION_SCHEMA it is called through — verified: called from one
               database it returns dynamic tables belonging to others. So it is
               left unqualified (resolving to this procedure's own database) and
               scoped by configuration rather than by a database name, which is
               what makes ops monitoring work across every database a deployment
               watches. */
            FROM TABLE(INFORMATION_SCHEMA.DYNAMIC_TABLE_REFRESH_HISTORY())
            WHERE DATABASE_NAME IN (
                    SELECT DISTINCT object_database FROM OPS_MONITOR_CONFIG
                     WHERE is_enabled AND object_type = 'DYNAMIC_TABLE'
                  )
        )
        WHERE rn = 1
    )
    SELECT
        c.ops_monitor_id,
        c.object_database || '.' || c.object_schema || '.' || c.object_name,
        c.object_type,
        c.check_type,
        CASE c.check_type
          WHEN 'FAILURE' THEN
            CASE WHEN r.STATE IS NULL             THEN 'UNKNOWN'
                 WHEN r.STATE = 'FAILED'          THEN 'FAILED'
                 WHEN r.STATE = 'UPSTREAM_FAILED' THEN 'FAILED'
                 ELSE 'HEALTHY' END
          WHEN 'LAG_BREACH' THEN
            CASE WHEN r.DATA_TIMESTAMP IS NULL THEN 'UNKNOWN'
                 WHEN DATEDIFF('second', r.DATA_TIMESTAMP, CURRENT_TIMESTAMP())
                      > (c.threshold_value * 60) THEN 'FAILED'
                 WHEN DATEDIFF('second', r.DATA_TIMESTAMP, CURRENT_TIMESTAMP())
                      > (c.threshold_value * 60 * 0.75) THEN 'WARNING'
                 ELSE 'HEALTHY' END
          WHEN 'REFRESH_MODE_DEGRADED' THEN
            /* A DT silently falling back from incremental to full refresh is a
               cost and latency regression worth investigating. */
            CASE WHEN r.REFRESH_ACTION IS NULL   THEN 'UNKNOWN'
                 WHEN r.REFRESH_ACTION = 'FULL'  THEN 'WARNING'
                 ELSE 'HEALTHY' END
          ELSE 'UNKNOWN'
        END,
        CASE c.check_type
          WHEN 'LAG_BREACH' THEN DATEDIFF('second', r.DATA_TIMESTAMP, CURRENT_TIMESTAMP()) / 60.0
          ELSE NULL
        END,
        c.threshold_value,
        OBJECT_CONSTRUCT('state', r.STATE,
                         'refresh_action', r.REFRESH_ACTION,
                         'data_timestamp', TO_VARCHAR(r.DATA_TIMESTAMP),
                         'refresh_end', TO_VARCHAR(r.REFRESH_END_TIME))
    FROM OPS_MONITOR_CONFIG c
    LEFT JOIN latest_refresh r
           ON r.DATABASE_NAME = c.object_database
          AND r.SCHEMA_NAME   = c.object_schema
          AND r.NAME          = c.object_name
    WHERE c.is_enabled
      AND c.object_type = 'DYNAMIC_TABLE';

    v_rows := SQLROWCOUNT;

    /* ---- Tasks: last run state and whether it ran at all ---------------- */
    INSERT INTO OPS_HEALTH_LOG
        (ops_monitor_id, object_fqn, object_type, check_type, status,
         observed_value, threshold_value, detail)
    WITH latest_task AS (
        SELECT *
        FROM (
            SELECT DATABASE_NAME, SCHEMA_NAME, NAME, STATE,
                   SCHEDULED_TIME, COMPLETED_TIME, ERROR_MESSAGE,
                   ROW_NUMBER() OVER (
                     PARTITION BY DATABASE_NAME, SCHEMA_NAME, NAME
                     ORDER BY SCHEDULED_TIME DESC
                   ) AS rn
            /* Account-wide, as with the refresh history above. */
            FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY())
            WHERE DATABASE_NAME IN (
                    SELECT DISTINCT object_database FROM OPS_MONITOR_CONFIG
                     WHERE is_enabled AND object_type = 'TASK'
                  )
              AND STATE <> 'SCHEDULED'
        )
        WHERE rn = 1
    )
    SELECT
        c.ops_monitor_id,
        c.object_database || '.' || c.object_schema || '.' || c.object_name,
        c.object_type,
        c.check_type,
        CASE c.check_type
          WHEN 'FAILURE' THEN
            CASE WHEN t.STATE IS NULL      THEN 'UNKNOWN'
                 WHEN t.STATE = 'FAILED'   THEN 'FAILED'
                 WHEN t.STATE = 'CANCELLED' THEN 'WARNING'
                 ELSE 'HEALTHY' END
          WHEN 'NOT_RUN' THEN
            CASE WHEN t.COMPLETED_TIME IS NULL THEN 'UNKNOWN'
                 WHEN DATEDIFF('minute', t.COMPLETED_TIME, CURRENT_TIMESTAMP())
                      > c.threshold_value THEN 'FAILED'
                 ELSE 'HEALTHY' END
          ELSE 'UNKNOWN'
        END,
        CASE c.check_type
          WHEN 'NOT_RUN' THEN DATEDIFF('minute', t.COMPLETED_TIME, CURRENT_TIMESTAMP())
          ELSE NULL
        END,
        c.threshold_value,
        OBJECT_CONSTRUCT('state', t.STATE,
                         'completed_time', TO_VARCHAR(t.COMPLETED_TIME),
                         'error_message', t.ERROR_MESSAGE)
    FROM OPS_MONITOR_CONFIG c
    LEFT JOIN latest_task t
           ON t.DATABASE_NAME = c.object_database
          AND t.SCHEMA_NAME   = c.object_schema
          AND t.NAME          = c.object_name
    WHERE c.is_enabled
      AND c.object_type = 'TASK';

    v_rows := v_rows + SQLROWCOUNT;

    /* ---- Stored procedures: failures in recent query history ------------
       Uses ACCOUNT_USAGE.QUERY_HISTORY rather than the INFORMATION_SCHEMA
       table functions. QUERY_HISTORY_BY_SESSION and QUERY_HISTORY require
       current-user/session context, which is not available inside a stored
       procedure ("Requested information on the current user is not
       accessible"). ACCOUNT_USAGE carries up to ~45 minutes of latency, which
       is acceptable for procedure failure detection but would not be for the
       task and dynamic table checks above — those stay on INFORMATION_SCHEMA. */
    INSERT INTO OPS_HEALTH_LOG
        (ops_monitor_id, object_fqn, object_type, check_type, status,
         observed_value, threshold_value, detail)
    WITH proc_runs AS (
        SELECT QUERY_TEXT, ERROR_MESSAGE, EXECUTION_STATUS, START_TIME,
               TOTAL_ELAPSED_TIME / 1000.0 AS elapsed_sec
        FROM SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY
        WHERE START_TIME >= DATEADD('hour', -24, CURRENT_TIMESTAMP())
          AND DATABASE_NAME IN (
                SELECT DISTINCT object_database FROM OPS_MONITOR_CONFIG
                 WHERE is_enabled AND object_type = 'PROCEDURE'
              )
    )
    SELECT
        c.ops_monitor_id,
        c.object_database || '.' || c.object_schema || '.' || c.object_name,
        c.object_type,
        c.check_type,
        CASE
          WHEN COUNT(p.QUERY_TEXT) = 0 THEN 'UNKNOWN'
          WHEN COUNT_IF(p.EXECUTION_STATUS = 'FAIL') > 0 THEN 'FAILED'
          ELSE 'HEALTHY'
        END,
        COUNT_IF(p.EXECUTION_STATUS = 'FAIL'),
        c.threshold_value,
        OBJECT_CONSTRUCT('runs_24h', COUNT(p.QUERY_TEXT),
                         'failures_24h', COUNT_IF(p.EXECUTION_STATUS = 'FAIL'),
                         'avg_elapsed_sec', ROUND(AVG(p.elapsed_sec), 2),
                         'last_error', MAX(p.ERROR_MESSAGE),
                         'source', 'ACCOUNT_USAGE.QUERY_HISTORY (latency up to ~45m)')
    FROM OPS_MONITOR_CONFIG c
    LEFT JOIN proc_runs p
           ON UPPER(p.QUERY_TEXT) LIKE '%' || UPPER(c.object_name) || '%'
    WHERE c.is_enabled
      AND c.object_type = 'PROCEDURE'
    GROUP BY c.ops_monitor_id, c.object_database, c.object_schema, c.object_name,
             c.object_type, c.check_type, c.threshold_value;

    v_rows := v_rows + SQLROWCOUNT;

    RETURN 'Collected ' || :v_rows || ' ops health checks';
END;
$$;

/* ===========================================================================
   ALERTING
   =========================================================================== */

/* Builds the digest body and records it. Sending is attempted only when a
   notification integration is configured, so the framework is safe to deploy
   before Henry approves an integration — nothing silently fails. */
CREATE OR REPLACE PROCEDURE SP_SEND_DQ_DIGEST(P_ALERT_ID VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Composes and dispatches the issue digest for one alert definition'
EXECUTE AS OWNER
AS
$$
DECLARE
    v_name        VARCHAR;
    v_channel     VARCHAR;
    v_recipients  VARCHAR;
    v_integration VARCHAR;
    v_sev         VARCHAR;
    v_dom         VARCHAR;
    v_min         NUMBER;
    v_count       NUMBER;
    v_body        VARCHAR;
    v_subject     VARCHAR;
    v_status      VARCHAR DEFAULT 'SENT';
    v_err         VARCHAR;
    v_type        VARCHAR;
    v_env         VARCHAR;
    v_noun        VARCHAR;
BEGIN
    SELECT alert_name, channel, recipients, notification_integration,
           severity_filter, domain_filter, COALESCE(min_issue_count, 1),
           UPPER(COALESCE(alert_type, 'DQ_ISSUE'))
      INTO v_name, v_channel, v_recipients, v_integration, v_sev, v_dom, v_min, v_type
      FROM ALERT_CONFIG
     WHERE alert_id = :P_ALERT_ID;

    IF (v_name IS NULL) THEN
        RETURN 'ERROR: alert ' || :P_ALERT_ID || ' not found';
    END IF;

    /* Environment label, so a DEV digest is never mistaken for a PROD one.
       Read from DQ_SETTINGS rather than a session variable: session variables do
       not exist when a procedure is executed by an alert or a task, only in the
       session that created it. */
    SELECT COALESCE(MAX(setting_value), 'DQ')
      INTO v_env
      FROM DQ_SETTINGS WHERE setting_key = 'ENV_LABEL';

    /* -----------------------------------------------------------------------
       The payload must match the trigger.

       SP_DEPLOY_ALERT builds a different firing condition per alert_type: an
       SLA alert fires on sla_state = 'BREACHED', an ops alert on a failed
       pipeline object. Previously this procedure ignored alert_type entirely and
       always reported open DQ issues filtered by severity and domain — so those
       alerts fired at exactly the right moment and then described the wrong
       thing. A pipeline-failure alert would arrive listing thirty-two unrelated
       data quality issues, which is worse than no alert: it trains people to
       distrust the channel.

       Each branch below counts and describes the same population its trigger
       condition selects.
       ----------------------------------------------------------------------- */
    IF (v_type = 'OPS_FAILURE') THEN
        SELECT COUNT(*)
          INTO v_count
          FROM V_OPS_HEALTH_CURRENT
         WHERE status = 'FAILED'
           AND (:v_dom IS NULL OR ARRAY_CONTAINS(domain::VARIANT, SPLIT(:v_dom, ',')));
        v_noun := 'failing pipeline object(s)';
    ELSEIF (v_type = 'SLA_BREACH') THEN
        SELECT COUNT(*)
          INTO v_count
          FROM V_ISSUES_OPEN
         WHERE sla_state = 'BREACHED'
           AND (:v_sev IS NULL OR ARRAY_CONTAINS(severity::VARIANT, SPLIT(:v_sev, ',')))
           AND (:v_dom IS NULL OR ARRAY_CONTAINS(domain::VARIANT,   SPLIT(:v_dom, ',')));
        v_noun := 'SLA breach(es)';
    ELSE
        /* Filters are stored as CSV; NULL means "no filter". */
        SELECT COUNT(*)
          INTO v_count
          FROM V_ISSUES_OPEN
         WHERE (:v_sev IS NULL OR ARRAY_CONTAINS(severity::VARIANT, SPLIT(:v_sev, ',')))
           AND (:v_dom IS NULL OR ARRAY_CONTAINS(domain::VARIANT,   SPLIT(:v_dom, ',')));
        v_noun := 'open issue(s)';
    END IF;

    IF (v_count < v_min) THEN
        INSERT INTO NOTIFICATION_LOG (alert_id, channel, recipients, subject, body, issue_count, status)
        SELECT :P_ALERT_ID, :v_channel, :v_recipients,
               'suppressed', 'Matching records (' || :v_count || ') below min_issue_count (' || :v_min || ')',
               :v_count, 'SUPPRESSED';
        RETURN 'Suppressed: ' || :v_count || ' < threshold ' || :v_min;
    END IF;

    v_subject := '[' || v_env || '] ' || v_name || ' — ' || v_count || ' ' || v_noun;

    IF (v_type = 'OPS_FAILURE') THEN
        SELECT LISTAGG(
                 '• [' || COALESCE(severity, 'UNKNOWN') || '] ' || object_type ||
                 ' ' || object_fqn || ' — ' || check_type || ' failed' ||
                 COALESCE(' (observed ' || observed_value ||
                          COALESCE(' vs threshold ' || threshold_value, '') || ')', '') ||
                 COALESCE(' | steward: ' || steward_id, ' | steward: unassigned') ||
                 ' | last checked ' || TO_VARCHAR(collected_at),
                 '\n'
               ) WITHIN GROUP (ORDER BY
                 CASE severity WHEN 'CRITICAL' THEN 1 WHEN 'HIGH' THEN 2
                               WHEN 'MEDIUM' THEN 3 ELSE 4 END,
                 object_fqn)
          INTO v_body
          FROM V_OPS_HEALTH_CURRENT
         WHERE status = 'FAILED'
           AND (:v_dom IS NULL OR ARRAY_CONTAINS(domain::VARIANT, SPLIT(:v_dom, ',')));

        v_body := 'Pipeline objects currently failing their health check:' || CHAR(10) || CHAR(10)
                  || COALESCE(v_body, '(none)') || CHAR(10) || CHAR(10)
                  || 'Data quality checks on downstream objects may still be passing '
                  || 'against stale data. Investigate the pipeline before trusting them.';
    ELSE
        SELECT LISTAGG(
                 '• [' || severity || '] ' || rule_name || ' on ' || target_fqn ||
                 COALESCE(' (' || target_column || ')', '') ||
                 ' — measured ' || measured_value ||
                 ', expected ' || threshold_operator || ' ' || threshold_value ||
                 ' | steward: ' || COALESCE(steward_name, 'unassigned') ||
                 ' | SLA: ' || sla_state,
                 /* Delimiter must be a literal constant — LISTAGG rejects a function
                    call here ("argument to function LISTAGG needs to be constant"),
                    so CHAR(10) fails even though it is valid in plain concatenation
                    below. The procedure body is only parsed at execution time, so
                    this compiles at CREATE and fails on first fire. */
                 '\n'
               ) WITHIN GROUP (ORDER BY
                 CASE severity WHEN 'CRITICAL' THEN 1 WHEN 'HIGH' THEN 2
                               WHEN 'MEDIUM' THEN 3 ELSE 4 END,
                 age_hours DESC)
          INTO v_body
          FROM V_ISSUES_OPEN
         WHERE (:v_type <> 'SLA_BREACH' OR sla_state = 'BREACHED')
           AND (:v_sev IS NULL OR ARRAY_CONTAINS(severity::VARIANT, SPLIT(:v_sev, ',')))
           AND (:v_dom IS NULL OR ARRAY_CONTAINS(domain::VARIANT,   SPLIT(:v_dom, ',')));

        v_body := IFF(:v_type = 'SLA_BREACH',
                      'Data quality issues that have breached their remediation SLA:',
                      'Open data quality issues requiring steward action:')
                  || CHAR(10) || CHAR(10)
                  || COALESCE(v_body, '(none)') || CHAR(10) || CHAR(10)
                  || 'Review and resolve in the Data Quality Command Center.';
    END IF;

    IF (v_channel = 'EMAIL' AND v_integration IS NOT NULL) THEN
        BEGIN
            CALL SYSTEM$SEND_EMAIL(:v_integration, :v_recipients, :v_subject, :v_body);
        EXCEPTION
            WHEN OTHER THEN
                v_status := 'FAILED';
                v_err    := SQLERRM;
        END;
    ELSEIF (v_channel <> 'TABLE_ONLY' AND v_integration IS NULL) THEN
        v_status := 'FAILED';
        v_err    := 'Channel ' || v_channel || ' requested but no notification_integration configured';
    END IF;

    INSERT INTO NOTIFICATION_LOG (alert_id, channel, recipients, subject, body, issue_count, status, error_message)
    SELECT :P_ALERT_ID, :v_channel, :v_recipients, :v_subject, :v_body, :v_count, :v_status, :v_err;

    UPDATE ALERT_CONFIG
       SET last_fired_at = CURRENT_TIMESTAMP(), fire_count = COALESCE(fire_count, 0) + 1
     WHERE alert_id = :P_ALERT_ID;

    RETURN v_status || ': ' || v_subject;
END;
$$;

/* Materialises an ALERT_CONFIG row into a real Snowflake ALERT object. */
CREATE OR REPLACE PROCEDURE SP_DEPLOY_ALERT(P_ALERT_ID VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Creates or replaces the Snowflake ALERT object for an alert definition and resumes it'
AS
$$
DECLARE
    v_alert_name VARCHAR;
    v_schedule   VARCHAR;
    v_sev        VARCHAR;
    v_dom        VARCHAR;
    v_min        NUMBER;
    v_type       VARCHAR;
    v_enabled    BOOLEAN;
    v_obj        VARCHAR;
    v_cond       VARCHAR;
    v_sql        VARCHAR;
    v_cp         VARCHAR;
    v_wh         VARCHAR;
BEGIN
    SELECT alert_name, COALESCE(schedule, '30 MINUTE'), severity_filter, domain_filter,
           COALESCE(min_issue_count, 1), alert_type, is_enabled
      INTO v_alert_name, v_schedule, v_sev, v_dom, v_min, v_type, v_enabled
      FROM ALERT_CONFIG
     WHERE alert_id = :P_ALERT_ID;

    IF (v_alert_name IS NULL) THEN
        RETURN 'ERROR: alert ' || :P_ALERT_ID || ' not found';
    END IF;

    /* The generated ALERT object holds DDL text that must name the control plane
       and a warehouse explicitly — an alert executes on its own, with no session
       context to inherit.

       Both come from DQ_SETTINGS rather than CURRENT_DATABASE()/CURRENT_SCHEMA().
       This procedure runs with caller's rights, so CURRENT_SCHEMA() would reflect
       whoever invoked it, which may not be the control plane at all. Session
       variables are no use either: they exist only in the session that created
       the procedure, not when a task or alert later executes it. */
    SELECT MAX(IFF(setting_key = 'CONTROL_PLANE_DATABASE', setting_value, NULL))
             || '.' ||
           MAX(IFF(setting_key = 'CONTROL_PLANE_SCHEMA',   setting_value, NULL)),
           MAX(IFF(setting_key = 'DEFAULT_WAREHOUSE',      setting_value, NULL))
      INTO v_cp, v_wh
      FROM DQ_SETTINGS;

    IF (v_cp IS NULL OR v_wh IS NULL OR CONTAINS(v_cp, 'NULL')) THEN
        RETURN 'ERROR: DQ_SETTINGS is missing CONTROL_PLANE_DATABASE, '
            || 'CONTROL_PLANE_SCHEMA or DEFAULT_WAREHOUSE. Re-run '
            || 'sql/10_dq_control_plane.sql with an environment config loaded.';
    END IF;

    v_obj := v_cp || '.ALRT_' || REGEXP_REPLACE(UPPER(v_alert_name), '[^A-Z0-9]', '_');

    /* Condition differs by alert type. Each returns rows only when the alert
       should fire, which is what Snowflake's IF(EXISTS(...)) expects.

       Keep these in step with the branches in SP_SEND_DQ_DIGEST: the condition
       decides WHEN an alert fires, the digest decides WHAT it says, and if they
       describe different populations the alert is actively misleading. */
    v_cond := CASE v_type
      WHEN 'SLA_BREACH' THEN
        'SELECT 1 FROM ' || v_cp || '.V_ISSUES_OPEN WHERE sla_state = ''BREACHED'''
        || IFF(v_sev IS NOT NULL, ' AND severity IN (''' || REPLACE(v_sev, ',', ''',''') || ''')', '')
        || IFF(v_dom IS NOT NULL, ' AND domain   IN (''' || REPLACE(v_dom, ',', ''',''') || ''')', '')
      WHEN 'OPS_FAILURE' THEN
        'SELECT 1 FROM ' || v_cp || '.V_OPS_HEALTH_CURRENT WHERE status = ''FAILED'''
        || IFF(v_dom IS NOT NULL, ' AND domain   IN (''' || REPLACE(v_dom, ',', ''',''') || ''')', '')
      ELSE
        'SELECT 1 FROM ' || v_cp || '.V_ISSUES_OPEN WHERE 1=1'
        || IFF(v_sev IS NOT NULL, ' AND severity IN (''' || REPLACE(v_sev, ',', ''',''') || ''')', '')
        || IFF(v_dom IS NOT NULL, ' AND domain   IN (''' || REPLACE(v_dom, ',', ''',''') || ''')', '')
    END;

    /* HAVING on a windowless aggregate lets min_issue_count gate the alert
       inside the condition itself, so Snowflake does not fire at all below it. */
    v_cond := 'SELECT 1 FROM (' || v_cond || ') HAVING COUNT(*) >= ' || v_min;

    v_sql := 'CREATE OR REPLACE ALERT ' || v_obj
          || ' WAREHOUSE = ' || v_wh
          || ' SCHEDULE = ''' || v_schedule || ''''
          || ' COMMENT = ''Managed by the DQ framework — alert_id ' || :P_ALERT_ID || ''''
          || ' IF (EXISTS (' || v_cond || '))'
          || ' THEN CALL ' || v_cp || '.SP_SEND_DQ_DIGEST(''' || :P_ALERT_ID || ''')';

    BEGIN
        EXECUTE IMMEDIATE :v_sql;
    EXCEPTION
        WHEN OTHER THEN
            RETURN 'ERROR creating alert: ' || SQLERRM;
    END;

    /* Alerts are created suspended and must be explicitly resumed. */
    IF (v_enabled) THEN
        v_sql := 'ALTER ALERT ' || v_obj || ' RESUME';
        BEGIN
            EXECUTE IMMEDIATE :v_sql;
        EXCEPTION
            WHEN OTHER THEN
                RETURN 'Created but could not resume: ' || SQLERRM;
        END;
    END IF;

    UPDATE ALERT_CONFIG
       SET snowflake_alert_name = :v_obj, is_deployed = TRUE
     WHERE alert_id = :P_ALERT_ID;

    RETURN 'Deployed alert ' || :v_obj || ' (' || IFF(:v_enabled, 'RESUMED', 'SUSPENDED') || ')';
END;
$$;

CREATE OR REPLACE PROCEDURE SP_SET_ALERT_ENABLED(P_ALERT_ID VARCHAR, P_ENABLED BOOLEAN)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Resumes or suspends the deployed Snowflake ALERT object'
AS
$$
DECLARE
    v_obj VARCHAR;
    v_sql VARCHAR;
BEGIN
    SELECT snowflake_alert_name INTO v_obj FROM ALERT_CONFIG WHERE alert_id = :P_ALERT_ID;

    IF (v_obj IS NULL) THEN
        UPDATE ALERT_CONFIG SET is_enabled = :P_ENABLED WHERE alert_id = :P_ALERT_ID;
        RETURN 'Alert not yet deployed; config updated only';
    END IF;

    v_sql := 'ALTER ALERT ' || v_obj || IFF(:P_ENABLED, ' RESUME', ' SUSPEND');
    BEGIN
        EXECUTE IMMEDIATE :v_sql;
    EXCEPTION
        WHEN OTHER THEN
            RETURN 'ERROR: ' || SQLERRM;
    END;

    UPDATE ALERT_CONFIG SET is_enabled = :P_ENABLED WHERE alert_id = :P_ALERT_ID;
    RETURN 'Alert ' || :v_obj || IFF(:P_ENABLED, ' resumed', ' suspended');
END;
$$;

/* ===========================================================================
   REPORTING
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_SNAPSHOT_SCORECARD()
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Writes daily health rollups at account, domain and layer grain for trend reporting'
AS
$$
DECLARE
    v_rows NUMBER;
BEGIN
    /* Idempotent per day: re-running replaces today's snapshot. */
    DELETE FROM SCORECARD_SNAPSHOT WHERE snapshot_date = CURRENT_DATE();

    INSERT INTO SCORECARD_SNAPSHOT
        (snapshot_date, grain, grain_value, monitors_evaluated, monitors_passing,
         monitors_failing, health_score, open_issues, critical_issues, sla_breaches, mttr_hours)
    WITH mon AS (
        SELECT domain, layer, evaluation_status FROM V_MONITOR_LATEST_RESULT WHERE is_enabled
    ), iss AS (
        SELECT domain, layer, severity, sla_state FROM V_ISSUES_OPEN
    ), mttr AS (
        SELECT AVG(DATEDIFF('hour', detected_at, resolved_at))::FLOAT AS h
        FROM ISSUE_LOG
        WHERE resolved_at >= DATEADD('day', -30, CURRENT_TIMESTAMP())
    )
    SELECT CURRENT_DATE(), 'ACCOUNT', 'ALL',
           COUNT(*), COUNT_IF(evaluation_status='PASS'), COUNT_IF(evaluation_status='FAIL'),
           ROUND(100.0*COUNT_IF(evaluation_status='PASS')
                 /NULLIF(COUNT_IF(evaluation_status IN ('PASS','FAIL')),0),1),
           (SELECT COUNT(*) FROM iss),
           (SELECT COUNT_IF(severity='CRITICAL') FROM iss),
           (SELECT COUNT_IF(sla_state='BREACHED') FROM iss),
           (SELECT h FROM mttr)
    FROM mon
    UNION ALL
    SELECT CURRENT_DATE(), 'DOMAIN', COALESCE(m.domain,'UNASSIGNED'),
           COUNT(*), COUNT_IF(m.evaluation_status='PASS'), COUNT_IF(m.evaluation_status='FAIL'),
           ROUND(100.0*COUNT_IF(m.evaluation_status='PASS')
                 /NULLIF(COUNT_IF(m.evaluation_status IN ('PASS','FAIL')),0),1),
           (SELECT COUNT(*) FROM iss i WHERE COALESCE(i.domain,'UNASSIGNED')=COALESCE(m.domain,'UNASSIGNED')),
           (SELECT COUNT_IF(i.severity='CRITICAL') FROM iss i WHERE COALESCE(i.domain,'UNASSIGNED')=COALESCE(m.domain,'UNASSIGNED')),
           (SELECT COUNT_IF(i.sla_state='BREACHED') FROM iss i WHERE COALESCE(i.domain,'UNASSIGNED')=COALESCE(m.domain,'UNASSIGNED')),
           NULL
    FROM mon m GROUP BY m.domain
    UNION ALL
    SELECT CURRENT_DATE(), 'LAYER', COALESCE(m.layer,'UNASSIGNED'),
           COUNT(*), COUNT_IF(m.evaluation_status='PASS'), COUNT_IF(m.evaluation_status='FAIL'),
           ROUND(100.0*COUNT_IF(m.evaluation_status='PASS')
                 /NULLIF(COUNT_IF(m.evaluation_status IN ('PASS','FAIL')),0),1),
           NULL, NULL, NULL, NULL
    FROM mon m GROUP BY m.layer;

    v_rows := SQLROWCOUNT;
    RETURN 'Wrote ' || :v_rows || ' scorecard rows for ' || CURRENT_DATE();
END;
$$;

/* ===========================================================================
   ORCHESTRATION — one call the task (or a human) can run end to end
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_RUN_DQ_CYCLE()
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Full cycle: snapshot DMF results, evaluate monitors, collect ops health, refresh scorecard'
AS
$$
DECLARE
    r1 VARCHAR; r2 VARCHAR; r3 VARCHAR; r4 VARCHAR;
BEGIN
    r1 := (CALL SP_SNAPSHOT_DMF_RESULTS(48));
    r2 := (CALL SP_EVALUATE_MONITORS());
    r3 := (CALL SP_COLLECT_OPS_HEALTH());
    r4 := (CALL SP_SNAPSHOT_SCORECARD());
    RETURN r1 || ' || ' || r2 || ' || ' || r3 || ' || ' || r4;
END;
$$;

/* --- Grant execution to the framework roles ------------------------------
   Owner and engineer get everything in the schema, now and in future.
   --------------------------------------------------------------------------- */
SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;

GRANT USAGE ON ALL    PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON FUTURE PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON ALL    PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT USAGE ON FUTURE PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);

/* Stewards get NAMED procedures only — never ALL, and never FUTURE.

   A steward may record remediation and revalidate an issue. A steward may not
   attach, detach, change a schedule or deploy an alert. The distinction matters:
   with USAGE on all procedures, a steward could call SP_DETACH_MONITOR and
   silently switch off the check reporting their own issue, and the audit trail
   would show nothing unusual.

   A FUTURE grant would be worse still — it would silently hand stewards every
   procedure added from here on, including ones written after whoever made this
   decision has moved on.

   Granted through EXECUTE IMMEDIATE because GRANT does not accept IDENTIFIER()
   for a procedure with an argument list, so the fully-qualified name has to be
   assembled as text.

   If you add a procedure stewards should be able to call, add it here. That the
   list is explicit is the point. */
EXECUTE IMMEDIATE $$
DECLARE
    v_granted VARCHAR DEFAULT '';
BEGIN
    LET c CURSOR FOR
        SELECT proc_signature FROM (
            SELECT * FROM VALUES
                ('SP_RECORD_REMEDIATION(VARCHAR, VARCHAR, VARCHAR, VARCHAR, VARCHAR)'),
                ('SP_REVALIDATE_ISSUE(VARCHAR)')
            AS t(proc_signature)
        );
    FOR rec IN c DO
        LET sig VARCHAR := rec.proc_signature;
        EXECUTE IMMEDIATE
            'GRANT USAGE ON PROCEDURE ' || $DQ_DB || '.' || $DQ_SCHEMA_NAME
            || '.' || sig || ' TO ROLE ' || $DQ_STEWARD_ROLE;
        v_granted := v_granted || SPLIT_PART(sig, '(', 1) || ' ';
    END FOR;
    RETURN 'Steward granted: ' || TRIM(v_granted);
END;
$$;

SELECT 'Ops, alerting and reporting procedures created' AS status;
