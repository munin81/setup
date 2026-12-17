#!/bin/bash
# =====================================================================
# Magnus Utilities — liberar_ip_firewall.sh
# Versão: 2.0 (17/12/2026)
# Função: Libera IP no firewall (firewalld/iptables), Fail2ban e/ou
#         Painel Web/API do Apache (magnus-blindagem.conf) sem apagar
#         os IPs já autorizados — ideal para HUB, N8N, SSH e migração.
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos: Executar como root
# Uso: bash liberar_ip_firewall.sh [IP] [--ssh|--web|--hub|--all]
#
# Idempotência: SIM (não duplica IPs já presentes no firewall ou Apache)
# Modifica estado: SIM (regras de firewall, Fail2ban e/ou Apache)
# Requer janela de manutenção: NÃO
# =====================================================================

set -o pipefail

# Garante /usr/sbin e /sbin no PATH (evita falhas ao entrar via 'su' sem '-')
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/local/bin:/usr/bin:/bin}"

[ "$EUID" -ne 0 ] && { echo "Execute como root."; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_LIB="$SCRIPT_DIR/../lib/common.sh"
if [ -f "$COMMON_LIB" ]; then
  source "$COMMON_LIB"
elif [ -f "/opt/magnus-utils/scripts/lib/common.sh" ]; then
  source "/opt/magnus-utils/scripts/lib/common.sh"
else
  VERDE='\033[0;32m'; AMARELO='\033[1;33m'; VERMELHO='\033[0;31m'; AZUL='\033[0;34m'; NEGRITO='\033[1m'; NC='\033[0m'
  ok()    { echo -e "  ${VERDE}✓${NC} $1"; }
  warn()  { echo -e "  ${AMARELO}⚠${NC} $1"; }
  erro()  { echo -e "  ${VERMELHO}✗ ERRO:${NC} $1"; exit 1; }
  info()  { echo -e "  ${AZUL}ℹ${NC} $1"; }
  titulo(){ echo ""; echo -e "${NEGRITO}${AZUL}═══ $1 ═══${NC}"; }
fi

clear
titulo "LIBERAR IP NO FIREWALL E PAINEL WEB/API (HUB / SSH / MIGRAÇÃO)"

# Validação e normalização IPv4 / CIDR
validar_ou_normalizar_ip() {
  local ENTRADA="$1"
  local IP_PART MASK_PART O1 O2 O3 O4 IP_INT MASK_INT NET_INT N1 N2 N3 N4 REDE_CIDR ESC

  if [[ "$ENTRADA" == */* ]]; then
    IP_PART="${ENTRADA%%/*}"
    MASK_PART="${ENTRADA#*/}"
    if ! [[ "$MASK_PART" =~ ^[0-9]+$ ]] || [ "$MASK_PART" -lt 0 ] || [ "$MASK_PART" -gt 32 ]; then
      return 1
    fi
  else
    IP_PART="$ENTRADA"
    MASK_PART=""
  fi

  if ! [[ "$IP_PART" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    return 1
  fi
  O1="${BASH_REMATCH[1]}"; O2="${BASH_REMATCH[2]}"; O3="${BASH_REMATCH[3]}"; O4="${BASH_REMATCH[4]}"
  if [ "$O1" -gt 255 ] || [ "$O2" -gt 255 ] || [ "$O3" -gt 255 ] || [ "$O4" -gt 255 ]; then
    return 1
  fi

  if [ -n "$MASK_PART" ] && [ "$MASK_PART" -lt 32 ]; then
    IP_INT=$(( (O1 << 24) | (O2 << 16) | (O3 << 8) | O4 ))
    if [ "$MASK_PART" -eq 0 ]; then
      MASK_INT=0
    else
      MASK_INT=$(( (0xFFFFFFFF << (32 - MASK_PART)) & 0xFFFFFFFF ))
    fi
    NET_INT=$(( IP_INT & MASK_INT ))
    if [ "$IP_INT" -ne "$NET_INT" ]; then
      N1=$(( (NET_INT >> 24) & 255 ))
      N2=$(( (NET_INT >> 16) & 255 ))
      N3=$(( (NET_INT >> 8) & 255 ))
      N4=$(( NET_INT & 255 ))
      REDE_CIDR="${N1}.${N2}.${N3}.${N4}/${MASK_PART}"
      echo "" >&2
      warn "O bloco '${ENTRADA}' possui bits de host preenchidos (firewalld rejeita com INVALID_ADDR)." >&2
      echo "    1) Liberar apenas o IP único: ${IP_PART}" >&2
      echo "    2) Liberar toda a faixa CIDR válida: ${REDE_CIDR}" >&2
      read -p "  Escolha [1]: " ESC </dev/tty
      ESC=${ESC:-1}
      [ "$ESC" = "2" ] && echo "$REDE_CIDR" || echo "$IP_PART"
      return 0
    fi
  fi

  echo "$ENTRADA"
  return 0
}

RAW_IP="${1:-}"
MODO_RAPIDO="${2:-}"
LIB_IP=""

while true; do
  if [ -z "$RAW_IP" ]; then
    read -p "  Informe o IP ou bloco CIDR a ser liberado (ex: 1.2.3.4 ou 1.2.3.0/24): " RAW_IP
  fi
  RAW_IP=$(echo "$RAW_IP" | tr -d '[:space:]')
  if [ -z "$RAW_IP" ]; then
    warn "Informe um IP ou bloco CIDR válido."
    continue
  fi
  LIB_IP=$(validar_ou_normalizar_ip "$RAW_IP") && break
  warn "IP ou bloco inválido: '$RAW_IP'"
  RAW_IP=""
done

# Detecta automaticamente a porta SSH real ativa neste servidor
SSH_PORT_ATUAL=$(sshd -T 2>/dev/null | awk '/^port / {print $2; exit}')
[ -z "$SSH_PORT_ATUAL" ] && SSH_PORT_ATUAL=$(grep -iE "^[[:space:]]*Port[[:space:]]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $NF}' | head -1)
SSH_PORT_ATUAL=${SSH_PORT_ATUAL:-22}

case "$MODO_RAPIDO" in
  --ssh|1) OPCAO_PORTA=1 ;;
  --web|2) OPCAO_PORTA=2 ;;
  --hub|3) OPCAO_PORTA=3 ;;
  4)       OPCAO_PORTA=4 ;;
  --all|5) OPCAO_PORTA=5 ;;
  *)
    echo ""
    info "Porta SSH detectada neste servidor: ${NEGRITO}TCP $SSH_PORT_ATUAL${NC}"
    info "Selecione o nível de liberação para ${NEGRITO}$LIB_IP${NC}:"
    echo "  1) SSH (porta TCP $SSH_PORT_ATUAL) — [Migração / Administração SSH]"
    echo "  2) Painel Web / API (Apache magnus-blindagem.conf) — [HUB / N8N / Novo Escritório]"
    echo "  3) Web/API + MySQL (Apache + porta 3306) — [HUB completo com acesso ao banco]"
    echo "  4) SSH + MySQL (portas TCP $SSH_PORT_ATUAL e 3306) — [Migração + DBeaver/Admin]"
    echo "  5) Acesso Total (Firewall zona trusted + Painel Web/API Apache) — [Servidores confiáveis]"
    echo ""
    read -p "  Escolha a opção [1-5, padrão 2]: " OPCAO_PORTA
    OPCAO_PORTA=${OPCAO_PORTA:-2}
    ;;
esac

# Helper: acrescenta o IP no Apache (magnus-blindagem.conf) preservando os IPs existentes
liberar_ip_apache_web() {
  local IP_ALVO="$1"
  local BLIND_LINK="/etc/apache2/conf-enabled/magnus-blindagem.conf"
  local HTACCESS="/var/www/html/mbilling/.htaccess"

  # 1. Libera em magnus-blindagem.conf (se a blindagem web estiver ativa)
  if [ -f "$BLIND_LINK" ]; then
    local REAL_BLIND
    REAL_BLIND=$(readlink -f "$BLIND_LINK" 2>/dev/null || echo "$BLIND_LINK")
    local IP_ESC
    IP_ESC=$(printf '%s' "$IP_ALVO" | sed 's/[.[\*^$()+?{|]/\\&/g')

    if grep -qE "^[[:space:]]*Require[[:space:]]+ip[[:space:]].*(^|[[:space:]])${IP_ESC}([[:space:]]|$)" "$REAL_BLIND" 2>/dev/null; then
      ok "IP $IP_ALVO já estava liberado em $REAL_BLIND."
    elif grep -qE "^[[:space:]]*Require[[:space:]]+ip[[:space:]]+" "$REAL_BLIND" 2>/dev/null; then
      local BKP_BLIND="${REAL_BLIND}.bak.$(date +%Y%m%d_%H%M%S)"
      cp -p "$REAL_BLIND" "$BKP_BLIND"
      sed -i -E "s|^([[:space:]]*Require[[:space:]]+ip[[:space:]]+.*)|\1 ${IP_ALVO}|" "$REAL_BLIND"

      if command -v apache2ctl >/dev/null 2>&1 && apache2ctl configtest 2>&1 | grep -qi "Syntax OK"; then
        systemctl reload apache2 >/dev/null 2>&1 || systemctl restart apache2 >/dev/null 2>&1 || true
        ok "IP $IP_ALVO acrescentado em $REAL_BLIND e Apache recarregado."
        local LISTA_ATUAL
        LISTA_ATUAL=$(grep -m1 -E "^[[:space:]]*Require[[:space:]]+ip[[:space:]]+" "$REAL_BLIND" | sed -E 's/^[[:space:]]*Require[[:space:]]+ip[[:space:]]+//')
        info "IPs autorizados no Painel Web/API agora: ${NEGRITO}${LISTA_ATUAL}${NC}"
      else
        cp -p "$BKP_BLIND" "$REAL_BLIND"
        erro "Falha na validação de sintaxe do Apache ao adicionar $IP_ALVO. Alteração revertida."
      fi
    else
      warn "Arquivo $REAL_BLIND encontrado, mas sem linha 'Require ip'. Verifique manualmente."
    fi
  else
    info "Blindagem Web do Apache ($BLIND_LINK) não está ativa — acesso Web/API já aberto no Apache."
  fi

  # 2. Verifica e remove eventual 'Deny from <IP>' no .htaccess do MagnusBilling
  if [ -f "$HTACCESS" ]; then
    local IP_ESC_HT
    IP_ESC_HT=$(printf '%s' "$IP_ALVO" | sed 's/[.[\*^$()+?{|]/\\&/g')
    if grep -qiE "^[[:space:]]*Deny[[:space:]]+from[[:space:]]+${IP_ESC_HT}([[:space:]]|$)" "$HTACCESS" 2>/dev/null; then
      cp -p "$HTACCESS" "${HTACCESS}.bak.$(date +%Y%m%d_%H%M%S)"
      sed -i -E "/^[[:space:]]*[Dd]eny[[:space:]]+[Ff]rom[[:space:]]+${IP_ESC_HT}([[:space:]]|$)/d" "$HTACCESS"
      ok "Regra 'Deny from $IP_ALVO' removida de $HTACCESS."
    fi
  fi
}

# ---------------------------------------------------------------------
# 1. Desbloquear no Fail2ban (SSH, Asterisk e Web/API Magnus)
# ---------------------------------------------------------------------
if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active fail2ban >/dev/null 2>&1; then
  info "Verificando se $LIB_IP está bloqueado no Fail2ban..."
  if iptables -S 2>/dev/null | grep -E "f2b-|fail2ban-" | grep -qF "$LIB_IP"; then
    for JAIL in sshd ssh ssh-iptables asterisk asterisk-iptables mbilling_login mbilling_ddos ip-blacklist; do
      timeout 3 fail2ban-client set "$JAIL" unbanip "$LIB_IP" >/dev/null 2>&1 || true
    done
    ok "IP $LIB_IP estava banido no Fail2ban e foi desbloqueado."
  else
    ok "Fail2ban verificado (IP não consta na lista de banidos)."
  fi
fi

# ---------------------------------------------------------------------
# 2. Aplicar no Apache Web/API (Opções 2, 3 e 5)
# ---------------------------------------------------------------------
if [ "$OPCAO_PORTA" = "2" ] || [ "$OPCAO_PORTA" = "3" ] || [ "$OPCAO_PORTA" = "5" ]; then
  liberar_ip_apache_web "$LIB_IP"
fi

# ---------------------------------------------------------------------
# 3. Aplicar no Firewalld / IPtables (Opções 1, 3, 4 e 5)
# ---------------------------------------------------------------------
if [ "$OPCAO_PORTA" != "2" ]; then
  APLICOU=0

  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
    info "firewalld detectado ativo — aplicando regras permanentes..."

    case "$OPCAO_PORTA" in
      1)
        firewall-cmd --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"$SSH_PORT_ATUAL\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"$SSH_PORT_ATUAL\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        ok "Porta SSH ($SSH_PORT_ATUAL/tcp) liberada para $LIB_IP no firewalld (runtime e permanente)."
        ;;
      3)
        firewall-cmd --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"3306\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"3306\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        ok "Porta MySQL (3306/tcp) liberada para $LIB_IP no firewalld (runtime e permanente)."
        ;;
      4)
        firewall-cmd --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"$SSH_PORT_ATUAL\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"$SSH_PORT_ATUAL\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"3306\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$LIB_IP\" port port=\"3306\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        ok "Portas $SSH_PORT_ATUAL e 3306/tcp liberadas para $LIB_IP no firewalld (runtime e permanente)."
        ;;
      5)
        firewall-cmd --zone=trusted --add-source="$LIB_IP" >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=trusted --add-source="$LIB_IP" >/dev/null 2>&1 || true
        ok "IP $LIB_IP adicionado à zona 'trusted' (acesso total) no firewalld (runtime e permanente)."
        ;;
      *)
        erro "Opção inválida."
        ;;
    esac

    APLICOU=1
  fi

  if [ $APLICOU -eq 0 ] && command -v iptables >/dev/null 2>&1; then
    info "Aplicando regra no iptables..."
    case "$OPCAO_PORTA" in
      1)
        iptables -C INPUT -p tcp -s "$LIB_IP" --dport "$SSH_PORT_ATUAL" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp -s "$LIB_IP" --dport "$SSH_PORT_ATUAL" -j ACCEPT
        ok "Porta SSH ($SSH_PORT_ATUAL/tcp) liberada no iptables."
        ;;
      3)
        iptables -C INPUT -p tcp -s "$LIB_IP" --dport 3306 -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp -s "$LIB_IP" --dport 3306 -j ACCEPT
        ok "Porta MySQL (3306/tcp) liberada no iptables."
        ;;
      4)
        iptables -C INPUT -p tcp -s "$LIB_IP" --dport "$SSH_PORT_ATUAL" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp -s "$LIB_IP" --dport "$SSH_PORT_ATUAL" -j ACCEPT
        iptables -C INPUT -p tcp -s "$LIB_IP" --dport 3306 -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp -s "$LIB_IP" --dport 3306 -j ACCEPT
        ok "Portas $SSH_PORT_ATUAL e 3306/tcp liberadas no iptables."
        ;;
      5)
        iptables -C INPUT -s "$LIB_IP" -j ACCEPT 2>/dev/null || iptables -I INPUT -s "$LIB_IP" -j ACCEPT
        ok "Acesso total liberado para $LIB_IP no iptables."
        ;;
    esac

    if [ -f /etc/iptables/rules.v4 ]; then
      iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
      ok "Regras salvas em /etc/iptables/rules.v4."
    fi
    APLICOU=1
  fi

  [ $APLICOU -eq 0 ] && warn "Nenhum firewall ativo detectado neste servidor. Verifique suas regras manualmente."
fi

# ---------------------------------------------------------------------
# Resumo Final
# ---------------------------------------------------------------------
titulo "IP LIBERADO COM SUCESSO"
echo ""
echo -e "  O IP ${NEGRITO}$LIB_IP${NC} agora tem a permissão solicitada neste servidor."
echo ""
case "$OPCAO_PORTA" in
  1|4)
    echo "  Para testar SSH a partir do outro servidor:"
    echo "    ssh -p $SSH_PORT_ATUAL root@<IP_DESTE_SERVIDOR>"
    ;;
  2)
    echo "  O acesso ao Painel Web / API (HTTP/HTTPS) foi liberado sem afetar os IPs já autorizados."
    ;;
  3)
    echo "  O acesso ao Painel Web / API (Apache) e MySQL (3306) foi liberado."
    ;;
  5)
    echo "  Acesso total liberado no Firewall (zona trusted) e no Painel Web / API (Apache)."
    ;;
esac
echo ""
exit 0
