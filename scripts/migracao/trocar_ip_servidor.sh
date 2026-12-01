#!/bin/bash
# =====================================================================
# Magnus Utilities — trocar_ip_servidor.sh
# Versão: 2.0 (27 de novembro de 2026)
# Função: Troca de IP do servidor (Cutover de Migração) para assumir o
#         IP do servidor de produção desligado, com:
#           - Baseline de contas SIP registradas no servidor antigo
#           - Deadman Switch automático (mínimo 10 min, extensível em +5 min)
#           - Monitor em tempo real comparando ramais SIP (antes vs agora)
#           - Confirmação explícita para tornar o IP definitivo ou rollback
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos:
#   - Rodar como root no servidor que terá o IP alterado
#   - Servidor de produção antigo DESLIGADO antes de aplicar o novo IP
#     (o script valida conflito via ping/ARP antes de aplicar)
#   - Recomendado console KVM/Proxmox aberto durante o cutover
#
# Uso:
#   bash trocar_ip_servidor.sh              # menu interativo completo
#   bash trocar_ip_servidor.sh --monitor    # acompanha ramais SIP e confirma/estende cutover ativo
#   bash trocar_ip_servidor.sh --extend     # adiciona +5 minutos ao deadman switch ativo
#   bash trocar_ip_servidor.sh --baseline   # captura/atualiza lista de contas SIP do servidor antigo
#   bash trocar_ip_servidor.sh --dry-run    # audita referências ao IP atual sem alterar
#   bash trocar_ip_servidor.sh --revert     # reverte para o IP anterior (último backup)
#   bash trocar_ip_servidor.sh --help       # exibe ajuda
#
# Idempotência: SIM (gera backup datado e atualiza configurações de forma determinística)
# Modifica estado: SIM (rede do SO, /etc/hosts, /etc/asterisk, banco mbilling, fail2ban)
# Requer janela de manutenção: SIM (encerra sessão SSH no IP antigo e reinicia Asterisk)
# =====================================================================

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
SCRIPT_SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "$SCRIPT_DIR/trocar_ip_servidor.sh")"

if [ -f "$SCRIPT_DIR/../lib/common.sh" ]; then
  source "$SCRIPT_DIR/../lib/common.sh"
else
  VERDE='\033[0;32m'; AMARELO='\033[1;33m'; VERMELHO='\033[0;31m'
  AZUL='\033[0;34m'; NEGRITO='\033[1m'; NC='\033[0m'
  ok()     { echo -e "  ${VERDE}✓${NC} $1"; }
  info()   { echo -e "  ${AZUL}➜${NC} $1"; }
  warn()   { echo -e "  ${AMARELO}⚠${NC} $1"; }
  erro()   { echo -e "  ${VERMELHO}✗ ERRO:${NC} $1"; exit 1; }
  titulo() { echo ""; echo -e "${NEGRITO}${AZUL}═══ $1 ═══${NC}"; }
  confirma() {
    read -p "  $1 [s/N]: " RESP
    [[ "$RESP" =~ ^[Ss]$ ]] || { erro "Operação cancelada pelo usuário."; }
  }
fi

# Diretórios de estado persistente
BASELINE_DIR="/var/lib/magnus-utils/sip-baseline"
CUTOVER_STATE_DIR="/var/lib/magnus-utils/cutover-active"
BANNER_FILE="/etc/profile.d/magnus-cutover-banner.sh"
HELPER_BIN="/usr/local/bin/confirmar-cutover"
MIN_DEADMAN_MIN=10
STEP_EXTEND_MIN=5

DRY_RUN=0
REVERT_MODE=0
MONITOR_MODE=0
EXTEND_MODE=0
BASELINE_MODE=0
for ARG in "$@"; do
  case "$ARG" in
    --dry-run|--check)     DRY_RUN=1 ;;
    --revert|--rollback)   REVERT_MODE=1 ;;
    --monitor|--confirm)   MONITOR_MODE=1 ;;
    --extend)              EXTEND_MODE=1 ;;
    --baseline)            BASELINE_MODE=1 ;;
    --help|-h)
      sed -n '/^# Magnus Utilities/,/^# ===/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
  esac
done

[ "$EUID" -ne 0 ] && erro "Este script deve ser executado como root."

# Diretório de logs padrão
LOG_DIR="/var/log/magnus-utils"
mkdir -p "$LOG_DIR"
chmod 750 "$LOG_DIR"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="$LOG_DIR/trocar_ip_servidor-$TIMESTAMP.log"
touch "$LOG_FILE"
chmod 640 "$LOG_FILE"

log_msg() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

# =====================================================================
# Funções Auxiliares de Validação, Formatação e Rede
# =====================================================================
validar_ipv4() {
  local IP="$1"
  if [[ ! "$IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    return 1
  fi
  local IFS='.'
  read -r O1 O2 O3 O4 <<< "$IP"
  for OCT in "$O1" "$O2" "$O3" "$O4"; do
    if [ "$OCT" -lt 0 ] || [ "$OCT" -gt 255 ] 2>/dev/null; then
      return 1
    fi
  done
  return 0
}

formatar_tempo() {
  local SEGS="$1"
  [ "$SEGS" -lt 0 ] 2>/dev/null && SEGS=0
  local MIN=$((SEGS / 60))
  local SEG=$((SEGS % 60))
  printf "%02d min %02d seg" "$MIN" "$SEG"
}

desenhar_barra() {
  local ATUAL="$1"
  local TOTAL="$2"
  local LARGURA=24
  local PCT=0
  local CHEIOS=0
  if [ "$TOTAL" -gt 0 ] 2>/dev/null; then
    PCT=$((ATUAL * 100 / TOTAL))
    [ "$PCT" -gt 100 ] && PCT=100
    CHEIOS=$((PCT * LARGURA / 100))
  fi
  local VAZIOS=$((LARGURA - CHEIOS))
  local BAR_OK BAR_NO
  BAR_OK=$(printf '%*s' "$CHEIOS" '' | tr ' ' '#')
  BAR_NO=$(printf '%*s' "$VAZIOS" '' | tr ' ' '-')
  printf "[%s%s] %3d%%" "$BAR_OK" "$BAR_NO" "$PCT"
}

prefix_para_netmask() {
  local PREFIX="$1"
  case "$PREFIX" in
    8)  echo "255.0.0.0" ;;
    16) echo "255.255.0.0" ;;
    20) echo "255.255.240.0" ;;
    21) echo "255.255.248.0" ;;
    22) echo "255.255.252.0" ;;
    23) echo "255.255.254.0" ;;
    24) echo "255.255.255.0" ;;
    25) echo "255.255.255.128" ;;
    26) echo "255.255.255.192" ;;
    27) echo "255.255.255.224" ;;
    28) echo "255.255.255.240" ;;
    29) echo "255.255.255.248" ;;
    30) echo "255.255.255.252" ;;
    31) echo "255.255.255.254" ;;
    32) echo "255.255.255.255" ;;
    *)  echo "255.255.255.0" ;;
  esac
}

netmask_para_prefix() {
  local MASK="$1"
  case "$MASK" in
    255.0.0.0)       echo "8" ;;
    255.255.0.0)     echo "16" ;;
    255.255.240.0)   echo "20" ;;
    255.255.248.0)   echo "21" ;;
    255.255.252.0)   echo "22" ;;
    255.255.254.0)   echo "23" ;;
    255.255.255.0)   echo "24" ;;
    255.255.255.128) echo "25" ;;
    255.255.255.192) echo "26" ;;
    255.255.255.224) echo "27" ;;
    255.255.255.240) echo "28" ;;
    255.255.255.248) echo "29" ;;
    255.255.255.252) echo "30" ;;
    255.255.255.254) echo "31" ;;
    255.255.255.255) echo "32" ;;
    *)               echo "" ;;
  esac
}

# =====================================================================
# Conexão Segura com MariaDB (sem expor senha no ps aux)
# =====================================================================
DB_READY=0
setup_mysql_access() {
  if mysql -u root -e "SELECT 1;" >/dev/null 2>&1; then
    DB_READY=1
    mysql_run() { mysql -u root -D mbilling "$@"; }
  elif [ -f "/root/passwordMysql.log" ]; then
    ROOT_DB_PASS=$(cat /root/passwordMysql.log 2>/dev/null | tr -d '[:space:]')
    if [ -n "$ROOT_DB_PASS" ] && MYSQL_PWD="$ROOT_DB_PASS" mysql -u root -e "SELECT 1;" >/dev/null 2>&1; then
      DB_READY=1
      mysql_run() { MYSQL_PWD="$ROOT_DB_PASS" mysql -u root -D mbilling "$@"; }
    fi
  fi

  if [ "$DB_READY" -eq 0 ] && [ -f "/etc/asterisk/res_config_mysql.conf" ]; then
    APP_DB_USER=$(grep -i "^dbuser" /etc/asterisk/res_config_mysql.conf | head -1 | cut -d'=' -f2 | tr -d ' ')
    APP_DB_PASS=$(grep -i "^dbpass" /etc/asterisk/res_config_mysql.conf | head -1 | cut -d'=' -f2 | tr -d ' ')
    APP_DB_HOST=$(grep -i "^dbhost" /etc/asterisk/res_config_mysql.conf | head -1 | cut -d'=' -f2 | tr -d ' ')
    APP_DB_HOST=${APP_DB_HOST:-127.0.0.1}
    if [ -n "$APP_DB_PASS" ] && MYSQL_PWD="$APP_DB_PASS" mysql -u "$APP_DB_USER" -h "$APP_DB_HOST" -D mbilling -e "SELECT 1;" >/dev/null 2>&1; then
      DB_READY=1
      mysql_run() { MYSQL_PWD="$APP_DB_PASS" mysql -u "$APP_DB_USER" -h "$APP_DB_HOST" -D mbilling "$@"; }
    fi
  fi
}

setup_mysql_access

# =====================================================================
# Funções de Telemetria SIP (PJSIP no MB8 e chan_sip no MB7)
# =====================================================================
detectar_motor_sip_local() {
  if asterisk -rx "pjsip show contacts" 2>/dev/null | grep -qE "Contact:|Objects found:"; then
    echo "pjsip"
  elif [ -f "/etc/asterisk/pjsip_magnus_user.conf" ] && [ ! -s "/etc/asterisk/sip_magnus_user.conf" ]; then
    echo "pjsip"
  else
    echo "chan_sip"
  fi
}

# Lista (ordenada, única) os ramais/AORs SIP efetivamente registrados agora neste servidor
coletar_ramais_online_local() {
  local ENGINE="$1"
  local TMP_AORS TMP_DYNAMIC
  if [ "$ENGINE" = "pjsip" ]; then
    TMP_AORS=$(asterisk -rx "pjsip show contacts" 2>/dev/null | awk '
      $1 == "Contact:" && $2 !~ /^<Aor/ && ($4 == "Avail" || $4 == "NonQual" || $4 == "Created") {
        aor = $2
        sub(/\/.*/, "", aor)
        if (aor != "") print aor
      }
    ' | LC_ALL=C sort -u)

    # Filtra apenas ramais (exclui troncos estáticos que também aparecem em pjsip show contacts)
    if [ -z "$TMP_AORS" ]; then
      return 0
    fi
    if [ "$DB_READY" -eq 1 ]; then
      TMP_DYNAMIC=$(mysql_run -N -e "SELECT name FROM pkg_sip WHERE host='dynamic' OR host IS NULL OR host='';" 2>/dev/null | LC_ALL=C sort -u)
    elif [ -f "/etc/asterisk/pjsip_magnus_user.conf" ]; then
      TMP_DYNAMIC=$(grep -E '^\[[^]]+\]' /etc/asterisk/pjsip_magnus_user.conf 2>/dev/null | tr -d '[]' | LC_ALL=C sort -u)
    fi

    if [ -n "$TMP_DYNAMIC" ]; then
      comm -12 <(printf '%s\n' "$TMP_AORS") <(printf '%s\n' "$TMP_DYNAMIC")
    else
      printf '%s\n' "$TMP_AORS"
    fi
  else
    asterisk -rx "sip show peers" 2>/dev/null | awk '
      NR > 1 && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $3 == "D" && $0 !~ /[[:space:]](UNREACHABLE|UNKNOWN)([[:space:]]|$)/ {
        name = $1
        sub(/\/.*/, "", name)
        if (name != "") print name
      }
    ' | LC_ALL=C sort -u
  fi
}

# Retorna todos os contatos/peers online (sem filtrar por DB) para cruzamento exato com o baseline
coletar_todos_contatos_online_local() {
  local ENGINE="$1"
  if [ "$ENGINE" = "pjsip" ]; then
    asterisk -rx "pjsip show contacts" 2>/dev/null | awk '
      $1 == "Contact:" && $2 !~ /^<Aor/ && ($4 == "Avail" || $4 == "NonQual" || $4 == "Created") {
        aor = $2
        sub(/\/.*/, "", aor)
        if (aor != "") print aor
      }
    ' | LC_ALL=C sort -u
  else
    coletar_ramais_online_local "chan_sip"
  fi
}

# Lista status dos troncos outbound (com registro em operadora) neste servidor
coletar_troncos_reg_local() {
  local ENGINE="$1"
  local MODE="${2:-ok}" # ok | fail | total
  if [ "$ENGINE" = "pjsip" ]; then
    local RAW_REG
    RAW_REG=$(asterisk -rx "pjsip show registrations" 2>/dev/null)
    case "$MODE" in
      ok)
        printf '%s\n' "$RAW_REG" | awk 'NF >= 3 && $0 !~ /^No objects found/ && $1 !~ /^<Registration/ && $1 !~ /^=/ && $1 != "Objects" && $1 != "No" && $3 == "Registered" { print $1 }' | LC_ALL=C sort -u
        ;;
      fail)
        printf '%s\n' "$RAW_REG" | awk 'NF >= 3 && $0 !~ /^No objects found/ && $1 !~ /^<Registration/ && $1 !~ /^=/ && $1 != "Objects" && $1 != "No" && $3 != "Registered" { print $1 " (" $3 ")" }' | LC_ALL=C sort -u
        ;;
      total)
        printf '%s\n' "$RAW_REG" | awk 'NF >= 3 && $0 !~ /^No objects found/ && $1 !~ /^<Registration/ && $1 !~ /^=/ && $1 != "Objects" && $1 != "No" { c++ } END { print c+0 }'
        ;;
    esac
  else
    local RAW_REG
    RAW_REG=$(asterisk -rx "sip show registry" 2>/dev/null)
    case "$MODE" in
      ok)
        printf '%s\n' "$RAW_REG" | awk 'NR > 1 && /[[:space:]]Registered[[:space:]]/ { print $3 "@" $1 }' | LC_ALL=C sort -u
        ;;
      fail)
        printf '%s\n' "$RAW_REG" | awk 'NR > 1 && NF >= 5 && $0 !~ /SIP registrations\./ && $0 !~ /[[:space:]]Registered[[:space:]]/ { print $3 "@" $1 " (" $5 ")" }' | LC_ALL=C sort -u
        ;;
      total)
        printf '%s\n' "$RAW_REG" | awk 'NR > 1 && NF >= 5 && $0 !~ /SIP registrations\./ { c++ } END { print c+0 }'
        ;;
    esac
  fi
}

# =====================================================================
# Captura Interativa do Baseline SIP do Servidor Antigo (via SSH)
# =====================================================================
capturar_baseline_remoto() {
  local DEFAULT_IP="${1:-}"
  local DEFAULT_PORT="${2:-22022}"
  local DEFAULT_USER="${3:-root}"

  if [ -f "$BASELINE_DIR/meta.env" ]; then
    # shellcheck disable=SC1090
    source "$BASELINE_DIR/meta.env" 2>/dev/null || true
    [ -z "$DEFAULT_IP" ] && DEFAULT_IP="${ORIGEM_IP:-}"
    [ -n "${ORIGEM_PORT:-}" ] && DEFAULT_PORT="$ORIGEM_PORT"
    [ -n "${ORIGEM_USER:-}" ] && DEFAULT_USER="$ORIGEM_USER"
  fi

  titulo "CAPTURAR CONTAS SIP REGISTRADAS NO SERVIDOR ANTIGO"
  echo ""
  echo "  Esta etapa conecta no servidor ANTIGO (enquanto ele ainda está ligado)"
  echo "  e anota exatamente quais ramais SIP e troncos estão registrados agora."
  echo "  Assim, depois que o IP virar, você consegue conferir quantos já voltaram!"
  echo ""

  if ! command -v sshpass >/dev/null 2>&1; then
    info "Instalando sshpass para conectar ao servidor antigo..."
    apt-get update -y >/dev/null 2>&1 && apt-get install -y sshpass >/dev/null 2>&1 || {
      warn "Não foi possível instalar o sshpass automaticamente."
      return 1
    }
  fi

  local SRC_IP SRC_PORT SRC_USER SRC_PASS
  while true; do
    if [ -n "$DEFAULT_IP" ]; then
      read -p "  IP do servidor ANTIGO [$DEFAULT_IP]: " SRC_IP
      SRC_IP=${SRC_IP:-$DEFAULT_IP}
    else
      read -p "  IP do servidor ANTIGO (ex: 1.2.3.4): " SRC_IP
    fi
    SRC_IP=$(echo "$SRC_IP" | tr -d '[:space:]')
    if validar_ipv4 "$SRC_IP"; then
      break
    fi
    warn "Endereço IPv4 inválido ('$SRC_IP')."
  done

  read -p "  Porta SSH do servidor antigo [$DEFAULT_PORT]: " SRC_PORT
  SRC_PORT=${SRC_PORT:-$DEFAULT_PORT}
  SRC_PORT=$(echo "$SRC_PORT" | tr -d '[:space:]')
  read -p "  Usuário SSH do servidor antigo [$DEFAULT_USER]: " SRC_USER
  SRC_USER=${SRC_USER:-$DEFAULT_USER}
  SRC_USER=$(echo "$SRC_USER" | tr -d '[:space:]')
  read -rsp "  Senha SSH do servidor antigo: " SRC_PASS
  echo ""

  if [ -z "$SRC_PASS" ]; then
    warn "Senha não informada — captura cancelada."
    return 1
  fi

  local SRC_SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o LogLevel=ERROR -o ConnectTimeout=10"

  info "Conectando em $SRC_USER@$SRC_IP:$SRC_PORT para ler os registros SIP..."
  local SRC_TEST_OUT SRC_TEST_RC
  SRC_TEST_OUT=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "echo OK" 2>&1)
  SRC_TEST_RC=$?
  if [ "$SRC_TEST_RC" -ne 0 ] || ! echo "$SRC_TEST_OUT" | grep -q "OK"; then
    warn "Não foi possível conectar via SSH no servidor antigo ($SRC_IP:$SRC_PORT) [código: $SRC_TEST_RC]."
    [ -n "$SRC_TEST_OUT" ] && echo -e "  ${AMARELO}Detalhe do SSH:${NC} $(echo "$SRC_TEST_OUT" | tail -n 2 | tr '\n' ' ')"
    [ "$SRC_TEST_RC" -eq 5 ] && warn "Causa provável: senha incorreta ou login root por senha bloqueado na origem."
    info "Verifique se o servidor antigo ainda está ligado, se a senha está correta e se o firewall dele libera este IP."
    return 1
  fi

  local SRC_ENGINE="chan_sip"
  local RAW_PEERS RAW_REG ONLINE_LIST TRONCOS_LIST TOTAL_CAD TOTAL_ONLINE TOTAL_TREG_OK TOTAL_TREG_CFG
  if SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "asterisk -rx 'pjsip show contacts' 2>/dev/null | grep -qE 'Contact:|Objects found:'" 2>/dev/null; then
    SRC_ENGINE="pjsip"
    RAW_PEERS=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "asterisk -rx 'pjsip show contacts' 2>/dev/null" || true)
    RAW_REG=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "asterisk -rx 'pjsip show registrations' 2>/dev/null" || true)
    local SRC_DYN_DB
    SRC_DYN_DB=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "mysql mbilling -N -e \"SELECT name FROM pkg_sip WHERE host='dynamic' OR host IS NULL OR host='';\" 2>/dev/null" | LC_ALL=C sort -u)
    local RAW_AORS
    RAW_AORS=$(printf '%s\n' "$RAW_PEERS" | awk '
      $1 == "Contact:" && $2 !~ /^<Aor/ && ($4 == "Avail" || $4 == "NonQual" || $4 == "Created") {
        aor = $2; sub(/\/.*/, "", aor); if (aor != "") print aor
      }
    ' | LC_ALL=C sort -u)
    if [ -n "$SRC_DYN_DB" ] && [ -n "$RAW_AORS" ]; then
      ONLINE_LIST=$(comm -12 <(printf '%s\n' "$RAW_AORS") <(printf '%s\n' "$SRC_DYN_DB"))
    else
      ONLINE_LIST="$RAW_AORS"
    fi
    TRONCOS_LIST=$(printf '%s\n' "$RAW_REG" | awk 'NF >= 3 && $1 !~ /^<Registration/ && $1 !~ /^=/ && $1 != "Objects" && $3 == "Registered" { print $1 }' | LC_ALL=C sort -u)
  else
    SRC_ENGINE="chan_sip"
    RAW_PEERS=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "asterisk -rx 'sip show peers' 2>/dev/null" || true)
    RAW_REG=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "asterisk -rx 'sip show registry' 2>/dev/null" || true)
    ONLINE_LIST=$(printf '%s\n' "$RAW_PEERS" | awk '
      NR > 1 && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $3 == "D" && $0 !~ /[[:space:]](UNREACHABLE|UNKNOWN)([[:space:]]|$)/ {
        name = $1; sub(/\/.*/, "", name); if (name != "") print name
      }
    ' | LC_ALL=C sort -u)
    TRONCOS_LIST=$(printf '%s\n' "$RAW_REG" | awk 'NR > 1 && /[[:space:]]Registered[[:space:]]/ { print $3 "@" $1 }' | LC_ALL=C sort -u)
  fi

  TOTAL_CAD=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "mysql mbilling -N -e 'SELECT COUNT(*) FROM pkg_sip;' 2>/dev/null" || echo "0")
  TOTAL_TREG_CFG=$(SSHPASS="$SRC_PASS" sshpass -e ssh $SRC_SSH_OPTS -p "$SRC_PORT" "$SRC_USER@$SRC_IP" "mysql mbilling -N -e \"SELECT COUNT(*) FROM pkg_trunk WHERE status=1 AND (register=1 OR (register_string IS NOT NULL AND register_string != ''));\" 2>/dev/null" || echo "0")

  TOTAL_ONLINE=0
  [ -n "$ONLINE_LIST" ] && TOTAL_ONLINE=$(printf '%s\n' "$ONLINE_LIST" | wc -l | tr -d '[:space:]')
  TOTAL_TREG_OK=0
  [ -n "$TRONCOS_LIST" ] && TOTAL_TREG_OK=$(printf '%s\n' "$TRONCOS_LIST" | wc -l | tr -d '[:space:]')

  mkdir -p "$BASELINE_DIR"
  chmod 700 "$BASELINE_DIR"
  printf '%s\n' "$RAW_PEERS" > "$BASELINE_DIR/raw_peers.txt"
  printf '%s\n' "$RAW_REG" > "$BASELINE_DIR/raw_registry.txt"
  [ -n "$ONLINE_LIST" ] && printf '%s\n' "$ONLINE_LIST" > "$BASELINE_DIR/ramais_online.list" || : > "$BASELINE_DIR/ramais_online.list"
  [ -n "$TRONCOS_LIST" ] && printf '%s\n' "$TRONCOS_LIST" > "$BASELINE_DIR/troncos_registrados.list" || : > "$BASELINE_DIR/troncos_registrados.list"

  cat << EOF_META > "$BASELINE_DIR/meta.env"
BASELINE_DATE="$(date '+%d/%m/%Y %H:%M:%S')"
BASELINE_EPOCH="$(date +%s)"
ORIGEM_IP="$SRC_IP"
ORIGEM_PORT="$SRC_PORT"
ORIGEM_USER="$SRC_USER"
ORIGEM_ENGINE="$SRC_ENGINE"
TOTAL_RAMAIS_CADASTRADOS="$TOTAL_CAD"
TOTAL_RAMAIS_ONLINE="$TOTAL_ONLINE"
TOTAL_TRONCOS_REG_CONFIG="$TOTAL_TREG_CFG"
TOTAL_TRONCOS_REG_ONLINE="$TOTAL_TREG_OK"
EOF_META
  chmod 600 "$BASELINE_DIR"/* 2>/dev/null || true

  echo ""
  ok "Foto atualizada do servidor antigo ($SRC_IP — $SRC_ENGINE) salva com sucesso!"
  echo -e "    • Ramais SIP cadastrados:     ${NEGRITO}$TOTAL_CAD${NC}"
  echo -e "    • Ramais SIP ONLINE agora:    ${VERDE}${NEGRITO}$TOTAL_ONLINE${NC} (serão conferidos após a troca de IP)"
  echo -e "    • Troncos com registro OK:    ${VERDE}${NEGRITO}$TOTAL_TREG_OK${NC} (de $TOTAL_TREG_CFG configurados)"
  echo ""
  log_msg "Baseline SIP atualizado de $SRC_IP ($SRC_ENGINE): $TOTAL_ONLINE ramais online, $TOTAL_TREG_OK troncos registrados."
  return 0
}

# =====================================================================
# Gerenciamento do Deadman Switch (Estender / Confirmar / Limpar)
# =====================================================================
limpar_estado_deadman() {
  local KILL_WATCHDOG="${1:-1}"
  if [ "$KILL_WATCHDOG" -eq 1 ] && [ -f "$CUTOVER_STATE_DIR/deadman.pid" ]; then
    local W_PID
    W_PID=$(cat "$CUTOVER_STATE_DIR/deadman.pid" 2>/dev/null | tr -d '[:space:]')
    if [ -n "$W_PID" ] && [ "$W_PID" != "$$" ] && [ "$W_PID" != "$PPID" ]; then
      kill "$W_PID" 2>/dev/null || true
    fi
  fi
  rm -rf "$CUTOVER_STATE_DIR" 2>/dev/null || true
  rm -f "$BANNER_FILE" "$HELPER_BIN" 2>/dev/null || true
}

estender_deadman_5min() {
  if [ ! -f "$CUTOVER_STATE_DIR/active" ] || [ ! -f "$CUTOVER_STATE_DIR/deadline.epoch" ]; then
    warn "Não há nenhuma troca de IP pendente de confirmação neste momento."
    return 1
  fi
  local NOW CUR_DEADLINE NEW_DEADLINE CUR_EXT
  NOW=$(date +%s)
  CUR_DEADLINE=$(cat "$CUTOVER_STATE_DIR/deadline.epoch" 2>/dev/null | tr -d '[:space:]')
  CUR_DEADLINE=${CUR_DEADLINE:-$NOW}
  if [ "$CUR_DEADLINE" -lt "$NOW" ]; then
    CUR_DEADLINE="$NOW"
  fi
  NEW_DEADLINE=$((CUR_DEADLINE + STEP_EXTEND_MIN * 60))
  echo "$NEW_DEADLINE" > "$CUTOVER_STATE_DIR/deadline.epoch"

  CUR_EXT=$(cat "$CUTOVER_STATE_DIR/extend_count" 2>/dev/null | tr -d '[:space:]')
  CUR_EXT=$(( ${CUR_EXT:-0} + 1 ))
  echo "$CUR_EXT" > "$CUTOVER_STATE_DIR/extend_count"

  local REM=$((NEW_DEADLINE - NOW))
  ok "Tempo aumentado em +${STEP_EXTEND_MIN} minutos! Novo tempo restante: $(formatar_tempo "$REM")."
  log_msg "Deadman switch estendido em +${STEP_EXTEND_MIN} min (total de extensões: $CUR_EXT). Novo prazo: $(date -d "@$NEW_DEADLINE" '+%H:%M:%S' 2>/dev/null || echo "$NEW_DEADLINE")."
  return 0
}

# =====================================================================
# Painel Interativo Pós-Cutover (Monitor SIP + Deadman Switch)
# =====================================================================
monitorar_e_confirmar_cutover() {
  if [ ! -f "$CUTOVER_STATE_DIR/active" ]; then
    titulo "STATUS DA TROCA DE IP"
    info "Não existe nenhuma troca de IP em período de teste (deadman switch inativo)."
    echo ""
    # Mesmo sem cutover ativo, oferece uma visualização rápida dos registros SIP locais vs baseline
    if [ -f "$BASELINE_DIR/meta.env" ]; then
      # shellcheck disable=SC1090
      source "$BASELINE_DIR/meta.env" 2>/dev/null || true
      local ENG
      ENG=$(detectar_motor_sip_local)
      local ATUAIS_RAMAIS ATUAIS_TODOS CNT_ATUAIS CNT_VOLTARAM
      ATUAIS_RAMAIS=$(coletar_ramais_online_local "$ENG")
      ATUAIS_TODOS=$(coletar_todos_contatos_online_local "$ENG")
      CNT_ATUAIS=0
      [ -n "$ATUAIS_RAMAIS" ] && CNT_ATUAIS=$(printf '%s\n' "$ATUAIS_RAMAIS" | wc -l | tr -d '[:space:]')
      CNT_VOLTARAM=0
      if [ -s "$BASELINE_DIR/ramais_online.list" ] && [ -n "$ATUAIS_TODOS" ]; then
        CNT_VOLTARAM=$(comm -12 "$BASELINE_DIR/ramais_online.list" <(printf '%s\n' "$ATUAIS_TODOS") | wc -l | tr -d '[:space:]')
      fi
      echo "  Comparativo rápido de contas SIP ($ENG):"
      echo "    • Servidor antigo (${ORIGEM_IP:-?} em ${BASELINE_DATE:-?}):  ${TOTAL_RAMAIS_ONLINE:-0} ramal(is) online"
      echo "    • Servidor atual (neste momento):                      $CNT_ATUAIS ramal(is) online ($CNT_VOLTARAM do servidor antigo)"
      echo ""
    fi
    return 0
  fi

  # Carrega dados do cutover ativo
  # shellcheck disable=SC1090
  source "$CUTOVER_STATE_DIR/state.env" 2>/dev/null || true

  local LOCAL_ENGINE
  LOCAL_ENGINE=$(detectar_motor_sip_local)

  while true; do
    if [ ! -f "$CUTOVER_STATE_DIR/active" ]; then
      clear
      titulo "TROCA DE IP ENCERRADA"
      warn "O período de teste foi encerrado (confirmado ou revertido em outra sessão)."
      return 0
    fi

    local NOW DEADLINE REMAINING EXT_COUNT
    NOW=$(date +%s)
    DEADLINE=$(cat "$CUTOVER_STATE_DIR/deadline.epoch" 2>/dev/null | tr -d '[:space:]')
    DEADLINE=${DEADLINE:-0}
    REMAINING=$((DEADLINE - NOW))
    EXT_COUNT=$(cat "$CUTOVER_STATE_DIR/extend_count" 2>/dev/null | tr -d '[:space:]')
    EXT_COUNT=${EXT_COUNT:-0}

    if [ "$REMAINING" -le 0 ]; then
      clear
      titulo "TEMPO DE SEGURANÇA ESGOTADO"
      warn "O relógio chegou a zero sem confirmação definitiva."
      warn "O sistema iniciou o retorno automático para o IP antigo (${CUTOVER_OLD_IP:-?})."
      echo "  Aguarde alguns segundos e reconecte em: ssh -p ${CUTOVER_SSH_PORT:-22022} root@${CUTOVER_OLD_IP:-?}"
      return 0
    fi

    # Coleta estado atual do Asterisk
    local ATUAIS_RAMAIS ATUAIS_TODOS CNT_ATUAIS
    ATUAIS_RAMAIS=$(coletar_ramais_online_local "$LOCAL_ENGINE")
    ATUAIS_TODOS=$(coletar_todos_contatos_online_local "$LOCAL_ENGINE")
    CNT_ATUAIS=0
    [ -n "$ATUAIS_RAMAIS" ] && CNT_ATUAIS=$(printf '%s\n' "$ATUAIS_RAMAIS" | wc -l | tr -d '[:space:]')

    local TREG_OK_LIST TREG_FAIL_LIST CNT_TREG_OK CNT_TREG_TOTAL
    TREG_OK_LIST=$(coletar_troncos_reg_local "$LOCAL_ENGINE" "ok")
    TREG_FAIL_LIST=$(coletar_troncos_reg_local "$LOCAL_ENGINE" "fail")
    CNT_TREG_TOTAL=$(coletar_troncos_reg_local "$LOCAL_ENGINE" "total")
    CNT_TREG_OK=0
    [ -n "$TREG_OK_LIST" ] && CNT_TREG_OK=$(printf '%s\n' "$TREG_OK_LIST" | wc -l | tr -d '[:space:]')

    # Cruzamento com o baseline do servidor antigo
    local HAS_BASELINE=0
    local BASE_TOTAL=0
    local BASE_TREG=0
    local VOLTARAM_LIST="" FALTANDO_LIST="" EXTRAS_LIST=""
    local CNT_VOLTARAM=0 CNT_FALTANDO=0 CNT_EXTRAS=0

    if [ -f "$BASELINE_DIR/meta.env" ] && [ -f "$BASELINE_DIR/ramais_online.list" ]; then
      HAS_BASELINE=1
      # shellcheck disable=SC1090
      source "$BASELINE_DIR/meta.env" 2>/dev/null || true
      BASE_TOTAL="${TOTAL_RAMAIS_ONLINE:-0}"
      BASE_TREG="${TOTAL_TRONCOS_REG_ONLINE:-0}"

      if [ -s "$BASELINE_DIR/ramais_online.list" ]; then
        if [ -n "$ATUAIS_TODOS" ]; then
          VOLTARAM_LIST=$(comm -12 "$BASELINE_DIR/ramais_online.list" <(printf '%s\n' "$ATUAIS_TODOS"))
          FALTANDO_LIST=$(comm -23 "$BASELINE_DIR/ramais_online.list" <(printf '%s\n' "$ATUAIS_TODOS"))
        else
          FALTANDO_LIST=$(cat "$BASELINE_DIR/ramais_online.list")
        fi
      fi
      if [ -n "$ATUAIS_RAMAIS" ]; then
        if [ -s "$BASELINE_DIR/ramais_online.list" ]; then
          EXTRAS_LIST=$(comm -13 "$BASELINE_DIR/ramais_online.list" <(printf '%s\n' "$ATUAIS_RAMAIS"))
        else
          EXTRAS_LIST="$ATUAIS_RAMAIS"
        fi
      fi

      [ -n "$VOLTARAM_LIST" ] && CNT_VOLTARAM=$(printf '%s\n' "$VOLTARAM_LIST" | wc -l | tr -d '[:space:]')
      [ -n "$FALTANDO_LIST" ] && CNT_FALTANDO=$(printf '%s\n' "$FALTANDO_LIST" | wc -l | tr -d '[:space:]')
      [ -n "$EXTRAS_LIST" ]   && CNT_EXTRAS=$(printf '%s\n' "$EXTRAS_LIST" | wc -l | tr -d '[:space:]')
    fi

    # Cor do relógio conforme urgência
    local COR_TIMER="$VERDE"
    if [ "$REMAINING" -lt 60 ]; then
      COR_TIMER="$VERMELHO"
    elif [ "$REMAINING" -lt 180 ]; then
      COR_TIMER="$AMARELO"
    fi

    clear
    echo -e "${NEGRITO}${AMARELO}╔══════════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${NEGRITO}${AMARELO}║   ⏳ TROCA DE IP EM PERÍODO DE TESTE — AGUARDANDO SUA CONFIRMAÇÃO    ║${NC}"
    echo -e "${NEGRITO}${AMARELO}╚══════════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${NEGRITO}RELÓGIO DE SEGURANÇA (DEADMAN SWITCH):${NC}"
    echo -e "    • Tempo restante até voltar sozinho:  ${COR_TIMER}${NEGRITO}$(formatar_tempo "$REMAINING")${NC}  (extensões +5m usadas: $EXT_COUNT)"
    echo -e "    • IP novo em teste:                   ${VERDE}${NEGRITO}${CUTOVER_NEW_IP:-?}${NC}"
    echo -e "    • IP antigo (retorno automático):     ${AMARELO}${CUTOVER_OLD_IP:-?}${NC}"
    echo -e "    • Última leitura:                     $(date '+%H:%M:%S')  (atualiza sozinho a cada 10 segundos)"
    echo ""
    echo -e "${NEGRITO}${AZUL}─── PLACAR DE CONTAS SIP REGISTRADAS (ANTES vs AGORA) ─────────────────${NC}"

    if [ "$HAS_BASELINE" -eq 1 ] && [ "$BASE_TOTAL" -gt 0 ]; then
      local BARRA
      BARRA=$(desenhar_barra "$CNT_VOLTARAM" "$BASE_TOTAL")
      echo -e "  Referência do servidor antigo (${ORIGEM_IP:-?}, capturada em ${BASELINE_DATE:-?}):"
      echo ""
      echo -e "    • Ramais que já voltaram:    ${VERDE}${NEGRITO}${CNT_VOLTARAM} de ${BASE_TOTAL}${NC}   ${NEGRITO}${BARRA}${NC}"
      if [ "$CNT_FALTANDO" -gt 0 ]; then
        echo -e "    • Ainda faltam registrar:    ${AMARELO}${NEGRITO}${CNT_FALTANDO}${NC} ramal(is)"
      else
        echo -e "    • Ainda faltam registrar:    ${VERDE}${NEGRITO}0 (TODOS os ramais do servidor antigo já voltaram!)${NC}"
      fi
      [ "$CNT_EXTRAS" -gt 0 ] && echo -e "    • Outros ramais online:      ${AZUL}${CNT_EXTRAS}${NC} (não estavam online na hora da foto)"
      echo -e "    • Total online neste server: ${NEGRITO}${CNT_ATUAIS}${NC} ramal(is) no Asterisk ($LOCAL_ENGINE)"
    elif [ "$HAS_BASELINE" -eq 1 ]; then
      echo -e "  Referência salva em ${BASELINE_DATE:-?}: 0 ramais estavam online no servidor antigo."
      echo -e "    • Ramais registrados AGORA neste servidor ($LOCAL_ENGINE): ${VERDE}${NEGRITO}${CNT_ATUAIS}${NC}"
    else
      warn "Nenhuma lista de referência do servidor antigo foi salva antes da troca."
      echo -e "    • Ramais SIP registrados AGORA neste servidor ($LOCAL_ENGINE): ${VERDE}${NEGRITO}${CNT_ATUAIS}${NC}"
    fi

    # Status dos troncos outbound
    if [ "$CNT_TREG_TOTAL" -gt 0 ] || [ "$BASE_TREG" -gt 0 ]; then
      if [ "$CNT_TREG_OK" -ge "$CNT_TREG_TOTAL" ] && [ "$CNT_TREG_TOTAL" -gt 0 ]; then
        echo -e "    • Troncos com registro:      ${VERDE}${NEGRITO}${CNT_TREG_OK} de ${CNT_TREG_TOTAL} registrados OK${NC} (servidor antigo tinha: ${BASE_TREG})"
      else
        echo -e "    • Troncos com registro:      ${AMARELO}${NEGRITO}${CNT_TREG_OK} de ${CNT_TREG_TOTAL} registrados${NC} (servidor antigo tinha: ${BASE_TREG})"
      fi
      if [ -n "$TREG_FAIL_LIST" ]; then
        echo -e "    ${VERMELHO}⚠ Troncos com falha de registro:${NC}"
        printf '%s\n' "$TREG_FAIL_LIST" | head -n 5 | sed 's/^/        - /'
      fi
    fi

    # Preview dos ramais que ainda faltam registrar
    if [ "$CNT_FALTANDO" -gt 0 ]; then
      echo ""
      echo -e "  ${AMARELO}${NEGRITO}Ramais do servidor antigo que AINDA NÃO registraram aqui:${NC}"
      local PREVIEW_FALTANDO
      PREVIEW_FALTANDO=$(printf '%s\n' "$FALTANDO_LIST" | head -n 15 | tr '\n' ' ' | sed 's/ $//')
      echo "    $PREVIEW_FALTANDO"
      if [ "$CNT_FALTANDO" -gt 15 ]; then
        echo "    ... e mais $((CNT_FALTANDO - 15)) ramal(is) (aperte L para ver a lista completa)."
      fi
      echo -e "  ${AZUL}ℹ Dica:${NC} Telefones IP e softphones levam normalmente de 1 a 5 minutos"
      echo "          para renovar o registro sozinhos. Se precisar de mais tempo, aperte [+]."
    fi

    echo ""
    echo -e "${NEGRITO}${AZUL}─── O QUE VOCÊ DESEJA FAZER? ──────────────────────────────────────────${NC}"
    echo -e "   ${NEGRITO}[+]${NC} Aumentar o tempo em ${VERDE}+${STEP_EXTEND_MIN} minutos${NC} (pode repetir quantas vezes precisar)"
    echo -e "   ${NEGRITO}[A]${NC} Atualizar esta tela agora"
    echo -e "   ${NEGRITO}[L]${NC} Ver lista completa de ramais (quem já voltou e quem ainda falta)"
    echo -e "   ${NEGRITO}[C]${NC} ${VERDE}${NEGRITO}CONFIRMAR troca de IP em definitivo${NC} (desliga o retorno automático)"
    echo -e "   ${NEGRITO}[R]${NC} ${VERMELHO}${NEGRITO}REVERTER para o IP antigo AGORA${NC} (desfaz a troca de IP)"
    echo -e "   ${NEGRITO}[S]${NC} Sair desta tela (o relógio de segurança CONTINUA contando)"
    echo ""

    local ESCOLHA=""
    read -t 10 -p "  Digite uma opção [+, A, L, C, R, S]: " ESCOLHA || true
    case "$ESCOLHA" in
      "+"|"5")
        estender_deadman_5min
        sleep 1
        ;;
      ""|[Aa])
        continue
        ;;
      [Ll])
        clear
        titulo "LISTA COMPLETA DE CONTAS SIP (ANTES vs AGORA)"
        echo ""
        echo -e "  ${VERDE}${NEGRITO}✓ JÁ REGISTRADOS NESTE SERVIDOR ($CNT_ATUAIS):${NC}"
        if [ -n "$ATUAIS_RAMAIS" ]; then
          printf '%s\n' "$ATUAIS_RAMAIS" | pr -4 -t -w 76 2>/dev/null || printf '%s\n' "$ATUAIS_RAMAIS" | sed 's/^/    /'
        else
          echo "    (nenhum ramal registrado até o momento)"
        fi
        echo ""
        if [ "$HAS_BASELINE" -eq 1 ]; then
          echo -e "  ${AMARELO}${NEGRITO}⏳ ESTAVAM NO SERVIDOR ANTIGO E AINDA NÃO REGISTRARAM ($CNT_FALTANDO):${NC}"
          if [ -n "$FALTANDO_LIST" ]; then
            printf '%s\n' "$FALTANDO_LIST" | pr -4 -t -w 76 2>/dev/null || printf '%s\n' "$FALTANDO_LIST" | sed 's/^/    /'
          else
            echo "    (nenhum — todos já registraram!)"
          fi
          echo ""
        fi
        read -p "  Pressione ENTER para voltar ao painel..." _
        ;;
      [Cc])
        echo ""
        echo -e "  ${AMARELO}${NEGRITO}ATENÇÃO — CONFIRMAÇÃO DEFINITIVA:${NC}"
        echo "  Ao confirmar, a reversão automática (deadman switch) será DESLIGADA"
        echo "  e este servidor ficará em definitivo com o IP ${CUTOVER_NEW_IP:-?}."
        if [ "$CNT_FALTANDO" -gt 0 ]; then
          warn "Ainda constam $CNT_FALTANDO ramal(is) do servidor antigo que não registraram aqui."
          echo "  (Se quiser esperar mais um pouco antes de confirmar, cancele aqui e aperte [+] para +5 min.)"
        fi
        echo ""
        local PALAVRA_CONF
        read -p "  Digite CONFIRMAR para tornar o IP definitivo (ou ENTER para voltar): " PALAVRA_CONF
        if [[ "${PALAVRA_CONF^^}" = "CONFIRMAR" ]]; then
          limpar_estado_deadman 1
          log_msg "Cutover CONFIRMADO DEFINITIVAMENTE pelo operador para ${CUTOVER_NEW_IP:-?} ($CNT_VOLTARAM/$BASE_TOTAL ramais do baseline, $CNT_ATUAIS total online)."
          echo ""
          echo -e "${VERDE}${NEGRITO}╔══════════════════════════════════════════════════════════════════════╗${NC}"
          echo -e "${VERDE}${NEGRITO}║       ✓ TROCA DE IP CONFIRMADA DEFINITIVAMENTE COM SUCESSO!         ║${NC}"
          echo -e "${VERDE}${NEGRITO}╚══════════════════════════════════════════════════════════════════════╝${NC}"
          echo ""
          ok "O IP ${CUTOVER_NEW_IP:-?} agora é definitivo neste servidor."
          ok "A reversão automática (deadman switch) foi desligada com segurança."
          info "Caso um dia ainda precise desfazer manualmente, o script /root/reverter_ip.sh foi mantido."
          echo ""
          return 0
        else
          warn "Confirmação cancelada — o relógio de segurança continua ativo."
          sleep 2
        fi
        ;;
      [Rr])
        echo ""
        warn "Você pediu para REVERTER o servidor para o IP antigo (${CUTOVER_OLD_IP:-?}) AGORA."
        echo "  Depois que este servidor voltar para ${CUTOVER_OLD_IP:-?}, o IP ${CUTOVER_NEW_IP:-?}"
        echo "  ficará livre novamente e você poderá religar o servidor antigo com segurança."
        echo ""
        local CONF_REV
        read -p "  Confirma reverter para o IP antigo agora? [s/N]: " CONF_REV
        if [[ "$CONF_REV" =~ ^[Ss]$ ]]; then
          log_msg "Rollback IMEDIATO acionado pelo operador no painel de monitoramento."
          bash /root/reverter_ip.sh
          exit 0
        else
          info "Reversão cancelada — voltando ao painel."
          sleep 1
        fi
        ;;
      [Ss])
        echo ""
        warn "Saindo da tela de monitoramento. ATENÇÃO:"
        echo -e "  • O relógio de reversão automática ${NEGRITO}CONTINUA CONTANDO${NC} ($(formatar_tempo "$REMAINING") restantes)."
        echo -e "  • Para voltar a esta tela a qualquer momento, digite: ${VERDE}${NEGRITO}confirmar-cutover${NC}"
        echo ""
        return 0
        ;;
      *)
        warn "Opção inválida. Use +, A, L, C, R ou S."
        sleep 1
        ;;
    esac
  done
}

# =====================================================================
# Descoberta Automática da Rede Atual
# =====================================================================
detectar_rede_atual() {
  IFACE=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')
  if [ -z "$IFACE" ]; then
    IFACE=$(ip -o link show up 2>/dev/null | awk -F': ' '$2 != "lo" {print $2; exit}' | cut -d'@' -f1)
  fi
  [ -z "$IFACE" ] && erro "Não foi possível detectar a interface de rede principal."

  CIDR_ATUAL=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4; exit}')
  [ -z "$CIDR_ATUAL" ] && erro "Não foi possível detectar o endereço IPv4 na interface $IFACE."

  OLD_IP="${CIDR_ATUAL%/*}"
  OLD_PREFIX="${CIDR_ATUAL#*/}"
  OLD_PREFIX=${OLD_PREFIX:-24}
  OLD_NETMASK=$(prefix_para_netmask "$OLD_PREFIX")

  OLD_GW=$(ip route show default 2>/dev/null | awk '/default/ {print $3; exit}')
  OLD_DNS=$(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null | grep -v '^127\.' | tr '\n' ' ' | sed 's/ *$//')
  OLD_DNS=${OLD_DNS:-"8.8.8.8 1.1.1.1"}

  # Detectar gerenciador de configuração de rede
  NET_BACKEND="interfaces"
  if ls /etc/netplan/*.yaml >/dev/null 2>&1 || ls /etc/netplan/*.yml >/dev/null 2>&1; then
    if command -v netplan >/dev/null 2>&1; then
      NET_BACKEND="netplan"
    fi
  elif systemctl is-active NetworkManager >/dev/null 2>&1 && command -v nmcli >/dev/null 2>&1; then
    if [ ! -f /etc/network/interfaces ] || ! grep -q "$IFACE" /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null; then
      NET_BACKEND="nmcli"
    fi
  fi

  # Detectar porta SSH atual
  SSH_PORT=$(sshd -T 2>/dev/null | awk '/^port / {print $2; exit}')
  if [ -z "$SSH_PORT" ]; then
    SSH_PORT=$(grep -iE "^[[:space:]]*Port[[:space:]]+[0-9]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $NF; exit}')
  fi
  SSH_PORT=${SSH_PORT:-22}

  # Detectar IP externo configurado no Asterisk (PJSIP ou chan_sip)
  AST_EXT_IP=$(grep -h -iE "^[[:space:]]*(external_media_address|external_signaling_address|externip|externaddr)[[:space:]]*=" /etc/asterisk/*.conf 2>/dev/null | head -1 | cut -d'=' -f2 | cut -d';' -f1 | tr -d '[:space:]')
}

detectar_rede_atual

# =====================================================================
# Função de Auditoria de Referências ao IP Atual
# =====================================================================
auditar_referencias_ip() {
  local TARGET_IP="$1"
  titulo "AUDITORIA DE REFERÊNCIAS AO IP ($TARGET_IP)"

  info "1. Configuração de Rede do Sistema Operacional ($NET_BACKEND):"
  if [ "$NET_BACKEND" = "interfaces" ]; then
    local NET_FILES
    NET_FILES=$(grep -l "$TARGET_IP" /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null)
    if [ -n "$NET_FILES" ]; then
      for F in $NET_FILES; do
        ok "IP estático encontrado em: $F"
      done
    elif grep -qE "iface[[:space:]]+$IFACE[[:space:]]+inet[[:space:]]+dhcp" /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null; then
      warn "Interface $IFACE está configurada via DHCP em /etc/network/interfaces (será convertida para estático)."
    else
      warn "IP $TARGET_IP não listado diretamente em /etc/network/interfaces (a configuração estática de $IFACE será atualizada/criada)."
    fi
  elif [ "$NET_BACKEND" = "netplan" ]; then
    ok "Gerenciado via Netplan (/etc/netplan/*.yaml)"
  else
    ok "Gerenciado via NetworkManager (nmcli)"
  fi

  if grep -q "$TARGET_IP" /etc/hosts 2>/dev/null; then
    ok "Encontrado em /etc/hosts"
  else
    info "Nenhuma referência em /etc/hosts"
  fi

  echo ""
  info "2. Configurações do Asterisk (/etc/asterisk/*.conf):"
  local AST_FILES
  AST_FILES=$(grep -l "$TARGET_IP" /etc/asterisk/*.conf 2>/dev/null)
  if [ -n "$AST_FILES" ]; then
    for F in $AST_FILES; do
      ok "Referência ao IP em: $F"
    done
  else
    info "Nenhuma referência direta a $TARGET_IP em /etc/asterisk/*.conf"
  fi
  if [ -n "$AST_EXT_IP" ]; then
    info "IP externo SIP/PJSIP atual no Asterisk: $AST_EXT_IP"
  fi

  echo ""
  info "3. Banco de Dados MagnusBilling (mbilling):"
  if [ "$DB_READY" -eq 1 ]; then
    local CNT_SERVERS CNT_CONF CNT_DID
    CNT_SERVERS=$(mysql_run -N -e "SELECT COUNT(*) FROM pkg_servers WHERE host='$TARGET_IP';" 2>/dev/null || echo "0")
    CNT_CONF=$(mysql_run -N -e "SELECT COUNT(*) FROM pkg_configuration WHERE config_value LIKE '%$TARGET_IP%';" 2>/dev/null || echo "0")
    CNT_DID=$(mysql_run -N -e "SELECT COUNT(*) FROM pkg_did_destination WHERE destination LIKE '%@$TARGET_IP%';" 2>/dev/null || echo "0")
    echo "    • pkg_servers (host = $TARGET_IP):              $CNT_SERVERS registro(s)"
    echo "    • pkg_configuration (contendo $TARGET_IP):      $CNT_CONF registro(s)"
    echo "    • pkg_did_destination (SIP URI @$TARGET_IP):    $CNT_DID registro(s)"
  else
    warn "Banco de dados mbilling não acessível no momento para auditoria."
  fi

  echo ""
  info "4. Outros Serviços (Apache, Fail2ban, SSH):"
  if grep -q "$TARGET_IP" /etc/fail2ban/jail.local /etc/fail2ban/jail.d/*.conf 2>/dev/null; then
    ok "Encontrado em /etc/fail2ban (ignoreip)"
  else
    info "Nenhuma referência em /etc/fail2ban"
  fi

  local APACHE_REFS
  APACHE_REFS=$(grep -l "$TARGET_IP" /etc/apache2/sites-available/*.conf /etc/apache2/conf-available/*.conf 2>/dev/null)
  if [ -n "$APACHE_REFS" ]; then
    for F in $APACHE_REFS; do
      ok "Referência no Apache: $F"
    done
  else
    info "Nenhuma referência fixa ao IP nos VirtualHosts do Apache"
  fi

  if grep -qE "^[[:space:]]*ListenAddress[[:space:]]+$TARGET_IP" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null; then
    warn "ListenAddress fixo encontrado no sshd_config ($TARGET_IP) — será atualizado para o novo IP."
  else
    info "SSH escutando em todas as interfaces (0.0.0.0) na porta $SSH_PORT"
  fi

  echo ""
  info "5. Baseline de Contas SIP:"
  if [ -f "$BASELINE_DIR/meta.env" ]; then
    # shellcheck disable=SC1090
    source "$BASELINE_DIR/meta.env" 2>/dev/null || true
    ok "Baseline salvo em ${BASELINE_DATE:-?} (origem ${ORIGEM_IP:-?}): ${TOTAL_RAMAIS_ONLINE:-0} ramal(is) online e ${TOTAL_TRONCOS_REG_ONLINE:-0} tronco(s) registrados."
  else
    info "Nenhum baseline SIP salvo ainda (será oferecida captura antes da troca de IP)."
  fi
}

# =====================================================================
# Execução de Rollback (--revert ou Opção 4)
# =====================================================================
executar_rollback() {
  titulo "REVERTER PARA O IP ANTERIOR (ROLLBACK)"
  if [ -x "/root/reverter_ip.sh" ]; then
    info "Script de rollback encontrado em /root/reverter_ip.sh"
    echo ""
    grep -E "^# (IP_ANTERIOR|IP_ATUAL|DATA_BACKUP):" /root/reverter_ip.sh 2>/dev/null | sed 's/^# /  • /'
    echo ""
    confirma "Deseja executar o rollback agora e voltar o servidor para o IP anterior?"
    bash /root/reverter_ip.sh
    exit 0
  else
    erro "Nenhum backup/script de reversão (/root/reverter_ip.sh) foi encontrado neste servidor."
  fi
}

# =====================================================================
# Tratamento de Flags Diretas (CLI)
# =====================================================================
if [ "$REVERT_MODE" -eq 1 ]; then
  executar_rollback
fi

if [ "$EXTEND_MODE" -eq 1 ]; then
  estender_deadman_5min
  exit $?
fi

if [ "$MONITOR_MODE" -eq 1 ]; then
  monitorar_e_confirmar_cutover
  exit 0
fi

if [ "$BASELINE_MODE" -eq 1 ]; then
  capturar_baseline_remoto
  exit $?
fi

if [ "$DRY_RUN" -eq 1 ]; then
  clear
  titulo "SIMULAÇÃO E AUDITORIA DE TROCA DE IP (--dry-run)"
  echo "  • Interface principal:  $IFACE"
  echo "  • IPv4 atual:           $OLD_IP/$OLD_PREFIX (Máscara: $OLD_NETMASK)"
  echo "  • Gateway atual:        $OLD_GW"
  echo "  • DNS atual:            $OLD_DNS"
  echo "  • Gerenciador de rede:  $NET_BACKEND"
  echo "  • Porta SSH ativa:      $SSH_PORT"
  auditar_referencias_ip "$OLD_IP"
  echo ""
  ok "Simulação concluída (modo somente leitura — nenhuma alteração realizada)."
  exit 0
fi

# Se já existe uma troca de IP em período de teste, entra direto no monitor para evitar confusão!
if [ -f "$CUTOVER_STATE_DIR/active" ]; then
  monitorar_e_confirmar_cutover
  exit 0
fi

# =====================================================================
# Menu Interativo Principal
# =====================================================================
clear
titulo "TROCA DE IP DO SERVIDOR (CUTOVER SEGURO COM DEADMAN SWITCH)"
echo ""
echo "  Resumo da Rede Atual deste Servidor:"
echo -e "    • Interface:          ${NEGRITO}$IFACE${NC}"
echo -e "    • IP Atual:           ${NEGRITO}$OLD_IP/$OLD_PREFIX${NC} (Máscara: $OLD_NETMASK)"
echo -e "    • Gateway Padrão:     ${NEGRITO}${OLD_GW:-Não detectado}${NC}"
echo -e "    • Servidores DNS:     ${NEGRITO}$OLD_DNS${NC}"
echo -e "    • Porta SSH:          ${NEGRITO}$SSH_PORT${NC}"
[ -n "$AST_EXT_IP" ] && echo -e "    • IP Externo SIP:     ${NEGRITO}$AST_EXT_IP${NC}"

if [ -f "$BASELINE_DIR/meta.env" ]; then
  # shellcheck disable=SC1090
  source "$BASELINE_DIR/meta.env" 2>/dev/null || true
  echo -e "    • Baseline SIP salvo: ${VERDE}${NEGRITO}${TOTAL_RAMAIS_ONLINE:-0} ramais online${NC} (capturado em ${BASELINE_DATE:-?} de ${ORIGEM_IP:-?})"
else
  echo -e "    • Baseline SIP salvo: ${AMARELO}Nenhum ainda${NC} (você pode capturar na Opção 3 ou no passo 1)"
fi

echo ""
echo "  Escolha uma operação:"
echo -e "    ${NEGRITO}1)${NC} Trocar IP deste servidor (com proteção automática de 10 min + monitor de ramais SIP)"
echo -e "    ${NEGRITO}2)${NC} Ver contagem de ramais SIP agora / acompanhar troca em andamento"
echo -e "    ${NEGRITO}3)${NC} Anotar quantos ramais SIP estão online no servidor antigo (antes de desligá-lo)"
echo -e "    ${NEGRITO}4)${NC} Reverter para o IP anterior (Rollback manual via /root/reverter_ip.sh)"
echo -e "    ${NEGRITO}5)${NC} Apenas auditar onde o IP atual ($OLD_IP) está configurado (Somente leitura)"
echo -e "    ${NEGRITO}0)${NC} Cancelar e voltar"
echo ""
read -p "  Opção [1]: " MENU_OPT
MENU_OPT=${MENU_OPT:-1}

case "$MENU_OPT" in
  1) ;;
  2)
    monitorar_e_confirmar_cutover
    exit 0
    ;;
  3)
    capturar_baseline_remoto
    exit $?
    ;;
  4) executar_rollback ;;
  5)
    auditar_referencias_ip "$OLD_IP"
    echo ""
    exit 0
    ;;
  0)
    info "Saindo sem alterações."
    exit 0
    ;;
  *)
    erro "Opção inválida."
    ;;
esac

# =====================================================================
# Passo 0: Explicação Clara (Passo a Passo) + Conferência do Baseline SIP
# =====================================================================
clear
titulo "COMO VAI FUNCIONAR ESTA TROCA DE IP (LEIA COM CALMA)"
echo ""
echo -e "  ${NEGRITO}1.${NC} Primeiro, vamos anotar quantos ramais SIP estão conectados no servidor antigo."
echo -e "  ${NEGRITO}2.${NC} Depois, você desliga o servidor antigo para liberar o IP de produção."
echo -e "  ${NEGRITO}3.${NC} Este servidor novo assume o IP de produção em ${NEGRITO}modo de teste${NC} com um"
echo -e "     ${VERDE}${NEGRITO}relógio de segurança (mínimo 10 minutos)${NC}."
echo -e "  ${NEGRITO}4.${NC} Sua conexão SSH atual vai cair (isso é normal!). Você reconecta no novo IP,"
echo -e "     digita ${VERDE}${NEGRITO}confirmar-cutover${NC} e acompanha em tempo real os ramais SIP voltando."
echo -e "  ${NEGRITO}5.${NC} Se precisar de mais tempo, aperte ${NEGRITO}[+]${NC} para somar ${NEGRITO}+5 minutos${NC} quantas vezes quiser."
echo -e "  ${NEGRITO}6.${NC} Só vira definitivo quando você digitar ${NEGRITO}CONFIRMAR${NC}. Se você perder o acesso"
echo -e "     ou não confirmar a tempo, este servidor ${AMARELO}VOLTA SOZINHO${NC} para ${NEGRITO}$OLD_IP${NC}!"
echo ""

titulo "PASSO 1/5 — FOTO DOS RAMAIS SIP DO SERVIDOR ANTIGO (ANTES DE DESLIGÁ-LO)"
if [ -f "$BASELINE_DIR/meta.env" ]; then
  # shellcheck disable=SC1090
  source "$BASELINE_DIR/meta.env" 2>/dev/null || true
  echo ""
  ok "Já temos uma lista salva do servidor antigo (${ORIGEM_IP:-?}):"
  echo -e "    • Capturada em:         ${NEGRITO}${BASELINE_DATE:-?}${NC}"
  echo -e "    • Ramais SIP online:    ${VERDE}${NEGRITO}${TOTAL_RAMAIS_ONLINE:-0}${NC}"
  echo -e "    • Troncos registrados:  ${VERDE}${NEGRITO}${TOTAL_TRONCOS_REG_ONLINE:-0}${NC}"
  echo ""
  echo "  Se o servidor antigo AINDA ESTIVER LIGADO, recomendamos atualizar esta foto agora"
  echo "  para ter o número exato de quem está conectado neste instante."
  echo ""
  echo "    [1] Atualizar a foto do servidor antigo agora (se ele ainda estiver ligado)"
  echo "    [2] Usar a foto já salva acima e continuar"
  read -p "  Escolha [2]: " RESP_BASE
  RESP_BASE=${RESP_BASE:-2}
  if [ "$RESP_BASE" = "1" ]; then
    capturar_baseline_remoto "${ORIGEM_IP:-}" "${ORIGEM_PORT:-22022}" "${ORIGEM_USER:-root}" || warn "Prosseguindo com o baseline salvo anteriormente."
  fi
else
  echo ""
  warn "Ainda não há nenhuma lista salva de quantos ramais SIP estão online no servidor antigo."
  echo "  Se o servidor antigo AINDA ESTIVER LIGADO, vale muito a pena capturar agora!"
  echo ""
  echo "    [1] Capturar agora via SSH do servidor antigo (Recomendado)"
  echo "    [2] Pular (o servidor antigo já está desligado — acompanhar apenas os registros novos)"
  read -p "  Escolha [1]: " RESP_BASE
  RESP_BASE=${RESP_BASE:-1}
  if [ "$RESP_BASE" = "1" ]; then
    capturar_baseline_remoto || warn "Não foi possível capturar agora. Você ainda poderá ver os ramais registrando no servidor novo."
  fi
fi

# =====================================================================
# Passo 2: Coleta e Validação do Novo Endereço IP e Tempo de Segurança
# =====================================================================
titulo "PASSO 2/5 — DADOS DO NOVO IP E TEMPO DE SEGURANÇA"
echo ""
info "Importante: Se o servidor de produção antigo ainda estiver ligado, DESLIGUE-O agora"
info "antes de avançar para o teste de conflito de rede."
echo ""

SUGGESTED_NEW_IP=""
if [ -f "$BASELINE_DIR/meta.env" ]; then
  # shellcheck disable=SC1090
  source "$BASELINE_DIR/meta.env" 2>/dev/null || true
  if validar_ipv4 "${ORIGEM_IP:-}" && [ "${ORIGEM_IP:-}" != "$OLD_IP" ]; then
    SUGGESTED_NEW_IP="$ORIGEM_IP"
  fi
fi

while true; do
  if [ -n "$SUGGESTED_NEW_IP" ]; then
    read -p "  Novo endereço IPv4 do servidor [$SUGGESTED_NEW_IP]: " NEW_IP
    NEW_IP=${NEW_IP:-$SUGGESTED_NEW_IP}
  else
    read -p "  Novo endereço IPv4 do servidor (ex: 1.2.3.4): " NEW_IP
  fi
  NEW_IP=$(echo "$NEW_IP" | tr -d '[:space:]')
  if ! validar_ipv4 "$NEW_IP"; then
    warn "Endereço IPv4 inválido ('$NEW_IP'). Use o formato X.X.X.X."
    continue
  fi
  if [ "$NEW_IP" = "$OLD_IP" ]; then
    warn "O novo IP informado ($NEW_IP) é idêntico ao IP atual ($OLD_IP)."
    continue
  fi
  if [[ "$NEW_IP" =~ ^127\. ]] || [ "$NEW_IP" = "0.0.0.0" ]; then
    warn "Endereço reservado não permitido ($NEW_IP)."
    continue
  fi
  break
done

while true; do
  read -p "  Prefixo CIDR (ex: 24) ou Máscara [$OLD_PREFIX]: " INPUT_MASK
  INPUT_MASK=${INPUT_MASK:-$OLD_PREFIX}
  INPUT_MASK=$(echo "$INPUT_MASK" | tr -d '[:space:]/')
  if [[ "$INPUT_MASK" =~ ^[0-9]{1,2}$ ]] && [ "$INPUT_MASK" -ge 8 ] && [ "$INPUT_MASK" -le 32 ]; then
    NEW_PREFIX="$INPUT_MASK"
    NEW_NETMASK=$(prefix_para_netmask "$NEW_PREFIX")
    break
  elif validar_ipv4 "$INPUT_MASK"; then
    CONV_PREFIX=$(netmask_para_prefix "$INPUT_MASK")
    if [ -n "$CONV_PREFIX" ]; then
      NEW_PREFIX="$CONV_PREFIX"
      NEW_NETMASK="$INPUT_MASK"
      break
    fi
  fi
  warn "Informe um prefixo CIDR válido entre 8 e 32 (ex: 24) ou máscara (ex: 255.255.255.0)."
done

while true; do
  read -p "  Gateway padrão [$OLD_GW]: " NEW_GW
  NEW_GW=${NEW_GW:-$OLD_GW}
  NEW_GW=$(echo "$NEW_GW" | tr -d '[:space:]')
  if validar_ipv4 "$NEW_GW"; then
    break
  fi
  warn "Gateway inválido ('$NEW_GW'). Informe um IPv4 válido."
done

read -p "  Servidores DNS separados por espaço [$OLD_DNS]: " NEW_DNS
NEW_DNS=${NEW_DNS:-$OLD_DNS}

DEFAULT_AST_IP="$NEW_IP"
read -p "  IP Externo SIP/RTP no Asterisk (external_media_address/externip) [$DEFAULT_AST_IP]: " NEW_AST_IP
NEW_AST_IP=${NEW_AST_IP:-$DEFAULT_AST_IP}
NEW_AST_IP=$(echo "$NEW_AST_IP" | tr -d '[:space:]')
validar_ipv4 "$NEW_AST_IP" || erro "IP externo SIP/RTP inválido: $NEW_AST_IP"

echo ""
info "Tempo inicial de segurança (Deadman Switch) antes da reversão automática:"
echo "  (Mínimo obrigatório: ${MIN_DEADMAN_MIN} minutos. Depois que o IP trocar, você poderá"
echo "   aumentar de +${STEP_EXTEND_MIN} em +${STEP_EXTEND_MIN} minutos quantas vezes precisar até confirmar.)"
while true; do
  read -p "  Tempo inicial em minutos [${MIN_DEADMAN_MIN}]: " DEADMAN_MIN
  DEADMAN_MIN=${DEADMAN_MIN:-$MIN_DEADMAN_MIN}
  DEADMAN_MIN=$(echo "$DEADMAN_MIN" | tr -d '[:space:]')
  if [[ "$DEADMAN_MIN" =~ ^[0-9]+$ ]] && [ "$DEADMAN_MIN" -ge "$MIN_DEADMAN_MIN" ] && [ "$DEADMAN_MIN" -le 180 ]; then
    break
  fi
  warn "Informe um número inteiro entre ${MIN_DEADMAN_MIN} e 180 minutos."
done

# =====================================================================
# Passo 3: Verificação Anti-Conflito de IP na Rede (Ping / ARP)
# =====================================================================
titulo "PASSO 3/5 — VERIFICAÇÃO SE O SERVIDOR ANTIGO JÁ ESTÁ DESLIGADO"

while true; do
  info "Verificando se o IP $NEW_IP está livre na rede (testando ICMP/ARP)..."
  CONFLITO_DETECTADO=0

  if ping -c 2 -W 1 "$NEW_IP" >/dev/null 2>&1; then
    CONFLITO_DETECTADO=1
  elif command -v arping >/dev/null 2>&1 && arping -c 2 -w 1 -I "$IFACE" "$NEW_IP" >/dev/null 2>&1; then
    CONFLITO_DETECTADO=1
  fi

  if [ "$CONFLITO_DETECTADO" -eq 1 ]; then
    echo ""
    warn "ALERTA CRÍTICO: O IP $NEW_IP AINDA ESTÁ RESPONDENDO NA REDE AGORA!"
    warn "Isso indica que o servidor de produção antigo AINDA ESTÁ LIGADO com este IP."
    warn "Trocar o IP agora causará conflito de IP (ARP duplicado) e queda das chamadas."
    echo ""
    echo "    [T] Testar novamente (desligue a máquina de produção antiga e escolha T)"
    echo "    [F] Forçar a troca mesmo assim (NÃO recomendado)"
    echo "    [C] Cancelar operação"
    read -p "  Escolha [T/f/c]: " RESP_CONFLITO
    RESP_CONFLITO=${RESP_CONFLITO:-T}
    case "$RESP_CONFLITO" in
      [Tt]) continue ;;
      [Ff])
        warn "Prosseguindo por decisão explícita do operador apesar de resposta no IP $NEW_IP."
        break
        ;;
      *)
        erro "Operação cancelada para evitar conflito de IP."
        ;;
    esac
  else
    ok "O IP $NEW_IP não respondeu na rede (máquina antiga desligada / IP livre para cutover)."
    break
  fi
done

# =====================================================================
# Passo 4: Auditoria e Confirmação Final do Plano
# =====================================================================
auditar_referencias_ip "$OLD_IP"

titulo "PASSO 4/5 — CONFIRMAÇÃO DO PLANO DE TROCA DE IP"
echo ""
echo -e "  • Interface de Rede:       ${NEGRITO}$IFACE${NC} ($NET_BACKEND)"
echo -e "  • Endereço IPv4:           ${AMARELO}$OLD_IP/$OLD_PREFIX${NC} ➔ ${VERDE}${NEGRITO}$NEW_IP/$NEW_PREFIX${NC} ($NEW_NETMASK)"
echo -e "  • Gateway Padrão:          ${AMARELO}$OLD_GW${NC} ➔ ${VERDE}$NEW_GW${NC}"
echo -e "  • Servidores DNS:          ${VERDE}$NEW_DNS${NC}"
echo -e "  • IP Externo Asterisk:     ${VERDE}$NEW_AST_IP${NC}"
echo -e "  • Reversão Automática:     ${VERDE}${NEGRITO}${DEADMAN_MIN} minutos${NC} (extensível em +${STEP_EXTEND_MIN} min até você confirmar)"
echo -e "  • Script de Rollback:      ${NEGRITO}/root/reverter_ip.sh${NC} (gerado automaticamente)"
echo ""
warn "ATENÇÃO: Assim que o novo IP for ativado, esta janela SSH em $OLD_IP vai travar/cair."
info "Isso é normal! Em seguida, conecte no novo IP e digite: confirmar-cutover"
echo ""
confirma "Confirma iniciar a troca de IP de $OLD_IP para $NEW_IP em modo seguro (${DEADMAN_MIN} min)?"

# =====================================================================
# Backup Completo, Script de Rollback e Watchdog do Deadman Switch
# =====================================================================
titulo "PASSO 5/5 — BACKUP, WATCHDOG DE SEGURANÇA E APLICAÇÃO DO NOVO IP"

# Garante arping instalado para enviar Gratuitous ARP em broadcast (evita cache ARP velho na rede local)
if ! command -v arping >/dev/null 2>&1; then
  info "Instalando iputils-arping para atualizar o cache ARP da rede automaticamente na virada..."
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y iputils-arping >/dev/null 2>&1 \
      && ok "iputils-arping instalado (Gratuitous ARP habilitado)." \
      || warn "Não foi possível instalar iputils-arping automaticamente (seguirá apenas com ping ao gateway)."
  fi
else
  ok "arping disponível (Gratuitous ARP será enviado na virada)."
fi

BKP_DIR="/root/backup-troca-ip-$TIMESTAMP"
mkdir -p "$BKP_DIR/etc_asterisk" "$BKP_DIR/network" "$BKP_DIR/apache2"
chmod 700 "$BKP_DIR"

[ -f /etc/network/interfaces ] && cp -a /etc/network/interfaces "$BKP_DIR/network/"
[ -d /etc/network/interfaces.d ] && cp -a /etc/network/interfaces.d "$BKP_DIR/network/"
[ -d /etc/netplan ] && cp -a /etc/netplan "$BKP_DIR/network/"
[ -f /etc/hosts ] && cp -a /etc/hosts "$BKP_DIR/network/hosts"
cp -a /etc/asterisk/*.conf "$BKP_DIR/etc_asterisk/" 2>/dev/null || true
[ -f /etc/fail2ban/jail.local ] && cp -a /etc/fail2ban/jail.local "$BKP_DIR/network/jail.local"
[ -f /etc/ssh/sshd_config ] && cp -a /etc/ssh/sshd_config "$BKP_DIR/network/sshd_config"

cat << EOF_REVERT > /root/reverter_ip.sh
#!/bin/bash
# =====================================================================
# Script de Rollback Automático — Gerado por trocar_ip_servidor.sh v2.0
# DATA_BACKUP: $TIMESTAMP
# IP_ANTERIOR: $OLD_IP/$OLD_PREFIX (Gateway: $OLD_GW)
# IP_ATUAL:    $NEW_IP/$NEW_PREFIX (Gateway: $NEW_GW)
# =====================================================================
set -o pipefail
[ "\$EUID" -ne 0 ] && { echo "Execute como root: bash /root/reverter_ip.sh"; exit 1; }

FROM_DEADMAN=0
[ "\${1:-}" = "--from-deadman" ] && FROM_DEADMAN=1

# Limpa estado do deadman switch e banner de login
if [ "\$FROM_DEADMAN" -eq 0 ] && [ -f "$CUTOVER_STATE_DIR/deadman.pid" ]; then
  W_PID=\$(cat "$CUTOVER_STATE_DIR/deadman.pid" 2>/dev/null | tr -d '[:space:]')
  if [ -n "\$W_PID" ] && [ "\$W_PID" != "\$\$" ] && [ "\$W_PID" != "\$PPID" ]; then
    kill "\$W_PID" 2>/dev/null || true
  fi
fi
rm -rf "$CUTOVER_STATE_DIR" 2>/dev/null || true
rm -f "$BANNER_FILE" "$HELPER_BIN" 2>/dev/null || true

echo "[\$(date '+%Y-%m-%d %H:%M:%S')] Restaurando configurações de rede e Asterisk de $BKP_DIR..." | tee -a "$LOG_FILE"
[ -f "$BKP_DIR/network/interfaces" ] && cp -a "$BKP_DIR/network/interfaces" /etc/network/interfaces
[ -d "$BKP_DIR/network/interfaces.d" ] && cp -a "$BKP_DIR/network/interfaces.d/"* /etc/network/interfaces.d/ 2>/dev/null || true
[ -d "$BKP_DIR/network/netplan" ] && cp -a "$BKP_DIR/network/netplan/"* /etc/netplan/ 2>/dev/null || true
[ -f "$BKP_DIR/network/hosts" ] && cp -a "$BKP_DIR/network/hosts" /etc/hosts
[ -f "$BKP_DIR/network/jail.local" ] && cp -a "$BKP_DIR/network/jail.local" /etc/fail2ban/jail.local
[ -f "$BKP_DIR/network/sshd_config" ] && cp -a "$BKP_DIR/network/sshd_config" /etc/ssh/sshd_config
cp -a "$BKP_DIR/etc_asterisk/"*.conf /etc/asterisk/ 2>/dev/null || true

chown asterisk:asterisk /etc/asterisk/*_magnus*.conf 2>/dev/null || true
chmod 664 /etc/asterisk/*_magnus*.conf 2>/dev/null || true

echo "Revertendo banco mbilling de $NEW_IP para $OLD_IP..." | tee -a "$LOG_FILE"
if mysql -u root -e "SELECT 1;" >/dev/null 2>&1; then
  mysql -u root -D mbilling -e "
    UPDATE pkg_servers SET host='$OLD_IP' WHERE host='$NEW_IP';
    UPDATE pkg_configuration SET config_value=REPLACE(config_value, '$NEW_IP', '$OLD_IP') WHERE config_value LIKE '%$NEW_IP%';
    UPDATE pkg_did_destination SET destination=REPLACE(destination, '@$NEW_IP', '@$OLD_IP') WHERE destination LIKE '%@$NEW_IP%';
  " 2>/dev/null || true
elif [ -f /root/passwordMysql.log ]; then
  RPW=\$(cat /root/passwordMysql.log | tr -d '[:space:]')
  MYSQL_PWD="\$RPW" mysql -u root -D mbilling -e "
    UPDATE pkg_servers SET host='$OLD_IP' WHERE host='$NEW_IP';
    UPDATE pkg_configuration SET config_value=REPLACE(config_value, '$NEW_IP', '$OLD_IP') WHERE config_value LIKE '%$NEW_IP%';
    UPDATE pkg_did_destination SET destination=REPLACE(destination, '@$NEW_IP', '@$OLD_IP') WHERE destination LIKE '%@$NEW_IP%';
  " 2>/dev/null || true
fi

echo "Aplicando retorno do IP $OLD_IP/$OLD_PREFIX na interface $IFACE em segundo plano..." | tee -a "$LOG_FILE"
nohup bash -c '
  sleep 1
  ip addr add "$OLD_IP/$OLD_PREFIX" dev "$IFACE" 2>/dev/null || true
  ip addr del "$NEW_IP/$NEW_PREFIX" dev "$IFACE" 2>/dev/null || true
  ip route replace default via "$OLD_GW" dev "$IFACE" 2>/dev/null || true
  if command -v netplan >/dev/null 2>&1 && ls /etc/netplan/*.y*ml >/dev/null 2>&1; then
    netplan apply 2>/dev/null || true
  fi
  if command -v arping >/dev/null 2>&1; then
    arping -c 3 -A -I "$IFACE" "$OLD_IP" 2>/dev/null || true
    arping -c 3 -U -I "$IFACE" "$OLD_IP" 2>/dev/null || true
  fi
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
  systemctl restart mariadb asterisk apache2 fail2ban 2>/dev/null || true
  echo "[\$(date "+%Y-%m-%d %H:%M:%S")] Rollback concluído: servidor retornou para $OLD_IP." >> "$LOG_FILE"
' >> "$LOG_FILE" 2>&1 </dev/null &
disown 2>/dev/null || true

echo ""
echo "Rollback disparado! Em poucos segundos este servidor voltará para $OLD_IP."
echo "Reconecte em: ssh -p $SSH_PORT root@$OLD_IP"
echo "Depois disso, o IP $NEW_IP estará livre caso precise religar o servidor antigo."
EOF_REVERT

chmod 700 /root/reverter_ip.sh
ok "Backup salvo em $BKP_DIR"
ok "Script de rollback de emergência criado em /root/reverter_ip.sh"
log_msg "Backup criado em $BKP_DIR e script /root/reverter_ip.sh gerado ($OLD_IP -> $NEW_IP, deadman ${DEADMAN_MIN}m)."

# =====================================================================
# Atualização dos Arquivos de Configuração e Banco de Dados
# =====================================================================

# 5.1 Desativar sobrescrita de rede do Cloud-Init se existir
if [ -d /etc/cloud/cloud.cfg.d ]; then
  echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
  ok "Cloud-init bloqueado para não sobrescrever o IP estático no próximo boot."
fi

# 5.2 Atualizar arquivos de rede do Linux
if [ "$NET_BACKEND" = "interfaces" ]; then
  NET_MODIFIED=0
  for NETF in /etc/network/interfaces /etc/network/interfaces.d/*; do
    [ -f "$NETF" ] || continue
    if grep -q "$OLD_IP" "$NETF" 2>/dev/null; then
      sed -i "s/\b${OLD_IP//./\\.}\b/$NEW_IP/g" "$NETF"
      if [ -n "$OLD_GW" ] && [ "$OLD_GW" != "$NEW_GW" ]; then
        sed -i "s/\b${OLD_GW//./\\.}\b/$NEW_GW/g" "$NETF"
      fi
      if [ "$OLD_NETMASK" != "$NEW_NETMASK" ]; then
        sed -i "s/\b${OLD_NETMASK//./\\.}\b/$NEW_NETMASK/g" "$NETF"
      fi
      sed -i "s|${NEW_IP}/${OLD_PREFIX}|${NEW_IP}/${NEW_PREFIX}|g" "$NETF"
      NET_MODIFIED=1
      ok "Arquivo de rede atualizado com o novo IP estático: $NETF"
    elif grep -qE "^[[:space:]]*iface[[:space:]]+$IFACE[[:space:]]+inet[[:space:]]+dhcp" "$NETF" 2>/dev/null; then
      sed -i -E "s|^([[:space:]]*iface[[:space:]]+$IFACE[[:space:]]+inet[[:space:]]+)dhcp.*|\1static\n    address $NEW_IP/$NEW_PREFIX\n    gateway $NEW_GW\n    dns-nameservers $NEW_DNS|" "$NETF"
      NET_MODIFIED=1
      ok "Interface $IFACE convertida de DHCP para IP estático ($NEW_IP/$NEW_PREFIX) em $NETF"
    fi
  done

  if [ "$NET_MODIFIED" -eq 0 ]; then
    cat << EOF_IFACE >> /etc/network/interfaces

auto $IFACE
iface $IFACE inet static
    address $NEW_IP/$NEW_PREFIX
    gateway $NEW_GW
    dns-nameservers $NEW_DNS
EOF_IFACE
    ok "Bloco estático adicionado para $IFACE em /etc/network/interfaces"
  fi

elif [ "$NET_BACKEND" = "netplan" ]; then
  for NPF in /etc/netplan/*.yaml /etc/netplan/*.yml; do
    [ -f "$NPF" ] || continue
    if grep -q "$OLD_IP" "$NPF" 2>/dev/null; then
      sed -i "s|${OLD_IP}/${OLD_PREFIX}|${NEW_IP}/${NEW_PREFIX}|g" "$NPF"
      sed -i "s/\b${OLD_IP//./\\.}\b/$NEW_IP/g" "$NPF"
      if [ -n "$OLD_GW" ] && [ "$OLD_GW" != "$NEW_GW" ]; then
        sed -i "s/\b${OLD_GW//./\\.}\b/$NEW_GW/g" "$NPF"
      fi
      ok "Configuração Netplan atualizada: $NPF"
    fi
  done

elif [ "$NET_BACKEND" = "nmcli" ]; then
  NM_CON=$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: -v dev="$IFACE" '$2 == dev {print $1; exit}')
  if [ -n "$NM_CON" ]; then
    nmcli connection modify "$NM_CON" ipv4.method manual ipv4.addresses "$NEW_IP/$NEW_PREFIX" ipv4.gateway "$NEW_GW" ipv4.dns "$NEW_DNS" >/dev/null 2>&1 || warn "Aviso ao atualizar perfil NetworkManager."
    ok "Perfil NetworkManager '$NM_CON' configurado para $NEW_IP/$NEW_PREFIX"
  fi
fi

# 5.3 Atualizar /etc/hosts e /etc/resolv.conf
if [ -f /etc/hosts ] && grep -q "$OLD_IP" /etc/hosts 2>/dev/null; then
  sed -i "s/\b${OLD_IP//./\\.}\b/$NEW_IP/g" /etc/hosts
  ok "Arquivo /etc/hosts atualizado ($OLD_IP ➔ $NEW_IP)."
fi

if [ -n "$NEW_DNS" ] && [ ! -L /etc/resolv.conf ]; then
  : > /etc/resolv.conf
  for DNS_SRV in $NEW_DNS; do
    echo "nameserver $DNS_SRV" >> /etc/resolv.conf
  done
  ok "Servidores DNS atualizados em /etc/resolv.conf ($NEW_DNS)."
fi

# 5.4 Atualizar Asterisk (PJSIP / chan_sip / RTP)
for ASTF in /etc/asterisk/*.conf; do
  [ -f "$ASTF" ] || continue
  CHANGED_AST=0
  if grep -q "$OLD_IP" "$ASTF" 2>/dev/null; then
    sed -i "s/\b${OLD_IP//./\\.}\b/$NEW_AST_IP/g" "$ASTF"
    CHANGED_AST=1
  fi
  if grep -qE "^[[:space:]]*(external_media_address|external_signaling_address|externip|externaddr)[[:space:]]*=" "$ASTF" 2>/dev/null; then
    sed -i -E "s|^([[:space:]]*(external_media_address|external_signaling_address|externip|externaddr)[[:space:]]*=[[:space:]]*)[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|\1$NEW_AST_IP|g" "$ASTF"
    CHANGED_AST=1
  fi
  [ "$CHANGED_AST" -eq 1 ] && ok "Asterisk atualizado ($NEW_AST_IP): $ASTF"
done

# Garantir permissões obrigatórias 664 nos *_magnus*.conf (Bug 2 MAGNUS_BUGS.md)
chown asterisk:asterisk /etc/asterisk/*_magnus*.conf 2>/dev/null || true
chmod 664 /etc/asterisk/*_magnus*.conf 2>/dev/null || true
usermod -aG asterisk www-data 2>/dev/null || true
ok "Permissões 664 (asterisk:asterisk) garantidas em /etc/asterisk/*_magnus*.conf"

# 5.5 Atualizar Banco de Dados mbilling
if [ "$DB_READY" -eq 1 ]; then
  mysql_run -e "
    UPDATE pkg_servers SET host='$NEW_IP' WHERE host='$OLD_IP';
    UPDATE pkg_configuration SET config_value=REPLACE(config_value, '$OLD_IP', '$NEW_IP') WHERE config_value LIKE '%$OLD_IP%';
    UPDATE pkg_did_destination SET destination=REPLACE(destination, '@$OLD_IP', '@$NEW_IP') WHERE destination LIKE '%@$OLD_IP%';
  " 2>/dev/null && ok "Referências ao IP atualizadas no banco mbilling (pkg_servers, pkg_configuration, pkg_did_destination)." || warn "Aviso ao atualizar referências no banco mbilling."
fi

# 5.6 Atualizar Fail2ban, Apache e SSH (se referenciavam o IP antigo)
for F2BF in /etc/fail2ban/jail.local /etc/fail2ban/jail.d/*.conf; do
  [ -f "$F2BF" ] || continue
  if grep -q "$OLD_IP" "$F2BF" 2>/dev/null; then
    sed -i "s/\b${OLD_IP//./\\.}\b/$NEW_IP/g" "$F2BF"
    ok "Fail2ban atualizado ($OLD_IP ➔ $NEW_IP): $F2BF"
  fi
done

for APF in /etc/apache2/sites-available/*.conf /etc/apache2/conf-available/*.conf; do
  [ -f "$APF" ] || continue
  if grep -q "$OLD_IP" "$APF" 2>/dev/null; then
    sed -i "s/\b${OLD_IP//./\\.}\b/$NEW_IP/g" "$APF"
    ok "Configuração do Apache atualizada: $APF"
  fi
done

for SSHF in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
  [ -f "$SSHF" ] || continue
  if grep -qE "^[[:space:]]*ListenAddress[[:space:]]+$OLD_IP" "$SSHF" 2>/dev/null; then
    sed -i "s/\b${OLD_IP//./\\.}\b/$NEW_IP/g" "$SSHF"
    ok "ListenAddress do SSH atualizado em: $SSHF"
  fi
done

# =====================================================================
# Preparação do Deadman Switch Extensível, Comando de Atalho e Banner SSH
# =====================================================================
mkdir -p "$CUTOVER_STATE_DIR"
chmod 700 "$CUTOVER_STATE_DIR"

START_EPOCH=$(date +%s)
# Soma +3s da transição inicial para o usuário ter exatamente os minutos escolhidos
DEADLINE_EPOCH=$((START_EPOCH + DEADMAN_MIN * 60 + 3))

echo "1" > "$CUTOVER_STATE_DIR/active"
echo "$DEADLINE_EPOCH" > "$CUTOVER_STATE_DIR/deadline.epoch"
echo "0" > "$CUTOVER_STATE_DIR/extend_count"

cat << EOF_STATE > "$CUTOVER_STATE_DIR/state.env"
CUTOVER_OLD_IP="$OLD_IP"
CUTOVER_NEW_IP="$NEW_IP"
CUTOVER_SSH_PORT="$SSH_PORT"
CUTOVER_DEADMAN_INIT_MIN="$DEADMAN_MIN"
CUTOVER_STARTED_AT="$(date '+%d/%m/%Y %H:%M:%S')"
CUTOVER_LOG_FILE="$LOG_FILE"
EOF_STATE
chmod 600 "$CUTOVER_STATE_DIR"/* 2>/dev/null || true

# Atalho simples de uma palavra para o operador leigo ao reconectar no SSH
cat << EOF_HELPER > "$HELPER_BIN"
#!/bin/bash
exec bash "$SCRIPT_SELF_PATH" --monitor "\$@"
EOF_HELPER
chmod 755 "$HELPER_BIN"

# Banner automático exibido assim que o operador reconectar via SSH no novo IP
cat << 'EOF_BANNER' > "$BANNER_FILE"
case "$-" in
  *i*)
    if [ -f "/var/lib/magnus-utils/cutover-active/active" ] && [ -f "/var/lib/magnus-utils/cutover-active/state.env" ]; then
      _CUT_NOW=$(date +%s)
      _CUT_DL=$(cat /var/lib/magnus-utils/cutover-active/deadline.epoch 2>/dev/null | tr -d '[:space:]')
      _CUT_REM=$(( ${_CUT_DL:-0} - _CUT_NOW ))
      [ "$_CUT_REM" -lt 0 ] && _CUT_REM=0
      _CUT_M=$((_CUT_REM / 60))
      _CUT_S=$((_CUT_REM % 60))
      . /var/lib/magnus-utils/cutover-active/state.env 2>/dev/null || true
      printf "\n"
      printf "\033[1;33m╔══════════════════════════════════════════════════════════════════════╗\033[0m\n"
      printf "\033[1;33m║  ⏳ TROCA DE IP EM PERÍODO DE TESTE (REVERSÃO AUTOMÁTICA ATIVA!)     ║\033[0m\n"
      printf "\033[1;33m╚══════════════════════════════════════════════════════════════════════╝\033[0m\n"
      printf "  • IP em teste: \033[1;32m%s\033[0m   |   Volta sozinho para \033[1;33m%s\033[0m em \033[1;31m%02d min %02d seg\033[0m\n\n" "${CUTOVER_NEW_IP:-?}" "${CUTOVER_OLD_IP:-?}" "$_CUT_M" "$_CUT_S"
      printf "  👉 Digite agora o comando abaixo para ver os ramais SIP voltando,\n"
      printf "     aumentar o tempo (+5 min), confirmar em definitivo ou reverter:\n\n"
      printf "        \033[1;32mconfirmar-cutover\033[0m\n\n"
    fi
    ;;
esac
EOF_BANNER
chmod 644 "$BANNER_FILE"

# Watchdog independente em segundo plano (respeita extensões de +5 min em tempo real)
cat << EOF_WATCHDOG > "$CUTOVER_STATE_DIR/watchdog.sh"
#!/bin/bash
echo "\$\$" > "$CUTOVER_STATE_DIR/deadman.pid"
echo "[\$(date '+%Y-%m-%d %H:%M:%S')] Deadman switch armado (prazo inicial: ${DEADMAN_MIN} min)." >> "$LOG_FILE"
while [ -f "$CUTOVER_STATE_DIR/active" ]; do
  NOW=\$(date +%s)
  DL=\$(cat "$CUTOVER_STATE_DIR/deadline.epoch" 2>/dev/null | tr -d '[:space:]')
  if [ -n "\$DL" ] && [ "\$DL" -gt 0 ] 2>/dev/null && [ "\$NOW" -ge "\$DL" ]; then
    echo "[\$(date '+%Y-%m-%d %H:%M:%S')] PRAZO DO DEADMAN SWITCH ESGOTADO SEM CONFIRMAÇÃO! Acionando /root/reverter_ip.sh..." >> "$LOG_FILE"
    rm -f "$CUTOVER_STATE_DIR/active"
    bash /root/reverter_ip.sh --from-deadman >> "$LOG_FILE" 2>&1
    exit 0
  fi
  sleep 5
done
echo "[\$(date '+%Y-%m-%d %H:%M:%S')] Deadman switch encerrado (cutover confirmado ou cancelado)." >> "$LOG_FILE"
EOF_WATCHDOG
chmod 700 "$CUTOVER_STATE_DIR/watchdog.sh"

nohup bash "$CUTOVER_STATE_DIR/watchdog.sh" >>"$LOG_FILE" 2>&1 </dev/null &
disown 2>/dev/null || true

ok "Deadman Switch ativado (${DEADMAN_MIN} minutos — extensível em degraus de +${STEP_EXTEND_MIN} min)."
ok "Atalho 'confirmar-cutover' e aviso automático de login SSH configurados."
log_msg "Arquivos e banco atualizados de $OLD_IP para $NEW_IP. Deadman switch ativo (${DEADMAN_MIN}m). Disparando transição da interface $IFACE."

# =====================================================================
# Transição Atômica da Interface de Rede em Background (imune a queda SSH)
# =====================================================================
echo ""
echo -e "${VERDE}${NEGRITO}╔══════════════════════════════════════════════════════════════════════╗${NC}"
echo -e "${VERDE}${NEGRITO}║       ✓ TUDO PRONTO! O IP VAI TROCAR EM 3 SEGUNDOS (MODO TESTE)     ║${NC}"
echo -e "${VERDE}${NEGRITO}╚══════════════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${NEGRITO}SIGA ESTES 4 PASSOS SIMPLES AGORA:${NC}"
echo ""
echo -e "  ${NEGRITO}Passo 1:${NC} Esta janela vai travar/desconectar em 3 segundos. ${VERDE}Isso é normal!${NC}"
echo ""
echo -e "  ${NEGRITO}Passo 2:${NC} Abra seu terminal e reconecte usando o NOVO IP:"
echo -e "           ${VERDE}${NEGRITO}ssh -p $SSH_PORT root@$NEW_IP${NC}"
echo ""
echo -e "  ${NEGRITO}Passo 3:${NC} Assim que entrar, digite apenas:"
echo -e "           ${VERDE}${NEGRITO}confirmar-cutover${NC}"
echo "           (Lá você verá quantos ramais SIP já voltaram, poderá apertar [+]"
echo "            para somar +5 min quantas vezes precisar e só tornará o IP"
echo "            definitivo quando digitar CONFIRMAR.)"
echo ""
echo -e "  ${NEGRITO}Passo 4:${NC} ${AMARELO}Segurança automática:${NC} se você NÃO confirmar em ${NEGRITO}${DEADMAN_MIN} minutos${NC}"
echo -e "           (ou perder o acesso), este servidor ${NEGRITO}VOLTA SOZINHO para $OLD_IP${NC}!"
echo ""

cat << EOF_APPLY > "$CUTOVER_STATE_DIR/apply_ip.sh"
#!/bin/bash
sleep 3
echo "[\$(date '+%Y-%m-%d %H:%M:%S')] Iniciando transição de rede em $IFACE: $OLD_IP -> $NEW_IP" >> "$LOG_FILE"

# Encerra cliente DHCP caso a máquina tivesse subido via DHCP inicialmente (usa -x para nunca matar o próprio script)
pkill -x dhclient 2>/dev/null || true
pkill -x dhcpcd 2>/dev/null || true

# Adiciona o novo IP e gateway e remove o IP antigo da interface
ip addr add "$NEW_IP/$NEW_PREFIX" dev "$IFACE" 2>>"$LOG_FILE" || true
ip route replace default via "$NEW_GW" dev "$IFACE" 2>>"$LOG_FILE" || true
ip addr del "$OLD_IP/$OLD_PREFIX" dev "$IFACE" 2>>"$LOG_FILE" || true

if [ "$NET_BACKEND" = "netplan" ] && command -v netplan >/dev/null 2>&1; then
  netplan apply >>"$LOG_FILE" 2>&1 || true
elif [ "$NET_BACKEND" = "nmcli" ] && command -v nmcli >/dev/null 2>&1; then
  nmcli device reapply "$IFACE" >>"$LOG_FILE" 2>&1 || true
fi

# Envia Gratuitous ARP para atualizar imediatamente o switch / bridge Proxmox / roteador
if command -v arping >/dev/null 2>&1; then
  arping -c 3 -A -I "$IFACE" "$NEW_IP" >>"$LOG_FILE" 2>&1 || true
  arping -c 3 -U -I "$IFACE" "$NEW_IP" >>"$LOG_FILE" 2>&1 || true
fi
ping -c 2 -W 1 "$NEW_GW" >>"$LOG_FILE" 2>&1 || true

# Reinicia serviços para assumirem o novo socket/IP
systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
systemctl restart mariadb 2>>"$LOG_FILE" || true
systemctl restart apache2 2>>"$LOG_FILE" || true
systemctl restart asterisk 2>>"$LOG_FILE" || true
systemctl restart fail2ban 2>>"$LOG_FILE" || true

echo "[\$(date '+%Y-%m-%d %H:%M:%S')] Cutover de IP aplicado em modo de teste para $NEW_IP (aguardando confirmação do operador)." >> "$LOG_FILE"
EOF_APPLY
chmod 700 "$CUTOVER_STATE_DIR/apply_ip.sh"

nohup bash "$CUTOVER_STATE_DIR/apply_ip.sh" >>"$LOG_FILE" 2>&1 </dev/null &
disown 2>/dev/null || true

exit 0
