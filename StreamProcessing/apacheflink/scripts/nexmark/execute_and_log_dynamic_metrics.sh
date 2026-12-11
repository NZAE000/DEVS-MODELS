#!/bin/bash

APP_NAME="$1"
NUM_MACHINES="$2"
NUM_CORES="$3"
TASKSLOTS="$4"
PARALLELISM="$5"
EVENTS="$6"
TPS="$7"

if [ $# -ne 7 ]; then
    echo "Use: bash execute_and_log_dynamic_metrics.sh <app> <n_machines> <cores> <taskslots> <parallelism> <events> <tps>"
    exit 1
fi

## Get absolute path and locate.
DIR_BASE="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
cd "$DIR_BASE" || exit 1

COMMON_DIR="$DIR_BASE/../common"

THROUGHPUT_PATH="$DIR_BASE/../../../metrics/nexmark/throughput/real/dynamic"
UTILIZATION_PATH="$DIR_BASE/../../../metrics/nexmark/utilization/real/dynamic"
CPU_UTIL_PATH="$DIR_BASE/../../../metrics/nexmark/cpu_util/real/dynamic"

mkdir -p "$THROUGHPUT_PATH"
mkdir -p "$UTILIZATION_PATH"
mkdir -p "$CPU_UTIL_PATH"

THROUGHPUT_OUTFILE="$THROUGHPUT_PATH/dynamic-throughput-real-${APP_NAME}-${NUM_MACHINES}-${NUM_CORES}-${PARALLELISM}.txt"
UTILIZATION_OUTFILE="$UTILIZATION_PATH/dynamic-utilization-real-${APP_NAME}-${NUM_MACHINES}-${NUM_CORES}-${PARALLELISM}.txt"
CPU_UTIL_OUTFILE="$CPU_UTIL_PATH/dynamic-cpu-real-${APP_NAME}-${NUM_MACHINES}-${NUM_CORES}-${PARALLELISM}.txt"
CPU_LOG="/tmp/cpu_${APP_NAME}_${TASKSLOTS}_${PARALLELISM}_${EVENTS}_${TPS}.log"

########################################################
# Init files
########################################################
echo -n "${TPS}:" > "$THROUGHPUT_OUTFILE"
echo -n "${TPS}:" > "$CPU_UTIL_OUTFILE"
echo "${TPS}" > "$UTILIZATION_OUTFILE"

########################################################
# Structures in memory
########################################################
declare -a THROUGHPUT_LIST
declare -a CPU_UTIL_LIST
declare -A UTILIZATION_MAP
declare -A ACCUM_BUSY_MAP
CURRENT_REQS=-1

# ========================================================
# Get aggregated live metric
#
# Returns:
#   numeric value
#   NA if metric cannot be obtained after retries
# ========================================================
get_metric_value() {
    local opername="$1"
    local metric="$2"
    local aggregation="$3"
    local output=""
    local value=""
    local column=""
    local attempt
    local -r max_attempts=1
    local -r retry_sleep=0.2

    case "$aggregation" in
        sum) column=2 ;;
        avg) column=3 ;;
        min) column=4 ;;
        max) column=5 ;;
        *)
            echo "[ERROR] Invalid metric aggregation: $aggregation" >&2
            echo "NA"
            return 0
            ;;
    esac

    for ((attempt=1; attempt<=max_attempts; attempt++)); do
        output="$(
            JOB_ID_OVERRIDE="$JOB_ID" \
            RAW_OUTPUT=true \
            bash "$COMMON_DIR/get_subtask_metrics_acc.sh" \
                "$opername" "$metric" "$aggregation" \
                2>/dev/null || printf '[]'
        )"

        value="$(
            jq -r \
                --arg metric "$metric" \
                --arg aggregation "$aggregation" '
                    [
                        .[]
                        | select(.id == $metric)
                        | .[$aggregation]
                    ][0] // empty
                ' <<< "$output" \
            2>/dev/null || true
        )"

        if [[ -n "$value" && "$value" != "null" ]]; then
            printf '%s\n' "$value"
            return 0
        fi

        #echo \
        #    "[DEBUG] Metric $metric_name for $subtask_name unavailable " \
        #    "(attempt $attempt/$max_attempts): $output" \
        #    >&2

        sleep "$retry_sleep"
    done

    echo "[WARNING] Metric '$metric' unavailable for '$opername' after $max_attempts attempts." >&2
    echo "NA"
}

# ========================================================
# Normalize operator names exactly as the common scripts
# ========================================================
normalize() {
    echo "$1" |
        tr -d '_[]: ' |
        tr '[:upper:]' '[:lower:]'
}

########################################################
# Config
########################################################
bash $COMMON_DIR/update_flink_cfg.sh "$TASKSLOTS" "$PARALLELISM"
bash $DIR_BASE/update_nexmark_cfg.sh "$EVENTS" "$TPS"

########################################################
# Reset cluster
########################################################
bash $DIR_BASE/shutdown_and_stop.sh
bash $DIR_BASE/start_and_setup.sh

########################################################
# execute query in background
########################################################
bash $DIR_BASE/run-query.sh "$APP_NAME" &
QUERY_PID=$!

########################################################
# Wait job creation
########################################################
JOB_ID=""
while true
do
    JOB_ID=$(bash $COMMON_DIR/get_job_id.sh)
    if [[ "$JOB_ID" != "" && "$JOB_ID" != "null" ]]; then
        break
    fi
    sleep 1
done

########################################################
# Wait RUNNING state
########################################################
while true
do
    STATE=$(bash $COMMON_DIR/get_query.sh $(bash $COMMON_DIR/get_job_id.sh) | jq -r '.state')
    echo "State: $STATE"
    if [[ "$STATE" == "RUNNING" ]]; then
        break
    fi
done

sleep 1

########################################################
# Get operator names
########################################################
mapfile -t OPERATORS < <(
    bash "$COMMON_DIR/get_query.sh" "$JOB_ID" |
    jq -r '.vertices[].name' |
    while IFS= read -r opname; do
        normalize "$opname"
    done |
    awk '!seen[$0]++'
)
for op in "${OPERATORS[@]}"
do
    UTILIZATION_MAP["$op"]=""
    ACCUM_BUSY_MAP["$op"]=""
done

########################################################
# Main loop
########################################################
current_req=0
while true
do
    #start=$(date +%s.%N) # Begin time point

    STATE=$(bash $COMMON_DIR/get_query.sh "$JOB_ID" | jq -r '.state')
    if [[ "$STATE" == "FINISHED" ]]; then
        break
    fi

    ####################################################
    # Accumulated time
    ####################################################
    ACCUM_TIME_MS=$(bash $COMMON_DIR/get_query.sh "$JOB_ID" | jq -r '.duration')
    ACCUM_TIME=$(echo "scale=6; $ACCUM_TIME_MS / 1000.0" | bc -l)

    ####################################################
    # Total requirements
    ####################################################
    total_req=$(get_metric_value "sourcedatagen" "numRecordsOut" "sum")
    total_req=$(awk -v x="$total_req" 'BEGIN { printf "%.0f", x + 0 }')

    ####################################################
    # Throughput: calculate if reqs change
    ####################################################
    if [[ "$CURRENT_REQS" != "$total_req" ]]; then
        CURRENT_REQS=$total_req #Update
        THROUGHPUT=$(echo "scale=6; $total_req / $ACCUM_TIME" | bc -l)
        THROUGHPUT_LIST+=("${ACCUM_TIME},${THROUGHPUT}")
    fi

    ####################################################
    # Calculate operator Utilization
    ####################################################
    for opername in "${OPERATORS[@]}"
    do
        BUSY_TIME_MS=$(get_metric_value "$opername" "exactAccumulateBusyTimeMs" "avg")
        BUSY_TIME=$(echo "$BUSY_TIME_MS / 1000.0" | bc -l)
        UTILIZATION=$(echo "scale=8; $BUSY_TIME / $ACCUM_TIME" | bc -l)

        UTILIZATION_MAP["$opername"]+="${UTILIZATION} "
    done

    ####################################################
    # CPU Utilization
    ####################################################
    mpstat -P ALL > "$CPU_LOG"
    cpu_sum=0
    cpu_count=0

    while read -r line
    do
        cpu=$(echo "$line" | awk '{print $2}')
        if [[ "$cpu" =~ ^[0-9]+$ ]]; then

            idle=$(echo "$line" | awk '{print $NF}')
            util=$(echo "100 - $idle" | bc -l)
            cpu_sum=$(echo "$cpu_sum + $util" | bc -l)
            cpu_count=$((cpu_count + 1))
        fi

    done < "$CPU_LOG"

    CPU_UTIL=$(echo "scale=6; $cpu_sum / $cpu_count" | bc -l)
    CPU_UTIL_LIST+=("${ACCUM_TIME},${CPU_UTIL}")
    ####################################################
done

rm "$CPU_LOG"

########################################################
# Wait for the process to finish
########################################################
wait $QUERY_PID

########################################################
# Write throughput
########################################################
printf "%s " "${THROUGHPUT_LIST[@]}" >> "$THROUGHPUT_OUTFILE"
echo "" >> "$THROUGHPUT_OUTFILE"

########################################################
# Write utilizacions
########################################################
for op in "${OPERATORS[@]}"
do
    echo "${op}:[${UTILIZATION_MAP[$op]}]" >> "$UTILIZATION_OUTFILE"
done

########################################################
# Write CPU
########################################################
#printf "%s " "${CPU_UTIL_LIST[@]}" >> "$CPU_UTIL_OUTFILE"
#echo "" >> "$CPU_UTIL_OUTFILE"

echo "Dynamic metrics successfully. Written to:"
echo "'$THROUGHPUT_OUTFILE'"
echo "'$UTILIZATION_OUTFILE'"
echo "'$CPU_UTIL_OUTFILE'"
