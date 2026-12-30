/* ============================================================================
   17 Inline (on-demand) Evaluation - reference only
   ----------------------------------------------------------------------------
   Scheduled results can be copied from SNOWFLAKE.LOCAL into control-plane
   history. Inline results do not prove a native association ran. Adapt only
   the bounded measurement and latest-result patterns; omit the bulk cycle
   and grants from the pilot.

   That path has a latency floor. A newly attached DMF reports nothing until its
   first scheduled evaluation, and the minimum cadence is 5 minutes. Two real
   situations need an answer sooner:

     * "I just fixed it — is it clean now?"  (steward revalidation)
     * "Assess this schema before we commit to monitoring it."  (onboarding)

   SP_EVALUATE_INLINE invokes each configured metric directly and writes the
   result into the same history table, so both paths converge on one set of
   views, issues and alerts. Metrics that cannot be invoked outside a scheduled
   association are skipped explicitly rather than silently reported as zero.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);

SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;

/* ---------------------------------------------------------------------------
   Column identity is normalised by stripping spaces, because MONITOR_CONFIG
   stores a readable list ('A, B, C') while Snowflake reports ARGUMENT_NAMES
   without spaces. Both sides must normalise or multi-column metrics never join.
   --------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW V_MONITOR_LATEST_RESULT
COMMENT = 'Most recent measurement for each configured monitor, with pass/fail decided in one place'
AS
WITH ranked AS (
    SELECT r.*,
           ROW_NUMBER() OVER (
             PARTITION BY r.target_database, r.target_schema, r.target_object,
                          r.metric_name, COALESCE(REPLACE(r.target_column, ' ', ''), '~')
             ORDER BY r.measurement_time DESC
           ) AS rn
    FROM DMF_RESULT_HISTORY r
)
SELECT
    m.monitor_id,
    m.rule_id,
    rl.rule_name,
    rl.rule_category,
    rl.metric_name,
    rl.remediation_hint,
    m.target_database || '.' || m.target_schema || '.' || m.target_object AS target_fqn,
    m.target_database,
    m.target_schema,
    m.target_object,
    m.target_object_type,
    m.target_column,
    m.threshold_operator,
    m.threshold_value,
    m.severity,
    m.domain,
    m.layer,
    m.steward_id,
    s.steward_name,
    s.email        AS steward_email,
    m.sla_hours,
    m.business_context,
    m.is_enabled,
    m.is_attached,
    m.schedule,
    x.measured_value,
    x.measurement_time,
    CASE
      WHEN x.measured_value IS NULL THEN 'NO_DATA'
      WHEN m.threshold_operator = '<='  AND x.measured_value <= m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '<'   AND x.measured_value <  m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '='   AND x.measured_value =  m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '>='  AND x.measured_value >= m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '>'   AND x.measured_value >  m.threshold_value THEN 'PASS'
      WHEN m.threshold_operator = '!='  AND x.measured_value != m.threshold_value THEN 'PASS'
      ELSE 'FAIL'
    END AS evaluation_status
FROM MONITOR_CONFIG m
JOIN RULE_LIBRARY rl ON rl.rule_id = m.rule_id
LEFT JOIN STEWARD s  ON s.steward_id = m.steward_id
LEFT JOIN ranked x
       ON x.rn = 1
      AND x.target_database = m.target_database
      AND x.target_schema   = m.target_schema
      AND x.target_object   = m.target_object
      AND x.metric_name     = rl.metric_name
      AND COALESCE(REPLACE(x.target_column, ' ', ''), '~')
        = COALESCE(REPLACE(m.target_column, ' ', ''), '~');

/* ---------------------------------------------------------------------------
   SP_EVALUATE_INLINE
   --------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE SP_EVALUATE_INLINE(P_MONITOR_ID VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Evaluates monitors immediately by invoking their metrics directly. Pass NULL to evaluate all enabled monitors.'
AS
$$
DECLARE
    v_ok      NUMBER DEFAULT 0;
    v_skipped NUMBER DEFAULT 0;
    v_failed  NUMBER DEFAULT 0;
    v_last    VARCHAR DEFAULT '';
    v_query   VARCHAR;
    v_res     RESULTSET;

    v_mid     VARCHAR;
    v_fqn     VARCHAR;
    v_metric  VARCHAR;
    v_mname   VARCHAR;
    v_scope   VARCHAR;
    v_col     VARCHAR;
    v_args    VARCHAR;
    v_db      VARCHAR;
    v_sch     VARCHAR;
    v_obj     VARCHAR;
    v_mdb     VARCHAR;
    v_msch    VARCHAR;

    v_sql     VARCHAR;
    v_value   FLOAT;
    v_inner   VARCHAR;
    v_reftbl  VARCHAR;
    v_refcol  VARCHAR;
    v_vrs     RESULTSET;
BEGIN
    v_query := 'SELECT m.monitor_id, m.target_database, m.target_schema, m.target_object, '
            || '       m.target_column, m.target_arguments, rl.rule_scope, rl.metric_name, '
            || '       rl.metric_database, rl.metric_schema '
            || 'FROM MONITOR_CONFIG m JOIN RULE_LIBRARY rl ON rl.rule_id = m.rule_id '
            || 'WHERE m.is_enabled'
            || IFF(:P_MONITOR_ID IS NOT NULL,
                   ' AND m.monitor_id = ''' || :P_MONITOR_ID || '''', '');

    v_res := (EXECUTE IMMEDIATE :v_query);
    LET c CURSOR FOR v_res;

    FOR rec IN c DO
        v_mid   := rec.monitor_id;
        v_db    := rec.target_database;
        v_sch   := rec.target_schema;
        v_obj   := rec.target_object;
        v_col   := rec.target_column;
        v_args  := rec.target_arguments;
        v_scope := rec.rule_scope;
        v_mname := rec.metric_name;
        v_mdb   := rec.metric_database;
        v_msch  := rec.metric_schema;

        v_fqn    := v_db || '.' || v_sch || '.' || v_obj;
        v_metric := v_mdb || '.' || v_msch || '.' || v_mname;
        v_sql    := NULL;

        /* --- Choose how to compute this metric ---------------------------- */
        IF (v_mname = 'ROW_COUNT') THEN
            v_sql := 'SELECT COUNT(*)::FLOAT AS v FROM ' || v_fqn;

        ELSEIF (v_mname = 'REFERENTIAL_INTEGRITY_COUNT') THEN
            /* Cannot be invoked directly, so compute the identical anti-join.
               target_arguments holds 'TABLE(db.sch.tbl(col))'; strip the wrapper
               to recover the reference table and column. NULL foreign keys are
               excluded, matching the DMF's FK semantics. */
            v_inner  := SUBSTR(v_args, 7, LENGTH(v_args) - 7);
            v_reftbl := SPLIT_PART(v_inner, '(', 1);
            v_refcol := REPLACE(SPLIT_PART(v_inner, '(', 2), ')', '');
            v_sql := 'SELECT COUNT(*)::FLOAT AS v FROM ' || v_fqn || ' s '
                  || 'LEFT JOIN ' || v_reftbl || ' r ON r.' || v_refcol || ' = s.' || v_col || ' '
                  || 'WHERE s.' || v_col || ' IS NOT NULL AND r.' || v_refcol || ' IS NULL';

        ELSEIF (v_mname = 'SCHEMA_CHANGE_COUNT') THEN
            /* Genuinely stateful: it compares against the previous evaluation,
               which only exists inside a scheduled association. */
            v_skipped := v_skipped + 1;
            CONTINUE;

        ELSEIF (v_col IS NULL) THEN
            v_skipped := v_skipped + 1;
            CONTINUE;

        ELSE
            /* Column and multi-column metrics, system and custom alike, accept a
               subquery as their TABLE argument. */
            v_sql := 'SELECT ' || v_metric || '(SELECT ' || v_col
                  || ' FROM ' || v_fqn || ')::FLOAT AS v';
        END IF;

        BEGIN
            v_vrs := (EXECUTE IMMEDIATE :v_sql);
            LET vc CURSOR FOR v_vrs;
            OPEN vc;
            FETCH vc INTO v_value;
            CLOSE vc;
        EXCEPTION
            WHEN OTHER THEN
                v_failed := v_failed + 1;
                v_last   := v_mname || ' on ' || v_fqn || ': ' || SQLERRM;
                CONTINUE;
        END;

        /* Written into the same history table the scheduled path uses, so the
           views, issue engine and alerts do not care which path produced it. */
        INSERT INTO DMF_RESULT_HISTORY
            (result_key, reference_id, measurement_time, scheduled_time,
             target_database, target_schema, target_object, target_column,
             metric_database, metric_schema, metric_name, measured_value)
        SELECT
            SHA2(:v_mid || '|INLINE|' || TO_VARCHAR(CURRENT_TIMESTAMP())),
            'INLINE',
            CURRENT_TIMESTAMP(),
            CURRENT_TIMESTAMP(),
            :v_db, :v_sch, :v_obj,
            NULLIF(REPLACE(COALESCE(:v_col, ''), ' ', ''), ''),
            :v_mdb, :v_msch, :v_mname,
            :v_value;

        v_ok := v_ok + 1;
    END FOR;

    RETURN 'Inline evaluation — measured: ' || :v_ok
           || ', skipped: ' || :v_skipped
           || ', failed: ' || :v_failed
           || IFF(:v_failed > 0, ' | last: ' || :v_last, '');
END;
$$;

/* Convenience wrapper: evaluate now, then raise/close issues from the result. */
CREATE OR REPLACE PROCEDURE SP_RUN_INLINE_CYCLE()
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'On-demand equivalent of SP_RUN_DQ_CYCLE: evaluate inline, then evaluate monitors and collect ops health'
AS
$$
DECLARE
    r1 VARCHAR; r2 VARCHAR; r3 VARCHAR;
BEGIN
    r1 := (CALL SP_EVALUATE_INLINE(NULL));
    r2 := (CALL SP_EVALUATE_MONITORS());
    r3 := (CALL SP_COLLECT_OPS_HEALTH());
    RETURN r1 || ' || ' || r2 || ' || ' || r3;
END;
$$;

GRANT USAGE ON ALL PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON ALL PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);

SELECT 'Inline evaluation created' AS status;
