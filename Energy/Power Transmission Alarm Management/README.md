# Power Alarm Management Demo - Terraform Deployment

A from-scratch, one-command deployment of the real-time grid alarm
demo. `terraform apply` here:

1. Creates a Confluent Cloud environment, Kafka cluster, and Flink compute
   pool (with the service accounts, API keys, and role bindings they need).
2. Creates an EC2 host, installs Cassandra 4.x with CDC enabled, and starts
   the embedded Debezium connector that ships Cassandra's change log to
   Kafka - plus the Python alarm generator, so there's live traffic
   immediately.
3. Submits the full `v2_multisource` Flink SQL pipeline (dedup ->
   rationalize -> correlate -> RCA -> dashboard analytics) to the new Flink
   compute pool, in dependency order.

This automates a hand-operated version of the same architecture. It
deliberately does **not** use an earlier, heavier iteration of this demo (EKS + Kafka Connect in Docker + a
PrivateLink Enterprise cluster) that was abandoned in favor of the simpler,
actually-proven-out design this template automates: a single native Cassandra
node, a standalone embedded Debezium JVM (no Kafka Connect), and a plain
public-internet Confluent Cloud cluster.

## Before you run this

- **This costs real money.** A Confluent Cloud Standard Kafka cluster + a
  Flink compute pool (30 CFU default - see "Lessons from the first live
  test" below for why) + a `t3.xlarge` EC2 instance running continuously are
  all billed. Nothing here auto-shuts-down - see **Tearing down** below, and
  don't leave it running unattended longer than you need it.
- **`terraform apply` is not something this assistant ran for you.** It
  creates and bills real cloud resources, so run it yourself after reviewing
  `terraform plan`.
- You need, ahead of time:
  - An AWS account + an existing EC2 key pair (Terraform does not create
    one) and its `.pem` file locally.
  - A Confluent Cloud organization + an **organization-level** API key
    (Administration -> API keys -> "+ Add API key" -> "My account", scope
    "Cloud resource management"). This is different from the per-cluster
    keys this module creates for you.
  - `terraform >= 1.5`, and Python 3 with the `requests` package
    (`pip install requests`) locally - the Flink SQL submission step runs
    from your machine via `local-exec`.
  - The Debezium connector jar (not stored in this repo). Download it once
    from Maven Central, with checksum verification:
    ```bash
    ./assets/download-jar.sh      # -> assets/debezium-cassandra.jar
    ```

## Status: fully applied and tested end-to-end

This template has been run for real against a brand-new AWS/Confluent Cloud
footprint (not just `terraform validate`/`plan`) - every resource,
including the two API key/data-source shapes that couldn't be checked
against live docs while this was first written, created and worked exactly
as written. `confluent_api_key.flink_api_key` (the Flink-region-scoped key)
and `data.confluent_organization.this` both resolved correctly on the first
try. The `flink_api_key_override`/`flink_api_secret_override` variables are
kept as a manual-key escape hatch (see `terraform.tfvars.example`) in case a
future provider version changes this, but it has not been needed in
practice.

What *did* need fixing, below - all already applied in this version of the
template. Verified true end-to-end, not just "every Flink job shows RUNNING":
a browser-visible dashboard, pointed at a fresh `terraform apply`'s outputs,
showing real decoded alarms (correct priority/class/recommended-action from
the 185-row rulebook, real dedup/noise-filter counters) that trace back to
actual rows written by the generator into Cassandra on the Terraform-created
EC2 host - the whole chain, confirmed with real numbers moving, not just
healthy-looking statuses.

## Running it

```bash
cd terraform
terraform init
cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars: Confluent org API key/secret, your EC2 key pair
# name + .pem path, and (optionally) VPC placement / generator tuning.

terraform plan    # review what will be created
terraform apply   # creates everything, including starting the Flink pipeline
```

A full apply takes roughly 10-15 minutes: Cassandra + Java install (~3 min),
file uploads including the 77MB Debezium jar (~1-2 min depending on your
link), Confluent environment/cluster/compute-pool provisioning (~3-5 min,
Confluent-side), then the 7-file Flink SQL submission (~2-3 min).

When it finishes:

```bash
terraform output                       # see everything below in one place
ssh -i <your .pem> ubuntu@$(terraform output -raw ec2_public_ip)
systemctl is-active cassandra debezium-cdc alarm-generator
```

### Wiring up the dashboard

The dashboard is not part of this repository or deployed by this
template. If you have a dashboard app, run it locally, pointed at what Terraform just created:

```bash
cd <your-dashboard-dir>
pip install -r requirements.txt
cat > .env <<EOF
BOOTSTRAP_SERVERS=$(terraform -chdir=/path/to/power-alarm-management-demo/terraform output -raw kafka_bootstrap_endpoint)
KAFKA_API_KEY=$(terraform -chdir=/path/to/power-alarm-management-demo/terraform output -raw dashboard_kafka_api_key)
KAFKA_API_SECRET=$(terraform -chdir=/path/to/power-alarm-management-demo/terraform output -raw dashboard_kafka_api_secret)
SCHEMA_REGISTRY_URL=$(terraform -chdir=/path/to/power-alarm-management-demo/terraform output -raw schema_registry_url)
SCHEMA_REGISTRY_API_KEY=$(terraform -chdir=/path/to/power-alarm-management-demo/terraform output -raw dashboard_schema_registry_api_key)
SCHEMA_REGISTRY_API_SECRET=$(terraform -chdir=/path/to/power-alarm-management-demo/terraform output -raw dashboard_schema_registry_api_secret)
EOF
export $(cat .env | xargs)
python server.py
# open http://localhost:8000
```

### The one manual step left: AI RCA narratives

`flink/sql/06_ai_rca_narrative.sql` needs a Flink `CREATE CONNECTION` to
AWS Bedrock before its `CREATE MODEL` statement can produce narratives -
this template deliberately does **not** create that connection for you
(doing so would mean putting your AWS credentials into Terraform state).
In the Confluent Cloud Flink SQL workspace, once this template has finished:

```sql
CREATE CONNECTION `bedrock-connection`
WITH (
  'type'              = 'bedrock',
  'endpoint'          = 'https://bedrock-runtime.<your-aws-region>.amazonaws.com/model/global.anthropic.claude-sonnet-5/invoke',
  'aws-access-key'    = '...',
  'aws-secret-key'    = '...'
  -- add 'aws-session-token' = '...' too if using temporary STS credentials -
  -- what happens when those expire (the INSERT INTO rca_incidents job fails and
  -- has to be resubmitted with fresh credentials).
);
```

Then re-run just the last file:
```bash
cd flink
FLINK_API_KEY=... FLINK_API_SECRET=... FLINK_REST_ENDPOINT=... \
FLINK_ORG_ID=... FLINK_ENV_ID=... FLINK_COMPUTE_POOL_ID=... \
FLINK_CATALOG=... FLINK_DATABASE=... \
python3 submit_statements.py sql/06_ai_rca_narrative.sql
```
(all of these env vars are printed by `terraform output` plus one
`terraform show` for the compute pool/environment/cluster display names -
or just read them straight out of `terraform/flink_statements.tf`'s
`environment {}` block, which sets the exact same variables for you on
every `apply`.)

## Tearing down

```bash
cd terraform
terraform destroy
```

This removes the EC2 host, the Confluent environment (which cascades to the
Kafka cluster, Flink compute pool, topics, and all the Flink statements
inside it), and every API key/service account/role binding created above.
It does **not** delete the Bedrock connection (that lived inside the
now-deleted environment, so it's gone anyway) or anything in your AWS
Bedrock account.

## Directory layout

```
terraform/              # everything terraform apply/destroy touches
  versions.tf            providers + required versions
  providers.tf
  variables.tf
  confluent.tf           environment, cluster, compute pool, service accounts, API keys, role bindings
  ec2.tf                 AMI lookup, security group, instance + all file/remote-exec provisioners
  flink_statements.tf    null_resource that runs flink/submit_statements.py
  outputs.tf
  terraform.tfvars.example
scripts/                 uploaded to the EC2 host and run by terraform/ec2.tf
  install.sh              the actual bootstrap logic (Java, Cassandra, venv, Debezium, systemd)
  connector.properties.tpl   Debezium config, templated with the real Confluent Kafka cluster + API key
  cassandra-debezium.yaml   minimal Cassandra config the connector's bundled schema loader needs
  start-debezium.sh / stop_debezium.sh
  cqlsh-wrapper            PATH-based fix for the OS-bundled cqlsh breaking under a modern Python
  debezium.logrotate       caps debezium.log/generator.log - these grew to 30GB+ unrotated in testing
  systemd/
    debezium-cdc.service
    alarm-generator.service.tpl   templated with generator_count/duplicate_rate/interval
flink/
  submit_statements.py    splits each .sql file into individual statements and submits them in order
  sql/                    Flink SQL pipeline 01b-07 (01, the superseded
                           source-tables file, is intentionally omitted - see its own header comment),
                           plus 03b_rules_seed.sql (the 185-row rule set 03's own file only has a
                           placeholder comment for - see "Lessons from the first live test" below)
cassandra/
  schema.cql              Cassandra schema (3 CDC-enabled tables)
producer/
  *.py, requirements.txt  alarm generators - uploaded to the EC2 host, not run locally
assets/
  download-jar.sh         downloads debezium-cassandra.jar (77MB Debezium 2.5.4.Final Cassandra 4
                           connector fat jar) from Maven Central - NOT in the repo, run it first
  README.md               jar details and how to compile EnsureTopics
  tools/                  EnsureTopics (preflight topic creation) + fix_stale_offset.sh (auto-heals
                           a stale CDC offset after a Cassandra restart)
```

## What's deliberately different from the hand-built setup

- **`fix_stale_offset.sh` path fixed.** The hand-run reference VM's
  `debezium-cdc.service` points `ExecStartPre` at
  `/root/debezium-cassandra/fix_stale_offset.sh`, but the script actually
  lives in `tools/fix_stale_offset.sh` on that VM - a latent bug (if
  Debezium ever crashes there, systemd's restart would fail on this missing
  path). This template's `scripts/systemd/debezium-cdc.service` points at
  the correct `tools/` path from the start.
- **Log rotation included.** `debezium.log` grew to 30GB+ unrotated on the
  reference VM. This template installs a logrotate config for both
  `debezium.log` and `generator.log` as part of initial bootstrap.
- **`--duplicate-rate` defaults to 0.10**, not the `0.25` the reference VM
  is temporarily running at (an emergency pre-demo fix, never tuned back
  down - see `generator_duplicate_rate` in `variables.tf` if you want to
  match the live reference VM instead).

## Lessons from the first live test (fresh VPC, Standard cluster)

Everything below was found and fixed by actually running this template
against a brand-new environment, not by inspection:

- **The account's default VPC isn't uniformly public.** The first attempt
  used `use_default_vpc = true` and landed the instance on a subnet with no
  internet-gateway route - every SSH attempt timed out at the raw TCP level
  (not a security-group problem; the SG was correctly open). Fixed by
  defaulting to a purpose-built, confirmed-public VPC (set via
  `vpc_name`/`subnet_name`). If you
  point this at a different account/VPC, verify the target subnet's route
  table actually has a `0.0.0.0/0 -> igw-*` route before trusting
  `use_default_vpc = true` there.
- **`apt-key` doesn't exist on current Ubuntu.** It was removed outright;
  `scripts/install.sh` now imports the Cassandra repo key via
  `gpg --dearmor` into `/etc/apt/trusted.gpg.d/` with an explicit
  `signed-by=` instead.
- **The cqlsh fix needed one more piece.** Pointing `CQLSH_PYTHON` at the
  venv (for a modern `cassandra-driver`) isn't enough on its own - `cqlshlib`
  itself is installed by the Cassandra package into the *system* Python's
  `dist-packages`, which an isolated venv can't see. `scripts/cqlsh-wrapper`
  now also sets `PYTHONPATH=/usr/lib/python3/dist-packages`.
- **Flink needs Schema Registry rights too, not just Kafka cluster rights -
  and so does the dashboard.** Every output table beyond the raw
  `cdc.alarms.*` topics uses Confluent Cloud Flink's default Avro format, so
  both the Flink and dashboard service accounts failed with
  `Permission denied to READ on Schema Registry subject` until
  `confluent_role_binding.flink_schema_registry` (ResourceOwner) and
  `confluent_role_binding.dashboard_schema_registry` (DeveloperRead), both on
  `<schema-registry>/subject=*`, were added in `confluent.tf`. The dashboard
  gap is especially sneaky: it still reports `mode: "live"` and HTTP 200 on
  every request - the decode failure is caught per-message and only visible
  in the dashboard's own log (`failed to decode message on ...: 403`), never
  surfaced to the browser.
- **`03_rules_table_and_rationalization.sql`'s own file only has a
  placeholder comment** (`<PASTE THE INSERT FROM ... HERE>`) where the
  185-row rule seed belongs - it was never actually in the deployed pipeline.
  Added as its own file, `flink/sql/03b_rules_seed.sql`, submitted right
  after `03` and before `04`.
- **The single worst bug, and the actual reason "the pipeline is stuck"
  took the longest to diagnose: a Cassandra package postinst auto-starts
  the service immediately on `apt-get install`, and a plain
  `systemctl stop` can silently no-op against that already-running process.**
  Confirmed live by comparing timestamps: the running Cassandra process's
  own start time was *10 seconds earlier* than `cassandra.yaml`'s last-modified
  time - meaning the config edits (`cdc_enabled: true`, `commitlog_segment_size:
  2MiB`) were written to disk, but the live process was still the original,
  unpatched one from the package's own auto-start, and the later
  `systemctl start` was a no-op against an already-"active" unit. The
  consequence compounds silently: `schema.cql`'s `WITH cdc = true` tables get
  created while the node's own CDC support is actually still off, and
  Cassandra stores `cdc = false` on them regardless of the DDL - no error,
  no warning, anywhere. Every downstream symptom (raw CDC topic frozen for
  hours, every Flink job "stuck" with healthy-looking RUNNING status) traced
  back to this one thing. Fixed two ways: `install.sh` now explicitly
  verifies the old process is actually dead (`pgrep`/targeted `kill` loop,
  **never** `pkill -f` - broad pattern matching can and did kill the SSH
  session running the fix itself, since the diagnostic commands' own command
  line contained the matched string) before touching the config, and adds a
  defensive `DESCRIBE TABLE` check right after `schema.cql` runs that fails
  the whole deployment loudly if `cdc = false` ever slips through again,
  instead of failing silently for hours downstream.
- **10 CFU is not enough for this pipeline.** This template's 7 SQL files
  expand to ~25 individual statements, and most `INSERT INTO ... SELECT`s
  are long-running streaming jobs that hold CFU for as long as they run -
  not just during submission. The compute pool hit `scaling_state:
  POOL_EXHAUSTED` and later statements sat in `PENDING` indefinitely until
  `flink_max_cfu` was raised to 30.
- **`data.aws_ami.ubuntu` with `most_recent = true` is dangerous for a
  long-lived instance.** A newer Ubuntu AMI appeared between two applies of
  this same template on two different days, and Terraform replaced the
  entire EC2 instance - destroying hours of live CDC/generator state -
  simply because `ami` is an immutable, replacement-forcing attribute.
  `aws_instance.host` now has `lifecycle { ignore_changes = [ami] }`;
  remove that block deliberately if you ever want to roll onto a newer AMI
  on purpose.
- **`flink/submit_statements.py` needed three resilience fixes**, all now
  in the script:
  1. A statement name is deterministic (hashed from its SQL text), so a
     re-run with unchanged SQL just confirms "already running." But a
     statement that previously failed (e.g. during the Schema Registry
     permission gap above) sits in a terminal `FAILED` phase forever -
     Flink statements can't be un-failed in place - so `create()` now
     deletes and recreates specifically when it finds an existing statement
     in a failed state, instead of "reusing" a dead one forever.
  2. A single slow TLS handshake or dropped connection to Confluent Cloud's
     API shouldn't abort a 20+ statement deployment. All HTTP calls now
     retry network-level failures a few times before giving up.
  3. A failure partway through one file (`06_ai_rca_narrative.sql` failing
     because the Bedrock connection doesn't exist yet is the expected,
     normal first-run case) no longer blocks independent later files
     (`07_dashboard_analytics.sql` has no dependency on `06`) from still
     being deployed in the same `terraform apply`. The script now continues
     to the next *file* on failure (statements within one file still abort
     on first failure, since they routinely depend on each other) and
     reports a summary of which files failed at the end.
