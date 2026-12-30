"""Pipeline Ops — monitoring the machinery, not just the data.

Content quality and pipeline health are different failure modes and need
different responses. A stopped refresh can leave content checks passing on
stale data.

Checks supported:
  DYNAMIC_TABLE  FAILURE, LAG_BREACH, REFRESH_MODE_DEGRADED
  TASK           FAILURE, NOT_RUN
  PROCEDURE      FAILURE
"""

from __future__ import annotations

import altair as alt
import streamlit as st

from lib import actions, queries as q
from lib.config import OPS_CHECK_TYPES, OPS_OBJECT_TYPES, SEVERITIES
from lib.ui import empty_state, fmt_num, ops_badge, page_header, result_message


def render(session) -> None:
    page_header(
        "Pipeline Ops",
        "Health of the dynamic tables, tasks and procedures that produce the data.",
        ":material/account_tree:",
    )

    tab_health, tab_dt, tab_tasks, tab_add = st.tabs(
        ["Current health", "Dynamic table refreshes", "Task runs", "Add a monitor"]
    )

    with tab_health:
        _render_health(session)
    with tab_dt:
        _render_dt(session)
    with tab_tasks:
        _render_tasks(session)
    with tab_add:
        _render_add(session)


def _render_health(session) -> None:
    c1, c2 = st.columns([4, 1])
    with c2:
        if st.button("Refresh now", icon=":material/refresh:"):
            with st.spinner("Collecting…"):
                msg = actions.collect_ops_health(session)
            actions.clear_caches()
            result_message(msg)
            st.rerun()

    health = q.ops_health(session)
    if health.empty:
        empty_state(
            "No ops health data yet.",
            "Click 'Refresh now' to run the collector.",
        )
        return

    m = st.columns(4)
    m[0].metric("Checks", len(health), border=True)
    m[1].metric(
        "Failed", int((health["STATUS"] == "FAILED").sum()), border=True,
        delta_color="inverse",
    )
    m[2].metric("Warning", int((health["STATUS"] == "WARNING").sum()), border=True)
    m[3].metric("Healthy", int((health["STATUS"] == "HEALTHY").sum()), border=True)

    unknown = int((health["STATUS"] == "UNKNOWN").sum())
    if unknown:
        st.caption(
            f"{unknown} check(s) report UNKNOWN — the object has no run history yet, "
            "or the monitored object does not exist."
        )

    problems = health[health["STATUS"].isin(["FAILED", "WARNING"])]
    if not problems.empty:
        st.subheader("Needs attention")
        for _, row in problems.iterrows():
            with st.container(border=True):
                cols = st.columns([4, 1, 2])
                with cols[0]:
                    st.markdown(f"**`{row['OBJECT_FQN']}`** — {row['CHECK_TYPE']}")
                    if row["BUSINESS_CONTEXT"]:
                        st.caption(row["BUSINESS_CONTEXT"])
                with cols[1]:
                    st.markdown(ops_badge(row["STATUS"]))
                with cols[2]:
                    if row["OBSERVED_VALUE"] is not None and str(row["OBSERVED_VALUE"]) != "nan":
                        st.caption(
                            f"observed {fmt_num(row['OBSERVED_VALUE'], 1)} · "
                            f"threshold {fmt_num(row['THRESHOLD_VALUE'], 1)}"
                        )
                if row["DETAIL"]:
                    with st.expander("Detail"):
                        st.json(row["DETAIL"])

    st.divider()
    st.subheader("All checks")
    st.dataframe(
        health[["STATUS", "OBJECT_FQN", "OBJECT_TYPE", "CHECK_TYPE", "OBSERVED_VALUE",
                "THRESHOLD_VALUE", "SEVERITY", "DOMAIN", "COLLECTED_AT"]],
        use_container_width=True, hide_index=True,
        column_config={"OBJECT_FQN": st.column_config.TextColumn("Object", width="medium")},
    )


def _render_dt(session) -> None:
    st.caption(
        "Look for failed refreshes and refreshes silently falling back from "
        "incremental to full — which multiplies both latency and cost."
    )
    refreshes = q.dynamic_table_refreshes(session)
    if refreshes.empty:
        empty_state("No refresh history for this database yet.")
        return

    m = st.columns(4)
    m[0].metric("Refreshes (recent)", len(refreshes), border=True)
    m[1].metric("Failed", int((refreshes["STATE"] != "SUCCEEDED").sum()), border=True,
                delta_color="inverse")
    m[2].metric("Full refreshes", int((refreshes["REFRESH_ACTION"] == "FULL").sum()), border=True)
    m[3].metric("Avg duration", f"{fmt_num(refreshes['DURATION_SEC'].mean(), 1)}s", border=True)

    latest = refreshes.sort_values("REFRESH_START_TIME").groupby("NAME").tail(1)
    st.subheader("Current lag by dynamic table")
    st.altair_chart(
        alt.Chart(latest)
        .mark_bar()
        .encode(
            x=alt.X("LAG_MINUTES:Q", title="Lag (minutes)"),
            y=alt.Y("NAME:N", sort="-x", title=None),
            color=alt.Color("SCHEMA_NAME:N", legend=alt.Legend(title="Layer", orient="bottom")),
            tooltip=["NAME", "SCHEMA_NAME", "LAG_MINUTES", "STATE", "REFRESH_ACTION"],
        )
        .properties(height=max(200, 32 * len(latest))),
        use_container_width=True,
    )

    st.subheader("Refresh history")
    st.dataframe(
        refreshes[["NAME", "SCHEMA_NAME", "STATE", "REFRESH_ACTION",
                   "REFRESH_START_TIME", "DURATION_SEC", "LAG_MINUTES"]],
        use_container_width=True, hide_index=True,
    )


def _render_tasks(session) -> None:
    st.caption(
        "The framework's own tasks appear here. If TASK_DQ_CYCLE stops running, the "
        "framework goes blind — which is why it monitors itself."
    )
    runs = q.task_runs(session)
    if runs.empty:
        empty_state("No task history for this database yet.")
        return

    m = st.columns(3)
    m[0].metric("Runs", len(runs), border=True)
    m[1].metric("Failed", int((runs["STATE"] == "FAILED").sum()), border=True,
                delta_color="inverse")
    m[2].metric("Succeeded", int((runs["STATE"] == "SUCCEEDED").sum()), border=True)

    failures = runs[runs["STATE"] == "FAILED"]
    if not failures.empty:
        st.error(f"{len(failures)} failed task run(s)", icon=":material/error:")
        st.dataframe(
            failures[["NAME", "SCHEDULED_TIME", "ERROR_MESSAGE"]],
            use_container_width=True, hide_index=True,
        )

    st.dataframe(
        runs[["NAME", "SCHEMA_NAME", "STATE", "SCHEDULED_TIME", "COMPLETED_TIME",
              "DURATION_SEC"]],
        use_container_width=True, hide_index=True,
    )


def _render_add(session) -> None:
    st.caption("Register a health check against a pipeline object.")

    stewards = q.stewards(session)
    existing = q.ops_monitors(session)

    obj_type = st.selectbox("Object type", OPS_OBJECT_TYPES)

    # Offer real candidates where we can enumerate them, so the user does not
    # have to type an object name from memory.
    candidates: list[str] = []
    if obj_type == "DYNAMIC_TABLE":
        objs = q.selectable_objects(session)
        dts = objs[objs["TARGET_OBJECT_TYPE"].str.upper().str.contains("DYNAMIC")]
        candidates = [f"{r['TARGET_SCHEMA']}.{r['TARGET_OBJECT']}" for _, r in dts.iterrows()]
    elif obj_type == "TASK":
        runs = q.task_runs(session)
        if not runs.empty:
            candidates = sorted({f"DQ.{n}" for n in runs["NAME"].dropna().unique()})
        candidates = candidates or ["DQ.TASK_DQ_CYCLE", "DQ.TASK_DQ_SCORECARD"]
    elif obj_type == "PROCEDURE":
        candidates = [
            "DQ.SP_EVALUATE_MONITORS", "DQ.SP_RUN_DQ_CYCLE",
            "DQ.SP_COLLECT_OPS_HEALTH", "DQ.SP_SNAPSHOT_DMF_RESULTS",
        ]

    with st.form("add_ops_monitor"):
        c1, c2 = st.columns(2)
        with c1:
            if candidates:
                picked = st.selectbox("Object (schema.name)", candidates)
                schema, name = picked.split(".", 1)
            else:
                schema = st.text_input("Schema", value="DQ")
                name = st.text_input("Object name", value="")
            check_type = st.selectbox("Check", OPS_CHECK_TYPES.get(obj_type, ["FAILURE"]))
        with c2:
            needs_threshold = check_type in ("LAG_BREACH", "NOT_RUN")
            threshold = st.number_input(
                "Threshold (minutes)" if needs_threshold else "Threshold (unused)",
                value=30.0 if needs_threshold else 0.0, step=5.0,
                disabled=not needs_threshold,
                help="Lag or time-since-last-run, in minutes.",
            )
            sev = st.selectbox("Severity", SEVERITIES, index=1)
            names = stewards["STEWARD_NAME"].tolist()
            stw = st.selectbox("Steward", names)

        domain = st.text_input("Domain", value="PLATFORM")
        context = st.text_area(
            "Business context",
            placeholder="What breaks downstream if this object fails.",
            height=80,
        )

        if st.form_submit_button("Register check", type="primary", icon=":material/add:"):
            if not name.strip():
                st.error("Object name is required.", icon=":material/error:")
            else:
                sid = stewards[stewards["STEWARD_NAME"] == stw].iloc[0]["STEWARD_ID"]
                msg = actions.register_ops_monitor(
                    session, object_type=obj_type, database=session.sql("SELECT CURRENT_DATABASE()").collect()[0][0],
                    schema=schema.strip().upper(), object_name=name.strip().upper(),
                    check_type=check_type,
                    threshold=threshold if needs_threshold else None,
                    severity=sev, domain=domain or None, steward_id=sid,
                    business_context=context or None,
                )
                actions.clear_caches()
                result_message(msg)

    st.divider()
    st.subheader("Registered ops monitors")
    if existing.empty:
        empty_state("None registered.")
    else:
        st.dataframe(
            existing, use_container_width=True, hide_index=True,
            column_config={"IS_ENABLED": st.column_config.CheckboxColumn("Enabled")},
        )
