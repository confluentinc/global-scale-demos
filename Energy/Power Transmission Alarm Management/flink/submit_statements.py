#!/usr/bin/env python3
"""
Submits the v2_multisource Flink SQL pipeline (sql/01b .. sql/07) to a
Confluent Cloud Flink compute pool via the Statements REST API, in order,
waiting for each statement to leave PENDING before submitting the next.

Why a script instead of native `confluent_flink_statement` Terraform
resources: each .sql file in this pipeline holds several statements (a
CREATE TABLE followed by one or more long-running INSERT INTO ... SELECT
jobs), and getting the statement-by-statement dependency ordering right
via Terraform resource graph edges is much more error-prone than just
running them in file order here - the same REST API, with HTTP Basic Auth
using a Flink API key as username/password, that was used (and
hand-verified) throughout the parent DEMO/ project's development.

Usage:
    FLINK_API_KEY=... FLINK_API_SECRET=... \\
    FLINK_REST_ENDPOINT=https://flink.ap-south-1.aws.confluent.cloud \\
    FLINK_ORG_ID=... FLINK_ENV_ID=... FLINK_COMPUTE_POOL_ID=... \\
    FLINK_CATALOG=power-alarm-management-demo FLINK_DATABASE=power-alarm-cluster \\
    python3 submit_statements.py sql/01b_cdc_to_avro.sql sql/02_deduplication.sql ...
"""
import os
import sys
import time
import uuid
import requests

REQUIRED_ENV = [
    "FLINK_API_KEY", "FLINK_API_SECRET", "FLINK_REST_ENDPOINT",
    "FLINK_ORG_ID", "FLINK_ENV_ID", "FLINK_COMPUTE_POOL_ID",
    "FLINK_CATALOG", "FLINK_DATABASE",
]
POLL_INTERVAL_SECONDS = 5
POLL_TIMEOUT_SECONDS = 300  # a compute pool still warming up partway through a
# 20+ statement deployment can leave a later statement PENDING past 2
# minutes even though it's healthy
TERMINAL_FAILURE_PHASES = {"FAILED", "FAILING"}
# DDL (CREATE TABLE) statements finish almost immediately and land in
# COMPLETED; DML (INSERT INTO ... SELECT) statements are long-running
# streaming jobs and settle into RUNNING - both count as "submitted OK".
OK_PHASES = {"COMPLETED", "RUNNING"}


def env(name):
    val = os.environ.get(name)
    if not val:
        sys.exit(f"Missing required environment variable: {name}")
    return val


def split_statements(sql_text):
    """Strips -- line comments and splits on top-level semicolons, tracking
    single-quoted string state (including '' as an escaped quote) so a
    semicolon or -- inside a string literal (e.g. the RCA prompt text in
    06_ai_rca_narrative.sql) is never mistaken for a statement boundary."""
    out, buf = [], []
    i, n = 0, len(sql_text)
    in_string = False
    while i < n:
        ch = sql_text[i]
        if in_string:
            if ch == "'":
                if i + 1 < n and sql_text[i + 1] == "'":
                    buf.append("''")
                    i += 2
                    continue
                in_string = False
            buf.append(ch)
            i += 1
            continue
        if ch == "'":
            in_string = True
            buf.append(ch)
            i += 1
            continue
        if ch == "-" and i + 1 < n and sql_text[i + 1] == "-":
            while i < n and sql_text[i] != "\n":
                i += 1
            continue
        if ch == ";":
            stmt = "".join(buf).strip()
            if stmt:
                out.append(stmt)
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        out.append(tail)
    return out


NETWORK_RETRY_ATTEMPTS = 4
NETWORK_RETRY_BACKOFF_SECONDS = 5


class FlinkClient:
    def __init__(self):
        self.base = env("FLINK_REST_ENDPOINT").rstrip("/")
        self.org = env("FLINK_ORG_ID")
        self.flink_env = env("FLINK_ENV_ID")
        self.pool = env("FLINK_COMPUTE_POOL_ID")
        self.catalog = env("FLINK_CATALOG")
        self.database = env("FLINK_DATABASE")
        self.auth = (env("FLINK_API_KEY"), env("FLINK_API_SECRET"))
        self.statements_url = f"{self.base}/sql/v1/organizations/{self.org}/environments/{self.flink_env}/statements"

    def _request(self, method, url, **kwargs):
        # A single slow TLS handshake or dropped connection talking to
        # Confluent Cloud's API from a home/office network shouldn't abort a
        # 20+ statement deployment. Retries only network-level failures - HTTP
        # error status codes still surface immediately via raise_for_status.
        last_exc = None
        for attempt in range(1, NETWORK_RETRY_ATTEMPTS + 1):
            try:
                return requests.request(method, url, auth=self.auth, timeout=30, **kwargs)
            except requests.exceptions.RequestException as exc:
                last_exc = exc
                if attempt < NETWORK_RETRY_ATTEMPTS:
                    print(f"  (network error on {method} {url}: {exc} - retrying {attempt}/{NETWORK_RETRY_ATTEMPTS})")
                    time.sleep(NETWORK_RETRY_BACKOFF_SECONDS)
        raise last_exc

    def get(self, name):
        r = self._request("GET", f"{self.statements_url}/{name}")
        if r.status_code == 404:
            return None
        r.raise_for_status()
        return r.json()

    def delete(self, name):
        r = self._request("DELETE", f"{self.statements_url}/{name}")
        if r.status_code not in (200, 202, 204, 404):
            r.raise_for_status()

    def create(self, name, sql):
        # Statement names are deterministic (hashed from the SQL text) so a
        # re-run with unchanged SQL just confirms "already running" instead
        # of resubmitting. But a statement that previously failed (e.g. an
        # RBAC gap that's since been fixed) is stuck in a TERMINAL phase
        # forever - Flink statements can't be un-failed in place - so that
        # one specific case needs a real delete + fresh create, not a reuse.
        existing = self.get(name)
        if existing:
            phase = existing.get("status", {}).get("phase", "UNKNOWN")
            if phase in TERMINAL_FAILURE_PHASES:
                print(f"  [{name}] exists but {phase} - deleting and retrying")
                self.delete(name)
                existing = None
            else:
                print(f"  [{name}] already exists ({phase}), reusing it")
                return existing

        body = {
            "name": name,
            "organization_id": self.org,
            "environment_id": self.flink_env,
            "spec": {
                "statement": sql,
                "compute_pool_id": self.pool,
                "properties": {
                    "sql.current-catalog": self.catalog,
                    "sql.current-database": self.database,
                },
            },
        }
        r = self._request("POST", self.statements_url, json=body)
        if r.status_code == 409:
            print(f"  [{name}] already exists, reusing it")
            return self.get(name)
        r.raise_for_status()
        return r.json()

    def wait_until_settled(self, name):
        deadline = time.time() + POLL_TIMEOUT_SECONDS
        while time.time() < deadline:
            doc = self.get(name)
            phase = (doc or {}).get("status", {}).get("phase", "UNKNOWN")
            if phase in OK_PHASES:
                return phase
            if phase in TERMINAL_FAILURE_PHASES:
                detail = doc.get("status", {}).get("detail", "")
                raise RuntimeError(f"Statement {name} failed ({phase}): {detail}")
            time.sleep(POLL_INTERVAL_SECONDS)
        raise TimeoutError(f"Statement {name} did not settle within {POLL_TIMEOUT_SECONDS}s (last phase unknown)")


def main():
    for v in REQUIRED_ENV:
        env(v)
    client = FlinkClient()
    sql_files = sys.argv[1:]
    if not sql_files:
        sys.exit("Usage: submit_statements.py <file1.sql> [file2.sql ...]")

    # A failure partway through one file (06_ai_rca_narrative.sql failing
    # because the Bedrock connection hasn't been created yet - see the
    # README's manual setup step - is the expected case on a first deploy)
    # should not block independent later files (07_dashboard_analytics.sql
    # has no dependency on 06 at all) from still getting deployed in the
    # same pass. Statements *within* one file still abort on first failure,
    # since later statements in a file routinely depend on earlier ones in
    # that same file (an INSERT depending on its own CREATE TABLE/MODEL).
    failed_files = []
    for path in sql_files:
        print(f"=== {path} ===")
        with open(path) as f:
            statements = split_statements(f.read())
        base_name = os.path.splitext(os.path.basename(path))[0].lower().replace("_", "-")
        try:
            for idx, stmt in enumerate(statements):
                stmt_name = f"{base_name}-{idx}-{uuid.uuid5(uuid.NAMESPACE_DNS, stmt[:200]).hex[:8]}"
                preview = " ".join(stmt.split())[:90]
                print(f"  -> {stmt_name}: {preview}...")
                client.create(stmt_name, stmt)
                phase = client.wait_until_settled(stmt_name)
                print(f"     settled: {phase}")
        except (RuntimeError, TimeoutError) as exc:
            print(f"  !! {path} failed: {exc}")
            failed_files.append(path)

    if failed_files:
        sys.exit(f"Completed with {len(failed_files)} failed file(s): {', '.join(failed_files)}")
    print("All statements submitted.")


if __name__ == "__main__":
    main()
