# Working on the DQ Command Center blueprint

Follow [docs/COCO_PLAYBOOK.html](docs/COCO_PLAYBOOK.html) one prompt at a time. Treat `sql/`, `templates/`, and `streamlit/` as read-only design references when following the playbook. Build the adapted pilot in a separate `pilot/` directory. Do not deploy the reference scripts or sample app unchanged.

## Scope and approvals

- Pin the approved DEV connection alias, organization/account and locator, role, warehouse, write schema, and exact fully qualified object and column allowlists. No defaults. A DEV label is not a security boundary. Use existing dedicated DEV roles, disable secondary roles for CLI execution, and verify actual context in every session that will execute work. Stop on uncertainty or mismatch.
- Only one approved synthetic business output is in scope. Read only its approved columns and return counts, not rows. Change data only in the separately approved fixture and use invented values. No account-wide metadata, UAT/production, changes to source models, native DMF attachments, tasks, alerts, schedules, or notifications. No account-level or blanket grants. Route missing object-scoped access to the platform owner for separate review.
- Show the plan and stop before implementing. After plan approval, show the exact diff, impacted objects and roles, commands, and tests. Wait for separate explicit approval for each exact DEV write or deployment batch, including stateful procedure calls, fixture mutations, and rebuilds. Approval for one batch does not authorize another.
- Use `snow sql -c` with explicit role, warehouse, database, and schema. Load the local config, fail-closed session guard, and approved change files in that order in one invocation. The guard must raise before writes; don't change context after the guard or reuse a preflight from a different session. Printed statuses and CLI exit status do not prove successful setup. DDL is not an all-or-nothing batch.

## Implementation requirements

- Seed reviewed rules and an active named steward before registering monitors. Check the real [registration signature](sql/12_procedures.sql). Require `P_AUTO_ATTACH = FALSE` and reject targets or check handlers outside the allowlist.
- Measure first, then confirm thresholds. Use explicit monitor IDs and record exact monitor identity, result source, value, and time. Distinguish fresh zero, `NO_DATA`, and execution failure. The reference latest-result view is not identity-safe for all associations. An `INLINE` row never proves scheduled monitoring.
- Scope pilot detection to one monitor and its fresh result; use only the designated fixture monitor for the acceptance exercise. Revalidate and audit the same issue ID. Verify the authenticated identity and assignment in the backend, restrict transitions, bind inputs, and update issue and audit consistently. A UI filter, supplied actor string, or `FIELD_POLICY` row does not enforce authorization.
- Leadership consumes approved aggregates only. Stewards consume an assigned-only projection and narrow vetted actions, never the stock procedures, raw data, config or arbitrary SQL. Keep per-user data and caller sessions out of shared caches. If the runtime cannot enforce separation and trusted actor identity, do not release the steward app.

Report results as verified in DEV, local-only, blocked, or not run. Keep query IDs, customer settings, and access-test evidence in approved storage outside Git. A dry run is not deployment or acceptance.