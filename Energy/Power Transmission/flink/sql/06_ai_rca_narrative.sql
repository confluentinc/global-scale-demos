-- =============================================================================
-- v2_multisource / 06_ai_rca_narrative.sql
-- DEPLOYED AND VERIFIED on Confluent Cloud, backed by AWS Bedrock (Claude
-- Sonnet 5). Turns each deterministic root-cause cluster into a
-- human-readable "why did this happen" narrative, then hands it to a
-- Streaming Agent for action. Two clearly separated steps, deliberately:
--
--   1. Rule-based correlation (05_*.sql, and this file's own incident_context
--      step) gives a DETERMINISTIC, auditable root-cause tag - which alarm
--      was root, which were consequences. This must not depend on an LLM:
--      it has to be reproducible and explainable to a regulator.
--   2. An LLM turns that structured fact set into a fluent narrative. This is
--      where hallucination risk lives, so it stays strictly downstream of,
--      and grounded in, step 1's structured output - the model is never
--      asked to invent the correlation itself, only to explain facts it's
--      handed.
--
-- Real constraints hit and fixed while deploying this file (all found by
-- actually testing against this Confluent Cloud environment):
--
-- 1. AI_COMPLETE (not ML_PREDICT) is the function used here. Confirmed live
--    via `SHOW FUNCTIONS LIKE '%AI%'` - AI_COMPLETE is a built-in,
--    purpose-made wrapper for exactly this "text in, text out" task,
--    simpler than ML_PREDICT's generic INPUT/OUTPUT ceremony. It's a TABLE
--    function under the hood (calling it in a bare SELECT fails with
--    "Cannot call table function here"), so it's always invoked via
--    `, LATERAL TABLE(AI_COMPLETE(model, input_text)) AS p(col)` - and it
--    takes exactly ONE input text column, not three, so the full prompt
--    (root description + cascade descriptions + recommended action +
--    instructions) has to be built into a single CONCAT'd string first.
--
-- 2. Getting AI_COMPLETE to actually reach a model took real trial and
--    error, discovered by reading exact error text from live calls:
--      - CREATE CONNECTION requires provider-specific secrets, found by
--        submitting incomplete WITH clauses and reading the "Missing
--        required options" hints - bedrock needs aws-access-key +
--        aws-secret-key (+ aws-session-token for temporary STS creds).
--      - CREATE MODEL for bedrock requires 'bedrock.connection' and
--        'bedrock.params.max_tokens' - same discovery method.
--      - The actual invocation then failed with a real Bedrock 400:
--        "Invocation of model ID anthropic.claude-sonnet-5 with on-demand
--        throughput isn't supported. Retry your request with the ID or ARN
--        of an inference profile." This is an AWS Bedrock account/region
--        policy, not a Confluent issue - newer Claude models require an
--        inference profile ID, not the raw model ID, in the endpoint's
--        /model/.../invoke path. Fixed by listing this account's real
--        inference profiles directly via boto3
--        (bedrock.list_inference_profiles) and using the one that actually
--        works: 'global.anthropic.claude-sonnet-5' in place of the raw
--        model ID in the connection's endpoint.
--
-- 3. Model choice was decided empirically, not assumed: 4 candidates were
--    invoked directly against Bedrock (bypassing Confluent) with the same
--    realistic RCA prompt this file builds. claude-3-haiku and
--    claude-3-sonnet (both on-demand-capable, no inference profile needed)
--    just restated the input facts with no real causal reasoning. The APAC
--    regional inference profile for Sonnet 4 is marked legacy/inactive on
--    this account and failed outright. Sonnet 5 (via the global inference
--    profile) was the only one that correctly explained the underlying
--    mechanism, explicitly distinguished root cause from consequences, and
--    gave concrete per-equipment next steps - confirmed again once wired
--    through Confluent, with real narratives like (PLANT_HYDRO_1 G3 penstock
--    pressure incident, cascade_count=10): "...culminated in a G3 unit trip
--    triggered by Runner Bearing Temp protection. The unit trip in turn
--    caused switching disturbances seen on the 11KV Hydro/Thermal Generator
--    Unit and 220KV Incomer Breaker alarms... Operators should confirm G3
--    has fully tripped and isolated safely, verify penstock pressure has
--    returned within normal limits before any restart attempt..."
--
-- 4. The hardest constraint, and the reason incident_context's design below
--    looks different from a straightforward re-join of correlated_incidents
--    (05_*.sql): AI_COMPLETE is NON-DETERMINISTIC (an LLM call), and Flink
--    refuses to feed a non-deterministic function from any stream that
--    could still emit UPDATE/DELETE changelog rows - it can't guarantee
--    replaying an update would reproduce the same narrative. The first
--    version of this file built incident_context as a time-bounded self-join
--    + GROUP BY (the same proven pattern as correlated_incidents), which is
--    correct but inherently an UPSERT stream (cascade_count can still grow
--    as more matches arrive within the 90s window) - INSERT INTO rca_incidents
--    failed immediately with: "The column(s): y (generated by
--    non-deterministic function: rca_narrator_AI_COMPLETE) can not satisfy
--    the determinism requirement for correctly processing update
--    message('UB'/'UA'/'D' in changelogMode...)".
--
--    Fixed by making incident_context genuinely APPEND-ONLY by construction
--    instead: a TUMBLE window (2 minutes - comfortably wider than the 90s
--    cascade window used everywhere else in this project) over
--    normalized_alarms, grouped by (window, correlation_key), picking the
--    root's fields via MAX(CASE WHEN causal_rank = 0 THEN ... END) and the
--    cascades via LISTAGG(CASE WHEN causal_rank IN (1,2) THEN ... END, ' | ').
--    TUMBLE + GROUP BY is proven append-only on this platform already (see
--    02_deduplication.sql's dedup tables, which declare no PRIMARY KEY/
--    changelog.mode at all and work fine) - a window aggregation emits
--    exactly once, after the watermark passes window_end, so there's
--    nothing left to retract. HAVING MAX(CASE WHEN causal_rank = 0 THEN 1
--    ELSE 0 END) = 1 drops windows that contain cascade-only noise with no
--    actual root alarm.
--
--    Real tradeoff of this fix, stated honestly: grouping by (window,
--    correlation_key) instead of by individual root alarm_id means two
--    separate root incidents on the same correlation_key inside the same
--    2-minute tumble bucket would merge into one row, and a cascade landing
--    just after a bucket boundary could be split into the next window's
--    group instead of this incident's. Acceptable for this demo's purposes;
--    a production version would want a proper session window (gap = 90s)
--    keyed per correlation_key instead of a fixed tumble bucket.
--
-- SETUP REQUIRED before this file's CREATE MODEL will work: a CREATE
-- CONNECTION named 'bedrock-connection' must already exist, pointing
-- at https://bedrock-runtime.<region>.amazonaws.com/model/global.anthropic.claude-sonnet-5/invoke
-- with valid AWS credentials. If those credentials are temporary STS
-- credentials (an aws-session-token was supplied), the connection WILL stop
-- working once that session expires - swap in a long-lived IAM access key,
-- or recreate the connection with fresh temporary credentials, to keep this
-- pipeline running. This is a deliberate manual, one-time step (see
-- ../../README.md) - not something Terraform creates for you, since that
-- would mean putting your AWS credentials into Terraform state.
-- =============================================================================

-- ---------------- gather full cascade context per incident (append-only) ----------------
-- WHAT: schema for the append-only incident context feed - deliberately no
-- PRIMARY KEY / changelog.mode option, so it defaults to plain append. This
-- is what makes it safe to feed into the non-deterministic AI_COMPLETE call
-- below (see constraint 4 above).
CREATE TABLE IF NOT EXISTS incident_context (
    window_start             TIMESTAMP_LTZ(3),
    window_end               TIMESTAMP_LTZ(3),
    correlation_key          STRING,
    root_alarm_id            STRING,
    root_event_ts            TIMESTAMP_LTZ(3),
    root_description         STRING,
    root_recommended_action  STRING,
    cascade_descriptions     STRING,
    cascade_count            BIGINT
);

-- WHAT: one pass over a 2-minute TUMBLE of normalized_alarms, grouped by
-- (window, correlation_key). Conditional aggregation (CASE WHEN causal_rank
-- = ...) picks the root's fields with MAX/MIN and the cascade descriptions
-- with LISTAGG, all within the SAME group - no self-join needed at all,
-- which is what keeps this genuinely append-only (a TUMBLE+GROUP BY with no
-- join is the simplest form Flink can prove will never need to retract).
-- HAVING drops windows where no root alarm actually appeared.
--
-- EXAMPLE: PLANT_HYDRO_1's G3 Penstock Pressure HH alarm (causal_rank=0) falls in
-- the same 2-minute window as 10 consequence alarms (causal_rank 1-2) for
-- the same correlation_key - this produces one row:
--   root_description='G3 Penstock Pressure PROCESS_ALARM_HH', cascade_count=10,
--   cascade_descriptions='G2 Generator Stator Winding Temp PROCESS_ALARM_H |
--   G3 Generator Stator Winding Temp PROCESS_ALARM_H | ... (10 total)'
-- - this exact fact set is what step 2 below turned into the real,
-- causally-grounded narrative shown in constraint 3's example.
INSERT INTO incident_context
SELECT window_start, window_end, correlation_key,
       MAX(CASE WHEN causal_rank = 0 THEN alarm_id END)             AS root_alarm_id,
       MIN(CASE WHEN causal_rank = 0 THEN event_ts END)             AS root_event_ts,
       MAX(CASE WHEN causal_rank = 0 THEN description END)         AS root_description,
       MAX(CASE WHEN causal_rank = 0 THEN recommended_action END)  AS root_recommended_action,
       LISTAGG(CASE WHEN causal_rank IN (1, 2) THEN description END, ' | ') AS cascade_descriptions,
       COUNT(CASE WHEN causal_rank IN (1, 2) THEN 1 END)            AS cascade_count
FROM TABLE(TUMBLE(TABLE normalized_alarms, DESCRIPTOR(event_ts), INTERVAL '2' MINUTES))
WHERE causal_rank IN (0, 1, 2)
GROUP BY window_start, window_end, correlation_key
HAVING MAX(CASE WHEN causal_rank = 0 THEN 1 ELSE 0 END) = 1;

-- ---------------- LLM-generated RCA narrative (AI_COMPLETE / Bedrock) ----------------
-- WHAT: registers the Bedrock Claude Sonnet 5 model against the
-- bedrock-connection connection (see SETUP REQUIRED above).
-- bedrock.params.max_tokens is a required option (same discovery pattern as
-- anthropic.params.max_tokens in an earlier direct-Anthropic experiment) -
-- 500 was enough for a complete narrative in testing (300 truncated it
-- mid-sentence).
CREATE MODEL IF NOT EXISTS rca_narrator
INPUT (x STRING)
OUTPUT (y STRING)
WITH (
    'provider' = 'bedrock',
    'task'     = 'text_generation',
    'bedrock.connection'        = 'bedrock-connection',
    'bedrock.params.max_tokens' = '500'
);

-- WHAT: schema for the final narrated-incident feed - also plain append
-- (incident_context feeding it is append-only, so no retraction ever
-- reaches this table either).
CREATE TABLE IF NOT EXISTS rca_incidents (
    correlation_key          STRING,
    root_alarm_id            STRING,
    root_event_ts            TIMESTAMP_LTZ(3),
    root_description         STRING,
    cascade_count            BIGINT,
    root_cause_narrative     STRING
);

-- WHAT: builds one combined prompt string per incident (root description +
-- cascade descriptions + recommended action + a fixed instruction
-- paragraph), then calls AI_COMPLETE via LATERAL TABLE.
--
-- EXAMPLE: for a STN_A1 "11KV Outgoing Feeder" root cause with 2 cascade
-- breaker trips, this produced (verified on the live topic):
--   "A root cause alarm was raised on the 11KV Outgoing Feeder, indicating a
--   fault condition on this circuit. This triggered a protection response,
--   resulting in cascade tripping of the associated 11KV Feeder Breakers (2
--   instances)... the rule engine flags a potential live conductor on
--   ground, which must be treated as a public safety hazard... Immediate
--   action: dispatch a field crew to physically inspect the feeder route
--   before any reclosing attempt, cordon off the suspected area..."
-- - a genuinely useful, specific, grounded operator note, not a generic
-- restatement of the input facts.
INSERT INTO rca_incidents
SELECT ic.correlation_key, ic.root_alarm_id, ic.root_event_ts, ic.root_description,
       ic.cascade_count, p.y AS root_cause_narrative
FROM incident_context AS ic,
LATERAL TABLE(AI_COMPLETE('rca_narrator',
    CONCAT(
        'You are a grid operations analyst writing a concise root-cause-analysis note for a shift supervisor at a power utility.\n\n',
        'Root cause alarm: ', ic.root_description, '.\n',
        'Recommended action from the rule engine: ', ic.root_recommended_action, '.\n\n',
        'Cascade alarms within this incident (', CAST(ic.cascade_count AS STRING), ' total): ',
        COALESCE(ic.cascade_descriptions, 'none'), '.\n\n',
        'Write a 3-4 sentence root-cause narrative for the operator: what happened, why the cascade occurred, ',
        'and what to do next. Be specific and grounded only in the facts given - do not invent additional ',
        'causes or equipment not mentioned.'
    )
)) AS p(y);

-- `rca_incidents` is the topic a Confluent Streaming Agent (or an MCP-
-- connected external agent) subscribes to for automated triage - see
-- README.md section 6 for the concrete utility use cases (auto-ticketing,
-- grid-code compliance drafting, the operator copilot, and the Context
-- Engine-backed asset-health profile that grounds all of them).
