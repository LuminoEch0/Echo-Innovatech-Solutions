-- ============================================================
-- HRM schema — the system of record for the lifecycle.
-- Applied by the one-shot migration job pod (k8s/portal-deploy)
-- or manually via the bastion psql on first bring-up.
-- Idempotent (IF NOT EXISTS everywhere) — safe to re-run.
-- ============================================================

CREATE TABLE IF NOT EXISTS employees (
    id          SERIAL PRIMARY KEY,
    username    TEXT,
    name        TEXT NOT NULL,
    email       TEXT NOT NULL UNIQUE,
    role        TEXT NOT NULL,          -- same string as Keycloak groups + Ansible map keys
    status      TEXT NOT NULL DEFAULT 'active',   -- active | departing | offboarded
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS lifecycle_requests (
    id              SERIAL PRIMARY KEY,
    employee_id     INT NOT NULL REFERENCES employees(id),
    kind            TEXT NOT NULL,      -- onboard | offboard
    inputs          JSONB NOT NULL,     -- username, role, ip, ...
    status          TEXT NOT NULL DEFAULT 'requested',  -- requested|dispatched|running|converged|closed|failed
    workflow_run_id BIGINT,            -- GitHub Actions run id (null until polled)
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- The IPAM table: "available" = pool minus live and in-progress rows
CREATE TABLE IF NOT EXISTS workspace_registry (
    address     TEXT PRIMARY KEY,       -- 172.16.20.10–49
    employee_id INT NOT NULL REFERENCES employees(id),
    status      TEXT NOT NULL,          -- in-progress | live | offboarded (address released)
    request_id  INT
);

-- Append-only: no component holds UPDATE/DELETE here — enforced by the
-- DB credential split (the backend role grants INSERT/SELECT only).
CREATE TABLE IF NOT EXISTS audit_events (
    id      BIGSERIAL PRIMARY KEY,
    event   TEXT NOT NULL,
    actor   TEXT NOT NULL,             -- username or 'pipeline'/'portal'
    detail  JSONB NOT NULL,
    at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Seed the two demo roles the assessment uses (and nothing else)
INSERT INTO audit_events (event, actor, detail)
SELECT 'schema-init', 'portal', '{"seed": "cs3-hrm"}'
WHERE NOT EXISTS (SELECT 1 FROM audit_events WHERE event = 'schema-init');
