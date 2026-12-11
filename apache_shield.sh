#!/usr/bin/env bash

set -euo pipefail

# ============================================================
# Apache Emergency Shield
# ============================================================

ACAO="${1:-}"
ROTA="${2:-}"
NAMESPACE="${3:-$(oc project -q)}"

REPLICAS="${REPLICAS_APACHE_SHIELD:-2}"
TIMEOUT="${TIMEOUT_APACHE_SHIELD:-180s}"

ANNOTATION="emergency-shield/original-backend"
LABEL="emergency-shield"

# ============================================================
# Funcoes auxiliares
# ============================================================

info() {
    printf '\033[1;34m[INFO]\033[0m %s\n' "$*"
}

ok() {
    printf '\033[1;32m[OK]\033[0m %s\n' "$*"
}

erro() {
    printf '\033[1;31m[ERRO]\033[0m %s\n' "$*" >&2
    exit 1
}

uso() {
    echo "Uso:"
    echo "  $0 ativar    <rota> [namespace]"
    echo "  $0 desativar <rota> [namespace]"
    echo "  $0 status    <rota> [namespace]"
    exit 1
}

k() {
    oc -n "$NAMESPACE" "$@"
}

command -v oc >/dev/null || erro "oc nao encontrado"
command -v jq >/dev/null || erro "jq nao encontrado"

[[ -n "$ACAO" && -n "$ROTA" ]] || uso

# Nome deterministico, limitado ao tamanho de um Service.
HASH=$(printf '%s' "$ROTA" | cksum | awk '{print $1}')
SHIELD="shield-${ROTA:0:40}-${HASH}"

ROUTE_JSON=$(k get route "$ROTA" -o json) ||
    erro "Route nao encontrada"

BACKUP=$(jq -r --arg a "$ANNOTATION" \
    '.metadata.annotations[$a] // empty' \
    <<< "$ROUTE_JSON")

# ============================================================
# ATIVAR
# ============================================================

ativar() {

    [[ -n "${IMAGEM_APACHE_SHIELD:-}" ]] ||
        erro "Exporte IMAGEM_APACHE_SHIELD"

    [[ -z "$BACKUP" ]] ||
        erro "Esta Route ja possui um Shield registrado"

    BACKEND=$(jq -r '.spec.to.name' <<< "$ROUTE_JSON")

    [[ "$BACKEND" != "$SHIELD" ]] ||
        erro "Route ja aponta para o Shield"

    TLS=$(jq -r '.spec.tls.termination // "none"' \
        <<< "$ROUTE_JSON")

    case "$TLS" in
        none|edge) ;;
        *) erro "TLS $TLS ainda nao suportado" ;;
    esac

    ALTERNATES=$(jq \
        '(.spec.alternateBackends // []) | length' \
        <<< "$ROUTE_JSON")

    [[ "$ALTERNATES" == "0" ]] ||
        erro "Route possui multiplos backends"

    TARGET_PORT=$(jq -r \
        '.spec.port.targetPort // empty' \
        <<< "$ROUTE_JSON")

    SERVICE_JSON=$(k get svc "$BACKEND" -o json)

    # Descobre a porta do Service correspondente
    # ao targetPort configurado na Route.

    PORT=$(jq -er --arg target "$TARGET_PORT" '
        [
            .spec.ports[] |
            select(
                (.protocol // "TCP") == "TCP"
                and (
                    $target == ""
                    or .name == $target
                    or (.targetPort | tostring) == $target
                )
            )
        ] |
        if length == 1
        then .[0].port
        else error("Porta ambigua ou nao encontrada")
        end
    ' <<< "$SERVICE_JSON") ||
        erro "Nao foi possivel determinar a porta"

    BACKEND_URL="http://${BACKEND}:${PORT}"

    # ConfigMap opcional com bloqueios extras. Cada chave terminada em .conf
    # vira um arquivo em /etc/httpd/shield.d/, incluido pelo 00-shield.conf
    # antes do proxy reverso (em ordem alfabetica). Assim da para juntar regras
    # genericas e regras da aplicacao no mesmo ConfigMap, sem rebuild.

    EXTRA_CM="${CONFIGMAP_EXTRA_SHIELD:-}"
    EXTRA_MOUNT=""
    EXTRA_VOLUME=""

    if [[ -n "$EXTRA_CM" ]]; then

        EXTRA_JSON=$(k get configmap "$EXTRA_CM" -o json 2>/dev/null) ||
            erro "ConfigMap $EXTRA_CM nao encontrado"

        EXTRA_KEYS=$(jq -r '
            .data // {} | to_entries[] |
            select((.key | endswith(".conf")) and (.value | length > 0)) |
            .key
        ' <<< "$EXTRA_JSON")

        [[ -n "$EXTRA_KEYS" ]] ||
            erro "ConfigMap $EXTRA_CM nao tem nenhuma chave *.conf com conteudo"

        EXTRA_MOUNT=$(printf '%s\n' \
            "        volumeMounts:" \
            "        - name: extra-conf" \
            "          mountPath: /etc/httpd/shield.d" \
            "          readOnly: true")

        EXTRA_VOLUME=$(printf '%s\n' \
            "      volumes:" \
            "      - name: extra-conf" \
            "        configMap:" \
            "          name: $EXTRA_CM")
    fi

    ORIGINAL=$(jq -c '{
        to: .spec.to,
        port: (.spec.port // null)
    }' <<< "$ROUTE_JSON")

    RESOURCE_VERSION=$(jq -r \
        '.metadata.resourceVersion' <<< "$ROUTE_JSON")

    info "Namespace:   $NAMESPACE"
    info "Route:       $ROTA"
    info "Backend:     $BACKEND_URL"
    info "Shield:      $SHIELD"
    info "Imagem:      $IMAGEM_APACHE_SHIELD"
    info "Replicas:    $REPLICAS"
    info "Extra:       ${EXTRA_CM:-nenhum}"

    if [[ -n "$EXTRA_CM" ]]; then
        while read -r chave; do
            info "             - $chave"
        done <<< "$EXTRA_KEYS"
    fi

    # Nao sobrescrever recursos preexistentes.

    if [[ -n "$(k get deployment "$SHIELD" \
        --ignore-not-found -o name)" ]] ||
       [[ -n "$(k get service "$SHIELD" \
        --ignore-not-found -o name)" ]]; then

        erro "Recursos do Shield ja existem. Verifique antes de continuar."
    fi

    info "Criando Deployment e Service..."

    cat <<EOF | k create -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${SHIELD}
  labels:
    app: ${SHIELD}
    component: ${LABEL}
spec:
  replicas: ${REPLICAS}
  selector:
    matchLabels:
      app: ${SHIELD}
  template:
    metadata:
      labels:
        app: ${SHIELD}
        component: ${LABEL}
    spec:
      automountServiceAccountToken: false
      containers:
      - name: apache
        image: "${IMAGEM_APACHE_SHIELD}"
        imagePullPolicy: IfNotPresent
        env:
        - name: BACKEND_URL
          value: "${BACKEND_URL}"
        ports:
        - name: http
          containerPort: 8080
        securityContext:
          runAsNonRoot: true
          allowPrivilegeEscalation: false
          capabilities:
            drop:
            - ALL
          seccompProfile:
            type: RuntimeDefault
        resources:
          requests:
            cpu: 50m
            memory: 64Mi
          limits:
            cpu: 500m
            memory: 256Mi
${EXTRA_MOUNT}
        readinessProbe:
          httpGet:
            path: /__shield_health
            port: http
          initialDelaySeconds: 2
          periodSeconds: 5
        livenessProbe:
          httpGet:
            path: /__shield_health
            port: http
          initialDelaySeconds: 10
          periodSeconds: 10
${EXTRA_VOLUME}
---
apiVersion: v1
kind: Service
metadata:
  name: ${SHIELD}
  labels:
    app: ${SHIELD}
    component: ${LABEL}
spec:
  selector:
    app: ${SHIELD}
  ports:
  - name: http
    port: 8080
    targetPort: http
EOF

    info "Aguardando disponibilidade do Apache..."

    if ! k rollout status deployment/"$SHIELD" \
        --timeout="$TIMEOUT"; then

        erro "Apache indisponivel. Route original preservada. Recursos mantidos para diagnostico."
    fi

    ok "Apache disponivel"

    # Imagem anterior a 1.3 nao inclui /etc/httpd/shield.d/: o pod sobe, mas
    # sem as regras do ConfigMap. Confere no proprio Apache antes de trocar
    # a Route.

    if [[ -n "$EXTRA_CM" ]]; then

        INCLUDES=$(k exec deployment/"$SHIELD" -- \
            httpd -t -D DUMP_INCLUDES 2>/dev/null) ||
            erro "Nao foi possivel conferir as regras extras no pod. Route original preservada. Recursos mantidos para diagnostico."

        while read -r chave; do
            grep -qF "/etc/httpd/shield.d/$chave" <<< "$INCLUDES" ||
                erro "Apache nao carregou $chave. A imagem $IMAGEM_APACHE_SHIELD suporta CONFIGMAP_EXTRA_SHIELD? Route original preservada. Recursos mantidos para diagnostico."
        done <<< "$EXTRA_KEYS"

        ok "Regras extras carregadas"
    fi

    # Guarda o backend original e altera a Route
    # na mesma operacao da API.
    # resourceVersion evita sobrescrever alteracoes concorrentes.

    PATCH=$(jq -nc \
        --arg annotation "$ANNOTATION" \
        --arg original "$ORIGINAL" \
        --arg shield "$SHIELD" \
        --arg rv "$RESOURCE_VERSION" \
        '{
            metadata: {
                resourceVersion: $rv,
                annotations: {
                    ($annotation): $original
                }
            },
            spec: {
                to: {
                    kind: "Service",
                    name: $shield
                },
                port: {
                    targetPort: "http"
                }
            }
        }')

    info "Redirecionando Route para o Apache..."

    k patch route "$ROTA" \
        --type=merge \
        -p "$PATCH"

    ok "Emergency Shield ATIVADO"
    ok "$ROTA -> $SHIELD -> $BACKEND:$PORT"
}

# ============================================================
# DESATIVAR
# ============================================================

desativar() {

    [[ -n "$BACKUP" ]] ||
        erro "Esta Route nao possui registro de ativacao"

    ATUAL=$(jq -r '.spec.to.name' <<< "$ROUTE_JSON")

    [[ "$ATUAL" == "$SHIELD" ]] ||
        erro "Route foi alterada externamente. Rollback automatico abortado"

    BACKEND=$(jq -er '.to.name' <<< "$BACKUP")

    k get svc "$BACKEND" >/dev/null ||
        erro "Service original nao encontrado"

    RESOURCE_VERSION=$(jq -r \
        '.metadata.resourceVersion' <<< "$ROUTE_JSON")

    info "Restaurando Service original: $BACKEND"

    PATCH=$(jq -nc \
        --arg annotation "$ANNOTATION" \
        --arg rv "$RESOURCE_VERSION" \
        --argjson original "$BACKUP" \
        '{
            metadata: {
                resourceVersion: $rv,
                annotations: {
                    ($annotation): null
                }
            },
            spec: {
                to: $original.to,
                port: $original.port
            }
        }')

    # Primeiro restaura o trafego.
    # Somente depois remove o Apache.

    k patch route "$ROTA" \
        --type=merge \
        -p "$PATCH"

    ok "Route restaurada"

    # Mantem o Apache por alguns segundos para
    # permitir a convergencia dos routers.

    info "Aguardando convergencia dos routers..."
    sleep "${SHIELD_DRAIN_SECONDS:-30}"

    info "Removendo recursos do Apache..."

    k delete deployment "$SHIELD" --ignore-not-found
    k delete service "$SHIELD" --ignore-not-found

    ok "Emergency Shield DESATIVADO"
    ok "$ROTA -> $BACKEND"
}

# ============================================================
# STATUS
# ============================================================

status() {

    ATUAL=$(jq -r '.spec.to.name' <<< "$ROUTE_JSON")

    echo "Namespace: $NAMESPACE"
    echo "Route:     $ROTA"
    echo "Service:   $ATUAL"

    if [[ -n "$BACKUP" && "$ATUAL" == "$SHIELD" ]]; then

        ok "Emergency Shield ATIVO"

        echo "Configuracao original:"
        jq . <<< "$BACKUP"

        echo
        k get deployment,svc,pods \
            -l "app=$SHIELD"

        EXTRA_ATUAL=$(k get deployment "$SHIELD" \
            -o jsonpath='{.spec.template.spec.volumes[?(@.name=="extra-conf")].configMap.name}' \
            2>/dev/null || true)

        if [[ -n "$EXTRA_ATUAL" ]]; then
            echo "Bloqueios extras: ConfigMap $EXTRA_ATUAL"
        else
            echo "Bloqueios extras: nenhum"
        fi

    elif [[ -n "$BACKUP" ]]; then

        info "Estado inconsistente: Route alterada externamente"

    else

        info "Emergency Shield INATIVO"

    fi
}

# ============================================================
# MAIN
# ============================================================

case "$ACAO" in
    ativar)    ativar ;;
    desativar) desativar ;;
    status)    status ;;
    *)         uso ;;
esac
