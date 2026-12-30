"""Snowpark session handling.

The app runs in Streamlit in Snowflake, where a session already exists, but is
kept runnable locally so the team can iterate in Cortex Code against the same
Snowflake objects without redeploying on every change.
"""

from __future__ import annotations

import streamlit as st


@st.cache_resource(show_spinner=False)
def get_session():
    """Return an active Snowpark session.

    Tries the Streamlit-in-Snowflake context first. Falls back to a local
    connection defined in ``.streamlit/secrets.toml`` under
    ``[connections.snowflake]``.
    """
    try:
        from snowflake.snowpark.context import get_active_session

        return get_active_session()
    except Exception:
        # Local development path.
        from snowflake.snowpark import Session

        cfg = dict(st.secrets["connections"]["snowflake"])
        return Session.builder.configs(cfg).create()


def current_user(session) -> str:
    """Snowflake login of the caller, used to attribute remediation actions."""
    try:
        return session.sql("SELECT CURRENT_USER()").collect()[0][0]
    except Exception:
        return "UNKNOWN"
