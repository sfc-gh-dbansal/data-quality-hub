/* ============================================================================
   01 Foundation - provisioning and grants reference only
   ----------------------------------------------------------------------------
   Do not run for the DEV pilot. This example assumes database creation,
   grant authority, and pre-existing warehouse access. It grants access to
   all and future objects. Use the pre-provisioned schema and named grants
   described in docs/PRIVILEGE_MODEL.md instead.
   ============================================================================ */

USE ROLE      IDENTIFIER($DQ_OWNER_ROLE);
USE WAREHOUSE IDENTIFIER($DQ_WH);


/* ---------------------------------------------------------------------------
   1. Derive the fully-qualified control plane schema name.
   GRANT needs a qualified schema, and IDENTIFIER() accepts a concatenated
   session variable, so we build it once here rather than repeating it.
   --------------------------------------------------------------------------- */
SET DQ_SCHEMA_FQN = $DQ_DB || '.' || $DQ_SCHEMA_NAME;


/* ---------------------------------------------------------------------------
   2. Control plane database and schema

   This example provisions the control plane, not monitored source objects.

   Nothing is dropped, including PUBLIC. In a real account the target database
   may pre-exist and something may be using it.
   --------------------------------------------------------------------------- */
CREATE DATABASE IF NOT EXISTS IDENTIFIER($DQ_DB)
  COMMENT = 'Data quality framework control plane';

USE DATABASE IDENTIFIER($DQ_DB);

CREATE SCHEMA IF NOT EXISTS IDENTIFIER($DQ_SCHEMA_NAME)
  COMMENT = 'Data quality control plane — registry, rules, issues, remediation, alerts';

USE SCHEMA IDENTIFIER($DQ_SCHEMA_NAME);


/* ---------------------------------------------------------------------------
   3. Compute grants
   The warehouse is expected to exist. If the name in the config is wrong, the
   USE WAREHOUSE above has already failed with a clearer message than anything
   we could produce here.
   --------------------------------------------------------------------------- */
GRANT USAGE ON WAREHOUSE IDENTIFIER($DQ_WH) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON WAREHOUSE IDENTIFIER($DQ_WH) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT USAGE ON WAREHOUSE IDENTIFIER($DQ_WH) TO ROLE IDENTIFIER($DQ_STEWARD_ROLE);


/* ---------------------------------------------------------------------------
   4. Database and schema grants

   Three functions, three levels of access:

     OWNER    — owns the framework. Creates and replaces its objects, attaches
                and detaches data metric functions, deploys alerts and tasks.
     ENGINEER — authors rules and registers monitors. Needs to create objects in
                the control plane schema (custom DMFs, views) but not to own it.
     STEWARD  — investigates and resolves issues. Reads everything in the control
                plane; writes nothing directly. Every steward write goes through
                an owner's-rights procedure, which is what makes the audit trail
                trustworthy and keeps the steward role genuinely read-only.

   If the config names the same role for more than one function, these grants
   simply overlap. That is harmless.
   --------------------------------------------------------------------------- */

/* Database usage for all three. */
GRANT USAGE ON DATABASE IDENTIFIER($DQ_DB) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);
GRANT USAGE ON DATABASE IDENTIFIER($DQ_DB) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT USAGE ON DATABASE IDENTIFIER($DQ_DB) TO ROLE IDENTIFIER($DQ_STEWARD_ROLE);

/* Owner: full control of the control plane schema. */
GRANT ALL ON SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_OWNER_ROLE);

/* Engineer: can add rules, custom DMFs and views, but does not own the schema. */
GRANT USAGE, CREATE TABLE, CREATE VIEW, CREATE FUNCTION, CREATE PROCEDURE
  ON SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);

/* Steward: read the control plane, and nothing more.
   ALL + FUTURE together, so this works whether the schema is empty now or
   already populated by a previous run. */
GRANT USAGE ON SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_STEWARD_ROLE);

GRANT SELECT ON ALL    TABLES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_STEWARD_ROLE);
GRANT SELECT ON FUTURE TABLES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_STEWARD_ROLE);
GRANT SELECT ON ALL    VIEWS  IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_STEWARD_ROLE);
GRANT SELECT ON FUTURE VIEWS  IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_STEWARD_ROLE);

/* Stewards call procedures to record remediation; they do not write tables.

   Note what is deliberately ABSENT: there is no blanket
   "GRANT USAGE ON ALL PROCEDURES ... TO steward" here. The control plane
   contains procedures that attach and detach monitors, deploy alerts and change
   schedules. A steward who could call SP_DETACH_MONITOR could silently switch
   off the check that is reporting their own issue, and nothing in the audit
   trail would look wrong.

   Stewards are therefore granted named procedures only, at the point where each
   procedure is defined. See the grant block at the end of
   sql/13_ops_alerting_procs.sql. */

/* Engineers need the same read and execute access as stewards, plus authoring. */
GRANT SELECT ON ALL    TABLES     IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT SELECT ON FUTURE TABLES     IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT SELECT ON ALL    VIEWS      IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT SELECT ON FUTURE VIEWS      IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT USAGE  ON ALL    PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);
GRANT USAGE  ON FUTURE PROCEDURES IN SCHEMA IDENTIFIER($DQ_SCHEMA_FQN) TO ROLE IDENTIFIER($DQ_ENGINEER_ROLE);


SELECT 'Foundation complete'          AS status,
       $DQ_SCHEMA_FQN                 AS control_plane,
       CURRENT_ROLE()                 AS deployed_as,
       $DQ_ENGINEER_ROLE              AS engineer_role,
       $DQ_STEWARD_ROLE               AS steward_role,
       'Run sql/01a_account_prerequisites.sql if not already done' AS next_step;
