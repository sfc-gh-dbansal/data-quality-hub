/* ============================================================================
   12 Stored Procedures - reference only
   ----------------------------------------------------------------------------
   Do not grant these procedures to the pilot app as written. Review the
   privileges, bound inputs, target allowlists, and assignment/actor checks
   in docs/EXTENDING.md before adapting any procedure.

   Procedure map
   -------------
   Registration   SP_REGISTER_MONITOR, SP_SET_MONITOR_ENABLED
   Attachment     SP_ATTACH_MONITOR, SP_DETACH_MONITOR, SP_SYNC_ATTACHMENTS
   Ingestion      SP_SNAPSHOT_DMF_RESULTS
   Detection      SP_EVALUATE_MONITORS
   Remediation    SP_RECORD_REMEDIATION, SP_REVALIDATE_ISSUE
   Ops            SP_COLLECT_OPS_HEALTH
   Alerting       SP_DEPLOY_ALERT, SP_SEND_DQ_DIGEST
   Reporting      SP_SNAPSHOT_SCORECARD
   Orchestration  SP_RUN_DQ_CYCLE
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);

SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;

/* ===========================================================================
   REGISTRATION
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_REGISTER_MONITOR(
    P_RULE_ID          VARCHAR,
    P_TARGET_DATABASE  VARCHAR,
    P_TARGET_SCHEMA    VARCHAR,
    P_TARGET_OBJECT    VARCHAR,
    P_TARGET_OBJECT_TYPE VARCHAR,
    P_TARGET_COLUMN    VARCHAR,
    P_TARGET_ARGUMENTS VARCHAR,
    P_SCHEDULE         VARCHAR,
    P_THRESHOLD_OPERATOR VARCHAR,
    P_THRESHOLD_VALUE  FLOAT,
    P_SEVERITY         VARCHAR,
    P_DOMAIN           VARCHAR,
    P_LAYER            VARCHAR,
    P_STEWARD_ID       VARCHAR,
    P_SLA_HOURS        NUMBER,
    P_BUSINESS_CONTEXT VARCHAR,
    P_AUTO_ATTACH      BOOLEAN
)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Registers a rule against an object. Returns the monitor_id. Optionally attaches the DMF immediately.'
AS
$$
DECLARE
    v_monitor_id VARCHAR;
    v_attach_msg VARCHAR DEFAULT 'not attached';
BEGIN
    /* Deterministic id from the natural key: re-registering the same rule on the
       same target updates rather than duplicating. */
    v_monitor_id := 'MON_' || SUBSTR(SHA2(UPPER(
        :P_RULE_ID || '|' || :P_TARGET_DATABASE || '|' || :P_TARGET_SCHEMA || '|' ||
        :P_TARGET_OBJECT || '|' || COALESCE(:P_TARGET_COLUMN, '~') || '|' ||
        COALESCE(:P_TARGET_ARGUMENTS, '~')
    )), 1, 16);

    MERGE INTO MONITOR_CONFIG t
    USING (SELECT :v_monitor_id AS monitor_id) s
       ON t.monitor_id = s.monitor_id
    WHEN MATCHED THEN UPDATE SET
        t.schedule           = :P_SCHEDULE,
        t.threshold_operator = :P_THRESHOLD_OPERATOR,
        t.threshold_value    = :P_THRESHOLD_VALUE,
        t.severity           = :P_SEVERITY,
        t.domain             = :P_DOMAIN,
        t.layer              = :P_LAYER,
        t.steward_id         = :P_STEWARD_ID,
        t.sla_hours          = :P_SLA_HOURS,
        t.business_context   = :P_BUSINESS_CONTEXT,
        t.is_enabled         = TRUE,
        t.updated_at         = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN INSERT (
        monitor_id, rule_id, target_database, target_schema, target_object,
        target_object_type, target_column, target_arguments, schedule,
        threshold_operator, threshold_value, severity, domain, layer,
        steward_id, sla_hours, business_context, is_enabled, is_attached
    ) VALUES (
        :v_monitor_id, :P_RULE_ID, :P_TARGET_DATABASE, :P_TARGET_SCHEMA, :P_TARGET_OBJECT,
        COALESCE(:P_TARGET_OBJECT_TYPE, 'TABLE'), :P_TARGET_COLUMN, :P_TARGET_ARGUMENTS,
        COALESCE(:P_SCHEDULE, '60 MINUTE'), COALESCE(:P_THRESHOLD_OPERATOR, '<='),
        COALESCE(:P_THRESHOLD_VALUE, 0), COALESCE(:P_SEVERITY, 'MEDIUM'),
        :P_DOMAIN, :P_LAYER, :P_STEWARD_ID, COALESCE(:P_SLA_HOURS, 24),
        :P_BUSINESS_CONTEXT, TRUE, FALSE
    );

    IF (:P_AUTO_ATTACH) THEN
        v_attach_msg := (CALL SP_ATTACH_MONITOR(:v_monitor_id));
    END IF;

    RETURN :v_monitor_id || ' | ' || :v_attach_msg;
END;
$$;

CREATE OR REPLACE PROCEDURE SP_SET_MONITOR_ENABLED(P_MONITOR_ID VARCHAR, P_ENABLED BOOLEAN)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Logical enable/disable. Does not detach the DMF; use SP_DETACH_MONITOR to stop billing.'
AS
$$
BEGIN
    UPDATE MONITOR_CONFIG
       SET is_enabled = :P_ENABLED, updated_at = CURRENT_TIMESTAMP()
     WHERE monitor_id = :P_MONITOR_ID;
    RETURN 'Monitor ' || :P_MONITOR_ID || ' enabled=' || :P_ENABLED;
END;
$$;

/* ===========================================================================
   ATTACHMENT — translates MONITOR_CONFIG rows into Snowflake DDL
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_ATTACH_MONITOR(P_MONITOR_ID VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Attaches the configured DMF at table or schema level and sets the evaluation schedule'
AS
$$
DECLARE
    v_fqn        VARCHAR;
    v_obj_kw     VARCHAR;
    v_metric     VARCHAR;
    v_scope      VARCHAR;
    v_column     VARCHAR;
    v_args       VARCHAR;
    v_schedule   VARCHAR;
    v_on_clause  VARCHAR;
    v_sql        VARCHAR;
    v_mon_scope  VARCHAR;
    v_overlap    NUMBER;
BEGIN
    /* monitor_scope decides whether the DMF is associated with one object or
       with a whole schema. Schema-level association uses identical DDL with
       ALTER SCHEMA in place of ALTER TABLE, and registers with LEVEL='Schema'.
       At scale it is the difference between one config row per table and one
       per schema. */
    SELECT CASE
             WHEN UPPER(COALESCE(m.monitor_scope, 'TABLE')) = 'SCHEMA'
               THEN m.target_database || '.' || m.target_schema
               ELSE m.target_database || '.' || m.target_schema || '.' || m.target_object
           END,
           /* DMF DDL uses the object's own ALTER keyword */
           CASE
             WHEN UPPER(COALESCE(m.monitor_scope, 'TABLE')) = 'SCHEMA' THEN 'SCHEMA'
             ELSE CASE UPPER(m.target_object_type)
                    WHEN 'DYNAMIC TABLE' THEN 'DYNAMIC TABLE'
                    WHEN 'VIEW'          THEN 'VIEW'
                    ELSE 'TABLE'
                  END
           END,
           rl.metric_database || '.' || rl.metric_schema || '.' || rl.metric_name,
           rl.rule_scope,
           m.target_column,
           m.target_arguments,
           m.schedule,
           UPPER(COALESCE(m.monitor_scope, 'TABLE'))
      INTO v_fqn, v_obj_kw, v_metric, v_scope, v_column, v_args, v_schedule, v_mon_scope
      FROM MONITOR_CONFIG m
      JOIN RULE_LIBRARY rl ON rl.rule_id = m.rule_id
     WHERE m.monitor_id = :P_MONITOR_ID;

    IF (v_fqn IS NULL) THEN
        RETURN 'ERROR: monitor ' || :P_MONITOR_ID || ' not found';
    END IF;

    /* Guard against paying twice for the same measurement.

       A schema-level association already evaluates the metric on every table in
       that schema. Attaching the same rule again at table level inside that
       schema produces two evaluations, two billed measurements, and two rows
       competing to be "the latest result" for one monitor. Snowflake will not
       stop you doing this, so the framework does. */
    IF (v_mon_scope = 'TABLE') THEN
        SELECT COUNT(*)
          INTO v_overlap
          FROM MONITOR_CONFIG s
          JOIN MONITOR_CONFIG t ON t.monitor_id = :P_MONITOR_ID
         WHERE UPPER(COALESCE(s.monitor_scope, 'TABLE')) = 'SCHEMA'
           AND s.is_enabled AND s.is_attached
           AND s.rule_id         = t.rule_id
           AND s.target_database = t.target_database
           AND s.target_schema   = t.target_schema;

        IF (v_overlap > 0) THEN
            RETURN 'SKIPPED: an attached schema-level monitor for this rule already covers '
                || :v_fqn || '. Attaching at table level would evaluate and bill the same '
                || 'metric twice. Detach the schema-level monitor first, or leave this one '
                || 'disabled.';
        END IF;
    END IF;

    /* Build the ON clause.
         TABLE scope        -> ON ()
         COLUMN scope       -> ON (col)
         MULTI_COLUMN scope -> ON (col1, col2, ...)   (target_column is a CSV)
         target_arguments   -> appended verbatim, which is how referential
                               integrity passes TABLE(ref_tbl(ref_col)) */
    IF (UPPER(v_scope) = 'TABLE' AND v_column IS NULL) THEN
        v_on_clause := 'ON ()';
    ELSEIF (v_args IS NOT NULL AND LENGTH(TRIM(v_args)) > 0) THEN
        v_on_clause := 'ON (' || v_column || ', ' || v_args || ')';
    ELSE
        v_on_clause := 'ON (' || v_column || ')';
    END IF;

    /* Schedule is a property of the object, not the individual DMF, so every
       DMF on a given table shares it. Set it first so the first evaluation is
       scheduled correctly. */
    v_sql := 'ALTER ' || v_obj_kw || ' ' || v_fqn ||
             ' SET DATA_METRIC_SCHEDULE = ''' || v_schedule || '''';
    EXECUTE IMMEDIATE :v_sql;

    v_sql := 'ALTER ' || v_obj_kw || ' ' || v_fqn ||
             ' ADD DATA METRIC FUNCTION ' || v_metric || ' ' || v_on_clause;

    BEGIN
        EXECUTE IMMEDIATE :v_sql;
    EXCEPTION
        WHEN OTHER THEN
            /* Re-attaching an already-attached DMF is not an error worth failing
               a batch over: record it and move on. */
            IF (CONTAINS(SQLERRM, 'already')) THEN
                UPDATE MONITOR_CONFIG
                   SET is_attached = TRUE, attached_at = COALESCE(attached_at, CURRENT_TIMESTAMP())
                 WHERE monitor_id = :P_MONITOR_ID;
                RETURN 'already attached: ' || :v_fqn;
            END IF;
            RETURN 'ERROR attaching ' || :v_fqn || ': ' || SQLERRM;
    END;

    UPDATE MONITOR_CONFIG
       SET is_attached = TRUE,
           attached_at = CURRENT_TIMESTAMP(),
           updated_at  = CURRENT_TIMESTAMP()
     WHERE monitor_id = :P_MONITOR_ID;

    RETURN 'attached: ' || :v_metric || ' -> ' || :v_fqn || ' ' || :v_on_clause;
END;
$$;

CREATE OR REPLACE PROCEDURE SP_DETACH_MONITOR(P_MONITOR_ID VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Detaches the DMF from its target, which stops serverless evaluation and its cost'
AS
$$
DECLARE
    v_fqn       VARCHAR;
    v_obj_kw    VARCHAR;
    v_metric    VARCHAR;
    v_scope     VARCHAR;
    v_column    VARCHAR;
    v_args      VARCHAR;
    v_on_clause VARCHAR;
    v_sql       VARCHAR;
BEGIN
    SELECT m.target_database || '.' || m.target_schema || '.' || m.target_object,
           CASE UPPER(m.target_object_type)
             WHEN 'DYNAMIC TABLE' THEN 'DYNAMIC TABLE'
             WHEN 'VIEW'          THEN 'VIEW'
             ELSE 'TABLE'
           END,
           rl.metric_database || '.' || rl.metric_schema || '.' || rl.metric_name,
           rl.rule_scope, m.target_column, m.target_arguments
      INTO v_fqn, v_obj_kw, v_metric, v_scope, v_column, v_args
      FROM MONITOR_CONFIG m
      JOIN RULE_LIBRARY rl ON rl.rule_id = m.rule_id
     WHERE m.monitor_id = :P_MONITOR_ID;

    IF (v_fqn IS NULL) THEN
        RETURN 'ERROR: monitor ' || :P_MONITOR_ID || ' not found';
    END IF;

    IF (UPPER(v_scope) = 'TABLE' AND v_column IS NULL) THEN
        v_on_clause := 'ON ()';
    ELSEIF (v_args IS NOT NULL AND LENGTH(TRIM(v_args)) > 0) THEN
        v_on_clause := 'ON (' || v_column || ', ' || v_args || ')';
    ELSE
        v_on_clause := 'ON (' || v_column || ')';
    END IF;

    v_sql := 'ALTER ' || v_obj_kw || ' ' || v_fqn ||
             ' DROP DATA METRIC FUNCTION ' || v_metric || ' ' || v_on_clause;
    BEGIN
        EXECUTE IMMEDIATE :v_sql;
    EXCEPTION
        WHEN OTHER THEN
            RETURN 'ERROR detaching ' || :v_fqn || ': ' || SQLERRM;
    END;

    UPDATE MONITOR_CONFIG
       SET is_attached = FALSE, reference_id = NULL, updated_at = CURRENT_TIMESTAMP()
     WHERE monitor_id = :P_MONITOR_ID;

    RETURN 'detached: ' || :v_metric || ' from ' || :v_fqn;
END;
$$;

/* Reconciles config against reality. Catches drift when someone attaches or
   drops a DMF outside the framework — which will happen. */
CREATE OR REPLACE PROCEDURE SP_SYNC_ATTACHMENTS()
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Reconciles MONITOR_CONFIG.is_attached and reference_id against ACCOUNT_USAGE'
AS
$$
DECLARE
    v_matched NUMBER;
BEGIN
    UPDATE MONITOR_CONFIG m
       SET is_attached  = TRUE,
           reference_id = r.ref_id,
           updated_at   = CURRENT_TIMESTAMP()
      FROM (
            SELECT ref.REF_ID AS ref_id,
                   ref.REF_DATABASE_NAME, ref.REF_SCHEMA_NAME, ref.REF_ENTITY_NAME,
                   ref.METRIC_NAME, ref.METRIC_DATABASE_NAME, ref.METRIC_SCHEMA_NAME
              FROM SNOWFLAKE.ACCOUNT_USAGE.DATA_METRIC_FUNCTION_REFERENCES ref
             /* Restrict to databases this framework actually monitors, taken
                from configuration rather than hard-coded. Deliberately not
                limited to the control plane database: in most deployments the
                data being watched lives elsewhere, often across several
                databases. Without this filter the query scans every DMF
                reference in the account. */
             WHERE ref.REF_DATABASE_NAME IN (
                     SELECT DISTINCT target_database FROM MONITOR_CONFIG
                   )
           ) r,
           RULE_LIBRARY rl
     WHERE rl.rule_id            = m.rule_id
       AND r.REF_DATABASE_NAME   = m.target_database
       AND r.REF_SCHEMA_NAME     = m.target_schema
       AND r.REF_ENTITY_NAME     = m.target_object
       AND r.METRIC_NAME         = rl.metric_name
       AND r.METRIC_SCHEMA_NAME  = rl.metric_schema;

    v_matched := SQLROWCOUNT;
    RETURN 'Synced ' || :v_matched || ' monitor attachments from ACCOUNT_USAGE';
END;
$$;

/* ===========================================================================
   INGESTION — snapshot DMF results into local, retained history
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_SNAPSHOT_DMF_RESULTS(P_LOOKBACK_HOURS NUMBER)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Copies new DMF measurements from SNOWFLAKE.LOCAL into the control-plane history'
EXECUTE AS OWNER
AS
$$
DECLARE
    v_inserted NUMBER;
BEGIN
    MERGE INTO DMF_RESULT_HISTORY t
    USING (
        SELECT
            SHA2(COALESCE(REFERENCE_ID, '~') || '|' || TO_VARCHAR(MEASUREMENT_TIME)) AS result_key,
            REFERENCE_ID,
            MEASUREMENT_TIME,
            SCHEDULED_TIME,
            TABLE_DATABASE  AS target_database,
            TABLE_SCHEMA    AS target_schema,
            TABLE_NAME      AS target_object,
            /* ARGUMENT_NAMES is an ARRAY, not a VARCHAR — it renders like a
               quoted string in query output, which makes string functions look
               like they should work on it. Flatten it with ARRAY_TO_STRING, then
               strip quotes and spaces so it joins cleanly to
               MONITOR_CONFIG.target_column (which stores a readable 'A, B, C'). */
            NULLIF(REPLACE(REPLACE(
                ARRAY_TO_STRING(COALESCE(ARGUMENT_NAMES, ARRAY_CONSTRUCT()), ','),
                '"', ''), ' ', ''), '') AS target_column,
            METRIC_DATABASE AS metric_database,
            METRIC_SCHEMA   AS metric_schema,
            METRIC_NAME     AS metric_name,
            TRY_TO_DOUBLE(TO_VARCHAR(VALUE)) AS measured_value
        FROM SNOWFLAKE.LOCAL.DATA_QUALITY_MONITORING_RESULTS
        /* Same reasoning as SP_SYNC_ATTACHMENTS: scope to the databases named
           in configuration, not to one hard-coded database. */
        WHERE TABLE_DATABASE IN (SELECT DISTINCT target_database FROM MONITOR_CONFIG)
          AND MEASUREMENT_TIME >= DATEADD('hour', -1 * COALESCE(:P_LOOKBACK_HOURS, 48), CURRENT_TIMESTAMP())
    ) s
       ON t.result_key = s.result_key
    WHEN NOT MATCHED THEN INSERT (
        result_key, reference_id, measurement_time, scheduled_time,
        target_database, target_schema, target_object, target_column,
        metric_database, metric_schema, metric_name, measured_value
    ) VALUES (
        s.result_key, s.REFERENCE_ID, s.MEASUREMENT_TIME, s.SCHEDULED_TIME,
        s.target_database, s.target_schema, s.target_object, s.target_column,
        s.metric_database, s.metric_schema, s.metric_name, s.measured_value
    );

    v_inserted := SQLROWCOUNT;
    RETURN 'Snapshotted ' || :v_inserted || ' new DMF measurements';
END;
$$;

/* ===========================================================================
   DETECTION — the core engine. Compares measurements to thresholds and
   maintains ISSUE_LOG, including automatic closure when a metric recovers.
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_EVALUATE_MONITORS()
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Evaluates every enabled monitor, opens/updates issues on failure, auto-resolves on recovery'
AS
$$
DECLARE
    v_new       NUMBER DEFAULT 0;
    v_repeat    NUMBER DEFAULT 0;
    v_resolved  NUMBER DEFAULT 0;
BEGIN
    /* ---- 1. Repeat failures: bump the existing open issue ---------------- */
    UPDATE ISSUE_LOG i
       SET last_seen_at     = v.measurement_time,
           occurrence_count = i.occurrence_count + 1,
           measured_value   = v.measured_value
      FROM V_MONITOR_LATEST_RESULT v
     WHERE v.monitor_id = i.monitor_id
       AND v.evaluation_status = 'FAIL'
       AND i.status IN ('OPEN', 'ACKNOWLEDGED', 'IN_PROGRESS')
       AND (i.last_seen_at IS NULL OR v.measurement_time > i.last_seen_at);
    v_repeat := SQLROWCOUNT;

    /* ---- 2. New failures: open an issue --------------------------------- */
    INSERT INTO ISSUE_LOG (
        issue_id, monitor_id, fingerprint, target_fqn, target_column,
        rule_id, rule_name, rule_category, metric_name,
        measured_value, threshold_operator, threshold_value,
        severity, domain, layer, steward_id,
        measurement_time, detected_at, last_seen_at, occurrence_count,
        status, sla_due_at
    )
    SELECT
        'ISS_' || SUBSTR(SHA2(v.monitor_id || '|' || TO_VARCHAR(v.measurement_time)), 1, 18),
        v.monitor_id,
        v.monitor_id,                                    -- one open issue per monitor
        v.target_fqn,
        v.target_column,
        v.rule_id, v.rule_name, v.rule_category, v.metric_name,
        v.measured_value, v.threshold_operator, v.threshold_value,
        v.severity, v.domain, v.layer, v.steward_id,
        v.measurement_time, CURRENT_TIMESTAMP(), v.measurement_time, 1,
        'OPEN',
        DATEADD('hour', COALESCE(v.sla_hours, 24), CURRENT_TIMESTAMP())
    FROM V_MONITOR_LATEST_RESULT v
    WHERE v.evaluation_status = 'FAIL'
      AND v.is_enabled
      AND NOT EXISTS (
            SELECT 1 FROM ISSUE_LOG x
             WHERE x.fingerprint = v.monitor_id
               AND x.status IN ('OPEN', 'ACKNOWLEDGED', 'IN_PROGRESS')
          );
    v_new := SQLROWCOUNT;

    INSERT INTO REMEDIATION_LOG (issue_id, event_type, to_status, actor, note, metadata)
    SELECT i.issue_id, 'DETECTED', 'OPEN', 'SYSTEM',
           i.rule_name || ' on ' || i.target_fqn ||
             COALESCE(' (' || i.target_column || ')', '') ||
             ' measured ' || i.measured_value ||
             ', threshold ' || i.threshold_operator || ' ' || i.threshold_value,
           OBJECT_CONSTRUCT('monitor_id', i.monitor_id, 'severity', i.severity,
                            'measured_value', i.measured_value)
      FROM ISSUE_LOG i
     WHERE i.detected_at >= DATEADD('minute', -1, CURRENT_TIMESTAMP())
       AND i.occurrence_count = 1;

    /* ---- 3. Recovery: auto-resolve issues whose metric now passes -------
       This is what "closes the loop" without a human clicking anything. The
       steward still sees the issue in history with resolved_by = SYSTEM. */
    UPDATE ISSUE_LOG i
       SET status              = 'RESOLVED',
           resolved_at         = CURRENT_TIMESTAMP(),
           resolved_by         = 'SYSTEM',
           resolution_note     = 'Auto-resolved: metric returned to passing threshold',
           revalidation_status = 'CONFIRMED_FIXED',
           revalidated_at      = CURRENT_TIMESTAMP(),
           revalidation_value  = v.measured_value
      FROM V_MONITOR_LATEST_RESULT v
     WHERE v.monitor_id = i.monitor_id
       AND v.evaluation_status = 'PASS'
       AND i.status IN ('OPEN', 'ACKNOWLEDGED', 'IN_PROGRESS');
    v_resolved := SQLROWCOUNT;

    INSERT INTO REMEDIATION_LOG (issue_id, event_type, from_status, to_status, actor, note)
    SELECT i.issue_id, 'REVALIDATED', 'OPEN', 'RESOLVED', 'SYSTEM',
           'Metric recovered to ' || i.revalidation_value || ' — issue closed automatically'
      FROM ISSUE_LOG i
     WHERE i.resolved_by = 'SYSTEM'
       AND i.resolved_at >= DATEADD('minute', -1, CURRENT_TIMESTAMP());

    RETURN 'Evaluation complete — new: ' || :v_new
           || ', repeat: ' || :v_repeat
           || ', auto-resolved: ' || :v_resolved;
END;
$$;

/* ===========================================================================
   REMEDIATION — steward-facing state transitions
   =========================================================================== */

CREATE OR REPLACE PROCEDURE SP_RECORD_REMEDIATION(
    P_ISSUE_ID    VARCHAR,
    P_NEW_STATUS  VARCHAR,
    P_ACTOR       VARCHAR,
    P_NOTE        VARCHAR,
    P_ROOT_CAUSE  VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Records a steward status transition and appends to the audit trail'
AS
$$
DECLARE
    v_from   VARCHAR;
    v_actor  VARCHAR;
BEGIN
    v_actor := COALESCE(:P_ACTOR, CURRENT_USER());

    SELECT status INTO v_from FROM ISSUE_LOG WHERE issue_id = :P_ISSUE_ID;

    IF (v_from IS NULL) THEN
        RETURN 'ERROR: issue ' || :P_ISSUE_ID || ' not found';
    END IF;

    IF (:P_NEW_STATUS NOT IN ('OPEN','ACKNOWLEDGED','IN_PROGRESS','RESOLVED','FALSE_POSITIVE','SUPPRESSED')) THEN
        RETURN 'ERROR: invalid status ' || :P_NEW_STATUS;
    END IF;

    UPDATE ISSUE_LOG
       SET status              = :P_NEW_STATUS,
           root_cause_category = COALESCE(:P_ROOT_CAUSE, root_cause_category),
           resolution_note     = COALESCE(:P_NOTE, resolution_note),
           assigned_to         = COALESCE(assigned_to, :v_actor),
           acknowledged_at     = IFF(:P_NEW_STATUS = 'ACKNOWLEDGED' AND acknowledged_at IS NULL,
                                     CURRENT_TIMESTAMP(), acknowledged_at),
           acknowledged_by     = IFF(:P_NEW_STATUS = 'ACKNOWLEDGED' AND acknowledged_by IS NULL,
                                     :v_actor, acknowledged_by),
           resolved_at         = IFF(:P_NEW_STATUS IN ('RESOLVED','FALSE_POSITIVE','SUPPRESSED'),
                                     CURRENT_TIMESTAMP(), resolved_at),
           resolved_by         = IFF(:P_NEW_STATUS IN ('RESOLVED','FALSE_POSITIVE','SUPPRESSED'),
                                     :v_actor, resolved_by),
           /* A human marking something resolved is a claim, not proof. Flag it
              for revalidation so the next DMF run confirms or reopens it. */
           revalidation_status = IFF(:P_NEW_STATUS = 'RESOLVED', 'PENDING', revalidation_status)
     WHERE issue_id = :P_ISSUE_ID;

    INSERT INTO REMEDIATION_LOG (issue_id, event_type, from_status, to_status, actor, note, metadata)
    SELECT :P_ISSUE_ID, 'STATUS_CHANGE', :v_from, :P_NEW_STATUS, :v_actor, :P_NOTE,
           OBJECT_CONSTRUCT('root_cause', :P_ROOT_CAUSE);

    RETURN 'Issue ' || :P_ISSUE_ID || ': ' || :v_from || ' -> ' || :P_NEW_STATUS;
END;
$$;

/* Re-runs the underlying metric on demand so a steward gets an immediate
   answer instead of waiting for the next scheduled evaluation. */
CREATE OR REPLACE PROCEDURE SP_REVALIDATE_ISSUE(P_ISSUE_ID VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Re-measures the metric behind an issue immediately and confirms or reopens it'
EXECUTE AS OWNER
AS
$$
DECLARE
    v_monitor  VARCHAR;
    v_fqn      VARCHAR;
    v_metric   VARCHAR;
    v_scope    VARCHAR;
    v_column   VARCHAR;
    v_args     VARCHAR;
    v_op       VARCHAR;
    v_thresh   FLOAT;
    v_value    FLOAT;
    v_sql      VARCHAR;
    v_on       VARCHAR;
    v_passes   BOOLEAN;
    v_rs       RESULTSET;
BEGIN
    SELECT i.monitor_id,
           m.target_database || '.' || m.target_schema || '.' || m.target_object,
           rl.metric_database || '.' || rl.metric_schema || '.' || rl.metric_name,
           rl.rule_scope, m.target_column, m.target_arguments,
           m.threshold_operator, m.threshold_value
      INTO v_monitor, v_fqn, v_metric, v_scope, v_column, v_args, v_op, v_thresh
      FROM ISSUE_LOG i
      JOIN MONITOR_CONFIG m ON m.monitor_id = i.monitor_id
      JOIN RULE_LIBRARY  rl ON rl.rule_id   = m.rule_id
     WHERE i.issue_id = :P_ISSUE_ID;

    IF (v_fqn IS NULL) THEN
        RETURN 'ERROR: issue ' || :P_ISSUE_ID || ' not found';
    END IF;

    /* SYSTEM$DATA_METRIC_SCAN evaluates a metric without an association, but it
       only supports system DMFs. For custom DMFs, call the function directly
       over the target using its TABLE(...) argument form. */
    IF (UPPER(v_scope) = 'TABLE' AND v_column IS NULL) THEN
        v_sql := 'SELECT ' || v_metric || '(SELECT 1 FROM ' || v_fqn || ') AS v';
        /* Table-scoped metrics such as ROW_COUNT cannot be invoked directly;
           fall back to counting rows for ROW_COUNT and skip otherwise. */
        IF (CONTAINS(UPPER(v_metric), 'ROW_COUNT')) THEN
            v_sql := 'SELECT COUNT(*)::FLOAT AS v FROM ' || v_fqn;
        ELSE
            RETURN 'SKIPPED: table-scoped metric ' || :v_metric
                   || ' cannot be revalidated inline; waiting for next scheduled run';
        END IF;
    ELSE
        v_sql := 'SELECT ' || v_metric || '(SELECT ' || v_column || ' FROM ' || v_fqn || ')::FLOAT AS v';
    END IF;

    BEGIN
        v_rs := (EXECUTE IMMEDIATE :v_sql);
        LET c CURSOR FOR v_rs;
        OPEN c;
        FETCH c INTO v_value;
        CLOSE c;
    EXCEPTION
        WHEN OTHER THEN
            RETURN 'ERROR revalidating: ' || SQLERRM;
    END;

    v_passes := CASE
                  WHEN v_op = '<='  AND v_value <= v_thresh THEN TRUE
                  WHEN v_op = '<'   AND v_value <  v_thresh THEN TRUE
                  WHEN v_op = '='   AND v_value =  v_thresh THEN TRUE
                  WHEN v_op = '>='  AND v_value >= v_thresh THEN TRUE
                  WHEN v_op = '>'   AND v_value >  v_thresh THEN TRUE
                  WHEN v_op = '!='  AND v_value != v_thresh THEN TRUE
                  ELSE FALSE
                END;

    UPDATE ISSUE_LOG
       SET revalidation_status = IFF(:v_passes, 'CONFIRMED_FIXED', 'STILL_FAILING'),
           revalidated_at      = CURRENT_TIMESTAMP(),
           revalidation_value  = :v_value,
           status              = IFF(:v_passes, 'RESOLVED', 'OPEN'),
           resolved_at         = IFF(:v_passes, COALESCE(resolved_at, CURRENT_TIMESTAMP()), NULL),
           measured_value      = :v_value
     WHERE issue_id = :P_ISSUE_ID;

    INSERT INTO REMEDIATION_LOG (issue_id, event_type, to_status, actor, note, metadata)
    SELECT :P_ISSUE_ID, 'REVALIDATED',
           IFF(:v_passes, 'RESOLVED', 'OPEN'), CURRENT_USER(),
           'On-demand revalidation measured ' || :v_value || ' against ' || :v_op || ' ' || :v_thresh,
           OBJECT_CONSTRUCT('passes', :v_passes, 'value', :v_value);

    RETURN IFF(:v_passes,
               'CONFIRMED_FIXED — measured ' || :v_value,
               'STILL_FAILING — measured ' || :v_value || ' (threshold ' || :v_op || ' ' || :v_thresh || ')');
END;
$$;

SELECT 'Core procedures created' AS status;
