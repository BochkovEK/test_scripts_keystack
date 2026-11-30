
#!/bin/bash

# ============================================================
# CONFIGURATION
# ============================================================

# Количество последовательных успешных циклов
SUCCESSFUL_CYCLES="${SUCCESSFUL_CYCLES:-10}"

# Интервал между циклами
CHECK_INTERVAL=5

# Обязательные переменные
if [ -z "${stand_name:-}" ]; then
    echo "ERROR: stand_name is not set"
    echo "Set it using: export stand_name=ebochkov-installer-v2"
    exit 1
fi

if [ -z "${GITLAB_TOKEN:-}" ]; then
    echo "ERROR: GITLAB_TOKEN is not set"
    echo "Set it using: export GITLAB_TOKEN=your_token"
    exit 1
fi

# Проверка количества успешных циклов
if ! [[ "$SUCCESSFUL_CYCLES" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: SUCCESSFUL_CYCLES must be a positive integer"
    exit 1
fi

# Необязательные переменные
domain="${domain:-vm.lab.itkey.com}"
vault_address="${vault_address:-vault.${stand_name}.${domain}}"

# Адреса сервисов
gitlab_url="https://gitlab.${stand_name}.${domain}"
netbox_url="https://netbox.${stand_name}.${domain}"
nexus_url="https://nexus.${stand_name}.${domain}"
grafana_url="https://grafana.${stand_name}.${domain}"
vault_url="https://${vault_address}/v1/sys/health"

# GitLab Repository API
gitlab_repo_url="${gitlab_url}/api/v4/projects/8/repository/branches?per_page=10"

# ============================================================
# LOGGING
# ============================================================

RUN_TS=$(date -u +%Y%m%dT%H%M%SZ)
LOG_FILE="/tmp/lcm-monitor-${RUN_TS}-$$.log"

exec > >(tee -a "$LOG_FILE") 2>&1

echo "===== LCM MONITOR STARTED ====="
echo "START: $(date -u)"
echo "LOG: $LOG_FILE"
echo "REQUIRED SUCCESSFUL CYCLES: $SUCCESSFUL_CYCLES"

# ============================================================
# MONITORING STATE
# ============================================================

OK_STREAK=0

# ============================================================
# MAIN MONITORING
# ============================================================

while true; do
    echo
    echo "===== $(date -u) ====="

    SERVICES_FAILED=0

    # --------------------------------------------------------
    # 1. HTTP CHECKS
    # --------------------------------------------------------

    for svc in \
        "gitlab-login|${gitlab_url}/users/sign_in|200" \
        "gitlab-root|${gitlab_url}/|302" \
        "netbox|${netbox_url}/login/|200" \
        "nexus|${nexus_url}/service/rest/v1/status|200" \
        "grafana|${grafana_url}/|302" \
        "vault|${vault_url}|200"; do

        NAME="${svc%%|*}"
        REST="${svc#*|}"
        URL="${REST%%|*}"
        EXPECT="${REST##*|}"

        HTTP=$(curl -sk --max-time 5 \
            -o /dev/null -w '%{http_code}' "$URL")

        if [ "$HTTP" = "$EXPECT" ]; then
            printf '[%-14s] (%-3s) OK\n' "$NAME" "$HTTP"
        else
            printf '[%-14s] (%-3s) NOT READY (expected %s)\n' \
                "$NAME" "$HTTP" "$EXPECT"
            SERVICES_FAILED=$((SERVICES_FAILED + 1))
        fi
    done

    # --------------------------------------------------------
    # 2. GITLAB REPOSITORY
    # REST API: чтение списка веток через PAT
    # --------------------------------------------------------

    echo
    echo "===== GITLAB REPOSITORY ====="

    REPO_HTTP=$(curl -sk --max-time 10 \
        -o /dev/null -w '%{http_code}' \
        -H "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
        "$gitlab_repo_url")

    if [ "$REPO_HTTP" = "200" ]; then
        printf '[%-14s] (%-3s) OK\n' "gitlab-repo" "$REPO_HTTP"
    else
        printf '[%-14s] (%-3s) NOT READY (expected 200)\n' \
            "gitlab-repo" "$REPO_HTTP"
        SERVICES_FAILED=$((SERVICES_FAILED + 1))
    fi

    # --------------------------------------------------------
    # 3. SUCCESSFUL CYCLES
    # --------------------------------------------------------

    if [ "$SERVICES_FAILED" -eq 0 ]; then
        OK_STREAK=$((OK_STREAK + 1))
    else
        OK_STREAK=0
    fi

    echo
    echo "FAILED CHECKS: $SERVICES_FAILED"
    echo "SUCCESSFUL CYCLES: $OK_STREAK/$SUCCESSFUL_CYCLES"

    # --------------------------------------------------------
    # 4. FUNCTIONAL RECOVERY
    # --------------------------------------------------------

    if [ "$OK_STREAK" -ge "$SUCCESSFUL_CYCLES" ]; then
        echo
        echo "===== ALL SERVICES AVAILABLE ====="
        echo "SUCCESSFUL CYCLES: $OK_STREAK"
        echo "TIME: $(date -u)"
        echo "===== MONITORING COMPLETED ====="
        exit 0
    fi

    sleep "$CHECK_INTERVAL"
done
