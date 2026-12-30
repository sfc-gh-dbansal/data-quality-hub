# Privilege model for the DEV pilot

Use existing dedicated DEV roles with only the privileges needed for their work. The role labels below are functional descriptions, not role names to create. Verify effective access, including inherited privileges, on the exact objects in the approved scope.

| Function | Access | Must not have through the pilot |
| --- | --- | --- |
| Baseline / measurement | Approved DEV warehouse and read-only access to the allowlisted synthetic output or a governed column projection. Measurement procedures can write only scoped control-plane history. | Source writes, unrelated objects, or account-wide metadata. |
| Builder | Approved warehouse and creation rights for the new objects in the named DEV schemas only. Mutates the isolated fixture and manages configuration via reviewed code. | Account administration or permission to change shared source models, roles, schedules, or integrations. |
| Steward | Assigned-only projection and `USAGE` on exact vetted action signatures, plus required parent access. | Raw data, unassigned issues, base-table writes, stock procedures, monitor edits, or admin actions. |
| Leadership | Approved aggregate view and usage of the approved DEV app, as applicable. | Individual issues, notes, source rows, configuration, or actions. |

If a privilege is missing, show the minimal object-scoped request to the platform owner. Authorize that change separately after the objects or procedures exist. Do not run the stock `01a_account_prerequisites.sql`, use an elevated role, or grant `ALL`, `FUTURE`, or `IMPORTED PRIVILEGES` to unblock the pilot.

## Identity and enforcement

The default Streamlit-in-Snowflake connection runs with owner privileges. `st.user.user_name` identifies the viewer; it does not authorize SQL. A filtered Issue Queue, a `FIELD_POLICY` row, and the stored `drill_down_projection` are not access boundaries in the reference app. The sample may read whole rows, run free-form SQL, and expose write controls. Do not grant it to the viewer roles or copy those paths.

Use reviewed projections and vetted actions that check the authenticated identity and current assignment server-side. Verify the identity inside the write path and compare the event's actor with the actual test steward. Do not accept an actor argument from the caller or give the caller base-table write privileges. Verify unauthorized action attempts on an issue whose state otherwise permits the action.

An approved container-runtime app on Streamlit 1.53.1 or later can use `st.connection("snowflake-callers-rights")` with caller grants. It uses the viewer's default role rather than the role selected in Snowsight. Confirm the effective identity, roles, and both allowed and denied objects/procedures in the real runtime. Never fall back to a broader owner-rights connection for a steward request, or cache one viewer's data for others. If the runtime cannot enforce the required separation, leave the steward app undeployed.

## Optional native monitoring is separate

The on-demand pilot uses aggregate SQL and does not need native Data Quality Monitoring grants or shared monitoring result views. If native attachment is later approved, Snowflake Data Quality Monitoring requires Enterprise Edition or higher, `EXECUTE DATA METRIC FUNCTION` on the account, DMF usage, and the required target privilege. The non-owner path needs `SELECT` and the documented `EXECUTE AS ROLE` association. Reading scheduled results uses different privileges; scope metadata to the exact target instead of requiring blanket access.

- [Data quality access control](https://docs.snowflake.com/en/user-guide/data-quality-access-control)
- [Streamlit privileges](https://docs.snowflake.com/en/developer-guide/streamlit/object-management/privileges)
- [Streamlit owner rights](https://docs.snowflake.com/en/developer-guide/streamlit/object-management/owners-rights) and [restricted caller rights](https://docs.snowflake.com/en/developer-guide/streamlit/features/restricted-callers-rights)
- [Stored procedure execution rights](https://docs.snowflake.com/en/developer-guide/stored-procedure/stored-procedures-rights)