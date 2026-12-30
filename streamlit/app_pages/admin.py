"""Admin — run the framework, manage stewards, inspect its own health.

Deliberately separated from the steward-facing pages: the actions here mutate
framework state or spend serverless credits, and belong to the platform owner
rather than to whoever is triaging issues today.
"""

from __future__ import annotations

import streamlit as st

from lib import actions, queries as q
from lib.config import DOMAIN_SOURCE
from lib.session import current_user
from lib.ui import empty_state, page_header, result_message


def render(session) -> None:
    page_header(
        "Admin",
        "Run evaluation cycles, manage stewards, and check the framework's own health.",
        ":material/settings:",
    )

    tab_run, tab_stewards, tab_diag, tab_about = st.tabs(
        ["Run the framework", "Stewards", "Diagnostics", "How it works"]
    )

    with tab_run:
        _render_run(session)
    with tab_stewards:
        _render_stewards(session)
    with tab_diag:
        _render_diagnostics(session)
    with tab_about:
        _render_about()


def _render_run(session) -> None:
    st.caption(
        "Reference controls for a wider framework. The DEV pilot runs on demand "
        "and does not expose them."
    )

    st.subheader("Evaluation paths")
    c1, c2 = st.columns(2, gap="large")

    with c1:
        with st.container(border=True):
            st.markdown("**Scheduled path** (production)")
            st.caption(
                "Snowflake evaluates each DMF on its cadence and writes to "
                "SNOWFLAKE.LOCAL. This copies those results in and raises issues. "
                "Reflects only what Snowflake has already evaluated."
            )
            if st.button("Snapshot + evaluate", icon=":material/cloud_download:",
                         use_container_width=True):
                with st.spinner("Running…"):
                    msg = actions.run_dq_cycle(session)
                actions.clear_caches()
                result_message(msg)

    with c2:
        with st.container(border=True):
            st.markdown("**On-demand path** (immediate)")
            st.caption(
                "Invokes every configured metric directly and writes to the same "
                "history table. Use after a fix, or to assess an object before "
                "committing to scheduled monitoring. Costs warehouse compute, not "
                "serverless DMF credits."
            )
            if st.button("Evaluate now", icon=":material/bolt:", type="primary",
                         use_container_width=True):
                with st.spinner("Measuring every monitor…"):
                    msg = session.sql(
                        f"CALL {q.DQ_SCHEMA}.SP_RUN_INLINE_CYCLE()"
                    ).collect()[0][0]
                actions.clear_caches()
                result_message(msg)

    st.divider()
    st.subheader("Individual steps")
    s1, s2, s3, s4 = st.columns(4)
    with s1:
        if st.button("Snapshot results", icon=":material/download:", use_container_width=True):
            result_message(actions.snapshot_results(session, 48))
            actions.clear_caches()
    with s2:
        if st.button("Evaluate monitors", icon=":material/fact_check:", use_container_width=True):
            result_message(actions.evaluate_monitors(session))
            actions.clear_caches()
    with s3:
        if st.button("Collect ops health", icon=":material/health_and_safety:",
                     use_container_width=True):
            result_message(actions.collect_ops_health(session))
            actions.clear_caches()
    with s4:
        if st.button("Refresh scorecard", icon=":material/assessment:", use_container_width=True):
            msg = session.sql(f"CALL {q.DQ_SCHEMA}.SP_SNAPSHOT_SCORECARD()").collect()[0][0]
            result_message(msg)
            actions.clear_caches()

    st.divider()
    st.subheader("Attachment reconciliation")
    st.caption(
        "Imports matching attachments. Compare actual references to detect stale flags."
    )
    if st.button("Reconcile with Snowflake", icon=":material/sync:", use_container_width=True):
        result_message(actions.sync_attachments(session))
        actions.clear_caches()


def _render_stewards(session) -> None:
    st.caption(
        "Stewards own domains. The Snowflake user mapping lets the Issue Queue filter "
        "to 'my issues' automatically."
    )
    stewards = q.stewards(session)
    if not stewards.empty:
        st.dataframe(
            stewards, use_container_width=True, hide_index=True,
            column_config={"IS_ACTIVE": st.column_config.CheckboxColumn("Active")},
        )

    st.divider()
    st.subheader("Add or update a steward")

    existing_ids = ["(new)"] + stewards["STEWARD_ID"].tolist() if not stewards.empty else ["(new)"]
    pick = st.selectbox("Steward", existing_ids)
    row = None
    if pick != "(new)" and not stewards.empty:
        row = stewards[stewards["STEWARD_ID"] == pick].iloc[0]

    with st.form("steward_form"):
        c1, c2 = st.columns(2)
        with c1:
            sid = st.text_input(
                "Steward ID", value=row["STEWARD_ID"] if row is not None else "STW_",
                disabled=row is not None,
            )
            name = st.text_input("Name", value=row["STEWARD_NAME"] if row is not None else "")
            email = st.text_input("Email", value=row["EMAIL"] if row is not None else "")
        with c2:
            domains = list(DOMAIN_SOURCE.keys())
            cur_dom = row["DOMAIN"] if row is not None and row["DOMAIN"] in domains else domains[0]
            domain = st.selectbox("Domain", domains, index=domains.index(cur_dom))
            role_title = st.text_input("Role", value=row["ROLE_TITLE"] if row is not None else "")
            sf_user = st.text_input(
                "Snowflake user", value=row["SNOWFLAKE_USER"] if row is not None else "",
                help="Used to auto-filter the Issue Queue to this person's issues.",
            )
        slack = st.text_input("Slack handle", value=row["SLACK_HANDLE"] if row is not None else "")

        if st.form_submit_button("Save steward", type="primary", icon=":material/save:"):
            if not sid.strip() or not name.strip():
                st.error("Steward ID and name are required.", icon=":material/error:")
            else:
                msg = actions.upsert_steward(
                    session, steward_id=sid.strip().upper(), name=name, email=email,
                    slack=slack or None, role_title=role_title or None, domain=domain,
                    snowflake_user=(sf_user or None) and sf_user.strip().upper(),
                )
                actions.clear_caches()
                result_message(msg)


def _render_diagnostics(session) -> None:
    st.caption("Is the framework itself working.")

    status = q.framework_status(session)
    if status.empty:
        empty_state("Could not read framework status.")
    else:
        st.dataframe(
            status, use_container_width=True, hide_index=True,
            column_config={
                "CHECK_NAME": st.column_config.TextColumn("Check", width="medium"),
                "VALUE": st.column_config.TextColumn("Value", width="small"),
                "DETAIL": st.column_config.TextColumn("Detail", width="large"),
            },
        )

    st.divider()
    c1, c2 = st.columns(2, gap="large")

    with c1:
        st.subheader("Session")
        st.code(
            f"user       {current_user(session)}\n"
            f"role       {session.sql('SELECT CURRENT_ROLE()').collect()[0][0]}\n"
            f"warehouse  {session.sql('SELECT CURRENT_WAREHOUSE()').collect()[0][0]}\n"
            f"database   {q.DQ_SCHEMA}",
            language=None,
        )

    with c2:
        st.subheader("Evaluation cost profile")
        profile = q.cost_profile(session)
        if profile.empty:
            empty_state("No attached monitors.")
        else:
            total = profile["METRIC_EVALUATIONS_PER_MONTH"].fillna(0).sum()
            st.metric("Metric evaluations / month", f"{int(total):,}", border=True)
            st.caption(
                "DMF evaluation is billed on Snowflake-managed serverless compute. "
                "Cadence is the primary lever — see Monitors → Cadence & cost."
            )

    st.divider()
    with st.expander("Run arbitrary read-only SQL against the control plane"):
        st.caption(
            "For debugging. Writes should go through the framework procedures so the "
            "audit trail stays intact."
        )
        default = f"SELECT * FROM {q.DQ_SCHEMA}.V_MONITOR_LATEST_RESULT LIMIT 20"
        query = st.text_area("Query", value=default, height=110)
        if st.button("Run", icon=":material/play_arrow:"):
            lowered = query.strip().lower()
            if not lowered.startswith(("select", "with", "show", "describe")):
                st.error("Read-only queries only.", icon=":material/block:")
            else:
                try:
                    st.dataframe(
                        session.sql(query).to_pandas(),
                        use_container_width=True, hide_index=True,
                    )
                except Exception as exc:
                    st.error(f"{exc}", icon=":material/error:")


def _render_about() -> None:
    # Build the source systems table dynamically from DOMAIN_REGISTRY
    try:
        domain_rows = session.sql(
            "SELECT domain_code, domain_name, COALESCE(ingestion_path, source_system, '') "
            "FROM DOMAIN_REGISTRY WHERE is_active ORDER BY display_order, domain_code"
        ).collect()
        if domain_rows:
            domain_table = "| Domain | Name | Ingestion path |\n|---|---|---|\n"
            domain_table += "\n".join(
                f"| **{r[0]}** | {r[1]} | {r[2]} |" for r in domain_rows
            )
        else:
            domain_table = "_No domains configured. Add rows to DOMAIN_REGISTRY._"
    except Exception:
        domain_table = "_DOMAIN_REGISTRY unavailable._"

    st.markdown(
        f"""
### Source systems

{domain_table}

### How a check becomes a closed issue

1. **RULE_LIBRARY** holds reusable rules: a Snowflake system or custom DMF.
2. **MONITOR_CONFIG** binds a rule to an object and column, with its own threshold,
   cadence, severity, steward and SLA. This is the single source of truth.
3. `SP_ATTACH_MONITOR` translates that row into
   `ALTER … ADD DATA METRIC FUNCTION`, and Snowflake evaluates it on schedule.
4. `SP_SNAPSHOT_DMF_RESULTS` copies measurements from `SNOWFLAKE.LOCAL` into
   **DMF_RESULT_HISTORY**, so the app needs no grants on the SNOWFLAKE database
   and history outlives Snowflake's own retention window.
5. `SP_EVALUATE_MONITORS` compares each measurement to its threshold and maintains
   **ISSUE_LOG** — opening, deduplicating, and **auto-closing** issues when a
   metric recovers.
6. Alerts route open issues to stewards. **REMEDIATION_LOG** is append-only.

### Design decisions worth knowing

- **Rules are data, not code.** Adding a check is an INSERT. This app is one
  client of the framework; a task, a notebook or Cortex Code are equally valid.
- **Every write goes through a stored procedure.** Stewards need no privilege on
  the monitored tables and cannot bypass the audit trail.
- **Enabled and attached are separate.** Disabling silences a noisy check but
  keeps its history; detaching stops serverless billing.
- **Two evaluation paths, one result table.** Scheduled evaluation is the
  production path; on-demand inline evaluation answers "is it fixed now" without
  waiting for the next cadence boundary.
- **Resolution is a claim, not proof.** Marking an issue resolved flags it for
  revalidation; the next measurement confirms the fix or reopens it.

### Known constraints

- Custom DMF bodies cannot call non-deterministic functions such as
  `CURRENT_TIMESTAMP()`. Use `SNOWFLAKE.CORE.DATA_METRIC_SCHEDULED_TIME()`.
- `SYSTEM$DATA_METRIC_SCAN` returns offending rows for system DMFs only. Custom
  rules carry an equivalent predicate for drill-down.
- `SCHEMA_CHANGE_COUNT` compares against its previous evaluation, so it only
  works on the scheduled path and is skipped inline.
- `DATA_METRIC_SCHEDULE` is a property of the object, not of each metric, so all
  DMFs on one table share a cadence.
- Minimum DMF cadence is 5 minutes. Data Quality Monitoring requires Enterprise
  Edition.
        """
    )
