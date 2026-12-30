/* ============================================================================
   01a Account Prerequisites - privileged operations reference only
   ----------------------------------------------------------------------------
   Do not run for the DEV pilot. These grants enable optional scheduled,
   metadata, and notification features. The pilot's aggregate SQL does not
   need these grants. Any later grant must be reviewed by the platform owner.
   ============================================================================ */

USE ROLE ACCOUNTADMIN;


/* ---------------------------------------------------------------------------
   1. Data metric function execution  — REQUIRED, NON-NEGOTIABLE

   This is the single most important grant in the framework and the one most
   often missed. EXECUTE DATA METRIC FUNCTION is an ACCOUNT-level privilege, and
   it must be held by the role that OWNS the DMF association.

   Without it, everything appears to work: the DMF attaches, no error is raised,
   the schedule is accepted. And then no result is ever produced. There is no
   error message anywhere to tell you why.
   --------------------------------------------------------------------------- */
GRANT EXECUTE DATA METRIC FUNCTION ON ACCOUNT TO ROLE IDENTIFIER($DQ_OWNER_ROLE);


/* ---------------------------------------------------------------------------
   2. Scheduled execution

   The framework runs a periodic task to snapshot DMF results, evaluate monitors
   against thresholds, open and close issues, and collect pipeline health.
   Serverless tasks need EXECUTE MANAGED TASK; warehouse-backed tasks need
   EXECUTE TASK. Both are granted so either mode works.

   EXECUTE ALERT is needed for the alert objects the framework materialises from
   ALERT_CONFIG. If you intend to run entirely without alerting, this one can be
   omitted — the framework degrades cleanly to table-only mode.
   --------------------------------------------------------------------------- */
GRANT EXECUTE MANAGED TASK ON ACCOUNT TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT EXECUTE TASK         ON ACCOUNT TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT EXECUTE ALERT        ON ACCOUNT TO ROLE IDENTIFIER($DQ_OWNER_ROLE);


/* ---------------------------------------------------------------------------
   3. Access to Snowflake's own metadata

   DATA_METRIC_USER      — lets a role call the built-in SNOWFLAKE.CORE.* DMFs.
                           Without it you can only use custom DMFs.
   GOVERNANCE_VIEWER     — read access to governance views, including
                           SNOWFLAKE.ACCOUNT_USAGE.DATA_METRIC_FUNCTION_REFERENCES,
                           which is how the framework discovers DMFs that already
                           existed in your account so you do not rebuild them.

   Note on DATA_QUALITY_MONITORING_VIEWER: it exists, but as an APPLICATION role,
   not a database role. SHOW DATABASE ROLES IN DATABASE SNOWFLAKE does not list
   it, which makes it look absent. It is not required by this framework — results
   are snapshotted into the control plane by an owner's-rights procedure instead,
   which gives retention beyond Snowflake's own window and avoids granting every
   steward access to the SNOWFLAKE database. Granted here to the owner only, for
   ad-hoc investigation.
   --------------------------------------------------------------------------- */
GRANT DATABASE ROLE SNOWFLAKE.DATA_METRIC_USER  TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT DATABASE ROLE SNOWFLAKE.DATA_METRIC_USER  TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT DATABASE ROLE SNOWFLAKE.GOVERNANCE_VIEWER TO ROLE IDENTIFIER($DQ_OWNER_ROLE);

GRANT APPLICATION ROLE SNOWFLAKE.DATA_QUALITY_MONITORING_VIEWER
  TO ROLE IDENTIFIER($DQ_OWNER_ROLE);


/* ---------------------------------------------------------------------------
   4. ACCOUNT_USAGE access

   The pipeline operations pages read task history, dynamic table refresh
   history and object inventory from ACCOUNT_USAGE. Coverage analysis reads
   ACCOUNT_USAGE.TABLES so it can span more than one database.

   Bear in mind ACCOUNT_USAGE carries latency — commonly up to a couple of
   hours. Anything created very recently may not appear yet. Absence in a
   coverage report is not proof of absence in the account.
   --------------------------------------------------------------------------- */
GRANT IMPORTED PRIVILEGES ON DATABASE SNOWFLAKE TO ROLE IDENTIFIER($DQ_OWNER_ROLE);


/* ---------------------------------------------------------------------------
   5. Notification integration usage — only if alerting outside Snowflake

   Skip this block entirely if DQ_NOTIFICATION_INTEGRATION is empty in your
   config. The framework then runs in table-only mode: alerts still evaluate on
   schedule and still record exactly what they would have sent into
   NOTIFICATION_LOG, but nothing leaves the account.

   That is the right posture until thresholds are calibrated. Alerting on
   uncalibrated thresholds is the fastest way to get a data quality programme
   ignored.
   --------------------------------------------------------------------------- */
EXECUTE IMMEDIATE $$
BEGIN
    IF (NULLIF(TRIM($DQ_NOTIFICATION_INTEGRATION), '') IS NULL) THEN
        RETURN 'Skipped — no notification integration configured (table-only mode)';
    END IF;
    EXECUTE IMMEDIATE
        'GRANT USAGE ON INTEGRATION ' || $DQ_NOTIFICATION_INTEGRATION
        || ' TO ROLE ' || $DQ_OWNER_ROLE;
    RETURN 'Granted USAGE on integration ' || $DQ_NOTIFICATION_INTEGRATION;
END;
$$;


/* ---------------------------------------------------------------------------
   6. Verify what actually got granted.
   Read this output rather than assuming success — a grant that silently did not
   apply is exactly the failure mode this file exists to prevent.
   --------------------------------------------------------------------------- */
SHOW GRANTS TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
