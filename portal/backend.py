# ============================================================
# CS3 portal backend (Flask + Gunicorn) — the HR application.
# Runs as a pod in the k3s cluster behind Traefik. Three-tier:
# this API + the templates (frontend) + the HRM RDS.
#
# Design anchors (Architecture Doc §6, §7):
#   · IPAM: pool 172.16.20.10-49; "available" = pool minus live and
#     in-progress registry rows; smallest-free default, overridable.
#   · The backend NEVER touches Keycloak users (the runner does);
#     it validates tokens and records requests only.
#   · Append-only audit rows; every state change keyed by run id.
# ============================================================
import os
import sys
import json
import logging
import secrets
from datetime import datetime, timezone

import psycopg2
import psycopg2.extras
import requests
from flask import Flask, request, jsonify, render_template, redirect, url_for, abort, session
from flask import request as _rq
import urllib3

urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)


class FlushingStreamHandler(logging.StreamHandler):
    def emit(self, record):
        super().emit(record)
        self.flush()


handler = FlushingStreamHandler(sys.stdout)
handler.setFormatter(
    logging.Formatter(
        fmt="%(asctime)s [%(levelname)s] [hr-portal] %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )
)

logging.basicConfig(level=logging.INFO, handlers=[handler], force=True)
app_logger = logging.getLogger("hr-portal")
app_logger.setLevel(logging.INFO)


# ── Configuration (injected by the pod manifest; see portal-deploy) ──
DB_HOST = os.environ["DB_HOST"]
DB_PORT = os.environ.get("DB_PORT", "5432")
DB_NAME = os.environ.get("DB_NAME", "hrm")
DB_USER = os.environ.get("DB_USER", "hrmadmin")
DB_PASSWORD = os.environ["DB_PASSWORD"]

KEYCLOAK_URL = os.environ.get("KEYCLOAK_URL", "https://keycloak.internal.domain:8443")
KEYCLOAK_REALM = os.environ.get("KEYCLOAK_REALM", "innovatech")
KEYCLOAK_CLIENT_ID = os.environ.get("KEYCLOAK_CLIENT_ID", "portal")
KEYCLOAK_CLIENT_SECRET = os.environ.get("KEYCLOAK_CLIENT_SECRET", "")

GITHUB_API = os.environ.get("GITHUB_API", "https://api.github.com")
GITHUB_REPO = os.environ.get("GITHUB_REPO", "innovatech/cloud-environment")  # owner/repo
GITHUB_TOKEN = os.environ.get("GITHUB_TOKEN", "")  # PAT with actions:write (from SSM/secret)

# The IPAM pool: .10–.49 per the design; .50 is template-owned.
POOL_START = int(os.environ.get("POOL_START", "10"))
POOL_END = int(os.environ.get("POOL_END", "49"))
SEGMENT = "172.16.20"

PORTAL_TOKEN = os.environ.get("PORTAL_TOKEN", "")  # shared secret for the runner's callbacks

app = Flask(__name__)
app.secret_key = os.environ.get("PORTAL_SECRET_KEY")


def db():
    return psycopg2.connect(
        host=DB_HOST, port=DB_PORT, dbname=DB_NAME, user=DB_USER, password=DB_PASSWORD
    )


def audit(event, actor, detail):
    """Append-only trail insert — no update/delete grant exists for this table."""
    conn = db()
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO audit_events (event, actor, detail, at) VALUES (%s,%s,%s,%s)",
            (event, actor, json.dumps(detail), datetime.now(timezone.utc)),
        )
    conn.commit()
    conn.close()


# ── Auth: validate the Keycloak session token on every request ──
def kc_user(token):
    """Introspect the bearer token; return the payload or None.

    The realm's userinfo endpoint validates the signature server-side,
    so the portal holds no identity truth of its own (design rule).
    """
    try:
        r = requests.get(
            f"{KEYCLOAK_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/userinfo",
            headers={"Authorization": f"Bearer {token}"},
            timeout=5,
            verify=False,  # self-signed IdP cert; trust boundary is the VPC segment
        )
        if r.status_code == 200:
            return r.json()
    except requests.RequestException:
        pass
    return None


def token_roles(user):
    """Map the Keycloak group list to the portal's role names."""
    groups = user.get("groups", []) or []
    return [g.split("/")[-1] for g in groups] if groups else []


def current_user():
    auth = _rq.headers.get("Authorization", "")
    token = auth.split(" ", 1)[1] if auth.startswith("Bearer ") else session.get("token")
    if not token:
        return None
    return kc_user(token)


def require_role(role):
    user = current_user()
    if not user or role not in token_roles(user):
        abort(403)
    return user


# ── IPAM: the segment's address manager (Architecture Doc §3/§7) ──
def used_addresses():
    """Live + in-progress rows — everything not releasable."""
    conn = db()
    with conn.cursor() as cur:
        cur.execute(
            "SELECT address FROM workspace_registry WHERE status IN ('live','in-progress')"
        )
        rows = [r[0] for r in cur.fetchall()]
    conn.close()
    return set(rows)


def free_addresses():
    used = used_addresses()
    return [f"{SEGMENT}.{i}" for i in range(POOL_START, POOL_END + 1)
            if f"{SEGMENT}.{i}" not in used]


def next_free():
    free = free_addresses()
    return free[0] if free else None


# ── Views: the HR-facing UI (server-rendered, per the MVP choice) ──
@app.route("/")
def index():
    user = current_user()
    if not user:
        return render_template("login.html", keycloak=KEYCLOAK_URL)
    conn = db()
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(
            "SELECT r.*, e.name, COALESCE(w.address, r.inputs->>'ip') AS address "
            "FROM lifecycle_requests r "
            "JOIN employees e ON e.id = r.employee_id "
            "LEFT JOIN workspace_registry w ON w.request_id = r.id "
            "ORDER BY r.created_at DESC LIMIT 20"
        )
        requests_rows = cur.fetchall()
    conn.close()
    return render_template("index.html", user=user, requests=requests_rows)


@app.route("/callback")
def callback():
    tok = requests.post(
        f"{KEYCLOAK_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/token",
        data={"grant_type": "authorization_code", "code": request.args.get("code"),
              "client_id": KEYCLOAK_CLIENT_ID, "client_secret": KEYCLOAK_CLIENT_SECRET,
              "redirect_uri": request.url_root.rstrip("/") + "/callback"},
        verify=False, timeout=5,
    ).json()
    if not tok.get("access_token"):
        return render_template("error.html", msg="Login failed"), 401
    session["token"] = tok["access_token"]
    return redirect(url_for("index"))


@app.route("/onboard", methods=["GET", "POST"])
def onboard():
    user = require_role("hr-admin")

    if request.method == "GET":
        # The form defaults to the smallest free address, dropdown of the free ones
        free = free_addresses()
        return render_template("onboard.html", free=free, default=next_free())

    # POST — the IPAM choice arrives from the form
    emp = request.form
    chosen_ip = emp.get("workspace_ip") or next_free()
    if chosen_ip not in free_addresses():
        audit("ipam-reject", user["preferred_username"], {"requested": chosen_ip})
        return render_template("error.html", msg="That address is not free"), 409

    conn = db()
    try:
        with conn.cursor() as cur:
            # 1. employee row
            cur.execute(
                "INSERT INTO employees (name, email, role, status, created_at, username) "
                "VALUES (%s,%s,%s,'active',now(),%s) RETURNING id",
                (emp["name"], emp["email"], emp["role"], emp["username"]),
            )
            emp_id = cur.fetchone()[0]

            # 2. registry row FIRST (pool minus registry = free — no double-book)
            cur.execute(
                "INSERT INTO workspace_registry (address, employee_id, status, request_id) "
                "VALUES (%s,%s,'in-progress',%s) "
                "ON CONFLICT (address) DO UPDATE SET "
                "employee_id = EXCLUDED.employee_id, "
                "status = 'in-progress', "
                "request_id = EXCLUDED.request_id "
                "WHERE workspace_registry.status = 'offboarded'",
                (chosen_ip, emp_id, 0),  # request_id patched below
            )
            if cur.rowcount == 0:
                conn.rollback()
                return render_template("error.html", msg="That address is not free"), 409

            # 3. lifecycle request row
            cur.execute(
                "INSERT INTO lifecycle_requests (employee_id, kind, inputs, status, created_at) "
                "VALUES (%s,'onboard',%s,'dispatched',now()) RETURNING id, workflow_run_id",
                (emp_id, json.dumps({
                    "username": emp["username"],
                    "role": emp["role"],
                    "email": emp["email"],
                    "ip": chosen_ip,
                })),
            )
            req_id, _run = cur.fetchone()

            cur.execute("UPDATE workspace_registry SET request_id=%s WHERE employee_id=%s AND status='in-progress'", (req_id, emp_id))
        conn.commit()
    finally:
        conn.close()

    # 4. fire the workflow (the pipeline owns execution from here)
    run = dispatch_workflow(
        "onboard.yml",
        {
            "employee_name": emp["name"],
            "employee_username": emp["username"],
            "employee_email": emp["email"],
            "employee_role": emp["role"],
            "workspace_ip": chosen_ip,
            "request_id": req_id,
        },
    )

    conn = db()
    with conn.cursor() as cur:
        cur.execute(
            "UPDATE lifecycle_requests SET workflow_run_id=%s, status='running' WHERE id=%s",
            (run.get("id"), req_id),
        )
        cur.execute(
            "INSERT INTO audit_events (event, actor, detail, at) VALUES (%s,%s,%s,now())",
            ("dispatch", user["preferred_username"],
             json.dumps({"request": req_id, "ip": chosen_ip, "run": run.get("id")})),
        )
    conn.commit()
    conn.close()

    app_logger.info(
        "ONBOARD_REQUESTED | requested_by=%s | employee=%s (%s) | username=%s | role=%s | workspace_ip=%s | request_id=%s | run_id=%s | status=workflow_dispatched",
        user.get("email") or user["preferred_username"],
        emp["name"],
        emp["email"],
        emp["username"],
        emp["role"],
        chosen_ip,
        req_id,
        run.get("id"),
    )

    return redirect(url_for("index"))


@app.route("/offboard", methods=["GET", "POST"])
def offboard():
    user = require_role("hr-admin")

    if request.method == "GET":
        conn = db()
        with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute("SELECT e.id, e.name, e.role, w.address FROM employees e "
                        "JOIN workspace_registry w ON w.employee_id = e.id "
                        "WHERE e.status='active' AND w.status='live'")
            live = cur.fetchall()
        conn.close()
        return render_template("offboard.html", live=live)

    emp_id = request.form["employee_id"]
    conn = db()
    with conn.cursor() as cur:
        cur.execute("SELECT w.address, e.role, e.name, e.username FROM employees e "
                    "JOIN workspace_registry w ON w.employee_id=e.id "
                    "WHERE e.id=%s AND w.status='live'", (emp_id,))
        row = cur.fetchone()
    conn.close()
    if not row:
        return render_template("error.html", msg="No live workspace for that employee"), 404

    conn = db()
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO lifecycle_requests (employee_id, kind, inputs, status, created_at) "
            "VALUES (%s,'offboard',%s,'dispatched',now()) RETURNING id",
            (emp_id, json.dumps({"ip": row[0]})),
        )
        req_id = cur.fetchone()[0]
        cur.execute("UPDATE employees SET status='departing' WHERE id=%s", (emp_id,))
    conn.commit()
    conn.close()

    run = dispatch_workflow(
        "offboard.yml",
        {
            "employee_id": emp_id,
            "employee_name": row[2],
            "employee_username": row[3],
            "employee_role": row[1],
            "workspace_ip": row[0],
            "request_id": req_id,
        },
    )

    conn = db()
    with conn.cursor() as cur:
        cur.execute(
            "UPDATE lifecycle_requests SET workflow_run_id=%s, status='running' WHERE id=%s",
            (run.get("id"), req_id),
        )
    conn.commit()
    conn.close()

    app_logger.info(
        "OFFBOARD_REQUESTED | requested_by=%s | employee=%s (%s) | role=%s | workspace_ip=%s | request_id=%s | run_id=%s | status=workflow_dispatched",
        user.get("email") or user["preferred_username"],
        row[2],
        row[3],
        row[1],
        row[0],
        req_id,
        run.get("id"),
    )

    audit("offboard-dispatch", user["preferred_username"], {"request": req_id, "ip": row[0], "run": run.get("id")})
    return redirect(url_for("index"))


# ── API: the runner's callback surface (X-Portal-Token auth) ──
@app.route("/api/requests/<int:req_id>/status", methods=["POST"])
def request_status(req_id):
    if not secrets.compare_digest(request.headers.get("X-Portal-Token", ""), PORTAL_TOKEN):
        abort(401)
    body = request.get_json(force=True)

    app_logger.info(
        "LIFECYCLE_STATUS_UPDATE | request_id=%s | status=%s | host=%s",
        req_id,
        body.get("status", "unknown"),
        body.get("host"),
    )

    conn = db()
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO audit_events (event, actor, detail, at) VALUES (%s,%s,%s,now())",
            (body.get("status", "unknown"), "pipeline",
             json.dumps({"request": req_id, "host": body.get("host")})),
        )
        if body.get("status") in ("closed",):
            cur.execute("UPDATE lifecycle_requests SET status='closed' WHERE id=%s", (req_id,))
            cur.execute("SELECT kind, employee_id FROM lifecycle_requests WHERE id=%s", (req_id,))
            row = cur.fetchone()
            if row:
                kind, emp_id = row
                if kind == "offboard":
                    # Release: match on the EMPLOYEE's live workspace, not on this
                    # request's id (registry rows are keyed to the onboard request)
                    cur.execute(
                        "UPDATE workspace_registry SET status='offboarded' "
                        "WHERE employee_id=%s AND status='live'", (emp_id,))
                    cur.execute(
                        "UPDATE employees SET status='offboarded' WHERE id=%s", (emp_id,))
                # kind == 'onboard': the converged callback already set 'live' — nothing to release
        elif body.get("status") == "converged":
            cur.execute(
                "UPDATE lifecycle_requests SET status='converged' WHERE id=%s", (req_id,))
            cur.execute(
                "UPDATE workspace_registry SET status='live' WHERE request_id=%s", (req_id,))
    conn.commit()
    conn.close()
    return "", 204


# ── GitHub workflow dispatch (uses the PAT; the runner is the only
#    other holder of workflow-writing rights) ─────────────────────
def dispatch_workflow(workflow, inputs):
    str_inputs = {k: str(v) for k, v in inputs.items()}
    r = requests.post(
        f"{GITHUB_API}/repos/{GITHUB_REPO}/actions/workflows/{workflow}/dispatches",
        headers={"Authorization": f"Bearer {GITHUB_TOKEN}",
                 "Accept": "application/vnd.github+json"},
        json={"ref": "main", "inputs": str_inputs}, timeout=10,
    )
    if r.status_code not in (200, 204):
        audit("dispatch-failed", "portal", {"workflow": workflow, "rc": r.status_code, "body": r.text[:300]})
        return {}
    runs = requests.get(
        f"{GITHUB_API}/repos/{GITHUB_REPO}/actions/workflows/{workflow}/runs",
        headers={"Authorization": f"Bearer {GITHUB_TOKEN}"},
        params={"per_page": 1}, timeout=10,
    )
    if runs.status_code == 200:
        items = runs.json().get("workflow_runs", [])
        if items:
            return {"id": items[0]["id"]}
    return {}   # run not visible yet → NULL is stored, audit row still has the request id


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)