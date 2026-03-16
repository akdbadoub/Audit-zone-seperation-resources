#!/bin/bash

# Zone Separation Audit Script
# Checks for High Availability / Zone Separation configuration across multiple GCP services.

OUTPUT_FILE="zone_separation_report.csv"
# Header
echo "Project,ResourceType,ResourceName,Location,ZoneSeparationStatus,Details" > "$OUTPUT_FILE"

# Helper function to append to report
report() {
    local project="$1"
    local type="$2"
    local name="$3"
    local loc="$4"
    local status="$5"
    local details="$6"
    echo "$project,$type,$name,$loc,$status,$details" >> "$OUTPUT_FILE"
}

# Helper to check API enablement
is_api_enabled() {
    local project="$1"
    local api="$2"
    gcloud services list --project="$project" --enabled --filter="config.name:$api" --format="value(config.name)" 2>/dev/null | grep -q "$api"
}

check_project() {
    local PROJECT_ID="$1"
    echo "Processing Project: $PROJECT_ID"

    # --- Cloud SQL ---
    echo "  Checking Cloud SQL..."
    if is_api_enabled "$PROJECT_ID" "sqladmin.googleapis.com"; then
        gcloud sql instances list --project="$PROJECT_ID" --format="csv[no-heading](name,region,settings.availabilityType)" 2>/dev/null | while IFS=, read -r NAME REGION AVAILABILITY; do
            if [[ "$AVAILABILITY" == "REGIONAL" ]]; then STATUS="Yes"; else STATUS="No"; fi
            report "$PROJECT_ID" "CloudSQL" "$NAME" "$REGION" "$STATUS" "AvailabilityType: $AVAILABILITY"
        done
    fi

    # --- GKE Clusters ---
    echo "  Checking GKE Clusters..."
    if is_api_enabled "$PROJECT_ID" "container.googleapis.com"; then
        gcloud container clusters list --project="$PROJECT_ID" --format="csv[no-heading](name,location)" 2>/dev/null | while IFS=, read -r NAME LOCATION; do
            if [[ "$LOCATION" =~ [a-z]+-[a-z]+[0-9]+$ ]]; then STATUS="Yes"; else STATUS="No"; fi
            report "$PROJECT_ID" "GKE Cluster" "$NAME" "$LOCATION" "$STATUS" "Location: $LOCATION"
        done
    fi

    # --- Compute Instances (VMs) ---
    echo "  Checking Compute Instances..."
    if is_api_enabled "$PROJECT_ID" "compute.googleapis.com"; then
        gcloud compute instances list --project="$PROJECT_ID" --format="csv[no-heading](name,zone)" 2>/dev/null | while IFS=, read -r NAME ZONE; do
            report "$PROJECT_ID" "Compute Instance" "$NAME" "$ZONE" "No" "Single VM in $ZONE"
        done

        # --- Compute Disks ---
        echo "  Checking Compute Disks..."
        gcloud compute disks list --project="$PROJECT_ID" --format="csv[no-heading](name,zone,replicaZones)" 2>/dev/null | while IFS=, read -r NAME ZONE REPLICA_ZONES; do
            if [[ -n "$REPLICA_ZONES" && "$REPLICA_ZONES" != ";" ]]; then
                # shellcheck disable=SC2001
                CLEAN_ZONES=$(echo "$REPLICA_ZONES" | sed 's/;/ /g')
                report "$PROJECT_ID" "Compute Disk" "$NAME" "$CLEAN_ZONES" "Yes" "Replicated"
            else
                report "$PROJECT_ID" "Compute Disk" "$NAME" "$ZONE" "No" "Zonal Disk"
            fi
        done
        
        # --- Cloud Interconnect ---
        echo "  Checking Cloud Interconnect..."
        # Interconnects are physical and regional/zonal. Attachments are what we usually check for redundancy.
        # Checking VLAN Attachments (InterconnectAttachments)
        gcloud compute interconnects attachments list --project="$PROJECT_ID" --format="csv[no-heading](name,region,edgeAvailabilityDomain)" 2>/dev/null | while IFS=, read -r NAME REGION EAD; do
             # Availability domain usually looks like AVAILABILITY_DOMAIN_1 or 2. 
             # Redundancy comes from having multiple attachments. Individual attachment is not fully HA on its own if the router fails?
             # For this script, we report existence.
             report "$PROJECT_ID" "Interconnect Attachment" "$NAME" "$REGION" "CheckManually" "Edge Domain: $EAD"
        done
    fi

    # --- Cloud Run Services ---
    echo "  Checking Cloud Run Services..."
    if is_api_enabled "$PROJECT_ID" "run.googleapis.com"; then
        gcloud run services list --project="$PROJECT_ID" --format="csv[no-heading](metadata.name,status.address.url)" --platform managed 2>/dev/null | while IFS=, read -r NAME URL; do
            report "$PROJECT_ID" "Cloud Run Service" "$NAME" "Regional" "Yes" "Serverless (Regional)"
        done
    fi

    # --- Redis Instances ---
    echo "  Checking Redis Instances..."
    if is_api_enabled "$PROJECT_ID" "redis.googleapis.com"; then
        gcloud redis instances list --project="$PROJECT_ID" --region=- --format="csv[no-heading](name,locationId,tier)" 2>/dev/null | while IFS=, read -r NAME LOCATION TIER; do
            if [[ "$TIER" == "STANDARD_HA" ]]; then STATUS="Yes"; else STATUS="No"; fi
            report "$PROJECT_ID" "Redis Instance" "$NAME" "$LOCATION" "$STATUS" "Tier: $TIER"
        done
    fi

    # --- AlloyDB ---
    echo "  Checking AlloyDB..."
    if is_api_enabled "$PROJECT_ID" "alloydb.googleapis.com"; then
         # AlloyDB Clusters
         gcloud alloydb clusters list --project="$PROJECT_ID" --region=- --format="csv[no-heading](name,location)" 2>/dev/null | while IFS=, read -r NAME LOCATION; do
             # Checking Instances count for this cluster could verify HA, but generally AlloyDB structure implies regional storage.
             # Compute redundancy depends on instance count.
             INST_COUNT=$(gcloud alloydb instances list --cluster="$NAME" --region="$LOCATION" --project="$PROJECT_ID" --format="value(name)" 2>/dev/null | wc -l)
             if [[ "$INST_COUNT" -gt 1 ]]; then STATUS="Yes"; else STATUS="No"; fi
             report "$PROJECT_ID" "AlloyDB Cluster" "$NAME" "$LOCATION" "$STATUS" "Instances: $INST_COUNT"
         done
    fi

    # --- Apigee ---
    echo "  Checking Apigee..."
    if is_api_enabled "$PROJECT_ID" "apigee.googleapis.com"; then
        gcloud apigee organizations list --project="$PROJECT_ID" --format="value(name)" 2>/dev/null | while read -r ORG; do
             report "$PROJECT_ID" "Apigee Org" "$ORG" "Global/Regional" "CheckManually" "Apigee Enabled"
        done
    fi

    # --- Artifact Registry ---
    echo "  Checking Artifact Registry..."
    if is_api_enabled "$PROJECT_ID" "artifactregistry.googleapis.com"; then
        gcloud artifacts repositories list --project="$PROJECT_ID" --format="csv[no-heading](name,location)" 2>/dev/null | while IFS=, read -r NAME LOCATION; do
            # Locations like 'us-central1' (Region) or 'us' (Multi-region) are "Zone Separated" or better.
            report "$PROJECT_ID" "Artifact Registry" "$NAME" "$LOCATION" "Yes" "Region/Multi-Region"
        done
    fi

    # --- BigQuery ---
    echo "  Checking BigQuery..."
    if is_api_enabled "$PROJECT_ID" "bigquery.googleapis.com"; then
        gcloud bigquery datasets list --project="$PROJECT_ID" --format="csv[no-heading](datasetReference.datasetId,location)" 2>/dev/null | while IFS=, read -r NAME LOCATION; do
            report "$PROJECT_ID" "BigQuery Dataset" "$NAME" "$LOCATION" "Yes" "Region/Multi-Region"
        done
    fi

    # --- Bigtable ---
    echo "  Checking Bigtable..."
    if is_api_enabled "$PROJECT_ID" "bigtable.googleapis.com"; then
        gcloud bigtable instances list --project="$PROJECT_ID" --format="csv[no-heading](name,state)" 2>/dev/null | while IFS=, read -r NAME STATE; do
            # Check cluster count
            CLUSTER_COUNT=$(gcloud bigtable clusters list --instances="$NAME" --project="$PROJECT_ID" --format="value(name)" 2>/dev/null | wc -l)
            if [[ "$CLUSTER_COUNT" -gt 1 ]]; then STATUS="Yes"; else STATUS="No"; fi
            report "$PROJECT_ID" "Bigtable Instance" "$NAME" "-" "$STATUS" "Clusters: $CLUSTER_COUNT"
        done
    fi

    # --- Cloud Composer ---
    echo "  Checking Cloud Composer..."
    if is_api_enabled "$PROJECT_ID" "composer.googleapis.com"; then
        gcloud composer environments list --project="$PROJECT_ID" --format="csv[no-heading](name,config.nodeConfig.location)" 2>/dev/null | while IFS=, read -r NAME LOCATION; do
             # Composer 2 is roughly regional.
             report "$PROJECT_ID" "Composer Env" "$NAME" "$LOCATION" "Yes" "Standard HA (Composer)"
        done
    fi

    # --- Cloud Data Fusion ---
    echo "  Checking Cloud Data Fusion..."
    if is_api_enabled "$PROJECT_ID" "datafusion.googleapis.com"; then
        gcloud data-fusion instances list --project="$PROJECT_ID" --format="csv[no-heading](name,zone,type)" 2>/dev/null | while IFS=, read -r NAME ZONE TYPE; do
             if [[ "$TYPE" == "ENTERPRISE" ]]; then STATUS="Yes"; else STATUS="No"; fi
             report "$PROJECT_ID" "Data Fusion" "$NAME" "$ZONE" "$STATUS" "Type: $TYPE"
        done
    fi

    # --- Cloud Functions (2nd gen) ---
    echo "  Checking Cloud Functions (2nd gen)..."
    if is_api_enabled "$PROJECT_ID" "cloudfunctions.googleapis.com"; then
         gcloud functions list --project="$PROJECT_ID" --filter="generation=2" --format="csv[no-heading](name,region)" 2>/dev/null | while IFS=, read -r NAME REGION; do
             report "$PROJECT_ID" "Cloud Function v2" "$NAME" "$REGION" "Yes" "Regional"
         done
    fi

    # --- Cloud Storage ---
    echo "  Checking Cloud Storage..."
    # Storage API is usually enabled
    gcloud alpha storage buckets list --project="$PROJECT_ID" --format="csv[no-heading](name,locationType,location)" 2>/dev/null | while IFS=, read -r NAME TYPE LOC; do
         # TYPE is usually REGION, DUAL_REGION, MULTI_REGION. All imply zone separation.
         report "$PROJECT_ID" "GCS Bucket" "$NAME" "$LOC" "Yes" "Type: $TYPE"
    done

    # --- Dataflow ---
    echo "  Checking Dataflow..."
    if is_api_enabled "$PROJECT_ID" "dataflow.googleapis.com"; then
         # Listing ACTIVE jobs
         gcloud dataflow jobs list --project="$PROJECT_ID" --status=active --format="csv[no-heading](name,type,location)" 2>/dev/null | while IFS=, read -r NAME TYPE LOCATION; do
             if [[ "$TYPE" == "JOB_TYPE_STREAMING" ]]; then 
                 STATUS="Yes" # Streaming jobs are generally redundant if autoscaling enabled
                 DETAILS="Streaming"
             else 
                 STATUS="No" # Batch is transient/zonal usually
                 DETAILS="Batch"
             fi
             report "$PROJECT_ID" "Dataflow Job" "$NAME" "$LOCATION" "$STATUS" "$DETAILS"
         done
    fi

    # --- Eventarc ---
    echo "  Checking Eventarc..."
    if is_api_enabled "$PROJECT_ID" "eventarc.googleapis.com"; then
         gcloud eventarc triggers list --project="$PROJECT_ID" --format="csv[no-heading](name,location)" 2>/dev/null | while IFS=, read -r NAME LOCATION; do
             report "$PROJECT_ID" "Eventarc Trigger" "$NAME" "$LOCATION" "Yes" "Regional"
         done
    fi

    # --- Filestore ---
    echo "  Checking Filestore..."
    if is_api_enabled "$PROJECT_ID" "file.googleapis.com"; then
         gcloud filestore instances list --project="$PROJECT_ID" --format="csv[no-heading](name,location,tier)" 2>/dev/null | while IFS=, read -r NAME LOCATION TIER; do
             if [[ "$TIER" == "ENTERPRISE" ]]; then STATUS="Yes"; else STATUS="No"; fi
             report "$PROJECT_ID" "Filestore" "$NAME" "$LOCATION" "$STATUS" "Tier: $TIER"
         done
    fi

    # --- Pub/Sub ---
    echo "  Checking Pub/Sub..."
    if is_api_enabled "$PROJECT_ID" "pubsub.googleapis.com"; then
         # Topics are global/regional. Check subscriptions?
         # Just listing topics to confirm usage.
         gcloud pubsub topics list --project="$PROJECT_ID" --format="value(name)" --limit=20 2>/dev/null | while read -r NAME; do
             report "$PROJECT_ID" "Pub/Sub Topic" "$NAME" "Global/Regional" "Yes" "Built-in HA"
         done
    fi
}

echo "Starting Audit..."
PROJECTS=$(gcloud projects list --format="value(projectId)")

for PROJECT in $PROJECTS; do
    check_project "$PROJECT"
done

echo "Audit complete. Report generated at $OUTPUT_FILE"


