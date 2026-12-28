#!/bin/bash
# =====================================================================
# Magnus Utilities — gerenciar_fail2ban_magnus.sh
# Versão: 1.1 (28 de dezembro de 2026)
# Função: Gerenciar bloqueios (ban/unban) e Lista Branca (ignoreip) do
#         Fail2ban no MagnusBilling 8 (PJSIP) e 7 (chan_sip), com
#         detecção automática dos IPs exatos (/32) ou blocos /24 dos
#         clientes registrados em /etc/fail2ban/jail.d/99-provedores-ignoreip.local
#         (à prova de sobrescrita pelo cron do MagnusBilling).
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos:
#   - Rodar como root no servidor MagnusBilling (MB8 ou MB7)
#   - Fail2ban instalado e ativo
#
# Uso:
#   bash gerenciar_fail2ban_magnus.sh                    # menu interativo
#   bash gerenciar_fail2ban_magnus.sh --dry-run          # auditoria somente leitura
#   bash gerenciar_fail2ban_magnus.sh --sync-clientes    # sincroniza blocos /24 registrados
#   bash gerenciar_fail2ban_magnus.sh --sync-clientes --yes  # sincroniza sem prompt
#   bash gerenciar_fail2ban_magnus.sh --help             # exibe ajuda
#
# Idempotência: SIM (não duplica IPs/blocos no .local e preserva IPs base)
# Modifica estado: SIM (gerencia /etc/fail2ban/jail.d/99-provedores-ignoreip.local
#                  e executa banip/unbanip/reload no Fail2ban mediante confirmação)
# Requer janela de manutenção: NÃO (reload do Fail2ban não derruba chamadas)
# =====================================================================

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
if [ -f "$SCRIPT_DIR/../lib/common.sh" ]; then
  source "$SCRIPT_DIR/../lib/common.sh"
elif [ -f "/opt/magnus-utils/scripts/lib/common.sh" ]; then
  source "/opt/magnus-utils/scripts/lib/common.sh"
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

DRY_RUN=0
MODE_SYNC=0
MODE_CHECK_MENU=0
AUTO_YES=0
for ARG in "$@"; do
  case "$ARG" in
    --dry-run|--audit|--status) DRY_RUN=1 ;;
    --sync-clientes|--sync)     MODE_SYNC=1 ;;
    --check-menu)               MODE_CHECK_MENU=1 ;;
    --yes|-y)                   AUTO_YES=1 ;;
    --help|-h)
      sed -n '/^# Magnus Utilities/,/^# ===/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      erro "Opção desconhecida: $ARG (use --help para ver as opções)."
      ;;
  esac
done

[ "$EUID" -ne 0 ] && erro "Este script deve ser executado como root."

command -v fail2ban-client >/dev/null 2>&1 || erro "Fail2ban (fail2ban-client) não está instalado neste servidor."

# Caminhos e logs padronizados
LOG_DIR="/var/log/magnus-utils"
mkdir -p "$LOG_DIR"
chmod 750 "$LOG_DIR"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="$LOG_DIR/gerenciar_fail2ban-$TIMESTAMP.log"
touch "$LOG_FILE"
chmod 640 "$LOG_FILE"

LOCAL_IGNORE_FILE="/etc/fail2ban/jail.d/99-provedores-ignoreip.local"
LEGACY_CONF_FILE="/etc/fail2ban/jail.d/99-provedores-ignoreip.conf"
JAIL_LOCAL="/etc/fail2ban/jail.local"

log_msg() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

# =====================================================================
# Detecção de Ambiente (Motor SIP, Jails, IP Local)
# =====================================================================
detectar_motor_sip() {
  if asterisk -rx "pjsip show contacts" 2>/dev/null | grep -qE "Contact:|Objects found:|No objects found"; then
    echo "pjsip"
  elif asterisk -rx "sip show peers" 2>/dev/null | grep -q "sip peers"; then
    echo "chan_sip"
  else
    echo "desconhecido"
  fi
}

detectar_jail_asterisk() {
  local STATUS_OUT
  STATUS_OUT=$(timeout 4 fail2ban-client status 2>/dev/null || true)
  for CANDIDATO in asterisk-iptables asterisk asterisk-tcp; do
    if echo "$STATUS_OUT" | grep -qw "$CANDIDATO"; then
      echo "$CANDIDATO"
      return 0
    fi
  done
  echo "asterisk-iptables"
}

detectar_jails_ativos() {
  timeout 4 fail2ban-client status 2>/dev/null \
    | awk -F':' '/Jail list:/ {print $2}' \
    | tr ',' '\n' \
    | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
    | grep -v '^$'
}

MEU_IP_LOCAL=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}')
[ -z "$MEU_IP_LOCAL" ] && MEU_IP_LOCAL=$(hostname -I 2>/dev/null | awk '{print $1}')
SIP_ENGINE=$(detectar_motor_sip)
JAIL_AST=$(detectar_jail_asterisk)

# =====================================================================
# Validação de IPv4 / CIDR e Matemática de Sub-rede (sem dependências)
# =====================================================================
validar_ipv4() {
  local IP="$1"
  [[ "$IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  read -r O1 O2 O3 O4 <<< "$IP"
  for OCT in "$O1" "$O2" "$O3" "$O4"; do
    [ "$OCT" -ge 0 ] && [ "$OCT" -le 255 ] 2>/dev/null || return 1
  done
  return 0
}

validar_ip_ou_cidr() {
  local ENTRY="$1"
  if [[ "$ENTRY" == */* ]]; then
    local IP="${ENTRY%/*}"
    local MASK="${ENTRY#*/}"
    validar_ipv4 "$IP" || return 1
    [[ "$MASK" =~ ^[0-9]{1,2}$ ]] && [ "$MASK" -ge 8 ] && [ "$MASK" -le 32 ] || return 1
    return 0
  else
    validar_ipv4 "$ENTRY"
  fi
}

ipv4_para_int() {
  local IFS='.'
  read -r A B C D <<< "$1"
  echo $(( (A << 24) + (B << 16) + (C << 8) + D ))
}

# Retorna 0 se IPv4 ($1) pertence ao IP ou CIDR ($2)
ip_pertence_a_entrada() {
  local IP="$1"
  local ENTRY="$2"
  validar_ipv4 "$IP" || return 1

  if [[ "$ENTRY" == */* ]]; then
    local NET="${ENTRY%/*}"
    local BITS="${ENTRY#*/}"
    validar_ipv4 "$NET" || return 1
    [[ "$BITS" =~ ^[0-9]{1,2}$ ]] || return 1
    local IP_INT NET_INT MASK_INT
    IP_INT=$(ipv4_para_int "$IP")
    NET_INT=$(ipv4_para_int "$NET")
    if [ "$BITS" -eq 0 ]; then
      MASK_INT=0
    else
      MASK_INT=$(( (0xFFFFFFFF << (32 - BITS)) & 0xFFFFFFFF ))
    fi
    [ $(( IP_INT & MASK_INT )) -eq $(( NET_INT & MASK_INT )) ]
  else
    [ "$IP" = "$ENTRY" ]
  fi
}

# Retorna 0 se o IP ou bloco ($1, ex: 45.184.252.26 ou 45.184.252.0/24) já está coberto pela lista ($2)
entrada_ja_coberta() {
  local ALVO="$1"
  local LISTA="$2"
  local ALVO_IP="${ALVO%/*}"
  local ALVO_BITS=32
  [[ "$ALVO" == */* ]] && ALVO_BITS="${ALVO#*/}"

  local ITEM
  for ITEM in $LISTA; do
    if [ "$ITEM" = "$ALVO" ]; then
      return 0
    fi
    # Se existe um bloco igual ou maior (menos bits na máscara) que cobre o alvo
    if [[ "$ITEM" == */* ]]; then
      local ITEM_BITS="${ITEM#*/}"
      if [ "$ITEM_BITS" -le "$ALVO_BITS" ] 2>/dev/null && ip_pertence_a_entrada "$ALVO_IP" "$ITEM"; then
        return 0
      fi
    fi
  done
  return 1
}

# Compatibilidade com chamadas antigas
bloco_ja_coberto() {
  entrada_ja_coberta "$1" "$2"
}

# =====================================================================
# Leitura e Gravação Segura de /etc/fail2ban/jail.d/99-provedores-ignoreip.local
# =====================================================================
ler_ignoreip_atual() {
  local TOKENS=""
  # Prioridade: se .local existe, lê dele; senão, semeia a partir do .conf legado + jail.local + runtime
  if [ -f "$LOCAL_IGNORE_FILE" ]; then
    TOKENS=$(awk '/^[[:space:]]*ignoreip[[:space:]]*=/ {sub(/^[^=]*=/, ""); print}' "$LOCAL_IGNORE_FILE" | tr '\n' ' ')
  else
    if [ -f "$LEGACY_CONF_FILE" ]; then
      TOKENS="$TOKENS $(awk '/^[[:space:]]*ignoreip[[:space:]]*=/ {sub(/^[^=]*=/, ""); print}' "$LEGACY_CONF_FILE" | tr '\n' ' ')"
    fi
    if [ -f "$JAIL_LOCAL" ]; then
      TOKENS="$TOKENS $(awk '/^[[:space:]]*ignoreip[[:space:]]*=/ {sub(/^[^=]*=/, ""); print}' "$JAIL_LOCAL" | tr '\n' ' ')"
    fi
  fi

  # Deduplica mantendo ordem e garantindo 127.0.0.1/8 e ::1 sempre presentes
  local RESULT="127.0.0.1/8 ::1"
  local T
  for T in $TOKENS; do
    [ -z "$T" ] && continue
    [ "$T" = "127.0.0.1" ] && continue
    [ "$T" = "127.0.0.1/8" ] && continue
    [ "$T" = "::1" ] && continue
    if ! printf '%s\n' $RESULT | grep -qxF "$T"; then
      RESULT="$RESULT $T"
    fi
  done
  echo "$RESULT"
}

salvar_ignoreip_local() {
  local NOVA_LISTA="$1"
  mkdir -p /etc/fail2ban/jail.d

  # Backup antes de alterar
  if [ -f "$LOCAL_IGNORE_FILE" ]; then
    cp -a "$LOCAL_IGNORE_FILE" "$LOG_DIR/99-provedores-ignoreip.local.bak.$TIMESTAMP" 2>/dev/null || true
  fi

  # Remove arquivo .conf legado se existir (para evitar confusão)
  if [ -f "$LEGACY_CONF_FILE" ]; then
    mv "$LEGACY_CONF_FILE" "$LOG_DIR/99-provedores-ignoreip.conf.migrado.$TIMESTAMP" 2>/dev/null || true
  fi

  cat << EOF_LOCAL > "$LOCAL_IGNORE_FILE"
# =====================================================================
# Magnus Utilities — Lista Branca Permanente de Provedores e Clientes
# Atualizado em: $(date '+%d/%m/%Y %H:%M:%S')
# NOTA: A extensão .local garante prioridade sobre /etc/fail2ban/jail.local,
#       impedindo que o cron Failtwobanip do MagnusBilling sobrescreva esta lista.
# =====================================================================
[DEFAULT]
ignoreip = $NOVA_LISTA
EOF_LOCAL
  chmod 644 "$LOCAL_IGNORE_FILE"
  log_msg "Arquivo $LOCAL_IGNORE_FILE atualizado: ignoreip = $NOVA_LISTA"

  info "Recarregando configuração do Fail2ban..."
  if timeout 15 fail2ban-client reload >/dev/null 2>&1; then
    ok "Fail2ban recarregado com sucesso (sem derrubar chamadas)."
  else
    warn "Aviso ao recarregar Fail2ban — verificando serviço..."
    systemctl is-active fail2ban >/dev/null 2>&1 || warn "Serviço fail2ban não está ativo!"
  fi
}

# =====================================================================
# Leitura Instantânea dos IPs Banidos no Kernel (nunca trava o console!)
# =====================================================================
listar_banidos_kernel() {
  local CHAIN="${1:-f2b-$JAIL_AST}"
  iptables -S "$CHAIN" 2>/dev/null \
    | awk '/^-A / && /-s / {
        for (i=1; i<=NF; i++) {
          if ($i == "-s") {
            ip = $(i+1)
            sub(/\/32$/, "", ip)
            print ip
          }
        }
      }' \
    | awk '!seen[$0]++'
}

desbanir_ip_em_todos_jails() {
  local IP="$1"
  local DESBANIU=0
  local JAIL
  for JAIL in $(detectar_jails_ativos); do
    local RES
    RES=$(timeout 4 fail2ban-client set "$JAIL" unbanip "$IP" 2>/dev/null || echo "0")
    if [ "$RES" = "1" ] || [ "$RES" = "$IP" ]; then
      ok "IP $IP desbanido do jail '$JAIL'."
      log_msg "Unban aplicado: IP=$IP jail=$JAIL"
      DESBANIU=1
    fi
  done
  # Garante remoção também caso exista na chain direta do kernel
  if [ "$DESBANIU" -eq 0 ]; then
    info "IP $IP não constava banido nos jails ativos."
  fi
}

# Desbane qualquer IP atualmente preso na f2b-asterisk-iptables que pertença à lista branca
desbanir_conflitos_com_whitelist() {
  local WHITELIST="$1"
  local BANIDOS
  BANIDOS=$(listar_banidos_kernel "f2b-$JAIL_AST")
  [ -z "$BANIDOS" ] && return 0

  local COUNT=0
  local BIP ENTRY
  while IFS= read -r BIP; do
    [ -z "$BIP" ] && continue
    for ENTRY in $WHITELIST; do
      if ip_pertence_a_entrada "$BIP" "$ENTRY"; then
        timeout 4 fail2ban-client set "$JAIL_AST" unbanip "$BIP" >/dev/null 2>&1 || true
        ok "Desbanido automaticamente $BIP (pertence a $ENTRY)."
        log_msg "Unban automático por whitelist: IP=$BIP entrada=$ENTRY"
        COUNT=$((COUNT + 1))
        break
      fi
    done
  done <<< "$BANIDOS"

  [ "$COUNT" -gt 0 ] && ok "Total de $COUNT IP(s) de clientes desbanido(s) automaticamente."
}

# =====================================================================
# Coleta de Clientes SIP Registrados (IPs exatos ou Blocos /24)
# =====================================================================
# Extrai 1 IPv4 por contato/ramal registrado (sem truncamento de nomes longos!)
coletar_ips_brutos_clientes() {
  if [ "$SIP_ENGINE" = "pjsip" ]; then
    local NOW_EPOCH
    NOW_EPOCH=$(date +%s)

    # Fonte 1 (Principal — nunca trunca usernames longos como P4599218198_101!):
    # AstDB registrar/contact contém o JSON completo com "uri" (já reescrito pelo rewrite_contact=yes) e "expiration_time"
    local DB_IPS
    DB_IPS=$(asterisk -rx "database show registrar/contact" 2>/dev/null \
      | sed -r 's/\x1B\[[0-9;]*[mK]//g' \
      | awk -v now="$NOW_EPOCH" '
        /\/registrar\/contact\// {
          line = $0
          if (match(line, /"expiration_time":"[0-9]+"/)) {
            exp_s = substr(line, RSTART, RLENGTH)
            gsub(/[^0-9]/, "", exp_s)
            if (exp_s + 0 < now) next
          }
          ip = ""
          if (match(line, /"uri":"[^"]*@[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
            part = substr(line, RSTART, RLENGTH)
            sub(/.*@/, "", part)
            ip = part
          } else if (match(line, /"via_addr":"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"/)) {
            part = substr(line, RSTART, RLENGTH)
            gsub(/[^0-9.]/, "", part)
            ip = part
          }
          if (ip != "") print ip
        }
      ')

    if [ -n "$DB_IPS" ]; then
      printf '%s\n' "$DB_IPS"
    else
      # Fonte 2 (Fallback via pjsip show contacts — limpa códigos ANSI e ignora apenas Unavail/Removed)
      asterisk -rx "pjsip show contacts" 2>/dev/null \
        | sed -r 's/\x1B\[[0-9;]*[mK]//g' \
        | grep -i "Contact:" \
        | grep -v "<Aor" \
        | grep -viE "[[:space:]](Unavail|Removed)([[:space:]]|$)" \
        | grep -oE '@[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' \
        | sed 's/^@//'
    fi
  elif [ "$SIP_ENGINE" = "chan_sip" ]; then
    asterisk -rx "sip show peers" 2>/dev/null \
      | sed -r 's/\x1B\[[0-9;]*[mK]//g' \
      | awk 'NR > 1 && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $3 == "D" && $0 !~ /[[:space:]](UNREACHABLE|UNKNOWN)([[:space:]]|$)/ { print $2 }'
  fi
}

# Retorna linhas no formato: "<qtd_ramais> <ip_ou_bloco>" ordenadas do maior para o menor
# Uso: coletar_clientes_registrados [ip|cidr24]
coletar_clientes_registrados() {
  local MODO="${1:-ip}"
  local IPS_RAW
  IPS_RAW=$(coletar_ips_brutos_clientes)
  [ -z "$IPS_RAW" ] && return 0

  if [ "$MODO" = "cidr24" ]; then
    printf '%s\n' "$IPS_RAW" \
      | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$/\1.0\/24/' \
      | sort | uniq -c | sort -rn
  else
    printf '%s\n' "$IPS_RAW" \
      | sort | uniq -c | sort -rn
  fi
}

# Compatibilidade
coletar_blocos_clientes_registrados() {
  coletar_clientes_registrados "cidr24"
}

coletar_ips_troncos_fixos() {
  if mysql -u root -D mbilling -e "SELECT 1;" >/dev/null 2>&1; then
    mysql -u root -D mbilling -N -e "SELECT DISTINCT host FROM pkg_trunk WHERE status = 1 AND host REGEXP '^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$';" 2>/dev/null
  elif [ -f /root/passwordMysql.log ]; then
    local RPW
    RPW=$(tr -d '[:space:]' < /root/passwordMysql.log 2>/dev/null)
    MYSQL_PWD="$RPW" mysql -u root -D mbilling -N -e "SELECT DISTINCT host FROM pkg_trunk WHERE status = 1 AND host REGEXP '^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$';" 2>/dev/null
  fi
}

# =====================================================================
# OPÇÃO 1: Sincronizar Clientes SIP Registrados (IP Exato ou Bloco /24)
# =====================================================================
sincronizar_clientes_registrados() {
  local MODO_SYNC="${1:-}"
  titulo "SINCRONIZAR CLIENTES SIP REGISTRADOS NO FAIL2BAN"
  echo ""
  info "Motor SIP detectado: ${NEGRITO}$SIP_ENGINE${NC}  |  Jail Fail2ban: ${NEGRITO}$JAIL_AST${NC}"
  info "Arquivo permanente:  ${NEGRITO}$LOCAL_IGNORE_FILE${NC}"
  echo ""

  if [ -z "$MODO_SYNC" ]; then
    if [ "$DRY_RUN" -eq 1 ] || [ "$AUTO_YES" -eq 1 ]; then
      MODO_SYNC="ip"
    else
      echo "  Como deseja liberar os clientes registrados na Lista Branca permanente?"
      echo -e "    ${NEGRITO}1)${NC} ${VERDE}Por IP exato de cada cliente (/32)${NC} — Mais seguro (libera só o IP real do cliente)"
      echo -e "    ${NEGRITO}2)${NC} ${AZUL}Por Bloco /24 do provedor${NC} — Ideal para CGNAT / IP dinâmico (cobre todo o /24)"
      echo ""
      read -p "  Escolha [1]: " ESC_MODO
      ESC_MODO=${ESC_MODO:-1}
      case "$ESC_MODO" in
        2) MODO_SYNC="cidr24" ;;
        *) MODO_SYNC="ip" ;;
      esac
      echo ""
    fi
  fi

  local LABEL_COL="IP DO CLIENTE"
  local LABEL_TIPO="IP(s)"
  if [ "$MODO_SYNC" = "cidr24" ]; then
    LABEL_COL="BLOCO /24"
    LABEL_TIPO="bloco(s) /24"
  fi

  local WHITELIST_ATUAL
  WHITELIST_ATUAL=$(ler_ignoreip_atual)
  local BANIDOS_ATUAIS
  BANIDOS_ATUAIS=$(listar_banidos_kernel "f2b-$JAIL_AST")

  local BLOCOS_RAW
  BLOCOS_RAW=$(coletar_clientes_registrados "$MODO_SYNC")
  if [ -z "$BLOCOS_RAW" ]; then
    warn "Nenhum ramal SIP registrado encontrado no Asterisk ($SIP_ENGINE) neste momento."
    return 0
  fi

  local NOVOS_BLOCOS=()
  local NOVOS_BLOCOS_2PLUS=()
  local TOTAL_BLOCOS=0
  local JA_LIBERADOS=0
  local BANIDOS_ENCONTRADOS=0

  echo -e "  ${NEGRITO}Clientes registrados agora no Asterisk (agrupados por $LABEL_COL):${NC}"
  echo ""
  printf "    %-6s %-20s %-18s %s\n" "RAMAIS" "$LABEL_COL" "STATUS WHITELIST" "ALERTA BANIDOS"
  echo "    ─────────────────────────────────────────────────────────────────────"

  while read -r QTD ENTRADA; do
    [ -z "$ENTRADA" ] && continue
    # Ignora redes privadas/loopback (10., 172.16-31., 192.168., 100.64-127., 127.)
    if [[ "$ENTRADA" =~ ^(127\.|10\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; then
      continue
    fi
    TOTAL_BLOCOS=$((TOTAL_BLOCOS + 1))

    # Verifica se existe algum IP desse cliente/bloco banido agora!
    local BAN_MATCH=""
    if [ -n "$BANIDOS_ATUAIS" ]; then
      local BIP
      while IFS= read -r BIP; do
        [ -z "$BIP" ] && continue
        if ip_pertence_a_entrada "$BIP" "$ENTRADA"; then
          BAN_MATCH="${BAN_MATCH}${BIP} "
          BANIDOS_ENCONTRADOS=$((BANIDOS_ENCONTRADOS + 1))
        fi
      done <<< "$BANIDOS_ATUAIS"
    fi

    local ALERT_TXT=""
    [ -n "$BAN_MATCH" ] && ALERT_TXT="${VERMELHO}BANIDO AGORA: ${BAN_MATCH}${NC}"

    if entrada_ja_coberta "$ENTRADA" "$WHITELIST_ATUAL"; then
      JA_LIBERADOS=$((JA_LIBERADOS + 1))
      printf "    %-6s %-20s ${VERDE}%-18s${NC} %b\n" "$QTD" "$ENTRADA" "✓ Já liberado" "$ALERT_TXT"
    else
      NOVOS_BLOCOS+=("$ENTRADA")
      [ "$QTD" -ge 2 ] 2>/dev/null && NOVOS_BLOCOS_2PLUS+=("$ENTRADA")
      printf "    %-6s %-20s ${AMARELO}%-18s${NC} %b\n" "$QTD" "$ENTRADA" "+ NOVO" "$ALERT_TXT"
    fi
  done <<< "$BLOCOS_RAW"

  echo ""
  echo "  Resumo: ${TOTAL_BLOCOS} ${LABEL_TIPO} ativos | ${JA_LIBERADOS} já protegidos | ${#NOVOS_BLOCOS[@]} novo(s)"
  [ "$BANIDOS_ENCONTRADOS" -gt 0 ] && warn "ATENÇÃO: Foram detectados $BANIDOS_ENCONTRADOS IP(s) banidos que pertencem a clientes ativos!"

  # Verifica também troncos com IP fixo
  local TRONCOS_NOVOS=()
  local TIP
  for TIP in $(coletar_ips_troncos_fixos); do
    [ -z "$TIP" ] && continue
    if ! entrada_ja_coberta "$TIP" "$WHITELIST_ATUAL"; then
      TRONCOS_NOVOS+=("$TIP")
    fi
  done

  if [ "${#TRONCOS_NOVOS[@]}" -gt 0 ]; then
    echo ""
    info "Troncos ativos com IP fixo fora da lista branca: ${NEGRITO}${TRONCOS_NOVOS[*]}${NC}"
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    echo ""
    ok "Modo somente leitura (--dry-run): nenhuma alteração aplicada."
    return 0
  fi

  if [ "${#NOVOS_BLOCOS[@]}" -eq 0 ] && [ "${#TRONCOS_NOVOS[@]}" -eq 0 ] && [ "$BANIDOS_ENCONTRADOS" -eq 0 ]; then
    echo ""
    ok "Todos os clientes registrados e troncos já estão protegidos no Fail2ban!"
    return 0
  fi

  local ADICIONAR_LISTA=""
  if [ "$AUTO_YES" -eq 1 ]; then
    ADICIONAR_LISTA="${NOVOS_BLOCOS[*]} ${TRONCOS_NOVOS[*]}"
  else
    echo ""
    echo "  O que deseja liberar no Fail2ban permanente ($LOCAL_IGNORE_FILE)?"
    echo -e "    ${NEGRITO}1)${NC} Liberar TODOS os ${#NOVOS_BLOCOS[@]} ${LABEL_TIPO} novos + troncos fixos (e desbanir eventuais presos)"
    if [ "${#NOVOS_BLOCOS_2PLUS[@]}" -gt 0 ] && [ "${#NOVOS_BLOCOS_2PLUS[@]}" -lt "${#NOVOS_BLOCOS[@]}" ]; then
      echo -e "    ${NEGRITO}2)${NC} Liberar apenas os ${#NOVOS_BLOCOS_2PLUS[@]} ${LABEL_TIPO} com 2 ou mais ramais + troncos fixos"
    fi
    echo -e "    ${NEGRITO}3)${NC} Escolher manualmente (digitar os IPs/blocos desejados)"
    echo -e "    ${NEGRITO}0)${NC} Cancelar e não alterar nada"
    echo ""
    read -p "  Escolha [1]: " OPT_SYNC
    OPT_SYNC=${OPT_SYNC:-1}

    case "$OPT_SYNC" in
      1)
        ADICIONAR_LISTA="${NOVOS_BLOCOS[*]} ${TRONCOS_NOVOS[*]}"
        ;;
      2)
        ADICIONAR_LISTA="${NOVOS_BLOCOS_2PLUS[*]} ${TRONCOS_NOVOS[*]}"
        ;;
      3)
        read -p "  Informe os IPs/blocos separados por espaço (ex: 1.2.3.4 1.2.3.0/24): " MANUAL_LIST
        local M
        for M in $MANUAL_LIST; do
          if validar_ip_ou_cidr "$M"; then
            ADICIONAR_LISTA="$ADICIONAR_LISTA $M"
          else
            warn "Ignorado valor inválido: '$M'"
          fi
        done
        ;;
      0)
        info "Cancelado — nenhuma alteração feita."
        return 0
        ;;
      *)
        warn "Opção inválida."
        return 1
        ;;
    esac
  fi

  local NOVA_LISTA="$WHITELIST_ATUAL"
  local ITEM ADICIONADOS=0
  for ITEM in $ADICIONAR_LISTA; do
    [ -z "$ITEM" ] && continue
    if ! printf '%s\n' $NOVA_LISTA | grep -qxF "$ITEM"; then
      NOVA_LISTA="$NOVA_LISTA $ITEM"
      ADICIONADOS=$((ADICIONADOS + 1))
    fi
  done

  if [ "$ADICIONADOS" -gt 0 ] || [ ! -f "$LOCAL_IGNORE_FILE" ]; then
    salvar_ignoreip_local "$NOVA_LISTA"
    ok "$ADICIONADOS novo(s) registro(s) gravado(s) em $LOCAL_IGNORE_FILE."
  fi

  desbanir_conflitos_com_whitelist "$NOVA_LISTA"
}

# =====================================================================
# OPÇÃO 2: Adicionar IP ou Bloco Manualmente na Lista Branca
# =====================================================================
adicionar_whitelist_manual() {
  titulo "ADICIONAR IP OU BLOCO NA LISTA BRANCA (IGNOREIP)"
  echo ""
  echo "  Exemplos válidos: 1.2.3.4 (IP único) ou 1.2.3.0/24 (bloco inteiro do provedor)"
  echo "  Você pode informar vários separados por espaço."
  echo ""
  read -p "  IP(s) ou bloco(s) para liberar (ENTER para cancelar): " INPUT_IPS
  [ -z "$INPUT_IPS" ] && { info "Cancelado."; return 0; }

  local WHITELIST_ATUAL NOVA_LISTA VALIDOS=0 ITEM
  WHITELIST_ATUAL=$(ler_ignoreip_atual)
  NOVA_LISTA="$WHITELIST_ATUAL"

  for ITEM in $INPUT_IPS; do
    if ! validar_ip_ou_cidr "$ITEM"; then
      warn "Formato inválido ignorado: '$ITEM'"
      continue
    fi
    if printf '%s\n' $NOVA_LISTA | grep -qxF "$ITEM"; then
      info "'$ITEM' já está na lista branca."
    else
      NOVA_LISTA="$NOVA_LISTA $ITEM"
      VALIDOS=$((VALIDOS + 1))
      ok "Adicionado à fila: $ITEM"
    fi
  done

  if [ "$VALIDOS" -eq 0 ]; then
    info "Nenhuma entrada nova para gravar. Verificando se algum IP informado está banido..."
    for ITEM in $INPUT_IPS; do
      validar_ipv4 "$ITEM" && desbanir_ip_em_todos_jails "$ITEM"
    done
    return 0
  fi

  echo ""
  confirma "Gravar $VALIDOS entrada(s) em $LOCAL_IGNORE_FILE e recarregar o Fail2ban?"
  salvar_ignoreip_local "$NOVA_LISTA"
  desbanir_conflitos_com_whitelist "$NOVA_LISTA"
}

# =====================================================================
# OPÇÃO 3: Remover IP ou Bloco da Lista Branca
# =====================================================================
remover_whitelist_manual() {
  titulo "REMOVER IP OU BLOCO DA LISTA BRANCA (IGNOREIP)"
  echo ""
  local WHITELIST_ATUAL
  WHITELIST_ATUAL=$(ler_ignoreip_atual)

  local ITENS=()
  local T IDX=0
  for T in $WHITELIST_ATUAL; do
    # Protege localhost contra remoção acidental
    if [ "$T" = "127.0.0.1/8" ] || [ "$T" = "127.0.0.1" ] || [ "$T" = "::1" ]; then
      continue
    fi
    ITENS+=("$T")
    IDX=$((IDX + 1))
    printf "    %2d) %s\n" "$IDX" "$T"
  done

  if [ "${#ITENS[@]}" -eq 0 ]; then
    info "Não há IPs ou blocos customizados na lista branca (apenas localhost)."
    return 0
  fi

  echo ""
  read -p "  Digite o(s) NÚMERO(S) para remover separados por espaço (ou ENTER para cancelar): " ESCOLHAS
  [ -z "$ESCOLHAS" ] && { info "Cancelado."; return 0; }

  local REMOVER_LISTA=""
  local N
  for N in $ESCOLHAS; do
    if [[ "$N" =~ ^[0-9]+$ ]] && [ "$N" -ge 1 ] && [ "$N" -le "${#ITENS[@]}" ]; then
      REMOVER_LISTA="$REMOVER_LISTA ${ITENS[$((N - 1))]}"
    else
      warn "Número inválido ignorado: '$N'"
    fi
  done

  [ -z "$REMOVER_LISTA" ] && { info "Nada selecionado."; return 0; }

  echo ""
  warn "Entradas que serão REMOVIDAS da lista branca:$REMOVER_LISTA"
  confirma "Confirma a remoção e o reload do Fail2ban?"

  local NOVA_LISTA=""
  for T in $WHITELIST_ATUAL; do
    if ! printf '%s\n' $REMOVER_LISTA | grep -qxF "$T"; then
      NOVA_LISTA="$NOVA_LISTA $T"
    fi
  done
  NOVA_LISTA=$(echo "$NOVA_LISTA" | sed 's/^ *//;s/ *$//')

  salvar_ignoreip_local "$NOVA_LISTA"
  ok "Removido com sucesso."
}

# =====================================================================
# OPÇÃO 4: Bloquear (Banir) IP Manualmente
# =====================================================================
bloquear_ip_manual() {
  titulo "BLOQUEAR (BANIR) IP NO FAIL2BAN"
  echo ""
  read -p "  Informe o endereço IPv4 para bloquear (ex: 1.2.3.4) [ENTER cancela]: " BAN_IP
  BAN_IP=$(echo "$BAN_IP" | tr -d '[:space:]')
  [ -z "$BAN_IP" ] && { info "Cancelado."; return 0; }

  validar_ipv4 "$BAN_IP" || { warn "Endereço IPv4 inválido: '$BAN_IP'"; return 1; }

  # Proteção contra auto-bloqueio
  if [[ "$BAN_IP" =~ ^127\. ]] || [ "$BAN_IP" = "$MEU_IP_LOCAL" ]; then
    erro "Operação bloqueada: não é permitido banir localhost ou o próprio IP deste servidor ($MEU_IP_LOCAL)."
  fi

  local SSH_MEU_IP
  SSH_MEU_IP=$(echo "${SSH_CLIENT:-}" | awk '{print $1}')
  if [ -n "$SSH_MEU_IP" ] && [ "$BAN_IP" = "$SSH_MEU_IP" ]; then
    erro "Operação bloqueada: este IP ($BAN_IP) é o da sua sessão SSH atual! Banir causaria auto-bloqueio."
  fi

  # Alerta se existe ramal registrado nesse IP agora
  if [ "$SIP_ENGINE" = "pjsip" ]; then
    local RAMAIS_NO_IP
    RAMAIS_NO_IP=$(asterisk -rx "pjsip show contacts" 2>/dev/null | grep -c "@${BAN_IP}:" || true)
    if [ "${RAMAIS_NO_IP:-0}" -gt 0 ]; then
      warn "CUIDADO: Existem $RAMAIS_NO_IP ramal(is) SIP REGISTRADO(S) agora neste IP ($BAN_IP)!"
    fi
  fi

  # Alerta se o IP está coberto pela whitelist
  local WHITELIST_ATUAL ENTRY
  WHITELIST_ATUAL=$(ler_ignoreip_atual)
  for ENTRY in $WHITELIST_ATUAL; do
    if ip_pertence_a_entrada "$BAN_IP" "$ENTRY"; then
      warn "Atenção: o IP $BAN_IP está coberto por '$ENTRY' na lista branca (banip manual ainda bloqueia, mas novos eventos serão ignorados)."
      break
    fi
  done

  echo ""
  echo "  Em qual jail deseja aplicar o bloqueio?"
  echo -e "    ${NEGRITO}1)${NC} $JAIL_AST (bloqueio SIP/Asterisk — padrão)"
  if detectar_jails_ativos | grep -qx "ip-blacklist"; then
    echo -e "    ${NEGRITO}2)${NC} ip-blacklist (bloqueio permanente)"
  fi
  if detectar_jails_ativos | grep -qx "sshd"; then
    echo -e "    ${NEGRITO}3)${NC} sshd (bloqueio SSH)"
  fi
  echo ""
  read -p "  Escolha [1]: " OPT_JAIL
  OPT_JAIL=${OPT_JAIL:-1}

  local TARGET_JAIL="$JAIL_AST"
  case "$OPT_JAIL" in
    1) TARGET_JAIL="$JAIL_AST" ;;
    2) TARGET_JAIL="ip-blacklist" ;;
    3) TARGET_JAIL="sshd" ;;
    *) warn "Opção inválida."; return 1 ;;
  esac

  confirma "Confirma BLOQUEAR o IP $BAN_IP no jail '$TARGET_JAIL' agora?"
  if timeout 5 fail2ban-client set "$TARGET_JAIL" banip "$BAN_IP" >/dev/null 2>&1; then
    ok "IP $BAN_IP bloqueado com sucesso no jail '$TARGET_JAIL'."
    log_msg "Ban manual aplicado: IP=$BAN_IP jail=$TARGET_JAIL"
  else
    warn "Não foi possível banir $BAN_IP no jail '$TARGET_JAIL'. Verifique se o jail está ativo."
  fi
}

# =====================================================================
# OPÇÃO 5: Desbanir (Remover do Bloqueio) IP Agora
# =====================================================================
desbanir_ip_interativo() {
  titulo "DESBANIR (TIRAR DO BLOQUEIO) IP NO FAIL2BAN"
  echo ""
  info "Lendo IPs banidos diretamente do kernel (instantâneo)..."

  local BANIDOS_ARR=()
  local BLOCOS_ATIVOS
  BLOCOS_ATIVOS=$(coletar_blocos_clientes_registrados | awk '{print $2}')

  local BIP IDX=0
  while IFS= read -r BIP; do
    [ -z "$BIP" ] && continue
    BANIDOS_ARR+=("$BIP")
    IDX=$((IDX + 1))
    local TAG=""
    local B
    for B in $BLOCOS_ATIVOS; do
      if ip_pertence_a_entrada "$BIP" "$B"; then
        TAG="${AMARELO}← MESMO /24 DE CLIENTE ATIVO ($B)!${NC}"
        break
      fi
    done
    printf "    %3d) %-18s %b\n" "$IDX" "$BIP" "$TAG"
  done < <(listar_banidos_kernel "f2b-$JAIL_AST")

  if [ "${#BANIDOS_ARR[@]}" -eq 0 ]; then
    ok "Nenhum IP banido na chain f2b-$JAIL_AST neste momento."
  fi

  echo ""
  echo "  Digite o(s) NÚMERO(S) da lista acima OU o(s) endereço(s) IP direto (separados por espaço)."
  read -p "  IP(s) ou número(s) para desbanir (ENTER para cancelar): " ESCOLHAS
  [ -z "$ESCOLHAS" ] && { info "Cancelado."; return 0; }

  local IPS_PARA_DESBANIR=()
  local TOK
  for TOK in $ESCOLHAS; do
    if validar_ipv4 "$TOK"; then
      IPS_PARA_DESBANIR+=("$TOK")
    elif [[ "$TOK" =~ ^[0-9]+$ ]] && [ "$TOK" -ge 1 ] && [ "$TOK" -le "${#BANIDOS_ARR[@]}" ]; then
      IPS_PARA_DESBANIR+=("${BANIDOS_ARR[$((TOK - 1))]}")
    else
      warn "Entrada inválida ignorada: '$TOK'"
    fi
  done

  [ "${#IPS_PARA_DESBANIR[@]}" -eq 0 ] && { info "Nenhum IP válido selecionado."; return 0; }

  echo ""
  local IP
  for IP in "${IPS_PARA_DESBANIR[@]}"; do
    desbanir_ip_em_todos_jails "$IP"
  done

  echo ""
  echo "  Deseja adicionar esse(s) IP(s) na Lista Branca permanente para não cair de novo?"
  echo -e "    ${NEGRITO}1)${NC} Apenas o IP exato (/32) — mais seguro"
  echo -e "    ${NEGRITO}2)${NC} O bloco /24 inteiro — ideal para CGNAT"
  echo -e "    ${NEGRITO}0)${NC} Não adicionar agora"
  read -p "  Escolha [0]: " RESP_WL
  RESP_WL=${RESP_WL:-0}
  if [ "$RESP_WL" = "1" ] || [ "$RESP_WL" = "2" ]; then
    local WHITELIST_ATUAL NOVA_LISTA ALVO_WL
    WHITELIST_ATUAL=$(ler_ignoreip_atual)
    NOVA_LISTA="$WHITELIST_ATUAL"
    for IP in "${IPS_PARA_DESBANIR[@]}"; do
      if [ "$RESP_WL" = "2" ]; then
        ALVO_WL=$(echo "$IP" | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$/\1.0\/24/')
      else
        ALVO_WL="$IP"
      fi
      if ! entrada_ja_coberta "$ALVO_WL" "$NOVA_LISTA"; then
        NOVA_LISTA="$NOVA_LISTA $ALVO_WL"
        ok "Adicionado na Lista Branca permanente: $ALVO_WL"
      fi
    done
    salvar_ignoreip_local "$NOVA_LISTA"
  fi
}

# =====================================================================
# OPÇÃO 6: Auditoria / Resumo Completo (Somente Leitura)
# =====================================================================
auditoria_fail2ban() {
  titulo "AUDITORIA FAIL2BAN & CLIENTES SIP (SOMENTE LEITURA)"
  echo ""
  info "Serviço Fail2ban: $(systemctl is-active fail2ban 2>/dev/null || echo 'inativo')"
  info "Motor SIP local:  $SIP_ENGINE  |  Jail Asterisk: $JAIL_AST"
  echo ""

  echo -e "  ${NEGRITO}1. Jails ativos:${NC}"
  local JAIL
  for JAIL in $(detectar_jails_ativos); do
    local CNT
    CNT=$(listar_banidos_kernel "f2b-$JAIL" | wc -l | tr -d '[:space:]')
    echo "    • $JAIL — $CNT IP(s) banido(s) no iptables"
  done

  echo ""
  echo -e "  ${NEGRITO}2. Lista Branca (ignoreip) ativa em runtime no jail '$JAIL_AST':${NC}"
  timeout 4 fail2ban-client get "$JAIL_AST" ignoreip 2>/dev/null | sed 's/^/    /' || warn "Não foi possível ler ignoreip em runtime."

  echo ""
  echo -e "  ${NEGRITO}3. Arquivo permanente ($LOCAL_IGNORE_FILE):${NC}"
  if [ -f "$LOCAL_IGNORE_FILE" ]; then
    ok "Presente (protegido contra sobrescrita do cron do Magnus)."
  else
    warn "Ainda não criado! Use a Opção 1 ou 2 para criá-lo (sem ele, o cron do Magnus sobrescreve jail.local)."
  fi

  echo ""
  echo -e "  ${NEGRITO}4. IPs banidos agora em f2b-$JAIL_AST (máx. 30 exibidos):${NC}"
  local BAN_LIST
  BAN_LIST=$(listar_banidos_kernel "f2b-$JAIL_AST")
  if [ -z "$BAN_LIST" ]; then
    ok "Nenhum IP banido no momento."
  else
    local TOT_BAN
    TOT_BAN=$(printf '%s\n' "$BAN_LIST" | wc -l | tr -d '[:space:]')
    echo "    Total: $TOT_BAN IP(s)"
    printf '%s\n' "$BAN_LIST" | head -n 30 | sed 's/^/    - /'
  fi

  echo ""
  local OLD_DRY="$DRY_RUN"
  DRY_RUN=1
  sincronizar_clientes_registrados
  DRY_RUN="$OLD_DRY"
}

# =====================================================================
# Modo --check-menu (checagem ultrarrápida para banner do setup.sh)
# =====================================================================
if [ "$MODE_CHECK_MENU" -eq 1 ]; then
  _WL=$(ler_ignoreip_atual)
  _BAN=$(listar_banidos_kernel "f2b-$JAIL_AST")
  _IPS=$(coletar_clientes_registrados "ip")
  _TOT=0; _NOVOS=0; _BAN_CLI=0
  while read -r _QTD _IP; do
    [ -z "$_IP" ] && continue
    if [[ "$_IP" =~ ^(127\.|10\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; then
      continue
    fi
    _TOT=$((_TOT + 1))
    if ! entrada_ja_coberta "$_IP" "$_WL"; then
      _NOVOS=$((_NOVOS + 1))
    fi
    if [ -n "$_BAN" ]; then
      while IFS= read -r _BIP; do
        [ -z "$_BIP" ] && continue
        if [ "$_BIP" = "$_IP" ]; then
          _BAN_CLI=$((_BAN_CLI + 1))
        fi
      done <<< "$_BAN"
    fi
  done <<< "$_IPS"
  echo "F2B_TOTAL_BLOCOS=$_TOT F2B_NOVOS_BLOCOS=$_NOVOS F2B_BANIDOS_CLIENTES=$_BAN_CLI F2B_LOCAL_OK=$([ -f "$LOCAL_IGNORE_FILE" ] && echo 1 || echo 0)"
  exit 0
fi

# =====================================================================
# Execução por Flags CLI (--dry-run ou --sync-clientes)
# =====================================================================
if [ "$DRY_RUN" -eq 1 ]; then
  clear
  auditoria_fail2ban
  exit 0
fi

if [ "$MODE_SYNC" -eq 1 ]; then
  clear
  sincronizar_clientes_registrados
  exit 0
fi

# =====================================================================
# Menu Interativo Principal
# =====================================================================
while true; do
  clear
  titulo "GERENCIADOR FAIL2BAN & WHITELIST DE CLIENTES SIP"
  local_ban_cnt=$(listar_banidos_kernel "f2b-$JAIL_AST" | wc -l | tr -d '[:space:]')
  echo ""
  echo -e "  • Motor SIP:          ${NEGRITO}$SIP_ENGINE${NC}  |  Jail principal: ${NEGRITO}$JAIL_AST${NC}"
  echo -e "  • Banidos agora:      ${AMARELO}${NEGRITO}${local_ban_cnt}${NC} IP(s) em f2b-$JAIL_AST"
  if [ -f "$LOCAL_IGNORE_FILE" ]; then
    echo -e "  • Arquivo permanente: ${VERDE}OK${NC} ($LOCAL_IGNORE_FILE)"
  else
    echo -e "  • Arquivo permanente: ${AMARELO}Não criado ainda${NC} (escolha Opção 1 para criar)"
  fi
  echo ""
  echo "  Escolha uma opção:"
  echo -e "    ${NEGRITO}1)${NC} Sincronizar clientes registrados (liberar por IP exato /32 ou Bloco /24 no Fail2ban)"
  echo -e "    ${NEGRITO}2)${NC} Adicionar IP ou bloco /24 na Lista Branca permanente (liberar + desbanir)"
  echo -e "    ${NEGRITO}3)${NC} Remover IP ou bloco da Lista Branca permanente"
  echo -e "    ${NEGRITO}4)${NC} Bloquear (BANIR) um IP manualmente agora"
  echo -e "    ${NEGRITO}5)${NC} Desbanir (TIRAR DO BLOQUEIO) um IP agora (lista interativa)"
  echo -e "    ${NEGRITO}6)${NC} Auditoria completa: ver banidos, whitelist e blocos de clientes (somente leitura)"
  echo -e "    ${NEGRITO}0)${NC} Voltar ao menu principal"
  echo ""
  read -p "  Opção [1-6 ou 0]: " OPT_MENU

  case "$OPT_MENU" in
    1) sincronizar_clientes_registrados; echo ""; read -p "  Pressione ENTER para continuar..." ;;
    2) adicionar_whitelist_manual;       echo ""; read -p "  Pressione ENTER para continuar..." ;;
    3) remover_whitelist_manual;         echo ""; read -p "  Pressione ENTER para continuar..." ;;
    4) bloquear_ip_manual;               echo ""; read -p "  Pressione ENTER para continuar..." ;;
    5) desbanir_ip_interativo;           echo ""; read -p "  Pressione ENTER para continuar..." ;;
    6) auditoria_fail2ban;               echo ""; read -p "  Pressione ENTER para continuar..." ;;
    0) exit 0 ;;
    *) warn "Opção inválida."; sleep 1 ;;
  esac
done
