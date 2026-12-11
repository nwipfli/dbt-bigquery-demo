# dbt BigQuery Multi-Pipeline Demo with Data Lineage and Metadata

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![dbt-bigquery](https://img.shields.io/badge/dbt--bigquery-v1.11%2B-FF694B.svg)](https://www.getdbt.com/)
[![Google Cloud](https://img.shields.io/badge/Google_Cloud-BigQuery-4285F4.svg)](https://cloud.google.com/bigquery)
[![Knowledge Catalog](https://img.shields.io/badge/GCP-Knowledge_Catalog-34A853.svg)](https://docs.cloud.google.com/knowledge-catalog/docs/dbt-transfer)
[![Terraform](https://img.shields.io/badge/Terraform-%3E%3D_1.5.0-7B42BC.svg)](https://www.terraform.io/)
[![Python](https://img.shields.io/badge/Python-3.10%2B-3776AB.svg)](https://www.python.org/)
[![uv](https://img.shields.io/badge/managed_by-uv-DE5FE9.svg)](https://github.com/astral-sh/uv)

A reproducible, enterprise-grade demonstration of **dbt Core** and **MetricFlow** running on **Google BigQuery**, featuring:
1. **Multi-Hop Data Pipelines & Lineage**: Automatic lineage capture across datasets (`ecommerce_raw` $\rightarrow$ `ecommerce_staging` $\rightarrow$ `ecommerce_marts`) in Google Cloud **Data Lineage API** and **BigQuery Studio**, with partitioned/clustered incremental models, model contracts, persisted column docs, and SCD Type-2 snapshots.
2. **Complete Knowledge Catalog Metadata Ingestion**: Full dbt Core & MetricFlow metadata transfer covering **all 12 dbt entry types**, **14 dbt aspect types**, and **both entry link types (`reference` and `schema-join`)** following the official [Google Cloud Knowledge Catalog dbt Metadata Transfer Specification](https://docs.cloud.google.com/knowledge-catalog/docs/dbt-transfer).

---

## 📑 Table of Contents

- [🏛️ Architecture & End-to-End Workflow](#architecture)
- [📊 dbt Pipelines, Semantic Layer & Lineage DAG](#pipelines)
- [📋 Knowledge Catalog dbt Metadata Ingestion Details](#metadata-ingestion)
- [📁 Repository Structure](#repository-structure)
- [🛠️ Prerequisites](#prerequisites)
- [🚀 Running the Demo](#running-the-demo)
- [🔍 Exploring Data Lineage in BigQuery Studio](#exploring-lineage)
- [📚 Exploring Imported dbt Metadata in Knowledge Catalog](#exploring-metadata)
- [🧹 Teardown & Cleanup](#cleanup)
- [🤝 Contributing](#contributing)
- [📄 License](#license)
- [👤 Author & Acknowledgments](#author)

---

## <a id="architecture"></a>🏛️ Architecture & End-to-End Workflow

The demo integrates **Terraform**, **uv / Python**, **dbt Core + MetricFlow**, **BigQuery**, and **Knowledge Catalog**:

```mermaid
flowchart TD
    subgraph Infra ["1. Infrastructure & IAM (Terraform)"]
        tf_apis["Enable APIs\n(bigquery, datalineage, dataplex, storage, iam)"]
        tf_bq["BigQuery Datasets\n(raw, staging, marts)"]
        tf_gcs["GCS Staging Bucket\n(PAP enforced, 7d lifecycle)"]
        tf_eg["Knowledge Catalog Entry Group\n(dbt-metadata-ingestion)"]
        tf_sa["Service Identity & Runner SA\n(gcp-sa-dataplex + ecommerce-dbt-runner)"]
        tf_apis --> tf_bq
        tf_apis --> tf_gcs
        tf_apis --> tf_eg
        tf_apis --> tf_sa
    end

    subgraph DataGen ["2. Ingestion (uv + Faker)"]
        gen["generate_synthetic_data.py"]
        gen --> raw_tables["Raw Tables (ecommerce_raw)\n5 tables + _ingested_at"]
    end

    subgraph dbtExec ["3. dbt Lifecycle & OpenLineage Emission"]
        debug["dbt debug"] --> fresh["dbt source freshness"]
        fresh --> art_fresh["sources.json"]
        fresh --> build["dbt-ol build\n(seeds, models, snapshots, unit & data tests)"]
        build --> ol_emit["OpenLineage RunEvents\n(processOpenLineageRunEvent)"]
        build --> art_man["manifest.json\nrun_results.json"]
        build --> docs["dbt docs generate --no-compile\n(or dbt parse --write-catalog on v2/Fusion)"]
        docs --> art_cat["catalog.json"]
    end

    subgraph KCIngest ["4. Knowledge Catalog Metadata Ingestion"]
        gcloud_cmd["gcloud dataplex dbt metadata-jobs create"]
        art_fresh & art_man & art_cat --> gcloud_cmd
        gcloud_cmd --> upload["Transform & Upload dbt_metadata.jsonl\nto GCS Staging Bucket"]
        upload --> kc_job["Knowledge Catalog Import Job"]
        kc_job --> kc_entries["Knowledge Catalog\n12 EntryTypes + reference & schema-join Links"]
    end

    subgraph LineageCapture ["5. Lineage, Semantic Context & Discovery"]
        raw_tables --> stg_views["Staging Views (ecommerce_staging)"]
        stg_views --> mart_tables["Mart Tables, Seed & Snapshot (ecommerce_marts)"]
        mart_tables -.-> bq_lineage["Data Lineage Graph\n(BigQuery SQL + OpenLineage dbt Processes)"]
        ol_emit -.-> bq_lineage
        kc_entries -.-> kc_search["Knowledge Catalog Search, lookupEntryLinks & lookupContext"]
    end

    classDef infraNode fill:#e8f0fe,stroke:#1a73e8,stroke-width:2px,color:#202124;
    classDef dataNode fill:#fef7e0,stroke:#f9ab00,stroke-width:2px,color:#202124;
    classDef dbtNode fill:#f3e8fd,stroke:#9334e6,stroke-width:2px,color:#202124;
    classDef kcNode fill:#e6f4ea,stroke:#1e8e3e,stroke-width:2px,color:#202124;
    classDef discNode fill:#e1f5fe,stroke:#0288d1,stroke-width:2px,color:#202124;

    class tf_apis,tf_bq,tf_gcs,tf_eg,tf_sa infraNode;
    class gen,raw_tables dataNode;
    class debug,fresh,art_fresh,build,ol_emit,art_man,docs,art_cat dbtNode;
    class gcloud_cmd,upload,kc_job,kc_entries kcNode;
    class stg_views,mart_tables,bq_lineage,kc_search discNode;
```

---

## <a id="pipelines"></a>📊 dbt Pipelines, Semantic Layer & Lineage DAG

The data model spans 3 governed dbt **groups** (`finance`, `marketing`, `operations`), a geographic **seed**, an SCD Type-2 **snapshot**, **model contracts**, **MetricFlow** semantic entities/metrics/saved queries, and downstream **exposures**:

```mermaid
flowchart TD
    subgraph Raw ["Raw Dataset (ecommerce_raw)"]
        raw_cust["raw_customers"]
        raw_prod["raw_products"]
        raw_ord["raw_orders"]
        raw_items["raw_order_items"]
        raw_pay["raw_payments"]
    end

    subgraph Staging ["Staging Views (ecommerce_staging, access: protected)"]
        stg_cust["stg_customers"]
        stg_prod["stg_products"]
        stg_ord["stg_orders"]
        stg_items["stg_order_items"]
        stg_pay["stg_payments"]
    end

    subgraph SeedSnap ["Seeds & Snapshots (ecommerce_marts)"]
        seed_reg["country_regions\n(Seed)"]
        snp_prod["snp_products\n(SCD Type-2 Snapshot)"]
    end

    subgraph PipelineFinance ["Group: finance"]
        fct_orders["fct_orders\n(Incremental MERGE, Partitioned, Contract)"]
        fct_rev["fct_daily_revenue\n(Partitioned Table)"]
        time_spine["time_spine_daily\n(Time Spine Table)"]
    end

    subgraph PipelineMarketing ["Group: marketing"]
        dim_cust["dim_customers\n(Customer 360, Contract)"]
        fct_clv["fct_customer_lifetime_value\n(Cohort Analytics Table)"]
    end

    subgraph PipelineOps ["Group: operations"]
        dim_prod["dim_products\n(Product Catalog Table)"]
        fct_prod_perf["fct_product_performance\n(Return & Margin Table)"]
    end

    subgraph SemanticExposures ["MetricFlow & Exposures"]
        sm_ord["orders_semantic + customers_semantic\n(Metrics & Saved Query)"]
        exp_bi["executive_revenue_dashboard\n(Exposure: dashboard)"]
        exp_ml["customer_churn_ml_pipeline\n(Exposure: ml)"]
    end

    raw_cust --> stg_cust
    raw_prod --> stg_prod
    raw_ord --> stg_ord
    raw_items --> stg_items
    raw_pay --> stg_pay

    stg_prod --> snp_prod

    stg_ord --> fct_orders
    stg_items --> fct_orders
    stg_pay --> fct_orders
    fct_orders --> fct_rev

    stg_cust --> dim_cust
    seed_reg --> dim_cust
    fct_orders --> dim_cust
    dim_cust --> fct_clv

    stg_prod --> dim_prod
    dim_prod --> fct_prod_perf
    stg_items --> fct_prod_perf
    stg_ord --> fct_prod_perf

    fct_orders --> sm_ord
    dim_cust --> sm_ord
    fct_rev --> exp_bi
    fct_orders --> exp_bi
    sm_ord --> exp_bi
    dim_cust --> exp_ml
    fct_clv --> exp_ml

    classDef rawNode fill:#fce8e6,stroke:#ea4335,stroke-width:2px,color:#202124;
    classDef stgNode fill:#e8f0fe,stroke:#1a73e8,stroke-width:2px,color:#202124;
    classDef martNode fill:#e6f4ea,stroke:#1e8e3e,stroke-width:2px,color:#202124;
    classDef semNode fill:#fef7e0,stroke:#f9ab00,stroke-width:2px,color:#202124;

    class raw_cust,raw_prod,raw_ord,raw_items,raw_pay rawNode;
    class stg_cust,stg_prod,stg_ord,stg_items,stg_pay stgNode;
    class seed_reg,snp_prod,fct_orders,fct_rev,time_spine,dim_cust,fct_clv,dim_prod,fct_prod_perf martNode;
    class sm_ord,exp_bi,exp_ml semNode;
```

---

## <a id="metadata-ingestion"></a>📋 Knowledge Catalog dbt Metadata Ingestion Details

Google Cloud Knowledge Catalog supports native dbt metadata ingestion via `gcloud dataplex dbt metadata-jobs create` (available in **`gcloud >= 586.0.0`**).

### 1. The 4 Required Artifacts & Prerequisites

As specified in the [Knowledge Catalog dbt Transfer Prerequisites](https://docs.cloud.google.com/knowledge-catalog/docs/dbt-transfer#dbt-prerequisites), producing the full metadata set requires generating all 4 JSON artifacts:

| Artifact File | Required / Optional | Generation Command | Content Ingested by Knowledge Catalog |
|---|---|---|---|
| **`manifest.json`** | **Required** | `dbt build` | Full DAG topology, model configs & contracts, raw & compiled SQL, groups, exposures, macros, and MetricFlow semantic models/metrics/saved queries. |
| **`catalog.json`** | Recommended | `dbt docs generate --no-compile` *(v1.x)* / `dbt parse --write-catalog` *(v2.x/Fusion)* | Physical column data types, table byte sizes, and row counts. *(Without this, schema aspects import with untyped columns).* |
| **`run_results.json`** | Recommended | `dbt build` | Data quality test outcomes (`pass`, `warn`, `fail`), execution timings, and model build statuses. |
| **`sources.json`** | Recommended | `dbt source freshness` | Source table freshness evaluation, observation timestamps, max loaded timestamps, and SLA adherence. |

### 2. Execution Command Sequence Best Practice

Use `;` rather than `&&` in automated pipelines so `dbt build` test failures still generate `catalog.json` and publish failing test verdicts into Knowledge Catalog:

* **dbt Core 1.x (validated on 1.11 / 1.12 — used in this project)**:
  ```bash
  dbt source freshness; dbt build; dbt docs generate --no-compile
  ```
* **dbt Core 2.x & dbt Fusion**:
  ```bash
  dbt source freshness; dbt build; dbt parse --write-catalog
  ```

> [!WARNING]
> **Why `--no-compile` (or `dbt parse --write-catalog` on v2/Fusion) is critical**: Running `dbt docs generate` without `--no-compile` on dbt 1.x overwrites `target/run_results.json` with a `success` status for every node, hiding real test failures.

### 3. Infrastructure & Least-Privilege IAM

Provisioned automatically via [terraform/main.tf](terraform/main.tf):
- **APIs**: `dataplex.googleapis.com`, `datalineage.googleapis.com`, `bigquery.googleapis.com`, `storage.googleapis.com`, `iam.googleapis.com`, `iamcredentials.googleapis.com`.
- **Knowledge Catalog Entry Group**: `google_dataplex_entry_group` (default ID: `dbt-metadata-ingestion`).
- **GCS Staging Bucket**: `google_storage_bucket` (`${PROJECT_ID}-${PREFIX}-dbt-staging`) with `public_access_prevention = "enforced"` and a 7-day lifecycle rule.
- **Knowledge Catalog Service Agent**: Explicitly initialized via `google_project_service_identity` and granted `roles/storage.objectViewer` on the staging bucket.
- **Dedicated Runner Service Account**: `${PREFIX}-dbt-runner` granted least-privilege Dataplex (`roles/dataplex.metadataJobOwner`, `roles/dataplex.entryGroupOwner`, `roles/dataplex.entryOwner`, `roles/dataplex.catalogViewer`), Data Lineage (`roles/datalineage.producer`), BigQuery (`roles/bigquery.jobUser`, `roles/bigquery.dataEditor`), and staging bucket (`roles/storage.objectAdmin`) roles.

### 4. OpenLineage + Data Lineage API Integration (`dbt-ol`)

`gcloud dataplex dbt metadata-jobs create` creates Knowledge Catalog `Entry` and `EntryLink` relationships (`reference` links between `dbt-model`/`dbt-seed`/`dbt-snapshot` and `@bigquery` tables, plus `schema-join` links), which are distinct from the **Data Lineage API** (`datalineage.googleapis.com`) graph shown in the Console **Lineage** tab.

To surface dbt execution processes directly in the **Lineage** tab alongside BigQuery's native SQL lineage, `run_demo.sh` uses **`openlineage-dbt` (`dbt-ol build`)** configured with the OpenLineage HTTP transport targeting:
```text
https://datalineage.googleapis.com/v1/projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}:processOpenLineageRunEvent
```
- Sets `OPENLINEAGE_NAMESPACE` (default: `${DBT_DATASET_PREFIX}_dbt`) and sends `X-Goog-User-Project: ${GCP_PROJECT_ID}` + OAuth bearer auth.
- Registers per-model and per-test OpenLineage `Process` and `Run` records (with `dbt` adapter version and BigQuery job metadata) in `datalineage.googleapis.com`.
- Pass `--skip-openlineage` to `./run_demo.sh` to fall back to plain `dbt build`.

### 5. Running the Metadata Ingestion Job

`run_demo.sh` invokes the GA command with a timestamped job ID:

```bash
gcloud dataplex dbt metadata-jobs create "dbt-demo-$(date -u +%Y%m%d-%H%M%S)" \
    --project="${GCP_PROJECT_ID}" \
    --location="${GCP_REGION}" \
    --artifacts-path="dbt/target" \
    --entry-group="${DATAPLEX_ENTRY_GROUP}" \
    --storage-uri="gs://${STAGING_BUCKET}/dbt-imports/"
```

#### Key CLI Flags:
- `--artifacts-path`: Local directory or GCS prefix containing the dbt artifacts (defaults to `.` or `target/`).
- `--entry-group`: Dedicated Knowledge Catalog Entry Group for this dbt project.
- `--storage-uri`: GCS folder prefix where `dbt_metadata.jsonl` is staged before ingestion.
- `--aspects-only`: Routine incremental sync updating observed run aspects without creating/deleting entries or entry links.
- `--validate-only`: Builds/uploads the JSONL and validates the job schema without ingesting.
- `--include-entry-links` (default: enabled): Emits `reference` links (DAG dependencies, tests, metrics, semantic models, project macros, and `@bigquery` physical tables) and `schema-join` links (from dbt `relationships` tests).

---

## <a id="repository-structure"></a>📁 Repository Structure

```
.
├── .env.example                       # Template configuration for project, region, entry group, & optional SA impersonation
├── .env                               # Local active environment configuration (gitignored)
├── .gitignore                         # Standard ignore rules
├── pyproject.toml                     # uv Python project configuration (dbt-bigquery >= 1.11.0)
├── uv.lock                            # Locked Python dependencies (generated locally, gitignored)
├── run_demo.sh                        # End-to-end orchestrator (--skip-infra, --aspects-only, --validate-only, --skip-openlineage, --simulate-dq-failure)
├── cleanup.sh                         # Automated resource destruction script
├── README.md                          # Complete demo guide & documentation
│
├── terraform/                         # Infrastructure as Code
│   ├── main.tf                        # APIs, BQ datasets, Entry Group, Service Identity, Runner SA, hardened GCS bucket
│   ├── variables.tf                   # Configurable project, region, dataset prefix, entry group, runner impersonators
│   └── outputs.tf                     # Provisioned resource IDs and runner SA email
│
├── scripts/                           # Synthetic data generation
│   └── generate_synthetic_data.py     # Faker script populating relational raw BQ tables with _ingested_at & job labels
│
└── dbt/                               # dbt Core + MetricFlow project
    ├── dbt_project.yml                # Project config with +persist_docs for models, seeds, & snapshots
    ├── profiles.yml                   # BigQuery OAuth profile with optional SA impersonation & job attribution labels
    ├── macros/
    │   ├── generate_schema_name.sql   # Custom schema routing macro
    │   ├── business_metrics.sql       # Shared margin & customer tier SQL macros
    │   └── macros.yml                 # Macro documentation & argument metadata
    ├── seeds/
    │   ├── country_regions.csv        # Country-to-sales-region & currency reference lookup
    │   └── seeds.yml                  # Seed schema, group, & data quality tests
    ├── snapshots/
    │   ├── snp_products.sql           # SCD Type-2 product catalog snapshot
    │   └── snapshots.yml              # Snapshot schema & group metadata
    ├── tests/
    │   └── assert_non_negative_net_revenue.sql # Singular test (+ simulate_dq_failure toggle)
    └── models/
        ├── groups.yml                 # Domain group definitions & owner contacts (finance, marketing, operations)
        ├── sources.yml                # Raw table declarations with _ingested_at freshness SLAs & tests
        ├── staging/                   # Protected staging views with column pruning & relationships tests
        │   ├── stg_customers.sql, stg_products.sql, stg_orders.sql, stg_order_items.sql, stg_payments.sql
        │   └── staging.yml
        └── marts/                     # Production analytics marts, MetricFlow, & exposures
            ├── semantic_models.yml    # MetricFlow semantic models, metrics, & saved query
            ├── exposures.yml          # Downstream BI dashboard & Vertex AI ML pipeline exposures
            ├── finance/               # fct_orders (incremental, partitioned, contract, unit test), fct_daily_revenue, time_spine_daily
            ├── marketing/             # dim_customers (contract, unit test), fct_customer_lifetime_value
            └── operations/            # dim_products, fct_product_performance
```

---

## <a id="prerequisites"></a>🛠️ Prerequisites

1. **Google Cloud SDK (`gcloud >= 586.0.0`)**:
   ```bash
   gcloud --version
   ```
2. **Terraform** ($\ge$ 1.5.0):
   ```bash
   terraform -version
   ```
3. **uv**:
   ```bash
   uv --version
   ```
4. **Google Cloud Authentication**:
   ```bash
   gcloud auth login
   gcloud auth application-default login
   ```

---

## <a id="running-the-demo"></a>🚀 Running the Demo

### 1. Configure Environment Variables
```bash
cp .env.example .env
```

Edit `.env`:
```ini
GCP_PROJECT_ID="your-gcp-project-id"
GCP_REGION="us-central1"
DBT_DATASET_PREFIX="ecommerce"
DATAPLEX_ENTRY_GROUP="dbt-metadata-ingestion"
```

### 2. Full End-to-End Execution
```bash
./run_demo.sh
```

### 3. Routine Incremental Re-runs (`--skip-infra --aspects-only`)
After initial setup, run incremental `MERGE` updates and `--aspects-only` Knowledge Catalog refreshes:
```bash
./run_demo.sh --skip-infra --aspects-only
```

### 4. Simulated DQ Failure Verdict Test
Verify that failing test verdicts are preserved and imported into Knowledge Catalog:
```bash
./run_demo.sh --skip-infra --simulate-dq-failure
```

---

## <a id="exploring-lineage"></a>🔍 Exploring Data Lineage in BigQuery Studio

1. Open the [Google Cloud BigQuery Studio Console](https://console.cloud.google.com/bigquery).
2. Expand dataset **`ecommerce_marts`** and click **`fct_daily_revenue`** or **`dim_customers`**.
3. Open the **Lineage** tab to trace cross-mart, seed, staging, and raw table dependencies.

---

## <a id="exploring-metadata"></a>📚 Exploring Imported dbt Metadata in Knowledge Catalog

### Console UI
1. Open the [Knowledge Catalog Search Page](https://console.cloud.google.com/dataplex/dp-search).
2. Enter `system=DBT` in the search bar, **or** enable **Try natural language search** and filter via **Filters** $\rightarrow$ **Systems** $\rightarrow$ **Imported Context** $\rightarrow$ **Managed Connectors** $\rightarrow$ **dbt**. *(Note: the Imported Context filter appears only in Natural Language Search mode).*
3. Inspect any model (`fct_orders`), semantic model (`orders_semantic`), metric (`net_revenue`), saved query (`regional_revenue_by_tier`), snapshot (`snp_products`), seed (`country_regions`), group (`finance`), or exposure (`executive_revenue_dashboard`).

### CLI & REST Verification
```bash
# Search all imported dbt models
gcloud dataplex entries search 'system=DBT AND type=dbt-model' --project="${GCP_PROJECT_ID}"

# Lookup full aspects on fct_orders
gcloud dataplex entries lookup model_ecommerce_analytics_fct_orders \
    --project="${GCP_PROJECT_ID}" \
    --location="${GCP_REGION}" \
    --entry-group="${DATAPLEX_ENTRY_GROUP}" \
    --view=FULL

# Lookup EntryLinks (e.g., dbt model -> physical @bigquery table)
curl -H "Authorization: Bearer $(gcloud auth print-access-token)" \
    "https://dataplex.googleapis.com/v1/projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}:lookupEntryLinks?entry=projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}/entryGroups/${DATAPLEX_ENTRY_GROUP}/entries/model_ecommerce_analytics_fct_orders&entryMode=SOURCE"

# Retrieve LLM-ready semantic context via lookupContext
curl -X POST \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" \
    -H "Content-Type: application/json" \
    "https://dataplex.googleapis.com/v1/projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}:lookupContext" \
    -d "{\"resources\": [\"projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}/entryGroups/${DATAPLEX_ENTRY_GROUP}/entries/model_ecommerce_analytics_fct_orders\"]}"
```

---

## <a id="cleanup"></a>🧹 Teardown & Cleanup

```bash
./cleanup.sh
```
*(Or `./run_demo.sh --destroy`)*

---

## <a id="contributing"></a>🤝 Contributing

1. Open an issue in the [GitHub Issue Tracker](https://github.com/nwipfli/dbt-bigquery-demo/issues).
2. Fork, create a feature branch, follow dbt & SQL formatting conventions, and open a Pull Request.

---

## <a id="license"></a>📄 License

Licensed under the **Apache License, Version 2.0** ([LICENSE](LICENSE)).

---

## <a id="author"></a>👤 Author & Acknowledgments

- **Author**: Nicolas Wipfli ([@nwipfli](https://github.com/nwipfli))
- **Documentation References**:
  - [Google Cloud Knowledge Catalog dbt Metadata Transfer](https://docs.cloud.google.com/knowledge-catalog/docs/dbt-transfer)
  - [Google Cloud Data Lineage Overview](https://docs.cloud.google.com/knowledge-catalog/docs/about-data-lineage)
  - [dbt-bigquery Documentation](https://docs.getdbt.com/reference/warehouse-setups/bigquery-setup)
