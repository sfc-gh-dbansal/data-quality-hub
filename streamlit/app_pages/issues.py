"""Issue Queue — the steward's working surface.

Example issue queue and remediation layout. The reference filters are not an
assignment access boundary. Do not copy its raw-row drill-down into the pilot.

Four things a steward needs that a plain table does not give them:
  * why this matters (business context and remediation guidance from the rule)
  * the actual offending rows, not just a count
  * whether the value is drifting or spiked once
  * proof the fix worked — on-demand revalidation rather than waiting an hour
"""

from __future__ import annotations

import altair as alt
import streamlit as st

from lib import actions, queries as q
from lib.config import ROOT_CAUSES, STEWARD_STATUSES
from lib.session import current_user
from lib.ui import (
    caption_source,
    empty_state,
    fmt_num,
    issue_headline,
    page_header,
    result_message,
    severity_badge,
    sla_badge,
    status_badge,
    threshold_text,
)


def render(session) -> None:
    page_header(
        "Issue Queue",
        "Triage, investigate and resolve flagged data quality issues.",
        ":material/assignment_late:",
    )

    issues = q.open_issues(session)
    stewards = q.stewards(session)
    me = current_user(session)

    if issues.empty:
        empty_state(
            "No open issues.",
            "Issues appear here once a DMF measurement breaches its configured threshold. "
            "If you have just deployed, wait for the first evaluation cycle.",
        )
        _render_history(session)
        return

    # --- Filters -----------------------------------------------------------
    with st.container(border=True):
        c1, c2, c3, c4 = st.columns(4)
        with c1:
            f_sev = st.multiselect("Severity", sorted(issues["SEVERITY"].dropna().unique()))
        with c2:
            f_dom = st.multiselect("Source domain", sorted(issues["DOMAIN"].dropna().unique()))
        with c3:
            f_stw = st.multiselect("Steward", sorted(issues["STEWARD_NAME"].dropna().unique()))
        with c4:
            f_sla = st.multiselect("SLA state", sorted(issues["SLA_STATE"].dropna().unique()))

        # Convenience for a steward who only wants their own queue. Matches on
        # the STEWARD.snowflake_user mapping rather than on display name.
        mine = stewards[stewards["SNOWFLAKE_USER"].fillna("").str.upper() == me.upper()]
        only_mine = False
        if not mine.empty:
            only_mine = st.toggle(
                f"Only issues assigned to me ({mine.iloc[0]['STEWARD_NAME']})", value=False
            )

    view = issues.copy()
    if f_sev:
        view = view[view["SEVERITY"].isin(f_sev)]
    if f_dom:
        view = view[view["DOMAIN"].isin(f_dom)]
    if f_stw:
        view = view[view["STEWARD_NAME"].isin(f_stw)]
    if f_sla:
        view = view[view["SLA_STATE"].isin(f_sla)]
    if only_mine and not mine.empty:
        view = view[view["STEWARD_NAME"] == mine.iloc[0]["STEWARD_NAME"]]

    st.caption(f"{len(view)} of {len(issues)} open issues")

    if view.empty:
        empty_state("No issues match these filters.")
        return

    st.dataframe(
        view[[
            "SEVERITY", "STATUS", "SLA_STATE", "RULE_NAME", "TARGET_FQN", "TARGET_COLUMN",
            "MEASURED_VALUE", "THRESHOLD_OPERATOR", "THRESHOLD_VALUE", "DOMAIN", "LAYER",
            "STEWARD_NAME", "AGE_HOURS", "OCCURRENCE_COUNT",
        ]],
        use_container_width=True,
        hide_index=True,
        column_config={
            "TARGET_FQN": st.column_config.TextColumn("Object", width="medium"),
            "OCCURRENCE_COUNT": st.column_config.NumberColumn(
                "Occurrences", help="Consecutive failing evaluations"
            ),
            "AGE_HOURS": st.column_config.NumberColumn("Age (h)"),
        },
    )

    st.divider()

    # --- Work a single issue ----------------------------------------------
    st.subheader("Work an issue")

    labels = {issue_headline(r): r["ISSUE_ID"] for _, r in view.iterrows()}
    picked_label = st.selectbox("Select an issue", list(labels.keys()))
    if not picked_label:
        return

    issue_id = labels[picked_label]
    row = view[view["ISSUE_ID"] == issue_id].iloc[0]

    _render_issue_detail(session, row, stewards, me)
    _render_history(session)


def _render_issue_detail(session, row, stewards, me: str) -> None:
    with st.container(border=True):
        head = st.columns([4, 1, 1, 1])
        with head[0]:
            st.markdown(f"#### {row['RULE_NAME']}")
            st.markdown(f"`{row['TARGET_FQN']}`" + (f" · `{row['TARGET_COLUMN']}`" if row["TARGET_COLUMN"] else ""))
        with head[1]:
            st.markdown(severity_badge(row["SEVERITY"]))
        with head[2]:
            st.markdown(status_badge(row["STATUS"]))
        with head[3]:
            st.markdown(sla_badge(row["SLA_STATE"]))

        m = st.columns(4)
        m[0].metric("Measured", fmt_num(row["MEASURED_VALUE"], 2), border=True)
        m[1].metric("Expected", threshold_text(row["THRESHOLD_OPERATOR"], row["THRESHOLD_VALUE"]), border=True)
        m[2].metric("Age", f"{fmt_num(row['AGE_HOURS'])}h", border=True)
        m[3].metric("Occurrences", fmt_num(row["OCCURRENCE_COUNT"]), border=True)

        caption_source(row["DOMAIN"])
        if row.get("REMEDIATION_HINT"):
            st.info(row["REMEDIATION_HINT"], icon=":material/lightbulb:")

    tabs = st.tabs(["Offending rows", "Measurement trend", "Take action", "Audit trail"])

    # --- Offending rows ---------------------------------------------------
    with tabs[0]:
        st.caption(
            "Rows behind this metric. System DMFs use SYSTEM$DATA_METRIC_SCAN so the "
            "sample is guaranteed consistent with how the metric is computed; custom "
            "DMFs use the equivalent predicate stored on the rule."
        )
        if st.button("Load offending rows", icon=":material/search:", key=f"drill_{row['ISSUE_ID']}"):
            with st.spinner("Scanning…"):
                rows = q.offending_rows(session, row["ISSUE_ID"], limit=100)
            if rows.empty:
                st.warning(
                    "No rows returned. Table-scoped metrics such as ROW_COUNT and "
                    "FRESHNESS describe the object as a whole rather than individual rows.",
                    icon=":material/info:",
                )
            else:
                st.caption(f"Showing up to 100 rows ({len(rows)} returned)")
                st.dataframe(rows, use_container_width=True, hide_index=True)

    # --- Trend ------------------------------------------------------------
    with tabs[1]:
        hist = q.issue_measurement_history(session, row["MONITOR_ID"])
        if hist.empty or len(hist) < 2:
            empty_state(
                "Not enough measurements to plot a trend yet.",
                "Two or more evaluations are needed.",
            )
        else:
            base = alt.Chart(hist).encode(x=alt.X("MEASUREMENT_TIME:T", title=None))
            line = base.mark_line(point=True).encode(
                y=alt.Y("MEASURED_VALUE:Q", title="Measured value"),
                tooltip=["MEASUREMENT_TIME:T", "MEASURED_VALUE:Q"],
            )
            rule = (
                alt.Chart(hist.assign(threshold=float(row["THRESHOLD_VALUE"])))
                .mark_rule(strokeDash=[6, 4], color="#B3261E")
                .encode(y="threshold:Q")
            )
            st.altair_chart(line + rule, use_container_width=True)
            st.caption("Dashed line is the configured threshold.")

    # --- Action -----------------------------------------------------------
    with tabs[2]:
        act_l, act_r = st.columns([3, 2], gap="large")

        with act_l:
            with st.form(f"remediate_{row['ISSUE_ID']}"):
                st.markdown("**Record a decision**")
                new_status = st.selectbox("New status", STEWARD_STATUSES)
                root_cause = st.selectbox(
                    "Root cause", ["(not determined)"] + ROOT_CAUSES,
                    help="Drives the recurring-cause analysis on the Trends page.",
                )
                note = st.text_area(
                    "Resolution note",
                    placeholder="What was found, what was changed, and where the fix was applied.",
                    height=110,
                )
                submitted = st.form_submit_button(
                    "Save", type="primary", icon=":material/save:"
                )

            if submitted:
                if new_status in ("RESOLVED", "FALSE_POSITIVE") and not note.strip():
                    st.error(
                        "A note is required when resolving or dismissing an issue — "
                        "it is the audit record.",
                        icon=":material/error:",
                    )
                else:
                    msg = actions.record_remediation(
                        session,
                        issue_id=row["ISSUE_ID"],
                        new_status=new_status,
                        actor=me,
                        note=note,
                        root_cause=None if root_cause.startswith("(") else root_cause,
                    )
                    actions.clear_caches()
                    result_message(msg)
                    if new_status == "RESOLVED":
                        st.caption(
                            "Marked resolved and flagged for revalidation. The next "
                            "evaluation confirms the fix or reopens the issue."
                        )
                    st.rerun()

        with act_r:
            st.markdown("**Verify the fix now**")
            st.caption(
                "Re-runs the metric immediately instead of waiting for the next "
                "scheduled evaluation. Confirms or reopens the issue."
            )
            if st.button("Revalidate", icon=":material/refresh:", key=f"reval_{row['ISSUE_ID']}"):
                with st.spinner("Re-measuring…"):
                    msg = actions.revalidate_issue(session, row["ISSUE_ID"])
                actions.clear_caches()
                result_message(msg)
                st.rerun()

            st.divider()
            st.markdown("**Reassign**")
            options = stewards["STEWARD_NAME"].tolist()
            current = row["STEWARD_NAME"] if row["STEWARD_NAME"] in options else None
            new_steward = st.selectbox(
                "Steward", options,
                index=options.index(current) if current else 0,
                key=f"reassign_{row['ISSUE_ID']}",
            )
            if st.button("Reassign issue", icon=":material/person:", key=f"do_reassign_{row['ISSUE_ID']}"):
                sid = stewards[stewards["STEWARD_NAME"] == new_steward].iloc[0]["STEWARD_ID"]
                session.sql(
                    f"""UPDATE {q.DQ_SCHEMA}.ISSUE_LOG
                           SET steward_id = '{sid}', assigned_to = '{new_steward}'
                         WHERE issue_id = '{row['ISSUE_ID']}'"""
                ).collect()
                actions.record_remediation(
                    session, issue_id=row["ISSUE_ID"], new_status=row["STATUS"],
                    actor=me, note=f"Reassigned to {new_steward}", root_cause=None,
                )
                actions.clear_caches()
                st.success(f"Reassigned to {new_steward}", icon=":material/check_circle:")
                st.rerun()

    # --- Audit ------------------------------------------------------------
    with tabs[3]:
        trail = q.issue_audit_trail(session, row["ISSUE_ID"])
        if trail.empty:
            empty_state("No audit entries.")
        else:
            st.caption("Append-only. Entries are never updated or deleted.")
            st.dataframe(trail, use_container_width=True, hide_index=True)


def _render_history(session) -> None:
    st.divider()
    with st.expander("Resolved and dismissed issues (last 30 days)"):
        hist = q.all_issues(session, days=30)
        if hist.empty:
            empty_state("No issue history yet.")
            return
        closed = hist[hist["STATUS"].isin(["RESOLVED", "FALSE_POSITIVE", "SUPPRESSED"])]
        if closed.empty:
            empty_state("Nothing closed yet.")
            return
        st.dataframe(
            closed[[
                "SEVERITY", "STATUS", "RULE_NAME", "TARGET_FQN", "TARGET_COLUMN",
                "MEASURED_VALUE", "DOMAIN", "DETECTED_AT", "RESOLVED_AT", "RESOLVED_BY",
                "ROOT_CAUSE_CATEGORY", "REVALIDATION_STATUS", "RESOLUTION_NOTE",
            ]],
            use_container_width=True,
            hide_index=True,
        )
        auto = int((closed["RESOLVED_BY"] == "SYSTEM").sum())
        if auto:
            st.caption(
                f"{auto} of {len(closed)} closed automatically when the metric returned "
                "to threshold — no steward action was required."
            )
