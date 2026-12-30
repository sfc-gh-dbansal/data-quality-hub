/* ============================================================================
   16 Orchestration - reference only; omit from the DEV pilot
   ----------------------------------------------------------------------------
   Wires the framework to run unattended:

     TASK_DQ_CYCLE      snapshot -> evaluate -> ops health -> scorecard
     TASK_DQ_SCORECARD  daily full scorecard refresh for trend reporting
     ALRT_*             one Snowflake ALERT object per enabled ALERT_CONFIG row

   Cadence comes from the environment config, not from this file. A development
   environment has no business running an evaluation cycle every ten minutes.

   TASKS ARE CREATED SUSPENDED
   ---------------------------
   This does not prevent the alert section from deploying enabled rows.
   Do not run this file for an on-demand pilot.

   The trade-off is real: an installed-but-suspended framework looks broken, and
   somebody will eventually conclude it does not work. sql/99_verify_install.sql
   therefore reports suspended tasks explicitly as a warning, so the state is
   visible rather than silent.

   NOTIFICATION INTEGRATIONS ARE NOT CREATED HERE
   ----------------------------------------------
   A notification integration is an account-level object, usually requiring
   platform-team approval, and its ALLOWED_RECIPIENTS may only contain verified
   users of the account. This framework will not create one for you.

   A blank DQ_NOTIFICATION_INTEGRATION does not stop enabled alert rows from
   using an integration they already reference. Review future outbound or
   recurring delivery separately.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);
USE DATABASE  IDENTIFIER($DQ_DB);
USE SCHEMA    IDENTIFIER($DQ_SCHEMA_NAME);

SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;


/* ---------------------------------------------------------------------------
   1. Orchestration tasks

   Serverless (USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE) rather than a dedicated
   warehouse: the cycle runs for seconds, and a warehouse resumed on every
   interval would cost more than the work it performs.

   Built with EXECUTE IMMEDIATE because CREATE TASK does not accept a session
   variable in its SCHEDULE clause. The procedure calls are left unqualified on
   purpose \u2014 a task executes in the schema it was created in, which is the
   control plane schema, so unqualified resolution is correct and avoids
   interpolating a name that could drift from the config.
   --------------------------------------------------------------------------- */
/* CHAR(39) for single quotes. The snow CLI splitter sees semicolons inside
   string literals and cuts the statement there. Wrapping in an anonymous block
   (EXECUTE IMMEDIATE $$...$$) makes the whole thing one statement for the CLI. */
EXECUTE IMMEDIATE $$
BEGIN
    EXECUTE IMMEDIATE
        'CREATE OR REPLACE TASK TASK_DQ_CYCLE'
     || ' SCHEDULE = '       || CHAR(39) || $DQ_CYCLE_SCHEDULE     || CHAR(39)
     || ' USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = ' || CHAR(39) || 'XSMALL' || CHAR(39)
     || ' SUSPEND_TASK_AFTER_NUM_FAILURES = 5'
     || ' COMMENT = '        || CHAR(39) || 'DQ cycle: snapshot, evaluate, ops health, scorecard' || CHAR(39)
     || ' AS CALL SP_RUN_DQ_CYCLE()';
    RETURN 'TASK_DQ_CYCLE created';
END;
$$;

EXECUTE IMMEDIATE $$
BEGIN
    EXECUTE IMMEDIATE
        'CREATE OR REPLACE TASK TASK_DQ_SCORECARD'
     || ' SCHEDULE = '       || CHAR(39) || $DQ_SCORECARD_SCHEDULE || CHAR(39)
     || ' USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = ' || CHAR(39) || 'XSMALL' || CHAR(39)
     || ' SUSPEND_TASK_AFTER_NUM_FAILURES = 3'
     || ' COMMENT = '        || CHAR(39) || 'Daily scorecard snapshot for trend reporting' || CHAR(39)
     || ' AS CALL SP_SNAPSHOT_SCORECARD()';
    RETURN 'TASK_DQ_SCORECARD created';
END;
$$;


/* ---------------------------------------------------------------------------
   2. Deploy alert definitions from ALERT_CONFIG

   Driven by the table rather than a hard-coded list of alert ids, so adding an
   alert is an INSERT plus a re-run of this file \u2014 not a code change here.

   An empty ALERT_CONFIG deploys nothing and reports so. That is the correct
   behaviour on a fresh install: the framework does not invent alerts, and
   alerting is the last thing you should switch on, not the first.

   Failures are collected rather than raised, because one malformed alert row
   should not prevent the rest from deploying. Read the returned message.
   --------------------------------------------------------------------------- */
EXECUTE IMMEDIATE $$
DECLARE
    v_ok   NUMBER  DEFAULT 0;
    v_fail NUMBER  DEFAULT 0;
    v_last VARCHAR DEFAULT '';
BEGIN
    LET c CURSOR FOR
        SELECT alert_id FROM ALERT_CONFIG WHERE is_enabled ORDER BY alert_id;
    FOR rec IN c DO
        /* Cursor field must be copied to a local before being bound into a
           CALL, otherwise: "invalid identifier 'REC.ALERT_ID'". */
        LET aid VARCHAR := rec.alert_id;
        BEGIN
            CALL SP_DEPLOY_ALERT(:aid);
            v_ok := v_ok + 1;
        EXCEPTION
            WHEN OTHER THEN
                v_fail := v_fail + 1;
                v_last := aid || ': ' || SQLERRM;
        END;
    END FOR;
    RETURN CASE
             WHEN v_ok = 0 AND v_fail = 0
               THEN 'No enabled alerts in ALERT_CONFIG — nothing deployed'
             ELSE 'Alerts deployed: ' || v_ok || ', failed: ' || v_fail
                  || IFF(v_fail > 0, ' | last error: ' || v_last, '')
           END;
END;
$$;


/* ---------------------------------------------------------------------------
   3. Report state and what to do next
   --------------------------------------------------------------------------- */
SHOW TASKS IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN);

SELECT
    'Orchestration created in ' || $DQ_SCHEMA_FQN            AS status,
    $DQ_CYCLE_SCHEDULE                                       AS cycle_schedule,
    $DQ_SCORECARD_SCHEDULE                                   AS scorecard_schedule,
    IFF(NULLIF(TRIM($DQ_NOTIFICATION_INTEGRATION), '') IS NULL,
        'No integration named in config; inspect enabled alert rows',
        'Environment integration: ' || $DQ_NOTIFICATION_INTEGRATION) AS notification_config,
    'Tasks are SUSPENDED; resuming requires separate review' AS task_state;
