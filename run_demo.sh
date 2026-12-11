#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# dbt BigQuery Multi-Pipeline Demo Runner with Knowledge Catalog Ingestion
# Orchestrates Terraform, Synthetic Data, dbt Lifecycle, & Knowledge Catalog
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

ASPECTS_ONLY=false
VALIDATE_ONLY=false
SKIP_INFRA=false
SKIP_OPENLINEAGE=false
SIMULATE_DQ_FAILURE=false

for arg in "$@"; do
    case "${arg}" in
        --destroy|--clean)
            exec ./cleanup.sh
            ;;
        --aspects-only)
            ASPECTS_ONLY=true
            ;;
        --validate-only)
            VALIDATE_ONLY=true
            ;;
        --skip-infra)
            SKIP_INFRA=true
            ;;
        --skip-openlineage)
            SKIP_OPENLINEAGE=true
            ;;
        --simulate-dq-failure)
            SIMULATE_DQ_FAILURE=true
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./run_demo.sh [OPTIONS]

Options:
  --skip-infra           Skip Terraform apply and synthetic data load (incremental re-run)
  --aspects-only         Run Knowledge Catalog import with --aspects-only
  --validate-only        Run Knowledge Catalog import with --validate-only
  --skip-openlineage     Use plain 'dbt build' instead of 'dbt-ol build' (skip Data Lineage OpenLineage emission)
  --simulate-dq-failure  Trigger a simulated dbt test failure and verify verdict ingestion
  --destroy, --clean     Destroy provisioned resources via ./cleanup.sh
  -h, --help             Show this help message
EOF
            exit 0
            ;;
        *)
            echo "Error: Unknown option '${arg}'. Run './run_demo.sh --help' for usage."
            exit 1
            ;;
    esac
done

echo "==================================================================="
echo "  dbt + BigQuery Multi-Pipeline Demo (Data Lineage & Catalog)"
echo "==================================================================="

# 1. Pre-flight Checks
echo "--> Checking CLI prerequisites..."
for tool in gcloud terraform uv; do
    if ! command -v "${tool}" &> /dev/null; then
        echo "Error: Required tool '${tool}' is not installed or not in PATH."
        exit 1
    fi
done

GCLOUD_VERSION="$(gcloud version --format='value(core)' 2>/dev/null || gcloud --version | awk 'NR==1{print $4}')"
if ! python3 -c "import sys; v=tuple(int(x) for x in sys.argv[1].split('.')[:3]); sys.exit(0 if v >= (586, 0, 0) else 1)" "${GCLOUD_VERSION}" 2>/dev/null; then
    echo "Error: gcloud CLI >= 586.0.0 is required for Knowledge Catalog dbt integration (found: ${GCLOUD_VERSION})."
    exit 1
fi
echo "    [OK] gcloud (${GCLOUD_VERSION}), terraform, and uv are present."

# 2. Check and Load Environment Variables
if [[ ! -f ".env" ]]; then
    if [[ -f ".env.example" ]]; then
        echo "Notice: .env not found. Creating .env from .env.example..."
        cp .env.example .env
        echo "Please edit .env with your GCP_PROJECT_ID and rerun this script."
        exit 1
    else
        echo "Error: Neither .env nor .env.example found."
        exit 1
    fi
fi

# Load variables
set -a
source .env
set +a

if [[ -z "${GCP_PROJECT_ID:-}" ]]; then
    echo "Error: GCP_PROJECT_ID is not set in .env."
    exit 1
fi

GCP_REGION="${GCP_REGION:-us-central1}"
DBT_DATASET_PREFIX="${DBT_DATASET_PREFIX:-ecommerce}"
DATAPLEX_ENTRY_GROUP="${DATAPLEX_ENTRY_GROUP:-dbt-metadata-ingestion}"

export TF_VAR_project_id="${GCP_PROJECT_ID}"
export TF_VAR_region="${GCP_REGION}"
export TF_VAR_dataset_prefix="${DBT_DATASET_PREFIX}"
export TF_VAR_entry_group_id="${DATAPLEX_ENTRY_GROUP}"
export DBT_PROFILES_DIR="${SCRIPT_DIR}/dbt"
export CLOUDSDK_METRICS_ENVIRONMENT="${CLOUDSDK_METRICS_ENVIRONMENT:+$CLOUDSDK_METRICS_ENVIRONMENT }datacloud.antigravity"

GCLOUD_IMPERSONATE_ARGS=()
DBT_TARGET_ARGS=()
if [[ -n "${DBT_IMPERSONATE_SA:-}" ]]; then
    GCLOUD_IMPERSONATE_ARGS+=(--impersonate-service-account="${DBT_IMPERSONATE_SA}")
    DBT_TARGET_ARGS+=(--target sa)
fi

echo "    Project ID:           ${GCP_PROJECT_ID}"
echo "    Region:               ${GCP_REGION}"
echo "    Dataset Prefix:       ${DBT_DATASET_PREFIX}"
echo "    Dataplex Entry Group: ${DATAPLEX_ENTRY_GROUP}"
echo "    Skip Infra:           ${SKIP_INFRA}"
echo "    Skip OpenLineage:     ${SKIP_OPENLINEAGE}"
echo "    Aspects Only:         ${ASPECTS_ONLY}"
echo "    Validate Only:        ${VALIDATE_ONLY}"
if [[ -n "${DBT_IMPERSONATE_SA:-}" ]]; then
    echo "    Impersonate SA:       ${DBT_IMPERSONATE_SA}"
fi
echo ""

# 3. Step 1 & 2: Terraform Infrastructure Provisioning + Synthetic Data Ingestion
if [[ "${SKIP_INFRA}" == "false" ]]; then
    echo "==================================================================="
    echo "  Step 1: Provisioning GCP Infrastructure with Terraform"
    echo "==================================================================="
    echo "--> Initializing and applying Terraform resources..."
    terraform -chdir=terraform init -input=false
    terraform -chdir=terraform apply -auto-approve -input=false
    echo "    [OK] BigQuery datasets, Dataplex entry group, service identity, runner SA, and GCS bucket provisioned."
    echo ""

    echo "==================================================================="
    echo "  Step 2: Generating Synthetic E-commerce Ingestion Data"
    echo "==================================================================="
    echo "--> Syncing Python environment with uv..."
    uv sync
    echo "--> Generating relational mock data and streaming to BigQuery raw tables..."
    uv run python scripts/generate_synthetic_data.py
    echo "    [OK] Raw tables populated in ${GCP_PROJECT_ID}.${DBT_DATASET_PREFIX}_raw."
    echo ""
else
    echo "--> Skipping Terraform apply and synthetic ingestion (--skip-infra)."
    uv sync
    echo ""
fi

# 4. Step 3: dbt Prerequisites & Model Execution (Preserve failing verdicts)
echo "==================================================================="
echo "  Step 3: Executing dbt Lifecycle (Knowledge Catalog Prerequisites)"
echo "==================================================================="
echo "--> Verifying BigQuery connection..."
uv run dbt debug --project-dir dbt --profiles-dir dbt ${DBT_TARGET_ARGS[@]+"${DBT_TARGET_ARGS[@]}"}

echo ""
echo "--> [1/3] Running 'dbt source freshness' (generates sources.json)..."
freshness_rc=0
uv run dbt source freshness --project-dir dbt --profiles-dir dbt ${DBT_TARGET_ARGS[@]+"${DBT_TARGET_ARGS[@]}"} || freshness_rc=$?
if [[ "${freshness_rc}" -ne 0 ]]; then
    echo "    [NOTICE] dbt source freshness exited with code ${freshness_rc}; continuing so freshness status is imported."
fi

echo ""
build_rc=0
DBT_BUILD_EXTRA_ARGS=()
if [[ "${SIMULATE_DQ_FAILURE}" == "true" ]]; then
    DBT_BUILD_EXTRA_ARGS+=(--vars '{"simulate_dq_failure": true}')
fi

if [[ "${SKIP_OPENLINEAGE}" == "false" ]]; then
    echo "--> [2/3] Running 'dbt-ol build' (executes dbt build + emits OpenLineage RunEvents to Data Lineage API)..."
    OL_ACCESS_TOKEN="$(gcloud auth print-access-token --quiet ${GCLOUD_IMPERSONATE_ARGS[@]+"${GCLOUD_IMPERSONATE_ARGS[@]}"})"
    export OPENLINEAGE_NAMESPACE="${OPENLINEAGE_NAMESPACE:-${DBT_DATASET_PREFIX}_dbt}"
    export OPENLINEAGE__TRANSPORT__TYPE="http"
    export OPENLINEAGE__TRANSPORT__URL="https://datalineage.googleapis.com"
    export OPENLINEAGE__TRANSPORT__ENDPOINT="v1/projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}:processOpenLineageRunEvent"
    export OPENLINEAGE__TRANSPORT__TIMEOUT="30.0"
    export OPENLINEAGE__TRANSPORT__AUTH__TYPE="api_key"
    export OPENLINEAGE__TRANSPORT__AUTH__API_KEY="${OL_ACCESS_TOKEN}"
    export OPENLINEAGE__TRANSPORT__CUSTOM_HEADERS="{\"X-Goog-User-Project\": \"${GCP_PROJECT_ID}\"}"

    uv run dbt-ol build --project-dir dbt --profiles-dir dbt ${DBT_TARGET_ARGS[@]+"${DBT_TARGET_ARGS[@]}"} ${DBT_BUILD_EXTRA_ARGS[@]+"${DBT_BUILD_EXTRA_ARGS[@]}"} || build_rc=$?

    unset OL_ACCESS_TOKEN OPENLINEAGE__TRANSPORT__AUTH__API_KEY
else
    echo "--> [2/3] Running 'dbt build' (seeds, models, snapshots, unit & data tests; generates manifest.json & run_results.json)..."
    uv run dbt build --project-dir dbt --profiles-dir dbt ${DBT_TARGET_ARGS[@]+"${DBT_TARGET_ARGS[@]}"} ${DBT_BUILD_EXTRA_ARGS[@]+"${DBT_BUILD_EXTRA_ARGS[@]}"} || build_rc=$?
fi

if [[ "${build_rc}" -ne 0 ]]; then
    echo "    [NOTICE] dbt build exited with code ${build_rc}; continuing to capture catalog.json and import test verdicts."
fi

echo ""
echo "--> [3/3] Running 'dbt docs generate --no-compile' (generates catalog.json without erasing test results)..."
uv run dbt docs generate --project-dir dbt --profiles-dir dbt ${DBT_TARGET_ARGS[@]+"${DBT_TARGET_ARGS[@]}"} --no-compile

echo ""
echo "--> Verifying generated dbt metadata artifacts:"
for artifact in manifest.json catalog.json run_results.json sources.json; do
    if [[ -f "dbt/target/${artifact}" ]]; then
        echo "    [OK] dbt/target/${artifact} is ready."
    else
        echo "    [WARNING] dbt/target/${artifact} is missing."
    fi
done
echo ""

# 5. Step 4: Ingest dbt Metadata into Knowledge Catalog
echo "==================================================================="
echo "  Step 4: Ingesting dbt Metadata into Knowledge Catalog"
echo "==================================================================="
STAGING_BUCKET="${GCP_PROJECT_ID}-${DBT_DATASET_PREFIX}-dbt-staging"
STORAGE_URI="gs://${STAGING_BUCKET}/dbt-imports/"
JOB_ID="dbt-demo-$(date -u +%Y%m%d-%H%M%S)"

IMPORT_ARGS=(
    "${JOB_ID}"
    --project="${GCP_PROJECT_ID}"
    --location="${GCP_REGION}"
    --artifacts-path="dbt/target"
    --entry-group="${DATAPLEX_ENTRY_GROUP}"
    --storage-uri="${STORAGE_URI}"
    --quiet
)
if [[ "${ASPECTS_ONLY}" == "true" ]]; then
    IMPORT_ARGS+=(--aspects-only)
fi
if [[ "${VALIDATE_ONLY}" == "true" ]]; then
    IMPORT_ARGS+=(--validate-only)
fi
if [[ ${#GCLOUD_IMPERSONATE_ARGS[@]} -gt 0 ]]; then
    IMPORT_ARGS+=("${GCLOUD_IMPERSONATE_ARGS[@]}")
fi

echo "--> Metadata Job ID:    ${JOB_ID}"
echo "--> Target Entry Group: ${DATAPLEX_ENTRY_GROUP}"
echo "--> Staging URI:        ${STORAGE_URI}"
echo "--> Executing gcloud dataplex dbt metadata-jobs create..."

gcloud dataplex dbt metadata-jobs create "${IMPORT_ARGS[@]}"

echo "    [OK] Knowledge Catalog dbt metadata job completed!"
echo ""

# 6. Step 5: Automated Verification & Exploration Instructions
if [[ "${VALIDATE_ONLY}" == "false" ]]; then
    echo "==================================================================="
    echo "  Step 5: Verifying Ingested Entries in Knowledge Catalog"
    echo "==================================================================="
    SEARCH_ARGS=(
        'system=DBT'
        --project="${GCP_PROJECT_ID}"
        --page-size=200
        --format=json
        --quiet
    )
    if [[ ${#GCLOUD_IMPERSONATE_ARGS[@]} -gt 0 ]]; then
        SEARCH_ARGS+=("${GCLOUD_IMPERSONATE_ARGS[@]}")
    fi

    gcloud dataplex entries search "${SEARCH_ARGS[@]}" | python3 -c "
import collections, json, sys
items = json.load(sys.stdin)
counts = collections.Counter(
    ((item.get('dataplexEntry') or item).get('entryType') or 'unknown').split('/')[-1]
    for item in items
)
print(f'    Total DBT entries indexed: {len(items)}')
for etype, count in sorted(counts.items()):
    print(f'      - {etype}: {count}')
"
    echo ""
    if [[ "${SKIP_OPENLINEAGE}" == "false" ]]; then
        echo "--> Verifying OpenLineage processes in Data Lineage API:"
        uv run python -c "
import json, urllib.request, google.auth, google.auth.transport.requests
creds, _ = google.auth.default(scopes=['https://www.googleapis.com/auth/cloud-platform'])
creds.refresh(google.auth.transport.requests.Request())
headers = {'Authorization': f'Bearer {creds.token}', 'X-Goog-User-Project': '${GCP_PROJECT_ID}'}
url = 'https://datalineage.googleapis.com/v1/projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}/processes?pageSize=200'
with urllib.request.urlopen(urllib.request.Request(url, headers=headers)) as resp:
    procs = json.loads(resp.read().decode()).get('processes', [])
ol_procs = [p for p in procs if (p.get('origin') or {}).get('sourceType') != 'BIGQUERY']
print(f'    Total Data Lineage processes: {len(procs)} (OpenLineage/non-BQ: {len(ol_procs)})')
"
        echo ""
    fi
fi

echo "==================================================================="
echo "  Demo Execution Summary"
echo "==================================================================="
echo ""
echo "1. Data Lineage in BigQuery Studio:"
echo "   URL: https://console.cloud.google.com/bigquery?project=${GCP_PROJECT_ID}"
echo "   - Expand dataset: ${DBT_DATASET_PREFIX}_marts"
echo "   - Click on 'fct_orders', 'dim_customers', or 'fct_daily_revenue'"
echo "   - Click the 'Lineage' tab to inspect upstream/downstream graph"
echo ""
echo "2. dbt Metadata in Knowledge Catalog:"
echo "   URL: https://console.cloud.google.com/dataplex/dp-search?project=${GCP_PROJECT_ID}"
echo "   - Search: system=DBT (or enable Natural Language Search -> Systems -> Imported Context -> dbt)"
echo "   - Inspect models, contracts, groups, MetricFlow metrics, saved queries, snapshots, seeds, macros, exposures, freshness, and test verdicts!"
echo ""
echo "To tear down all resources when finished:"
echo "  ./cleanup.sh"
echo "==================================================================="

if [[ "${freshness_rc}" -ne 0 ]]; then
    echo "Error: dbt source freshness reported failures (exit code ${freshness_rc}), after metadata import completed."
    exit "${freshness_rc}"
fi

if [[ "${build_rc}" -ne 0 ]]; then
    if [[ "${SIMULATE_DQ_FAILURE}" == "true" ]]; then
        echo "Notice: Simulated DQ failure (--simulate-dq-failure) triggered dbt build exit code ${build_rc}; failure verdict was imported into Knowledge Catalog."
    else
        echo "Error: dbt build reported failures (exit code ${build_rc}), after metadata import completed."
        exit "${build_rc}"
    fi
fi
