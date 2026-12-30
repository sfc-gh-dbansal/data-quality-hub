# Data Quality Hub for Snowflake

A reusable blueprint for standing up a Data Quality Command Center in any client's Snowflake account. It gives leadership an aggregate quality dashboard and gives data stewards an assigned-issue workflow, built with Cortex Code one guided step at a time.

## Quickstart

1. **Collect client inputs.** Fill in the [client intake worksheet](docs/CLIENT_INTAKE.md): the DEV connection, roles, the one output to monitor, a test fixture, and test users.
2. **Open in Cortex Code.** Clone this repository and open its root in Cortex Code. [AGENTS.md](AGENTS.md) loads the guardrails automatically.
3. **Run the playbook.** Open [`docs/COCO_PLAYBOOK.html`](docs/COCO_PLAYBOOK.html) in a browser and paste **one prompt at a time**, from P0 to P10, using the values from the worksheet.

Everything client-specific stays in an untracked local config and the adapted `pilot/` directory. The repository itself needs no edits per client.

## What the playbook builds

1. **P0–P2: Pin DEV and plan.** Confirm the named connection, account, dedicated roles and warehouse, write schema, and exact object allowlist.
2. **P3–P6: Build and measure.** Approve the plan, review the diff, and authorize each DEV execution separately. Baseline and register checks for a nonempty output, missing keys, and duplicate keys at the confirmed grain. Measure on demand, without native DMF attachments or schedules.
3. **P7–P10: Prove and present.** Show that a known failure opens an assigned issue, and that revalidating the same issue ID reopens or resolves it. Build the app: leadership sees aggregate counts; stewards see and act on assigned issues only. Verify bindings, policies, and access before handoff.

The monitored output is read-only. Test data changes happen only in the separate approved DEV fixture, using invented keys. The pilot excludes account-wide discovery, production changes, raw-row access, email, and recurring automation.

## Repository contents

- [Client intake worksheet](docs/CLIENT_INTAKE.md): every input the playbook needs.
- [Deployment workflow](docs/DEPLOYMENT.md) and [privilege model](docs/PRIVILEGE_MODEL.md): DEV boundaries, approvals, and verification.
- [Reference map and procedure contracts](docs/EXTENDING.md): what to adapt and what to leave out.
- [`sql/`](sql/), [`templates/`](templates/), and the [environment template](config/environments/_template.sql): patterns to adapt, **not** numbered scripts to run as an installer.
- [Streamlit source](streamlit/README.md): **reference only**, with known startup and access-control gaps. P9 builds a separate app.

The package contains no live acceptance results. Run P9 in the client's approved DEV environment before calling the build complete. Keep credentials, resolved config, and query evidence in approved storage outside Git.
