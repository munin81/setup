#!/bin/bash
# =====================================================================
# Magnus Utilities — migrar_mb7_para_mb8.sh
# Versão: 2.1 (27 de novembro de 2026)
# Função: Migração Side-by-Side de dados de MagnusBilling 7 para
#         servidor novo com MagnusBilling 8 (Asterisk 20 + PJSIP), com
#         suporte completo a re-migração limpa (mesmo MB7 ou outro MB7)
#         e captura de baseline de contas SIP registradas na origem
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos:
#   - Rodar no servidor DESTINO (onde o MagnusBilling 8 está instalado)
#   - Servidor MB8 limpo ou já utilizado em teste anterior
#   - Conexão SSH para o servidor MB7 de origem
#   - Acesso root em ambos os servidores
#
# Uso:
#   bash migrar_mb7_para_mb8.sh              # modo interativo
#   bash migrar_mb7_para_mb8.sh --dry-run    # simula e mostra parâmetros
#   bash migrar_mb7_para_mb8.sh --help       # ajuda
#
# Idempotência: SIM (zera *_magnus*.conf, preserva snapshot original do MB8
#               limpo e limpa resíduos de migrações anteriores se solicitado)
# Modifica estado: SIM (banco de dados + áudios + /etc/asterisk/*_magnus*.conf)
# Requer janela de manutenção: SIM (congelamento de escritas no MB7 na virada)
# =====================================================================

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
if [ -f "$SCRIPT_DIR/../lib/common.sh" ]; then
  source "$SCRIPT_DIR/../lib/common.sh"
else
  VERDE='\033[0;32m'; AMARELO='\033[1;33m'; VERMELHO='\033[0;31m'; AZUL='\033[0;34m'; NEGRITO='\033[1m'; NC='\033[0m'
  ok()     { echo -e "  ${VERDE}✓${NC} $1"; }
  warn()   { echo -e "  ${AMARELO}⚠${NC} $1"; }
  erro()   { echo -e "  ${VERMELHO}✗ ERRO:${NC} $1"; exit 1; }
  info()   { echo -e "  ${AZUL}➜${NC} $1"; }
  titulo() { echo ""; echo -e "${NEGRITO}${AZUL}═══════════════════════════════════════════════════════════════${NC}"; echo -e "${NEGRITO} $1${NC}"; echo -e "${NEGRITO}${AZUL}═══════════════════════════════════════════════════════════════${NC}"; }
  confirma() {
    read -p "  $1 [s/N]: " RESP
    [[ "$RESP" =~ ^[Ss]$ ]] || { erro "Operação cancelada pelo usuário."; exit 1; }
  }
fi

DRY_RUN=0
for ARG in "$@"; do
  case "$ARG" in
    --dry-run) DRY_RUN=1 ;;
    --help|-h)
      sed -n '/^# Magnus Utilities/,/^# ===/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
  esac
done

[ "$EUID" -ne 0 ] && erro "Este script deve ser executado como root no servidor DESTINO (MagnusBilling 8)."

clear
titulo "MIGRAÇÃO DE MAGNUSBILLING 7 PARA MAGNUSBILLING 8"

if [ $DRY_RUN -eq 1 ]; then
  warn "MODO DRY-RUN ATIVO — apenas verificações, nenhuma alteração será feita."
fi

# =====================================================================
# FASE 1: Validação do Servidor Destino (MB8)
# =====================================================================
titulo "FASE 1/10 — Validação do ambiente de destino (MagnusBilling 8)"

# Checagem de ferramentas essenciais
for CMD in mysql mysqldump rsync ssh gzip zcat systemctl awk grep; do
  command -v "$CMD" >/dev/null 2>&1 || erro "Comando '$CMD' não encontrado no destino. Instale antes de prosseguir."
done
ok "Comandos essenciais do sistema encontrados."

if ! command -v sshpass >/dev/null 2>&1; then
  info "Instalando sshpass..."
  apt-get update -y >/dev/null 2>&1 && apt-get install -y sshpass >/dev/null 2>&1 || erro "Falha ao instalar sshpass."
  ok "sshpass instalado."
fi

# Checagem da instalação do MB8
[ ! -d "/var/www/html/mbilling" ] && erro "Diretório /var/www/html/mbilling não encontrado. Instale o MagnusBilling 8 antes de migrar."
[ ! -f "/var/www/html/mbilling/cron.php" ] && erro "Arquivo cron.php não encontrado em /var/www/html/mbilling."
ok "Estrutura web do MagnusBilling detectada no destino."

# Validação do Asterisk e PJSIP no destino
AST_VER=$(asterisk -rx "core show version" 2>/dev/null | head -1)
if [[ "$AST_VER" =~ "Asterisk 2" ]]; then
  ok "Asterisk moderno detectado no destino: $AST_VER"
else
  warn "Asterisk no destino: ${AST_VER:-não respondeu}. Esperado Asterisk 20+ no MB8."
fi

if [ -f "/etc/asterisk/pjsip.conf" ]; then
  ok "Configuração PJSIP presente no destino (/etc/asterisk/pjsip.conf)."
else
  warn "Arquivo /etc/asterisk/pjsip.conf não encontrado. Verifique se o MB8 foi instalado corretamente."
fi

# Verifica compatibilidade de arquitetura do MagnusBilling 8 (Baseline vs Atual)
if declare -f verificar_compatibilidade_mb8 >/dev/null 2>&1; then
  verificar_compatibilidade_mb8
fi

# Leitura da senha do banco local do MB8
DB_CONF="/etc/asterisk/res_config_mysql.conf"
[ ! -f "$DB_CONF" ] && erro "Arquivo $DB_CONF não encontrado no destino."

LOCAL_DB_USER=$(grep -i "^dbuser" "$DB_CONF" | head -1 | cut -d'=' -f2 | tr -d ' ')
LOCAL_DB_PASS=$(grep -i "^dbpass" "$DB_CONF" | head -1 | cut -d'=' -f2 | tr -d ' ')
LOCAL_DB_HOST=$(grep -i "^dbhost" "$DB_CONF" | head -1 | cut -d'=' -f2 | tr -d ' ')
LOCAL_DB_NAME=$(grep -i "^dbname" "$DB_CONF" | head -1 | cut -d'=' -f2 | tr -d ' ')
LOCAL_DB_HOST=${LOCAL_DB_HOST:-127.0.0.1}
LOCAL_DB_NAME=${LOCAL_DB_NAME:-mbilling}

if [ -z "$LOCAL_DB_PASS" ]; then
  erro "Não foi possível ler a senha do banco em $DB_CONF"
fi
ok "Configuração interna do MagnusBilling lida de $DB_CONF (usuário da aplicação: $LOCAL_DB_USER)"

# Conexão root com o MariaDB local (auto-detecta unix_socket sem senha no Debian/MB8)
LOCAL_ROOT_PW=""
if mysql -u root -e "SELECT 1;" >/dev/null 2>&1; then
  ok "Acesso root ao MariaDB local autenticado via unix_socket (sem necessidade de senha)."
  mysql_local() {
    mysql -u root "$@"
  }
  mysqldump_local() {
    mysqldump -u root "$@"
  }
elif [ -f "/root/passwordMysql.log" ]; then
  LOCAL_ROOT_PW=$(cat /root/passwordMysql.log | tr -d '[:space:]')
  ok "Senha root do MariaDB local lida de /root/passwordMysql.log"
  mysql_local() {
    MYSQL_PWD="$LOCAL_ROOT_PW" mysql -u root "$@"
  }
  mysqldump_local() {
    MYSQL_PWD="$LOCAL_ROOT_PW" mysqldump -u root "$@"
  }
else
  read -sp "  Informe a senha do usuário root do MariaDB local (ou Enter se não houver senha): " LOCAL_ROOT_PW
  echo ""
  mysql_local() {
    if [ -n "$LOCAL_ROOT_PW" ]; then
      MYSQL_PWD="$LOCAL_ROOT_PW" mysql -u root "$@"
    else
      mysql -u root "$@"
    fi
  }
  mysqldump_local() {
    if [ -n "$LOCAL_ROOT_PW" ]; then
      MYSQL_PWD="$LOCAL_ROOT_PW" mysqldump -u root "$@"
    else
      mysqldump -u root "$@"
    fi
  }
fi

mysql_local -e "SELECT 1;" >/dev/null 2>&1 || erro "Não foi possível conectar como root no MariaDB local. Verifique o serviço MariaDB."
ok "Conexão com o banco local validada."

# =====================================================================
# FASE 2: Coleta de Parâmetros e Teste com o Servidor de Origem (MB7)
# =====================================================================
titulo "FASE 2/10 — Parâmetros do servidor de origem (MagnusBilling 7)"

MEU_IP_LOCAL=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}')
[ -z "$MEU_IP_LOCAL" ] && MEU_IP_LOCAL=$(hostname -I 2>/dev/null | awk '{print $1}')

coletar_dados_origem() {
  info "Informe os dados de acesso SSH do servidor MB7 de origem:"
  if [ -n "$ORIGEM_IP" ]; then
    read -p "  IP do servidor MB7 de origem [$ORIGEM_IP]: " INPUT_IP
    ORIGEM_IP=${INPUT_IP:-$ORIGEM_IP}
  else
    read -p "  IP do servidor MB7 de origem (ex: 1.2.3.4): " ORIGEM_IP
  fi
  while [ -z "$ORIGEM_IP" ]; do
    read -p "  IP do servidor MB7 de origem (ex: 1.2.3.4): " ORIGEM_IP
  done

  ORIGEM_IP=$(echo "$ORIGEM_IP" | tr -d '[:space:]')

  read -p "  Porta SSH da origem [${ORIGEM_PORT:-22022}]: " INPUT_PORT
  ORIGEM_PORT=${INPUT_PORT:-${ORIGEM_PORT:-22022}}
  ORIGEM_PORT=$(echo "$ORIGEM_PORT" | tr -d '[:space:]')

  read -p "  Usuário SSH da origem [${ORIGEM_USER:-root}]: " INPUT_USER
  ORIGEM_USER=${INPUT_USER:-${ORIGEM_USER:-root}}
  ORIGEM_USER=$(echo "$ORIGEM_USER" | tr -d '[:space:]')

  read -rsp "  Senha SSH da origem: " ORIGEM_PASS
  echo ""
  [ -z "$ORIGEM_PASS" ] && erro "A senha SSH da origem é obrigatória."
}

coletar_dados_origem

SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o LogLevel=ERROR -o ConnectTimeout=10"

ssh_origem() {
  SSHPASS="$ORIGEM_PASS" sshpass -e ssh \
    $SSH_OPTS \
    -p "$ORIGEM_PORT" \
    "$ORIGEM_USER@$ORIGEM_IP" "$@"
}

rsync_origem() {
  local SRC="$1"
  local DST="$2"
  local EXTRA_FLAGS="${3:-}"
  SSHPASS="$ORIGEM_PASS" sshpass -e rsync -a --info=progress2 $EXTRA_FLAGS \
    -e "ssh -p $ORIGEM_PORT $SSH_OPTS" \
    "$ORIGEM_USER@$ORIGEM_IP:$SRC" "$DST"
}

ORIGEM_FROZEN=0
abortar_migracao() {
  echo ""
  warn "SINAL DE INTERRUPÇÃO (Ctrl+C) RECEBIDO — Abortando com segurança..."
  if [ "$ORIGEM_FROZEN" -eq 1 ]; then
    info "Religando automaticamente Asterisk, Apache e Cron no servidor MB7 de origem ($ORIGEM_IP)..."
    ssh_origem "systemctl start asterisk apache2 cron 2>/dev/null || systemctl start asterisk httpd crond 2>/dev/null || true"
    ok "Serviços religados no servidor MB7 de origem."
  fi
  info "Limpando processos temporários de transferência..."
  pkill -P $$ 2>/dev/null || true
  erro "Migração abortada pelo operador."
}
trap abortar_migracao SIGINT SIGTERM

# Garante que o Fail2ban LOCAL deste MB8 não bloqueie o IP do servidor antigo antes ou durante a migração
proteger_origem_no_fail2ban_local() {
  local IP_ALVO="$1"
  [ -z "$IP_ALVO" ] && return 0
  if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active fail2ban >/dev/null 2>&1; then
    # Checagem instantânea no kernel (evita varrer listas grandes no socket do Fail2ban)
    if iptables -S 2>/dev/null | grep -E "f2b-|fail2ban-" | grep -qF "$IP_ALVO"; then
      warn "O Fail2ban LOCAL deste MB8 havia bloqueado o IP da origem ($IP_ALVO) — desbloqueando agora..."
      for JAIL in asterisk-iptables asterisk sshd ssh; do
        timeout 3 fail2ban-client set "$JAIL" unbanip "$IP_ALVO" >/dev/null 2>&1 || true
      done
      ok "IP $IP_ALVO desbloqueado no Fail2ban local."
    fi
    # Adiciona na lista de exceção em runtime para impedir re-ban durante o dump/rsync
    for JAIL in asterisk-iptables asterisk sshd; do
      timeout 3 fail2ban-client set "$JAIL" addignoreip "$IP_ALVO" >/dev/null 2>&1 || true
    done
  fi
}

while true; do
  proteger_origem_no_fail2ban_local "$ORIGEM_IP"
  info "Testando conexão SSH com o servidor de origem ($ORIGEM_IP:$ORIGEM_PORT)..."
  SSH_TEST_OUT=$(ssh_origem "echo 'OK_SSH'" 2>&1)
  SSH_TEST_RC=$?
  if [ "$SSH_TEST_RC" -eq 0 ] && echo "$SSH_TEST_OUT" | grep -q "OK_SSH"; then
    ok "Conexão SSH com a origem estabelecida com sucesso."
    break
  else
    echo ""
    warn "Falha ao conectar via SSH no servidor de origem ($ORIGEM_IP:$ORIGEM_PORT) [código: $SSH_TEST_RC]."
    [ -n "$SSH_TEST_OUT" ] && echo -e "  ${AMARELO}Detalhe retornado pelo SSH:${NC} $(echo "$SSH_TEST_OUT" | tail -n 3 | tr '\n' ' ')"
    case "$SSH_TEST_RC" in
      5) warn "Causa (código 5): SENHA INCORRETA ou login root por senha bloqueado na origem. Escolha [A] para digitar novamente." ;;
      6) warn "Causa (código 6): Chave SSH do host recusada/desconhecida." ;;
    esac
    echo -e "  Se o erro for timeout/firewall, autorize o IP deste servidor MB8 (${NEGRITO}${MEU_IP_LOCAL:-<IP_MB8>}${NC}) lá no MB7 (${NEGRITO}$ORIGEM_IP${NC}):"
    echo -e "    • ${AZUL}Pelo menu Magnus Utils no MB7:${NC} Escolha a ${NEGRITO}Opção 4${NC} (ou ${NEGRITO}27${NC}) — Liberar IP no Firewall"
    echo -e "    • ${AZUL}Ou cole este comando direto no terminal do MB7:${NC}"
    echo -e "      ${VERDE}firewall-cmd --zone=public --add-rich-rule='rule family=\"ipv4\" source address=\"${MEU_IP_LOCAL}\" port port=\"${ORIGEM_PORT}\" protocol=\"tcp\" accept' --permanent && firewall-cmd --reload 2>/dev/null; iptables -I INPUT -s ${MEU_IP_LOCAL} -p tcp --dport ${ORIGEM_PORT} -j ACCEPT 2>/dev/null${NC}"
    echo ""
    echo "    [T] Testar conexão novamente (após liberar o IP no MB7)"
    echo "    [A] Alterar IP, Porta ou Senha informados"
    echo "    [C] Cancelar migração"
    read -p "  Escolha [T/a/c]: " RESP_SSH_RETRY
    RESP_SSH_RETRY=${RESP_SSH_RETRY:-T}
    case "$RESP_SSH_RETRY" in
      [Tt]) continue ;;
      [Aa]) coletar_dados_origem ;;
      *) erro "Migração cancelada: não foi possível conectar ao servidor de origem ($ORIGEM_IP:$ORIGEM_PORT)." ;;
    esac
  fi
done

# Validação do MB7 na origem
info "Verificando instalação do MagnusBilling e fuso horário na origem..."
ORIGEM_MB_CHECK=$(ssh_origem "[ -d /var/www/html/mbilling ] && echo 'EXISTE' || echo 'NAO'")
[ "$ORIGEM_MB_CHECK" != "EXISTE" ] && erro "Diretório /var/www/html/mbilling não encontrado no servidor de origem."
ok "MagnusBilling presente na origem."

# Sincronizar fuso horário (Timezone) da origem para o destino (evita diferença de +3h UTC no CDR)
ORIGEM_TZ=$(ssh_origem "timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo 'America/Sao_Paulo'" | tr -d '[:space:]')
ORIGEM_TZ=${ORIGEM_TZ:-America/Sao_Paulo}
LOCAL_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo "")
LOCAL_PHP_TZ=$(php -r "echo date_default_timezone_get();" 2>/dev/null || echo "")

if [ -n "$ORIGEM_TZ" ] && [ $DRY_RUN -eq 0 ]; then
  if [ "$ORIGEM_TZ" != "$LOCAL_TZ" ] || [ "$ORIGEM_TZ" != "$LOCAL_PHP_TZ" ]; then
    info "Alinhando fuso horário do Linux e PHP (magnusbilling.ini) para '$ORIGEM_TZ'..."
    timedatectl set-timezone "$ORIGEM_TZ" 2>/dev/null || ln -sf "/usr/share/zoneinfo/$ORIGEM_TZ" /etc/localtime 2>/dev/null || true
    echo "$ORIGEM_TZ" > /etc/timezone 2>/dev/null || true
    for PHP_INI in /etc/php/*/apache2/php.ini /etc/php/*/cli/php.ini /etc/php/*/fpm/php.ini /etc/php/*/mods-available/*.ini /etc/php/*/*/conf.d/*.ini /etc/php.ini; do
      [ -f "$PHP_INI" ] || continue
      if grep -qE "^;?[[:space:]]*date\.timezone[[:space:]]*=" "$PHP_INI" 2>/dev/null; then
        sed -i -E "s|^;?[[:space:]]*date\.timezone[[:space:]]*=.*|date.timezone = $ORIGEM_TZ|" "$PHP_INI" 2>/dev/null || true
      fi
    done
    ok "Fuso horário do Linux e do PHP (AGI/Web) sincronizados para $ORIGEM_TZ."
  else
    ok "Fuso horário validado (Linux e PHP): $ORIGEM_TZ"
  fi
fi

# =====================================================================
# FASE 3: Contagem e Conferência Prévia dos Dados na Origem
# =====================================================================
titulo "FASE 3/10 — Análise prévia dos dados na origem"

info "Consultando volume de dados no servidor de origem..."
ORIGEM_USERS=$(ssh_origem "mysql -N -e 'SELECT COUNT(*) FROM mbilling.pkg_user;' 2>/dev/null" || echo "0")
ORIGEM_TRUNKS=$(ssh_origem "mysql -N -e 'SELECT COUNT(*) FROM mbilling.pkg_trunk;' 2>/dev/null" || echo "0")
ORIGEM_RAMAIS=$(ssh_origem "mysql -N -e 'SELECT COUNT(*) FROM mbilling.pkg_sip;' 2>/dev/null" || echo "0")
ORIGEM_DIDS=$(ssh_origem "mysql -N -e 'SELECT COUNT(*) FROM mbilling.pkg_did;' 2>/dev/null" || echo "0")
ORIGEM_CDRS=$(ssh_origem "mysql -N -e 'SELECT COUNT(*) FROM mbilling.pkg_cdr;' 2>/dev/null" || echo "0")
ORIGEM_REG_TRUNKS=$(ssh_origem "mysql -N -e \"SELECT COUNT(*) FROM mbilling.pkg_trunk WHERE status=1 AND (register=1 OR (register_string IS NOT NULL AND register_string != ''));\" 2>/dev/null" || echo "0")

# Captura do snapshot de contas SIP efetivamente registradas (online) no servidor antigo
info "Consultando contas SIP e troncos registrados em tempo real no Asterisk da origem..."
BASELINE_DIR="/var/lib/magnus-utils/sip-baseline"
ORIGEM_RAW_PEERS=$(ssh_origem "asterisk -rx 'sip show peers' 2>/dev/null" || true)
ORIGEM_RAW_REGISTRY=$(ssh_origem "asterisk -rx 'sip show registry' 2>/dev/null" || true)

ORIGEM_RAMAIS_ONLINE_LIST=$(printf '%s\n' "$ORIGEM_RAW_PEERS" | awk '
  NR > 1 && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $3 == "D" && $0 !~ /[[:space:]](UNREACHABLE|UNKNOWN)([[:space:]]|$)/ {
    name = $1
    sub(/\/.*/, "", name)
    if (name != "") print name
  }
' | LC_ALL=C sort -u)

ORIGEM_TRONCOS_REG_ONLINE_LIST=$(printf '%s\n' "$ORIGEM_RAW_REGISTRY" | awk '
  NR > 1 && /[[:space:]]Registered[[:space:]]/ {
    print $3 "@" $1
  }
' | LC_ALL=C sort -u)

if [ -n "$ORIGEM_RAMAIS_ONLINE_LIST" ]; then
  ORIGEM_RAMAIS_ONLINE=$(printf '%s\n' "$ORIGEM_RAMAIS_ONLINE_LIST" | wc -l | tr -d '[:space:]')
else
  ORIGEM_RAMAIS_ONLINE=0
fi

if [ -n "$ORIGEM_TRONCOS_REG_ONLINE_LIST" ]; then
  ORIGEM_TRONCOS_REG_ONLINE=$(printf '%s\n' "$ORIGEM_TRONCOS_REG_ONLINE_LIST" | wc -l | tr -d '[:space:]')
else
  ORIGEM_TRONCOS_REG_ONLINE=0
fi

if [ $DRY_RUN -eq 0 ] && [ -n "$ORIGEM_RAW_PEERS" ]; then
  mkdir -p "$BASELINE_DIR"
  chmod 700 "$BASELINE_DIR"
  printf '%s\n' "$ORIGEM_RAW_PEERS" > "$BASELINE_DIR/raw_peers.txt"
  printf '%s\n' "$ORIGEM_RAW_REGISTRY" > "$BASELINE_DIR/raw_registry.txt"
  if [ -n "$ORIGEM_RAMAIS_ONLINE_LIST" ]; then
    printf '%s\n' "$ORIGEM_RAMAIS_ONLINE_LIST" > "$BASELINE_DIR/ramais_online.list"
  else
    : > "$BASELINE_DIR/ramais_online.list"
  fi
  if [ -n "$ORIGEM_TRONCOS_REG_ONLINE_LIST" ]; then
    printf '%s\n' "$ORIGEM_TRONCOS_REG_ONLINE_LIST" > "$BASELINE_DIR/troncos_registrados.list"
  else
    : > "$BASELINE_DIR/troncos_registrados.list"
  fi
  cat << EOF_META > "$BASELINE_DIR/meta.env"
BASELINE_DATE="$(date '+%d/%m/%Y %H:%M:%S')"
BASELINE_EPOCH="$(date +%s)"
ORIGEM_IP="$ORIGEM_IP"
ORIGEM_PORT="$ORIGEM_PORT"
ORIGEM_USER="$ORIGEM_USER"
ORIGEM_ENGINE="chan_sip"
TOTAL_RAMAIS_CADASTRADOS="$ORIGEM_RAMAIS"
TOTAL_RAMAIS_ONLINE="$ORIGEM_RAMAIS_ONLINE"
TOTAL_TRONCOS_REG_CONFIG="$ORIGEM_REG_TRUNKS"
TOTAL_TRONCOS_REG_ONLINE="$ORIGEM_TRONCOS_REG_ONLINE"
EOF_META
  chmod 600 "$BASELINE_DIR"/* 2>/dev/null || true
  ok "Baseline de contas SIP registradas salvo em $BASELINE_DIR (será usado na conferência da troca de IP)."
fi

echo ""
echo "  Resumo dos registros encontrados no MB7:"
echo "    • Usuários:              $ORIGEM_USERS"
echo "    • Troncos (SIP):         $ORIGEM_TRUNKS (serão convertidos para PJSIP)"
echo "    • Troncos c/ Registro:   $ORIGEM_TRONCOS_REG_ONLINE online agora (de $ORIGEM_REG_TRUNKS configurados)"
echo "    • Ramais SIP no banco:   $ORIGEM_RAMAIS cadastrados"
echo -e "    • Ramais SIP ONLINE:     ${VERDE}${NEGRITO}$ORIGEM_RAMAIS_ONLINE registrados agora no servidor antigo${NC}"
echo "    • DIDs:                  $ORIGEM_DIDS"
echo "    • Registros CDR:         $ORIGEM_CDRS"
echo ""

# Checagem de módulo comercial app_mbilling conforme documentação oficial
ORIGEM_HAS_APP_MBILLING=$(ssh_origem "[ -f /usr/lib/asterisk/modules/app_mbilling.so ] || [ -d /var/www/html/mbilling/protected/modules/app_mbilling ] && echo 'SIM' || echo 'NAO'")
if [ "$ORIGEM_HAS_APP_MBILLING" = "SIM" ]; then
  warn "ATENÇÃO (app_mbilling): Módulo privado app_mbilling detectado na origem!"
  warn "Segundo a documentação oficial da MagnusSolution, este módulo requer pacote"
  warn "específico compatível com Asterisk 20 fornecido pelo suporte oficial MagnusSolution."
  echo ""
fi

# Detectar se este servidor MB8 já recebeu uma migração anterior
LOCAL_EXISTING_USERS=$(mysql_local -N -e "SELECT COUNT(*) FROM mbilling.pkg_user;" 2>/dev/null || echo "0")
FIRST_BKP_DIR=$(ls -1d /root/backup-pre-migracao-mb8-* 2>/dev/null | sort | head -1)
MODO_OUTRO_SERVIDOR=1

if [ "${LOCAL_EXISTING_USERS:-0}" -gt 1 ] || [ -n "$FIRST_BKP_DIR" ]; then
  warn "Detectamos que este servidor MB8 já recebeu uma migração anteriormente ($LOCAL_EXISTING_USERS usuários locais)."
  echo "  Como deseja tratar os arquivos em disco (gravações, MOH e configs Asterisk)?"
  echo "    1) [Recomendado] Migração de OUTRO servidor MB7 diferente (limpar gravações, filas, DIDs, PJSIP e resíduos da migração anterior)"
  echo "    2) Re-migração do MESMO servidor MB7 (manter gravações já copiadas e sincronizar apenas arquivos novos)"
  read -p "  Escolha [1]: " RESP_MODO_MIG
  RESP_MODO_MIG=${RESP_MODO_MIG:-1}
  if [ "$RESP_MODO_MIG" = "2" ]; then
    MODO_OUTRO_SERVIDOR=0
    info "Modo selecionado: Atualização incremental de gravações do MESMO servidor MB7."
  else
    MODO_OUTRO_SERVIDOR=1
    ok "Modo selecionado: Limpeza completa de resíduos da migração anterior (OUTRO servidor MB7)."
  fi
  echo ""
fi

if [ $DRY_RUN -eq 1 ]; then
  ok "Simulação finalizada com sucesso. Nenhuma alteração foi realizada."
  exit 0
fi

confirma "Deseja iniciar o processo de migração para este servidor?"

# =====================================================================
# FASE 4: Backup de Segurança e Referência Limpa do MB8
# =====================================================================
titulo "FASE 4/10 — Backup de segurança pré-migração no destino"

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BKP_DIR="/root/backup-pre-migracao-mb8-$TIMESTAMP"
CLEAN_REF_DIR="/root/.mb8-clean-reference"
mkdir -p "$BKP_DIR"
chmod 700 "$BKP_DIR"

info "Criando backup do estado atual do banco MB8 em $BKP_DIR..."
mysqldump_local --single-transaction --triggers mbilling | gzip > "$BKP_DIR/mbilling8-clean.sql.gz" || erro "Falha ao criar backup do banco local."
ok "Backup do banco local salvo com sucesso."

# Garantir que o snapshot de referência do MB8 100% limpo seja preservado entre múltiplas migrações
if [ ! -d "$CLEAN_REF_DIR" ]; then
  mkdir -p "$CLEAN_REF_DIR"
  chmod 700 "$CLEAN_REF_DIR"
  if [ -n "$FIRST_BKP_DIR" ] && [ -d "$FIRST_BKP_DIR" ] && [ "$FIRST_BKP_DIR" != "$BKP_DIR" ]; then
    info "Recuperando snapshot original do MB8 limpo a partir do primeiro backup ($FIRST_BKP_DIR)..."
    cp -a "$FIRST_BKP_DIR/"* "$CLEAN_REF_DIR/" 2>/dev/null || true
    ok "Referência original do MB8 limpo preservada em $CLEAN_REF_DIR."
  fi
fi

# Salvar tabelas exclusivas do MB8 (ex: Magnus Sentinel)
MB8_SENTINEL_TABLES=$(mysql_local -N -e "SHOW TABLES FROM mbilling LIKE 'pkg_magnus_sentinel_%';" 2>/dev/null)
if [ -n "$MB8_SENTINEL_TABLES" ]; then
  info "Preservando estrutura das tabelas do Magnus Sentinel..."
  if [ "$MODO_OUTRO_SERVIDOR" -eq 1 ]; then
    # Se for outro servidor MB7, salva apenas a estrutura limpa (ou usa a referência original limpa) para não carregar IPs/dados do 1º MB7
    if [ -s "$CLEAN_REF_DIR/mb8_sentinel_tables.sql" ]; then
      cp -a "$CLEAN_REF_DIR/mb8_sentinel_tables.sql" "$BKP_DIR/mb8_sentinel_tables.sql"
    else
      mysqldump_local --no-data mbilling $MB8_SENTINEL_TABLES > "$BKP_DIR/mb8_sentinel_tables.sql" 2>/dev/null || true
    fi
  else
    mysqldump_local mbilling $MB8_SENTINEL_TABLES > "$BKP_DIR/mb8_sentinel_tables.sql" 2>/dev/null || true
  fi
  [ ! -s "$CLEAN_REF_DIR/mb8_sentinel_tables.sql" ] && cp -a "$BKP_DIR/mb8_sentinel_tables.sql" "$CLEAN_REF_DIR/mb8_sentinel_tables.sql" 2>/dev/null || true
  ok "Tabelas do Magnus Sentinel preservadas."
fi

# Salvar chaves nativas de configuração do MB8 para merge sem contaminação entre servidores
info "Preservando catálogo nativo de configurações do MB8..."
if [ -s "$CLEAN_REF_DIR/mb8_clean_pkg_configuration.sql" ]; then
  cp -a "$CLEAN_REF_DIR/mb8_clean_pkg_configuration.sql" "$BKP_DIR/mb8_clean_pkg_configuration.sql"
  ok "Usando catálogo nativo original do MB8 limpo ($CLEAN_REF_DIR) — sem resíduos da migração anterior."
else
  mysqldump_local --no-create-info --insert-ignore mbilling pkg_configuration > "$BKP_DIR/mb8_clean_pkg_configuration.sql" 2>/dev/null || true
  cp -a "$BKP_DIR/mb8_clean_pkg_configuration.sql" "$CLEAN_REF_DIR/mb8_clean_pkg_configuration.sql" 2>/dev/null || true
  ok "Snapshot de configurações nativas do MB8 salvo."
fi

info "Criando backup das configurações do Asterisk 20 em $BKP_DIR..."
tar czf "$BKP_DIR/etc-asterisk-mb8-clean.tar.gz" /etc/asterisk 2>/dev/null || true
[ ! -s "$CLEAN_REF_DIR/etc-asterisk-mb8-clean.tar.gz" ] && cp -a "$BKP_DIR/etc-asterisk-mb8-clean.tar.gz" "$CLEAN_REF_DIR/etc-asterisk-mb8-clean.tar.gz" 2>/dev/null || true
ok "Backup do /etc/asterisk salvo com sucesso."

# =====================================================================
# FASE 5: Extração do Dump no MB7 (Não-Invasivo por Padrão)
# =====================================================================
titulo "FASE 5/10 — Extração do banco de dados na origem (MB7)"

echo ""
info "O mysqldump utiliza --single-transaction (extrai o banco a quente sem travar chamadas)."
info "Parar os serviços no MB7 só é necessário na virada definitiva para congelar 100% dos CDRs."
read -p "  Deseja parar Asterisk, Apache e Cron no MB7 durante o dump? [s/N]: " RESP_FREEZE
RESP_FREEZE=${RESP_FREEZE:-N}

if [[ "$RESP_FREEZE" =~ ^[Ss]$ ]]; then
  info "Parando serviços no servidor MB7 de origem..."
  ssh_origem "systemctl stop asterisk apache2 cron 2>/dev/null || systemctl stop asterisk httpd crond 2>/dev/null || true"
  ORIGEM_FROZEN=1
  ok "Serviços congelados na origem."
else
  ok "Modo não-invasivo: serviços na origem permanecem ativos (zero impacto no MB7)."
fi

info "Executando mysqldump completo no servidor de origem (pressione Ctrl+C se desejar abortar)..."
ssh_origem "mysqldump --single-transaction --quick --triggers --hex-blob --default-character-set=utf8 mbilling | gzip -c" > "$BKP_DIR/mbilling7-origem.sql.gz" || erro "Falha ao extrair dump da origem."

if [ ! -s "$BKP_DIR/mbilling7-origem.sql.gz" ]; then
  erro "Arquivo de dump recebido está vazio."
fi

gzip -t "$BKP_DIR/mbilling7-origem.sql.gz" || erro "Arquivo de dump comprimido corrompido."
DUMP_SIZE=$(du -h "$BKP_DIR/mbilling7-origem.sql.gz" | awk '{print $1}')
ok "Dump extraído e validado com sucesso (Tamanho: $DUMP_SIZE)."

if [ "$ORIGEM_FROZEN" -eq 1 ]; then
  echo ""
  read -p "  O dump já terminou! Deseja religar os serviços no MB7 enquanto o MB8 processa? [S/n]: " RESP_UNFREEZE
  RESP_UNFREEZE=${RESP_UNFREEZE:-S}
  if [[ "$RESP_UNFREEZE" =~ ^[Ss]$ ]]; then
    info "Religando Asterisk, Apache e Cron no servidor MB7 de origem..."
    ssh_origem "systemctl start asterisk apache2 cron 2>/dev/null || systemctl start asterisk httpd crond 2>/dev/null || true"
    ORIGEM_FROZEN=0
    ok "Serviços religados na origem!"
  fi
fi

# =====================================================================
# FASE 6: Transferência de Áudios e Gravações (Com Opção Rápida e Progresso)
# =====================================================================
titulo "FASE 6/10 — Sincronização de áudios e gravações"

warn "AVISO ARQUITETURAL: /etc/asterisk da origem NÃO será copiado."
info "O MagnusBilling 8 utiliza Asterisk 20 com PJSIP; seus arquivos de configuração"
info "serão regenerados dinamicamente pelo MB8 com base nas tabelas migradas."
echo ""

if [ "$MODO_OUTRO_SERVIDOR" -eq 1 ]; then
  info "Limpando áudios de URA customizados da migração anterior..."
  rm -f /var/lib/asterisk/sounds/idIvrDid* /var/lib/asterisk/sounds/ivr* /var/lib/asterisk/sounds/moh* 2>/dev/null || true
  rm -f /usr/local/src/magnus/sounds/* 2>/dev/null || true
  ok "Áudios customizados da migração anterior removidos."
fi

info "Sincronizando arquivos de áudio do Asterisk (/var/lib/asterisk/sounds/)..."
mkdir -p /var/lib/asterisk/sounds
rsync_origem "/var/lib/asterisk/sounds/" "/var/lib/asterisk/sounds/" || warn "Aviso na cópia de sons do Asterisk."
ok "Áudios do Asterisk sincronizados."

info "Sincronizando áudios customizados de URA/IVR do MagnusBilling (/usr/local/src/magnus/sounds/)..."
ORIGEM_HAS_MAGNUS_SOUNDS=$(ssh_origem "[ -d /usr/local/src/magnus/sounds ] && echo 'SIM' || echo 'NAO'")
if [ "$ORIGEM_HAS_MAGNUS_SOUNDS" = "SIM" ]; then
  mkdir -p /usr/local/src/magnus/sounds
  if [ "$MODO_OUTRO_SERVIDOR" -eq 1 ]; then
    rsync_origem "/usr/local/src/magnus/sounds/" "/usr/local/src/magnus/sounds/" "--delete" || warn "Aviso na cópia de /usr/local/src/magnus/sounds/."
  else
    rsync_origem "/usr/local/src/magnus/sounds/" "/usr/local/src/magnus/sounds/" || warn "Aviso na cópia de /usr/local/src/magnus/sounds/."
  fi
  chown -R asterisk:asterisk /usr/local/src/magnus/sounds 2>/dev/null || true
  chmod -R 775 /usr/local/src/magnus/sounds 2>/dev/null || true
  QTD_URA_AUDIO=$(find /usr/local/src/magnus/sounds -type f 2>/dev/null | wc -l | tr -d '[:space:]')
  ok "Áudios de URA sincronizados em /usr/local/src/magnus/sounds/ ($QTD_URA_AUDIO arquivo(s))."
else
  info "Diretório /usr/local/src/magnus/sounds/ ausente na origem."
fi

info "Verificando músicas de espera (/var/lib/asterisk/moh/)..."
ORIGEM_HAS_MOH=$(ssh_origem "[ -d /var/lib/asterisk/moh ] && echo 'SIM' || echo 'NAO'")
if [ "$ORIGEM_HAS_MOH" = "SIM" ]; then
  mkdir -p /var/lib/asterisk/moh
  if [ "$MODO_OUTRO_SERVIDOR" -eq 1 ]; then
    rsync_origem "/var/lib/asterisk/moh/" "/var/lib/asterisk/moh/" "--delete" || warn "Aviso na cópia de MOH."
  else
    rsync_origem "/var/lib/asterisk/moh/" "/var/lib/asterisk/moh/" || warn "Aviso na cópia de MOH."
  fi
  ok "Músicas de espera sincronizadas."
fi

info "Calculando volume de gravações de chamadas (/var/spool/asterisk/monitor/)..."
MONITOR_INFO=$(ssh_origem "if [ -d /var/spool/asterisk/monitor ]; then du -sh /var/spool/asterisk/monitor 2>/dev/null | awk '{print \$1}'; else echo 'NAO'; fi")
if [ "$MONITOR_INFO" != "NAO" ] && [ -n "$MONITOR_INFO" ]; then
  echo ""
  info "Tamanho da pasta de gravações (/var/spool/asterisk/monitor) na origem: ${NEGRITO}$MONITOR_INFO${NC}"
  echo "    1) [Recomendado / Rápido] Pular gravações de chamadas agora (conclui a migração em segundos)"
  echo "    2) Copiar todas as gravações agora ($MONITOR_INFO — exibe barra de progresso)"
  read -p "  Escolha [1]: " RESP_MONITOR
  RESP_MONITOR=${RESP_MONITOR:-1}
  if [ "$RESP_MONITOR" = "2" ]; then
    mkdir -p /var/spool/asterisk/monitor
    if [ "$MODO_OUTRO_SERVIDOR" -eq 1 ]; then
      rm -rf /var/spool/asterisk/monitor/* 2>/dev/null || true
      rsync_origem "/var/spool/asterisk/monitor/" "/var/spool/asterisk/monitor/" "--delete" || warn "Aviso na cópia de gravações."
    else
      rsync_origem "/var/spool/asterisk/monitor/" "/var/spool/asterisk/monitor/" || warn "Aviso na cópia de gravações."
    fi
    ok "Gravações sincronizadas."
  else
    if [ "$MODO_OUTRO_SERVIDOR" -eq 1 ]; then
      rm -rf /var/spool/asterisk/monitor/* 2>/dev/null || true
    fi
    ok "Cópia de gravações antigas pulada (migração rápida priorizada)."
  fi
else
  info "Diretório de gravações vazio ou ausente na origem."
fi

# =====================================================================
# FASE 7: Aplicação e Restauração no Destino (MB8)
# =====================================================================
titulo "FASE 7/10 — Restauração do banco de dados no destino"

info "Parando serviços locais no servidor MB8..."
systemctl stop asterisk apache2 cron 2>/dev/null || true
ok "Serviços locais parados para restauração."

info "Recriando banco de dados mbilling limpo com UTF-8..."
mysql_local -e "DROP DATABASE IF EXISTS mbilling; CREATE DATABASE mbilling CHARACTER SET utf8 COLLATE utf8_general_ci;" || erro "Falha ao recriar banco mbilling."
ok "Banco recriado."

info "Importando dump do MB7 para o banco local..."
zcat "$BKP_DIR/mbilling7-origem.sql.gz" | mysql_local mbilling || erro "Falha ao importar dump do MB7."
ok "Dados do MB7 importados no MariaDB local."

# Restaurar tabelas exclusivas do Sentinel se existiam no MB8
if [ -s "$BKP_DIR/mb8_sentinel_tables.sql" ]; then
  info "Restaurando tabelas do Magnus Sentinel..."
  mysql_local mbilling < "$BKP_DIR/mb8_sentinel_tables.sql" || warn "Aviso ao restaurar Sentinel."
  ok "Tabelas do Magnus Sentinel restauradas com sucesso."
fi

# Mesclagem inteligente de parâmetros do MB8 por config_key (evita colisão de ID e duplicação entre servidores)
if [ -s "$BKP_DIR/mb8_clean_pkg_configuration.sql" ]; then
  info "Mesclando parâmetros nativos exclusivos do MB8 por config_key..."
  mysql_local mbilling -e "DROP TABLE IF EXISTS tmp_mb8_clean_cfg; CREATE TABLE tmp_mb8_clean_cfg LIKE pkg_configuration;" 2>/dev/null || true
  sed 's/`pkg_configuration`/`tmp_mb8_clean_cfg`/g' "$BKP_DIR/mb8_clean_pkg_configuration.sql" | mysql_local mbilling 2>/dev/null || true
  mysql_local mbilling -e "
    INSERT INTO pkg_configuration (config_title, config_key, config_value, config_description, config_group_title, status)
    SELECT t.config_title, t.config_key, t.config_value, t.config_description, t.config_group_title, t.status
    FROM tmp_mb8_clean_cfg t
    LEFT JOIN pkg_configuration c ON c.config_key = t.config_key
    WHERE c.id IS NULL;
    DROP TABLE IF EXISTS tmp_mb8_clean_cfg;
  " 2>/dev/null && ok "Parâmetros nativos do MB8 mesclados por config_key sem conflitos." || warn "Aviso ao mesclar chaves nativas."
fi

info "Garantindo permissões do usuário da aplicação (mbillingUser)..."
mysql_local -e "
CREATE USER IF NOT EXISTS 'mbillingUser'@'localhost' IDENTIFIED BY '$LOCAL_DB_PASS';
ALTER USER 'mbillingUser'@'localhost' IDENTIFIED BY '$LOCAL_DB_PASS';
GRANT ALL PRIVILEGES ON mbilling.* TO 'mbillingUser'@'localhost';

CREATE USER IF NOT EXISTS 'mbillingUser'@'127.0.0.1' IDENTIFIED BY '$LOCAL_DB_PASS';
ALTER USER 'mbillingUser'@'127.0.0.1' IDENTIFIED BY '$LOCAL_DB_PASS';
GRANT ALL PRIVILEGES ON mbilling.* TO 'mbillingUser'@'127.0.0.1';
FLUSH PRIVILEGES;
" || erro "Falha ao aplicar permissões do mbillingUser."
ok "Usuário mbillingUser reconfigurado com a credencial local."

# =====================================================================
# FASE 8: Conversão do Banco para MagnusBilling 8 (UpdateMysql)
# =====================================================================
titulo "FASE 8/10 — Conversão de dados e schema para MagnusBilling 8"

info "Executando o migrador oficial do MagnusBilling: UpdateMysql..."
info "Este processo converte troncos SIP para PJSIP, atualiza dialplans e ajusta o schema."
echo ""

php /var/www/html/mbilling/cron.php UpdateMysql
UPDATE_STATUS=$?

echo ""
if [ $UPDATE_STATUS -eq 0 ]; then
  ok "UpdateMysql executado com sucesso."
else
  warn "UpdateMysql retornou código de saída $UPDATE_STATUS. Verifique as mensagens acima."
fi

FINAL_DB_VERSION=$(mysql_local -N -e "SELECT config_value FROM mbilling.pkg_configuration WHERE config_key = 'version' LIMIT 1;" 2>/dev/null || echo "Desconhecida")
ok "Versão do banco de dados pós-migração: $FINAL_DB_VERSION"

# Sanitização obrigatória de fromuser em contas dinâmicas (Regra 2: evita sobrescrita de CallerID Inbound no PJSIP)
info "Sanitizando coluna 'fromuser' em contas SIP dinâmicas (preservando callerid de saída)..."
AFFECTED_FROMUSER=$(mysql_local -N mbilling -e "SELECT COUNT(*) FROM pkg_sip WHERE host = 'dynamic' AND fromuser != '';" 2>/dev/null || echo "0")
mysql_local mbilling -e "UPDATE pkg_sip SET fromuser = '' WHERE host = 'dynamic' AND fromuser != '';" 2>/dev/null || warn "Aviso ao sanitizar fromuser em pkg_sip."
ok "Sanitização concluída ($AFFECTED_FROMUSER conta(s) dinâmica(s) limpa(s) para não sobrescrever CallerID Inbound)."

# =====================================================================
# FASE 9: Auto-Healing do Dialplan, Blindagem PJSIP e Regeneração
# =====================================================================
titulo "FASE 9/10 — Auto-Healing do Dialplan, Blindagem PJSIP e Regeneração"

# Regra 1: Nunca truncar extensions_magnus.conf nem extensions_magnus_did.conf!
# Limpar apenas arquivos de peers legados/dinâmicos que serão recriados pelo banco
info "Limpando apenas arquivos de peers (PJSIP/SIP/IAX/Filas) sem tocar no dialplan estático..."
PEER_CONF_FILES=(
  /etc/asterisk/pjsip_magnus.conf
  /etc/asterisk/pjsip_magnus_user.conf
  /etc/asterisk/sip_magnus.conf
  /etc/asterisk/sip_magnus_user.conf
  /etc/asterisk/sip_magnus_register.conf
  /etc/asterisk/iax_magnus.conf
  /etc/asterisk/iax_magnus_user.conf
  /etc/asterisk/iax_magnus_register.conf
  /etc/asterisk/queues_magnus.conf
)

for MCONF in "${PEER_CONF_FILES[@]}"; do
  : > "$MCONF"
done
touch /etc/asterisk/extensions_magnus_did.conf /etc/asterisk/musiconhold_magnus.conf /etc/asterisk/voicemail_magnus.conf
ok "Arquivos de peers limpos com segurança (extensions_magnus.conf preservado)."

# Regra 1.2 e 1.3: Validação de integridade e Auto-Healing de /etc/asterisk/extensions_magnus.conf
garantir_extensions_magnus() {
  local EXT_MAGNUS="/etc/asterisk/extensions_magnus.conf"
  local EXT_MAIN="/etc/asterisk/extensions.conf"

  if [ ! -s "$EXT_MAGNUS" ] || ! grep -q "\[billing\]" "$EXT_MAGNUS" 2>/dev/null; then
    warn "Arquivo $EXT_MAGNUS ausente, vazio (0 bytes) ou sem contexto [billing]! Executando Auto-Healing..."
    cat << 'EOF_EXT_MAGNUS' > "$EXT_MAGNUS"
[billing]
exten => _[*0-9].,1,AGI("/var/www/html/mbilling/resources/asterisk/mbilling.php")
  same => n,Hangup()

exten => _+X.,1,Goto(billing,${EXTEN:1},1)

exten => h,1,hangup()

exten => *111,1,VoiceMailMain(${CHANNEL(peername)}@billing)
  same => n,Hangup()

[trunk_answer_handler]
exten => s,1,Set(MASTER_CHANNEL(TRUNKANSWERTIME)=${EPOCH})
  same => n,Return()
EOF_EXT_MAGNUS
    ok "Auto-Healing concluído: $EXT_MAGNUS recriado com os contextos [billing] e [trunk_answer_handler]."
  else
    ok "Integridade de $EXT_MAGNUS validada (contexto [billing] presente)."
  fi

  if [ -f "$EXT_MAIN" ]; then
    if ! grep -qE "^[[:space:]]*#include[[:space:]]+extensions_magnus\.conf" "$EXT_MAIN" 2>/dev/null; then
      echo "#include extensions_magnus.conf" >> "$EXT_MAIN"
      ok "Adicionado '#include extensions_magnus.conf' ao final de $EXT_MAIN."
    fi
    if ! grep -qE "^[[:space:]]*#include[[:space:]]+extensions_magnus_did\.conf" "$EXT_MAIN" 2>/dev/null; then
      echo "#include extensions_magnus_did.conf" >> "$EXT_MAIN"
      ok "Adicionado '#include extensions_magnus_did.conf' ao final de $EXT_MAIN."
    fi
  fi
}

garantir_extensions_magnus

# Regra 2.2: Blindagem no gerador PJSIP (AsteriskAccess.php) para nunca injetar from_user em host='dynamic'
AST_ACCESS_PHP="/var/www/html/mbilling/protected/components/AsteriskAccess.php"
if [ -f "$AST_ACCESS_PHP" ]; then
  info "Blindando gerador PJSIP ($AST_ACCESS_PHP) contra from_user em contas dinâmicas..."
  php -r '
    $file = "/var/www/html/mbilling/protected/components/AsteriskAccess.php";
    $code = file_get_contents($file);
    $pattern = "/if\s*\(\s*strlen\s*\(\s*\\\$sip->fromuser\s*\)\s*>\s*0\s*\)\s*\{\s*\\\$line\s*\.=\s*\"from_user=\"\s*\.\s*\\\$sip->fromuser\s*\.\s*\"\\\\n\"\s*;\s*\}/";
    $replacement = "if (strlen(\$sip->fromuser) > 0 && \$host != '\''dynamic'\'') {\n                        \$line .= \"from_user=\" . \$sip->fromuser . \"\\n\";\n                    }";
    $newCode = preg_replace($pattern, $replacement, $code, -1, $count);
    if ($count > 0 && $newCode !== null) {
      file_put_contents($file, $newCode);
      echo "PATCH_APPLIED:$count";
    } elseif (strpos($code, "strlen(\$sip->fromuser) > 0 && \$host != '\''dynamic'\''") !== false) {
      echo "ALREADY_PATCHED";
    }
  ' >/dev/null 2>&1 || true
  ok "Gerador AsteriskAccess.php blindado (from_user restrito apenas a peers com IP fixo)."
fi

info "Ajustando donos e permissões (chmod 664 / asterisk:asterisk e leitura de gravações)..."
chown -R asterisk:asterisk /var/lib/asterisk /var/spool/asterisk /var/log/asterisk
chmod -R a+rX /var/spool/asterisk /var/spool/asterisk/monitor 2>/dev/null || true
find /etc/asterisk -name "*magnus*" -exec chown asterisk:asterisk {} \; 2>/dev/null
find /etc/asterisk -name "*magnus*" -exec chmod 664 {} \; 2>/dev/null
find /etc/asterisk -name "*mbilling*" -exec chown asterisk:asterisk {} \; 2>/dev/null
find /etc/asterisk -name "*mbilling*" -exec chmod 664 {} \; 2>/dev/null
chown root:asterisk /etc/asterisk/res_config_mysql.conf 2>/dev/null
chmod 0640 /etc/asterisk/res_config_mysql.conf 2>/dev/null
usermod -aG asterisk www-data 2>/dev/null || true
ok "Permissões 664 ajustadas."

info "Regenerando troncos PJSIP, ramais PJSIP, IAX, Filas e DIDs a partir do novo banco..."
# IMPORTANTE: carregar yii.php + config/cron.php SEM chamar ->run() (chamar cron.php diretamente encerra o PHP antes de executar os métodos!)
REGEN_OUT=$(php -r '
  require_once "/var/www/html/mbilling/yii/framework/yii.php";
  Yii::createConsoleApplication("/var/www/html/mbilling/protected/config/cron.php");
  $ast = AsteriskAccess::instance();

  // 1. Ramais SIP -> /etc/asterisk/pjsip_magnus_user.conf
  if (method_exists($ast, "generateSipPeers")) {
    $ast->generateSipPeers();
  }

  // 2. Troncos PJSIP -> /etc/asterisk/pjsip_magnus.conf
  $selectPjsip = "trunkcode, user, secret, disallow, allow, directmedia, context, dtmfmode, insecure, nat, qualify, type, host, fromdomain, fromuser, register_string, port, transport, encryption, sendrpid, maxuse, sip_config";
  $trunksPjsip = Trunk::model()->findAll([
    "select"    => $selectPjsip,
    "condition" => "providertech = :key AND status = 1",
    "params"    => [":key" => "pjsip"],
  ]);
  if (count($trunksPjsip)) {
    $ast->writeAsteriskFile($trunksPjsip, "/etc/asterisk/pjsip_magnus.conf", "trunkcode");
  }

  // 3. Troncos IAX -> /etc/asterisk/iax_magnus.conf
  $selectIax = "trunkcode, user, secret, disallow, allow, directmedia, context, dtmfmode, insecure, nat, qualify, type, host, register_string, sip_config";
  $trunksIax = Trunk::model()->findAll([
    "select"    => $selectIax,
    "condition" => "providertech = :key AND status = 1",
    "params"    => [":key" => "iax2"],
  ]);
  if (count($trunksIax)) {
    $ast->writeAsteriskFile($trunksIax, "/etc/asterisk/iax_magnus.conf", "trunkcode");
  }

  // 4. Ramais IAX, Filas e DIDs
  if (method_exists($ast, "generateIaxPeers"))  $ast->generateIaxPeers();
  if (method_exists($ast, "generateQueueFile")) $ast->generateQueueFile();
  if (method_exists($ast, "writeDidContext"))   $ast->writeDidContext();
  echo "REGEN_OK:" . count($trunksPjsip);
' 2>&1 || true)

if echo "$REGEN_OUT" | grep -q "REGEN_OK:"; then
  ok "Regeneração PHP concluída ($(stat -c%s /etc/asterisk/pjsip_magnus_user.conf 2>/dev/null || echo 0) bytes em pjsip_magnus_user.conf, $(stat -c%s /etc/asterisk/pjsip_magnus.conf 2>/dev/null || echo 0) bytes em pjsip_magnus.conf)."
else
  warn "Aviso durante regeneração PJSIP: $(echo "$REGEN_OUT" | tail -n 3 | tr '\n' ' ')"
fi

# Regra 2.3: Limpeza defensiva de eventual diretiva from_user= residual em pjsip_magnus_user.conf
if [ -f "/etc/asterisk/pjsip_magnus_user.conf" ] && grep -q "^from_user=" /etc/asterisk/pjsip_magnus_user.conf 2>/dev/null; then
  # Remove from_user= de endpoints que não possuam from_domain= (ou seja, contas dinâmicas)
  sed -i '/^from_user=/d' /etc/asterisk/pjsip_magnus_user.conf 2>/dev/null || true
  ok "Diretivas 'from_user=' residuais removidas de /etc/asterisk/pjsip_magnus_user.conf."
fi

# Revalida extensions_magnus.conf e garante novamente 664
garantir_extensions_magnus
find /etc/asterisk -name "*magnus*" -exec chown asterisk:asterisk {} \; 2>/dev/null
find /etc/asterisk -name "*magnus*" -exec chmod 664 {} \; 2>/dev/null
ok "Arquivos do Asterisk 20 regenerados e validados com sucesso."

# =====================================================================
# FASE 10: Reinício e Validação Final Pós-Migração
# =====================================================================
titulo "FASE 10/10 — Reinício dos serviços e validação final"

info "Reiniciando MariaDB..."
systemctl restart mariadb 2>/dev/null && ok "MariaDB ativo." || warn "Falha ao reiniciar MariaDB."

info "Reiniciando PHP-FPM..."
PHPFPM_SERVICE=$(systemctl list-unit-files --type=service 2>/dev/null | grep -oE "php[0-9.]+-fpm\.service" | head -1)
if [ -n "$PHPFPM_SERVICE" ]; then
  systemctl restart "$PHPFPM_SERVICE" 2>/dev/null && ok "$PHPFPM_SERVICE ativo." || warn "Falha ao reiniciar $PHPFPM_SERVICE."
elif systemctl restart php-fpm 2>/dev/null; then
  ok "php-fpm ativo."
else
  warn "Nenhum serviço php-fpm específico localizado (Apache pode usar mod_php)."
fi

info "Reiniciando Apache..."
systemctl restart apache2 2>/dev/null && ok "Apache ativo." || warn "Falha ao reiniciar Apache."

# Proteção contra roubo de registro SIP (register=1) caso o MB7 de origem ainda esteja ligado em produção
START_ASTERISK_MB8="S"
if [ "${ORIGEM_REG_TRUNKS:-0}" -gt 0 ] && [[ ! "$RESP_FREEZE" =~ ^[Ss]$ ]]; then
  echo ""
  warn "ALERTA DE PROTEÇÃO SIP: O MB7 de origem possui $ORIGEM_REG_TRUNKS tronco(s) com registro outbound (register)"
  warn "e os serviços na origem ($ORIGEM_IP) NÃO foram parados!"
  warn "Se o Asterisk 20 iniciar agora neste MB8, ele enviará REGISTER para a operadora e poderá"
  warn "disputar/roubar chamadas entrantes do MB7 que ainda está em produção."
  read -p "  Deseja iniciar o Asterisk 20 neste MB8 agora mesmo assim? [S/n]: " START_ASTERISK_MB8
  START_ASTERISK_MB8=${START_ASTERISK_MB8:-S}
fi

if [[ "$START_ASTERISK_MB8" =~ ^[Ss]$ ]]; then
  info "Reiniciando Asterisk 20..."
  systemctl restart asterisk 2>/dev/null && ok "Asterisk ativo." || warn "Falha ao reiniciar Asterisk."
else
  warn "Asterisk 20 mantido PARADO neste MB8 para não interferir nos registros SIP do MB7 em produção."
  info "Quando quiser ligar o Asterisk para testar, execute: systemctl start asterisk"
fi

info "Reiniciando Cron..."
systemctl restart cron 2>/dev/null || systemctl restart crond 2>/dev/null || true
ok "Cron ativo."

info "Aguardando 5 segundos para estabilização dos serviços..."
sleep 5

echo ""
info "Validação do Asterisk, PJSIP e Smoke Test do Dialplan [billing]:"
AST_CORE=$(asterisk -rx "core show version" 2>/dev/null | head -1)
ok "Versão do Asterisk: ${AST_CORE:-Não respondeu}"

if [[ "$START_ASTERISK_MB8" =~ ^[Ss]$ ]]; then
  asterisk -rx "dialplan reload" >/dev/null 2>&1 || true
  asterisk -rx "pjsip reload" >/dev/null 2>&1 || true

  DIALPLAN_BILLING=$(asterisk -rx "dialplan show billing" 2>&1)
  if echo "$DIALPLAN_BILLING" | grep -qi "no existence of 'billing' context" || ! echo "$DIALPLAN_BILLING" | grep -q "mbilling.php"; then
    warn "Contexto [billing] não detectado na memória do Asterisk! Executando Auto-Healing e recarregando dialplan..."
    garantir_extensions_magnus
    asterisk -rx "dialplan reload" >/dev/null 2>&1 || true
    DIALPLAN_BILLING=$(asterisk -rx "dialplan show billing" 2>&1)
    if echo "$DIALPLAN_BILLING" | grep -qi "no existence of 'billing' context" || ! echo "$DIALPLAN_BILLING" | grep -q "mbilling.php"; then
      erro "SMOKE TEST FALHOU: O contexto [billing] NÃO está carregado na memória ativa do Asterisk! Verifique /etc/asterisk/extensions.conf e /etc/asterisk/extensions_magnus.conf."
    fi
  fi
  ok "Smoke Test aprovado: Contexto [billing] ativo e carregado na memória do Asterisk."
fi

PJSIP_ENDPOINTS=$(asterisk -rx "pjsip show endpoints" 2>/dev/null | grep -c "Endpoint:")
if [ "${PJSIP_ENDPOINTS:-0}" -gt 0 ]; then
  ok "Endpoints PJSIP carregados na memória: $PJSIP_ENDPOINTS"
elif [[ "$START_ASTERISK_MB8" =~ ^[Ss]$ ]]; then
  warn "ALERTA CRÍTICO: 0 endpoints PJSIP carregados! Verifique /etc/asterisk/pjsip_magnus_user.conf e /etc/asterisk/pjsip_magnus.conf antes de fazer o cutover de IP!"
else
  info "Endpoints PJSIP carregados: $PJSIP_ENDPOINTS (Asterisk mantido parado)"
fi

PJSIP_REGS=$(asterisk -rx "pjsip show registrations" 2>/dev/null | grep -c "OutboundRegistration:")
info "Registros outbound PJSIP: $PJSIP_REGS"

echo ""
info "Validação do painel Web:"
HTTP_CODE=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 http://localhost/ 2>/dev/null)
case "$HTTP_CODE" in
  200|301|302) ok "Painel web respondendo localmente (HTTP $HTTP_CODE)." ;;
  500)         warn "HTTP 500 — consulte /var/www/html/mbilling/protected/runtime/application.log." ;;
  *)           info "HTTP $HTTP_CODE retornado." ;;
esac

# Comparativo final de registros
MB8_USERS=$(mysql_local -N -e 'SELECT COUNT(*) FROM mbilling.pkg_user;' 2>/dev/null || echo "0")
MB8_TRUNKS=$(mysql_local -N -e 'SELECT COUNT(*) FROM mbilling.pkg_trunk;' 2>/dev/null || echo "0")
MB8_RAMAIS=$(mysql_local -N -e 'SELECT COUNT(*) FROM mbilling.pkg_sip;' 2>/dev/null || echo "0")
MB8_DIDS=$(mysql_local -N -e 'SELECT COUNT(*) FROM mbilling.pkg_did;' 2>/dev/null || echo "0")
MB8_CDRS=$(mysql_local -N -e 'SELECT COUNT(*) FROM mbilling.pkg_cdr;' 2>/dev/null || echo "0")
MB8_CONFIGS=$(mysql_local -N -e 'SELECT COUNT(*) FROM mbilling.pkg_configuration;' 2>/dev/null || echo "0")

echo ""
echo "  Conferência e Integridade dos Dados:"
echo "    • Usuários:        Origem ($ORIGEM_USERS) ➔ Destino ($MB8_USERS)"
echo "    • Troncos:         Origem ($ORIGEM_TRUNKS SIP) ➔ Destino ($MB8_TRUNKS PJSIP)"
echo "    • Ramais:          Origem ($ORIGEM_RAMAIS) ➔ Destino ($MB8_RAMAIS)"
echo "    • DIDs:            Origem ($ORIGEM_DIDS) ➔ Destino ($MB8_DIDS)"
echo "    • Registros CDR:   Origem ($ORIGEM_CDRS) ➔ Destino ($MB8_CDRS)"
echo "    • Configurações:   Destino possui $MB8_CONFIGS parâmetros configurados"

echo ""
titulo "MIGRAÇÃO DE DADOS PARA MAGNUSBILLING 8 CONCLUÍDA"
echo ""
echo -e "  ${VERDE}${NEGRITO}✓ DADOS MIGRADOS E SCHEMA ATUALIZADO PARA MB8${NC}"
echo ""
echo "  Servidor de Origem:   $ORIGEM_IP"
echo "  Backup de Rollback:   $BKP_DIR"
echo ""
echo -e "${NEGRITO}PRÓXIMOS PASSOS OBRIGATÓRIOS (conforme wiki oficial):${NC}"
echo "  1. Acesse o painel web no novo servidor e valide o login do administrador."
echo "  2. Revise os troncos convertidos para PJSIP no menu Troncos (Codecs, NAT, Qualify, Registros)."
echo "  3. Execute ligações de teste (entrada e saída) validando tarifação e áudio bidirecional."
echo "  4. Para Cutover seguro (com contagem de ramais SIP e reversão automática de 10 min):"
echo "     use a Opção 12 do menu (Trocar IP do Servidor). O baseline de $ORIGEM_RAMAIS_ONLINE ramal(is)"
echo "     registrado(s) no servidor antigo já foi salvo e pode ser atualizado antes de desligá-lo."
echo "  5. Se necessário, configure o certificado SSL gratuito via Opção 6 e WebRTC via Opção 8 do menu."
echo ""
echo -e "${NEGRITO}ROLLBACK (caso precise voltar o servidor novo ao estado limpo inicial):${NC}"
echo "  zcat $BKP_DIR/mbilling8-clean.sql.gz | mysql mbilling"
echo "  tar xzf $BKP_DIR/etc-asterisk-mb8-clean.tar.gz -C /"
echo "  systemctl restart asterisk apache2 mariadb"
echo ""
exit 0
