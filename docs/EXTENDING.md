# Reference map and procedure contracts

Use the [prompt playbook](COCO_PLAYBOOK.html) for the build order. The SQL and app below illustrate a wider framework than the pilot. Adapt individual definitions after review; do not run the numbered files as an installer.

| Reference | Borrow for the pilot | Leave out or adapt |
| --- | --- | --- |
| [Environment template](../config/environments/_template.sql), [bootstrap](../sql/00_bootstrap.sql), [foundation](../sql/01_foundation.sql), [prerequisites](../sql/01a_account_prerequisites.sql) | Explicit local settings and preflight checks. | Use a pre-provisioned DEV schema and a new fail-closed guard. Stock bootstrap can print invalid config without aborting; foundation and prerequisites assume broad grant and provisioning rights. |
| [Control plane](../sql/10_dq_control_plane.sql) | `STEWARD`, `RULE_LIBRARY`, `MONITOR_CONFIG`, `DMF_RESULT_HISTORY`, `ISSUE_LOG`, `REMEDIATION_LOG`. | Seed reviewed pilot rows. Omit account-wide coverage, broad grants, and alert tables. Derive coverage from explicit allowed output monitors and their results. |
| [Core procedures](../sql/12_procedures.sql), [inline evaluation](../sql/17_inline_evaluation.sql) | Registration, history, comparisons, and issue state model. In the reference, the latest-result view in `17` replaces the one in `10`. | Use exact monitor keys, bounded evaluation, allowlisted handlers, and secure issue access. The reference latest-result match does not use exact association IDs. |
| [DMF library](../sql/11_dmf_library.sql), [custom DMF template](../templates/custom_dmf.sql) | Metric design examples for later work. | Use deterministic aggregate SQL in the pilot. Do not create or attach custom DMFs or expose raw rows. |
| [Ops/alerts](../sql/13_ops_alerting_procs.sql), [cadence](../sql/15_schedule_control.sql), [orchestration](../sql/16_orchestration.sql), [verifier](../sql/99_verify_install.sql) | Optional pipeline health, scheduling, and diagnostics designs. | Do not run in the pilot. Orchestration can deploy enabled alerts; blank integration settings are not an outbound lock. A recent history count does not prove a scheduled run. |
| [Streamlit source](../streamlit/README.md) | Overview and issue queue layout ideas. | Build a new app with the [pilot privilege model](PRIVILEGE_MODEL.md). The sample manifest is for inspection. |

## Procedure contracts in the reference

`SP_REGISTER_MONITOR` takes these 17 arguments in order:

```text
P_RULE_ID, P_TARGET_DATABASE, P_TARGET_SCHEMA, P_TARGET_OBJECT,
P_TARGET_OBJECT_TYPE, P_TARGET_COLUMN, P_TARGET_ARGUMENTS, P_SCHEDULE,
P_THRESHOLD_OPERATOR, P_THRESHOLD_VALUE, P_SEVERITY, P_DOMAIN, P_LAYER,
P_STEWARD_ID, P_SLA_HOURS, P_BUSINESS_CONTEXT, P_AUTO_ATTACH
```

Create or verify the `RULE_LIBRARY` row before registering a monitor. Rule scope, metric identity or reviewed handler mapping, category, and remediation hints belong on the rule. With `P_AUTO_ATTACH = FALSE`, the stock response is `MON_... | not attached`. Capture the ID and verify the binding. Registration is an upsert; `FALSE` does not detach an existing check. Do not treat the returned string or configured cadence as proof of Snowflake attachment state.

`SP_EVALUATE_INLINE(P_MONITOR_ID)` writes a measurement with `REFERENCE_ID = 'INLINE'`; it opens no issue. Use a known non-null ID. `NULL` evaluates all enabled monitors in the reference. `SP_EVALUATE_MONITORS()` is unscoped and does not correctly revalidate `RESOLVED/PENDING` on the same issue. `SP_RUN_INLINE_CYCLE()` adds bulk work and operations collection. Adapt a detector that accepts one known monitor and a fresh measurement.

`SP_RECORD_REMEDIATION(P_ISSUE_ID, P_NEW_STATUS, P_ACTOR, P_NOTE, P_ROOT_CAUSE)` trusts the actor supplied and does not check assignment. `SP_REVALIDATE_ISSUE(P_ISSUE_ID)` updates the existing issue and audit log, not measurement history. Adapt the state transitions, not the stock authorization or metric selection. Prove the outcome on the same issue using its state and audit rows.

Native attachment is separate. `SP_ATTACH_MONITOR(P_MONITOR_ID)` takes just one ID. The reference changes the object-wide cadence and does not implement the non-owner `EXECUTE AS ROLE` path. `SP_SYNC_ATTACHMENTS()` marks matches but does not clear every stale flag. If a future attachment is approved, inspect the actual target references and require a native result tied to the exact association before claiming scheduled monitoring.

## Snowflake documentation

- [Executing SQL files on one connection](https://docs.snowflake.com/en/developer-guide/snowflake-cli/sql/execute-sql)
- [Custom DMF signatures](https://docs.snowflake.com/en/sql-reference/sql/create-data-metric-function) and [native expectations](https://docs.snowflake.com/en/user-guide/data-quality-expectations)