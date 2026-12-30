"""Alerts — declarative notification rules.

An alert here is a row in DQ.ALERT_CONFIG. SP_DEPLOY_ALERT materialises it into a
real Snowflake ALERT object, so alert logic is data that can be reviewed, diffed
and version-controlled rather than DDL scattered across a codebase.

Reference only. Existing configurations and test firing can send email;
leaving the integration field blank is not an outbound guard. The DEV pilot
does not include an alerts page.
"""

from __future__ import annotations

import streamlit as st

from lib import actions, queries as q
from lib.config import ALERT_CHANNELS, ALERT_TYPES, SCHEDULE_PRESETS, SEVERITIES
from lib.ui import empty_state, page_header, result_message


def render(session) -> None:
    page_header(
        "Alerts",
        "Route quality and pipeline failures to the people who own them.",
        ":material/notifications_active:",
    )

    tab_manage, tab_create, tab_log = st.tabs(
        ["Manage alerts", "Create an alert", "Notification history"]
    )

    with tab_manage:
        _render_manage(session)
    with tab_create:
        _render_create(session)
    with tab_log:
        _render_log(session)


def _render_manage(session) -> None:
    alerts = q.alerts(session)
    if alerts.empty:
        empty_state("No alerts defined.")
        return

    m = st.columns(4)
    m[0].metric("Defined", len(alerts), border=True)
    m[1].metric("Deployed", int(alerts["IS_DEPLOYED"].sum()), border=True)
    m[2].metric("Enabled", int(alerts["IS_ENABLED"].sum()), border=True)
    m[3].metric("Total fires", int(alerts["FIRE_COUNT"].fillna(0).sum()), border=True)

    st.dataframe(
        alerts[[
            "ALERT_NAME", "ALERT_TYPE", "CHANNEL", "SEVERITY_FILTER", "DOMAIN_FILTER",
            "MIN_ISSUE_COUNT", "SCHEDULE", "RECIPIENTS", "IS_DEPLOYED", "IS_ENABLED",
            "LAST_FIRED_AT", "FIRE_COUNT",
        ]],
        use_container_width=True,
        hide_index=True,
        column_config={
            "IS_DEPLOYED": st.column_config.CheckboxColumn("Deployed"),
            "IS_ENABLED": st.column_config.CheckboxColumn("Enabled"),
            "MIN_ISSUE_COUNT": st.column_config.NumberColumn(
                "Min issues", help="Alert stays silent below this many matching issues"
            ),
        },
    )

    st.divider()
    labels = {r["ALERT_NAME"]: r["ALERT_ID"] for _, r in alerts.iterrows()}
    picked = st.selectbox("Select an alert", list(labels.keys()))
    aid = labels[picked]
    row = alerts[alerts["ALERT_ID"] == aid].iloc[0]

    with st.container(border=True):
        st.markdown(f"#### {row['ALERT_NAME']}")
        st.caption(row["DESCRIPTION"] or "")
        detail = st.columns(4)
        detail[0].metric("Type", row["ALERT_TYPE"], border=True)
        detail[1].metric("Channel", row["CHANNEL"], border=True)
        detail[2].metric("Cadence", row["SCHEDULE"], border=True)
        detail[3].metric("Times fired", int(row["FIRE_COUNT"] or 0), border=True)
        if row["SNOWFLAKE_ALERT_NAME"]:
            st.caption(f"Snowflake object: `{row['SNOWFLAKE_ALERT_NAME']}`")
        if row["CHANNEL"] != "TABLE_ONLY" and not row["NOTIFICATION_INTEGRATION"]:
            st.warning(
                f"Channel is {row['CHANNEL']} but no notification integration is set — "
                "the digest will be recorded and marked FAILED rather than delivered.",
                icon=":material/warning:",
            )

    c1, c2, c3, c4 = st.columns(4)
    with c1:
        if st.button("Deploy / redeploy", icon=":material/rocket_launch:", key=f"dep_{aid}"):
            result_message(actions.deploy_alert(session, aid))
            actions.clear_caches()
            st.rerun()
    with c2:
        if row["IS_ENABLED"]:
            if st.button("Suspend", icon=":material/pause:", key=f"sus_{aid}"):
                result_message(actions.set_alert_enabled(session, aid, False))
                actions.clear_caches()
                st.rerun()
        else:
            if st.button("Resume", icon=":material/play_arrow:", key=f"res_{aid}"):
                result_message(actions.set_alert_enabled(session, aid, True))
                actions.clear_caches()
                st.rerun()
    with c3:
        if st.button("Test fire now", icon=":material/send:", key=f"fire_{aid}"):
            with st.spinner("Composing digest…"):
                msg = actions.test_fire_alert(session, aid)
            actions.clear_caches()
            result_message(msg)
            st.caption("See the Notification history tab for the exact payload.")
    with c4:
        st.caption("Test fire bypasses the schedule and verifies the whole path.")

    with st.expander("Edit this alert"):
        _alert_form(session, existing=row)


def _render_create(session) -> None:
    st.caption(
        "Filters combine: an alert fires when at least `min issues` open issues match "
        "every filter set. Leave a filter empty to match everything."
    )
    _alert_form(session, existing=None)


def _alert_form(session, existing) -> None:
    mons = q.monitors(session)
    domains = sorted(mons["DOMAIN"].dropna().unique()) if not mons.empty else []
    key = f"alert_form_{existing['ALERT_ID'] if existing is not None else 'new'}"

    with st.form(key):
        c1, c2 = st.columns(2)
        with c1:
            alert_id = st.text_input(
                "Alert ID",
                value=existing["ALERT_ID"] if existing is not None else "ALT_MY_ALERT",
                disabled=existing is not None,
            )
            alert_name = st.text_input(
                "Name", value=existing["ALERT_NAME"] if existing is not None else "My alert"
            )
            alert_type = st.selectbox(
                "Type", ALERT_TYPES,
                index=ALERT_TYPES.index(existing["ALERT_TYPE"])
                if existing is not None and existing["ALERT_TYPE"] in ALERT_TYPES else 0,
                help="DQ_ISSUE matches open issues; SLA_BREACH matches overdue issues; "
                     "OPS_FAILURE matches pipeline failures.",
            )
            schedule = st.selectbox(
                "Cadence", SCHEDULE_PRESETS,
                index=SCHEDULE_PRESETS.index(existing["SCHEDULE"])
                if existing is not None and existing["SCHEDULE"] in SCHEDULE_PRESETS else 1,
            )
        with c2:
            sev_filter = st.multiselect(
                "Severity filter", SEVERITIES,
                default=[s for s in str(existing["SEVERITY_FILTER"] or "").split(",") if s]
                if existing is not None else [],
            )
            dom_filter = st.multiselect(
                "Domain filter", domains,
                default=[d for d in str(existing["DOMAIN_FILTER"] or "").split(",") if d]
                if existing is not None else [],
            )
            min_count = st.number_input(
                "Minimum issues to fire", min_value=1, step=1,
                value=int(existing["MIN_ISSUE_COUNT"]) if existing is not None else 1,
            )
            channel = st.selectbox(
                "Channel", ALERT_CHANNELS,
                index=ALERT_CHANNELS.index(existing["CHANNEL"])
                if existing is not None and existing["CHANNEL"] in ALERT_CHANNELS else 0,
            )

        recipients = st.text_input(
            "Recipients (comma-separated)",
            value=existing["RECIPIENTS"] if existing is not None else "",
            help="For EMAIL these must be verified users listed in the notification "
                 "integration's ALLOWED_RECIPIENTS.",
        )
        integration = st.text_input(
            "Notification integration",
            value=(existing["NOTIFICATION_INTEGRATION"] or "") if existing is not None else "",
        )
        description = st.text_area(
            "Description", value=existing["DESCRIPTION"] if existing is not None else "",
            height=70,
        )
        deploy_now = st.toggle("Deploy immediately", value=False)

        if st.form_submit_button("Save alert", type="primary", icon=":material/save:"):
            if not alert_id.strip() or not alert_name.strip():
                st.error("Alert ID and name are required.", icon=":material/error:")
            else:
                msg = actions.upsert_alert(
                    session,
                    alert_id=alert_id.strip().upper(),
                    alert_name=alert_name,
                    alert_type=alert_type,
                    description=description,
                    severity_filter=",".join(sev_filter) if sev_filter else None,
                    domain_filter=",".join(dom_filter) if dom_filter else None,
                    min_issue_count=int(min_count),
                    schedule=schedule,
                    channel=channel,
                    recipients=recipients or None,
                    notification_integration=integration or None,
                )
                result_message(msg)
                if deploy_now:
                    result_message(actions.deploy_alert(session, alert_id.strip().upper()))
                actions.clear_caches()


def _render_log(session) -> None:
    log = q.notification_log(session)
    if log.empty:
        empty_state(
            "No notifications recorded yet.",
            "Use 'Test fire now' on the Manage tab to generate one.",
        )
        return

    m = st.columns(3)
    m[0].metric("Total", len(log), border=True)
    m[1].metric("Sent", int((log["STATUS"] == "SENT").sum()), border=True)
    m[2].metric("Suppressed", int((log["STATUS"] == "SUPPRESSED").sum()), border=True)

    st.dataframe(
        log[["SENT_AT", "ALERT_ID", "CHANNEL", "RECIPIENTS", "SUBJECT",
             "ISSUE_COUNT", "STATUS", "ERROR_MESSAGE"]],
        use_container_width=True, hide_index=True,
    )

    st.divider()
    st.subheader("Digest payload")
    st.caption("Exactly what a steward receives.")
    options = {
        f"{r['SENT_AT']} — {r['SUBJECT']}": i for i, r in log.iterrows()
    }
    picked = st.selectbox("Notification", list(options.keys()))
    body = log.loc[options[picked], "BODY"]
    st.code(body or "(empty)", language=None)
