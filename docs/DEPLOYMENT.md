# Build and test the DEV pilot

Use the [Cortex Code Prompt Playbook](COCO_PLAYBOOK.html) one step at a time. This repository is a design reference, not an installer. The first build uses one approved synthetic output, one isolated fixture, and on-demand aggregate SQL. It does not require native DMF attachment or shared account monitoring data.

## Before writes

Confirm the named DEV connection, organization/account name and locator, existing dedicated roles, warehouse, and pre-provisioned schema. List exact FQNs and columns in the read allowlist and exact pilot objects in the separate write allowlist. The same Snowflake account may also contain production. Verify context and actual grants rather than relying on the name of a role, connection, or schema. See the [privilege model](PRIVILEGE_MODEL.md).

P1-P3 draft an untracked config and a guard that raises on mismatch or unresolved settings. `sql/00_bootstrap.sql` can print `CONFIGURATION INCOMPLETE` or `INVALID` without aborting; it is not that guard. `sql/01_foundation.sql` assumes provisioning and grant authority. Do not run either file or `sql/01a_account_prerequisites.sql` as part of the pilot.

Approve the plan before editing, then review the exact diff and DEV commands. Load the reviewed local config, guard, and approved pilot change files in the **same** explicitly pinned connection/session, in that order. Use the command shape in P3. Prove with a harmless check that the CLI stops before subsequent statements when the guard raises. A successful dry run or preflight in a separate session is not authorization to execute DDL, upload files, or mutate a fixture. If you cannot guard the session that performs the change, stop.

## Acceptance

- Verify fresh `INLINE` results for all three registered output checks. `NO_DATA` is separate from a measured zero, a failure, or a passing result.
- On the fixture, verify the expected measurement and one assigned `OPEN` issue. Prove both `OPEN/STILL_FAILING` and `RESOLVED/CONFIRMED_FIXED` on the **same issue ID**, with the authenticated actor in the audit events.
- Build the new app under `pilot/app/`; do not deploy `streamlit/`. Test an assigned steward, an unassigned steward with the same narrow role, and a restricted leadership viewer. Check denied reads and writes in the backend as well as the UI.
- Reconcile exact Snowflake associations, rights, and policies. Verify no attachments, recurring automation, or outbound path were introduced by the pilot. If any pilot rebuild is separately approved, verify bindings, grants, and policies again. Do not drop a shared database for cleanup.

The stock `99_verify_install.sql` reports rows and does not gate acceptance. It can report zero failures with no measurements. Scheduled monitoring, external alerts, broader coverage, and promotion require separate review after the pilot. See [the reference map](EXTENDING.md) for the relevant sources and their limitations.