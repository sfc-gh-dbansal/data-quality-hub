# Client intake worksheet

Fill this in with the client before starting P0 in the [playbook](COCO_PLAYBOOK.html). It collects every value the prompts ask for, so you can complete the build in one pass. Keep the completed copy in approved storage outside Git. Never record credentials.

## 1. DEV boundary (P0–P1)

| Setting | Value |
| --- | --- |
| Named DEV connection alias | |
| Organization / account name | |
| Account locator | |
| Warehouse | |
| Control-plane database.schema (pre-provisioned) | |

## 2. Roles (P2)

Use existing dedicated DEV roles. See [PRIVILEGE_MODEL.md](PRIVILEGE_MODEL.md).

| Purpose | Role |
| --- | --- |
| Owner / builder | |
| Engineer (rules and monitors) | |
| Steward | |
| Leadership (aggregates only) | |

## 3. Data in scope (P0, P4)

| Setting | Value |
| --- | --- |
| Monitored output FQN (read-only, synthetic) | |
| Approved columns | |
| Business key / grain | |
| Separate writable fixture FQN | |
| Output owner | |

## 4. People (P6–P9)

| Purpose | Identity |
| --- | --- |
| Named active steward | |
| Test user: assigned steward | |
| Test user: unassigned steward | |
| Test user: leadership viewer | |

## 5. Starter checks (P5–P6)

Thresholds are confirmed after the first measurement, not before.

- [ ] Output is nonempty
- [ ] Missing keys
- [ ] Duplicate keys at the confirmed grain

## Ready to start

- [ ] All values above are confirmed by the client
- [ ] Client has approved the scope in writing
- [ ] Cortex Code is open at the repository root
