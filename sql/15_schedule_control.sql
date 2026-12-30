/* ============================================================================
   15 Schedule Control - reference only; omit from the DEV pilot
   ----------------------------------------------------------------------------
   DMF evaluation runs on Snowflake-managed serverless compute and is billed per
   evaluation. Cadence is therefore the primary cost lever in the framework: any
   set of monitors at 5-minute cadence costs 12x the same set evaluated hourly.

   The single most effective thing you can do here is match cadence to how often
   the data actually changes. Evaluating hourly a table that is loaded once a day
   may repeat measurements unnecessarily. Review target type, cost, and
   object-wide impact before changing cadence.

   DATA_METRIC_SCHEDULE is a property of the monitored OBJECT, not of each DMF,
   so all DMFs on a table share one cadence. These procedures set it in bulk and
   keep MONITOR_CONFIG.schedule in agreement with what is actually deployed.

   Accepted schedule forms:
     'n MINUTE'            minimum 5
     'USING CRON ... UTC'  for business-hours-only evaluation
     'TRIGGER_ON_CHANGES'  evaluate only when the table actually changes
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);

SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;

CREATE OR REPLACE PROCEDURE SP_SET_SCHEDULE_BULK(
    P_SCHEDULE   VARCHAR,
    P_LAYER      VARCHAR,
    P_DOMAIN     VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
COMMENT = 'Sets DATA_METRIC_SCHEDULE on every monitored object matching the layer/domain filter. NULL filter = all.'
AS
$$
DECLARE
    v_ok    NUMBER DEFAULT 0;
    v_fail  NUMBER DEFAULT 0;
    v_last  VARCHAR DEFAULT '';
    v_sql   VARCHAR;
    v_query VARCHAR;
    v_fqn   VARCHAR;
    v_kw    VARCHAR;
    v_res   RESULTSET;
BEGIN
    /* Built dynamically rather than as a declared cursor with bind variables:
       a declared cursor cannot bind a NULL procedure argument, and NULL is how
       this procedure expresses "no filter". One row per distinct object, since
       the schedule is object-scoped rather than per-DMF. */
    v_query := 'SELECT DISTINCT '
            || '  target_database || ''.'' || target_schema || ''.'' || target_object AS fqn, '
            || '  CASE UPPER(target_object_type) '
            || '    WHEN ''DYNAMIC TABLE'' THEN ''DYNAMIC TABLE'' '
            || '    WHEN ''VIEW'' THEN ''VIEW'' ELSE ''TABLE'' END AS kw '
            || 'FROM MONITOR_CONFIG WHERE is_enabled AND is_attached'
            || IFF(:P_LAYER  IS NOT NULL, ' AND layer  = ''' || :P_LAYER  || '''', '')
            || IFF(:P_DOMAIN IS NOT NULL, ' AND domain = ''' || :P_DOMAIN || '''', '');

    v_res := (EXECUTE IMMEDIATE :v_query);

    LET c CURSOR FOR v_res;
    FOR rec IN c DO
        v_fqn := rec.fqn;
        v_kw  := rec.kw;
        v_sql := 'ALTER ' || v_kw || ' ' || v_fqn ||
                 ' SET DATA_METRIC_SCHEDULE = ''' || :P_SCHEDULE || '''';
        BEGIN
            EXECUTE IMMEDIATE :v_sql;
            v_ok := v_ok + 1;
        EXCEPTION
            WHEN OTHER THEN
                v_fail := v_fail + 1;
                v_last := SQLERRM;
        END;
    END FOR;

    /* Keep config in step with deployed reality. */
    UPDATE MONITOR_CONFIG
       SET schedule = :P_SCHEDULE, updated_at = CURRENT_TIMESTAMP()
     WHERE is_enabled AND is_attached
       AND (:P_LAYER  IS NULL OR layer  = :P_LAYER)
       AND (:P_DOMAIN IS NULL OR domain = :P_DOMAIN);

    RETURN 'Set schedule ''' || :P_SCHEDULE || ''' on ' || :v_ok || ' object(s), '
           || :v_fail || ' failed'
           || IFF(:v_fail > 0, ' | last: ' || :v_last, '');
END;
$$;

/* Estimated monthly DMF evaluation volume — the number to look at BEFORE
   attaching monitors at scale, not after the first invoice. */
CREATE OR REPLACE VIEW V_DMF_COST_PROFILE
COMMENT = 'Evaluation volume per object and cadence, for cost planning'
AS
WITH per_object AS (
    SELECT target_database || '.' || target_schema || '.' || target_object AS target_fqn,
           ANY_VALUE(layer)  AS layer,
           ANY_VALUE(domain) AS domain,
           ANY_VALUE(schedule) AS schedule,
           COUNT(*) AS dmf_count
    FROM MONITOR_CONFIG
    WHERE is_enabled AND is_attached
    GROUP BY 1
)
SELECT
    target_fqn,
    layer,
    domain,
    schedule,
    dmf_count,
    /* Only MINUTE-form schedules are computable here; CRON and
       TRIGGER_ON_CHANGES are reported as NULL rather than guessed. */
    CASE
      WHEN schedule ILIKE '% MINUTE'
        THEN ROUND(43200.0 / TRY_TO_NUMBER(SPLIT_PART(schedule, ' ', 1)), 0)
      ELSE NULL
    END AS evaluations_per_object_per_month,
    CASE
      WHEN schedule ILIKE '% MINUTE'
        THEN ROUND(43200.0 / TRY_TO_NUMBER(SPLIT_PART(schedule, ' ', 1)) * dmf_count, 0)
      ELSE NULL
    END AS metric_evaluations_per_month
FROM per_object;

GRANT USAGE ON ALL PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON ALL PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);

SELECT 'Schedule control created' AS status;
