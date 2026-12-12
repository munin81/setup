#!/bin/bash
# =====================================================================
# Magnus Utilities — blindar_ssh_magnus.sh
# Versão: 2.2 (12 de dezembro de 2026)
# Função: Restringir o acesso SSH exclusivamente aos IPs cadastrados
#         e permitir alteração segura para uma porta SSH customizada
#         (bloqueia/evita a conexão no firewall para qualquer IP não autorizado)
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos:
#   - Rodar como root via SSH
#   - Firewalld ativo (padrão MagnusBilling) ou IPtables instalado
#
# Uso: bash blindar_ssh_magnus.sh
#
# Idempotência: SIM
# Modifica estado: SIM (/etc/ssh/sshd_config e regras de firewall)
# Requer janela de manutenção: Recomendado console KVM aberto
# =====================================================================

set -o pipefail

# Garante /usr/sbin e /sbin no PATH (evita falhas ao entrar via 'su' sem '-')
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/local/bin:/usr/bin:/bin}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_LIB="$SCRIPT_DIR/../lib/common.sh"
if [ -f "$COMMON_LIB" ]; then
    source "$COMMON_LIB"
elif [ -f "/opt/magnus-utils/scripts/lib/common.sh" ]; then
    source "/opt/magnus-utils/scripts/lib/common.sh"
else
    VERDE='\033[0;32m'; AMARELO='\033[1;33m'; VERMELHO='\033[0;31m'; AZUL='\033[0;34m'; NEGRITO='\033[1m'; NC='\033[0m'
    ok() { echo -e "  ${VERDE}✓${NC} $1"; }
    info() { echo -e "  ${AZUL}➜${NC} $1"; }
    warn() { echo -e "  ${AMARELO}⚠${NC} $1"; }
    erro() { echo -e "  ${VERMELHO}✗ ERRO:${NC} $1"; exit 1; }
    titulo() { echo ""; echo -e "${NEGRITO}${AZUL}═══ $1 ═══${NC}"; }
    confirma() {
        read -p "  $1 [s/N]: " RESP
        [[ "$RESP" =~ ^[Ss]$ ]] || erro "Operação cancelada pelo usuário."
    }
fi

[ "$EUID" -ne 0 ] && erro "Este script deve ser executado como root."

SSHD_BIN="$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)"
[ ! -x "$SSHD_BIN" ] && erro "Binário 'sshd' não encontrado no servidor. O pacote openssh-server está instalado?"

clear
titulo "BLINDAGEM DE ACESSO SSH (POR IP CADASTRADO E PORTA)"

echo ""
info "Este utilitário bloqueia a porta SSH no firewall para qualquer visitante não cadastrado."
info "Diferente da web (que exibe página de bloqueio), o SSH ${NEGRITO}evita e descarta a conexão${NC},"
info "impedindo scanners de porta, ataques de força bruta e tentativas de autenticação."
echo ""

# ---------------------------------------------------------------------
# 0. Pré-validação obrigatória de Firewall ativo (nunca pular em silêncio)
# ---------------------------------------------------------------------
FW_ENGINE=""
if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
    FW_ENGINE="firewalld"
    ok "Firewall detectado e ativo: firewalld"
elif command -v firewall-cmd >/dev/null 2>&1; then
    warn "O firewalld está instalado, mas INATIVO (stopped)."
    read -p "  Deseja ativar o serviço firewalld agora antes de blindar o SSH? [S/n]: " ATIVAR_FWD
    ATIVAR_FWD=${ATIVAR_FWD:-S}
    if [[ "$ATIVAR_FWD" =~ ^[Ss]$ ]]; then
        systemctl enable --now firewalld >/dev/null 2>&1 || erro "Falha ao iniciar firewalld."
        FW_ENGINE="firewalld"
        ok "Serviço firewalld iniciado e habilitado."
    else
        erro "Não é possível blindar o SSH sem firewall ativo. Inicie o firewalld (systemctl enable --now firewalld) e tente novamente."
    fi
elif command -v iptables >/dev/null 2>&1; then
    FW_ENGINE="iptables"
    warn "Firewalld não encontrado — será utilizado iptables."
else
    warn "Nenhum firewall (firewalld ou iptables) foi encontrado neste servidor!"
    info "Em servidores Debian 12/13 recém-instalados, o firewalld é instalado automaticamente pelo instalador do MagnusBilling 8 (Opção 1)."
    info "Você pode instalar o MagnusBilling 8 primeiro (Opção 1) ou instalar o firewalld agora:"
    echo -e "      ${VERDE}apt update && apt install -y firewalld && systemctl enable --now firewalld${NC}"
    echo ""
    erro "Blindagem abortada: instale/ative o firewalld antes de executar a blindagem SSH."
fi
echo ""

# ---------------------------------------------------------------------
# Função de validação e normalização de IPv4 / CIDR
# ---------------------------------------------------------------------
validar_ip_cidr() {
    local ENTRADA="$1"
    local IP_PART MASK_PART O1 O2 O3 O4 IP_INT MASK_INT NET_INT N1 N2 N3 N4 REDE_CIDR ESCOLHA_CIDR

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
            warn "O bloco '${ENTRADA}' possui bits de host preenchidos (o firewalld rejeita com INVALID_ADDR)." >&2
            echo "    1) Liberar apenas o IP único: ${IP_PART}" >&2
            echo "    2) Liberar toda a faixa CIDR válida: ${REDE_CIDR}" >&2
            read -p "  Escolha [1]: " ESCOLHA_CIDR </dev/tty
            ESCOLHA_CIDR=${ESCOLHA_CIDR:-1}
            if [ "$ESCOLHA_CIDR" = "2" ]; then
                echo "$REDE_CIDR"
            else
                echo "$IP_PART"
            fi
            return 0
        fi
    fi

    echo "$ENTRADA"
    return 0
}

# ---------------------------------------------------------------------
# 1. Identificar e Configurar Porta SSH
# ---------------------------------------------------------------------
mkdir -p /run/sshd 2>/dev/null || true
chmod 0755 /run/sshd 2>/dev/null || true

CURRENT_SSH_PORT=$("$SSHD_BIN" -T 2>/dev/null | awk '/^port / {print $2; exit}')
if [ -z "$CURRENT_SSH_PORT" ]; then
    CURRENT_SSH_PORT=$(grep -iE "^[[:space:]]*Port[[:space:]]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $NF}' | head -1)
fi
CURRENT_SSH_PORT=${CURRENT_SSH_PORT:-22}

info "Porta SSH atual detectada no sistema: ${NEGRITO}$CURRENT_SSH_PORT${NC}"
echo ""

read -p "  Deseja alterar a porta SSH do servidor? [s/N]: " QUER_MUDAR_PORTA
if [[ "$QUER_MUDAR_PORTA" =~ ^[Ss]$ ]]; then
    while true; do
        read -p "  Informe a nova porta SSH customizada (ex: entre 10000 e 60000): " DESIRED_PORT
        DESIRED_PORT=$(echo "$DESIRED_PORT" | tr -d '[:space:]')
        if [ -z "$DESIRED_PORT" ]; then
            warn "Digite uma porta numérica customizada (evite portas padrão conhecidas)."
            continue
        fi
        if ! [[ "$DESIRED_PORT" =~ ^[0-9]+$ ]] || [ "$DESIRED_PORT" -lt 1024 ] || [ "$DESIRED_PORT" -gt 65535 ]; then
            warn "Porta inválida ('$DESIRED_PORT'). Informe um número entre 1024 e 65535."
            continue
        fi
        TARGET_SSH_PORT="$DESIRED_PORT"
        break
    done
else
    TARGET_SSH_PORT="$CURRENT_SSH_PORT"
fi

# ---------------------------------------------------------------------
# 2. Coleta dos IPs Autorizados
# ---------------------------------------------------------------------
echo ""
info "Informe os IPs ou blocos CIDR que terão permissão de conexão SSH."
echo ""

ALLOWED_IPS=""
while true; do
    read -p "  IP/Bloco autorizado 1 (ex: 1.2.3.4 ou 1.2.3.0/24): " B1
    B1=$(echo "$B1" | tr -d '[:space:]')
    [ -z "$B1" ] && { warn "Informe ao menos um IP ou bloco CIDR autorizado."; continue; }
    B1_VALID=$(validar_ip_cidr "$B1") || { warn "IP/CIDR inválido: '$B1'. Use formato ex: 1.2.3.4 ou 1.2.3.0/24."; continue; }
    ALLOWED_IPS="$B1_VALID"
    break
done

while true; do
    read -p "  Outro IP/Bloco autorizado (ex: 1.2.3.4 — ENTER para encerrar): " BX
    BX=$(echo "$BX" | tr -d '[:space:]')
    [ -z "$BX" ] && break
    BX_VALID=$(validar_ip_cidr "$BX") || { warn "IP/CIDR inválido: '$BX'. Tente novamente."; continue; }
    ALLOWED_IPS="$ALLOWED_IPS $BX_VALID"
done

echo ""
titulo "RESUMO DA CONFIGURAÇÃO"
echo "  Firewall ativo:      $FW_ENGINE"
if [ "$TARGET_SSH_PORT" != "$CURRENT_SSH_PORT" ]; then
    echo "  Porta SSH atual:     TCP $CURRENT_SSH_PORT"
    echo "  Nova Porta SSH:      TCP $TARGET_SSH_PORT (será reconfigurada)"
else
    echo "  Porta protegida:     TCP $TARGET_SSH_PORT (inalterada)"
fi
echo "  IPs com permissão:   $ALLOWED_IPS"
echo "  Demais conexões:     Descartadas/bloqueadas no firewall (sem handshake)"
echo ""
confirma "Deseja aplicar a blindagem e configurações agora?"

# ---------------------------------------------------------------------
# 3. Backup de Segurança
# ---------------------------------------------------------------------
titulo "1. Criando backups de segurança"
BKP_DIR="/root/ssh-blindagem-backup-$(date +%Y%m%d_%H%M%S)"
mkdir -p "$BKP_DIR"

# Backup do SSH
cp -a /etc/ssh/sshd_config "$BKP_DIR/sshd_config"
[ -d /etc/ssh/sshd_config.d ] && cp -rp /etc/ssh/sshd_config.d "$BKP_DIR/" 2>/dev/null

# Detecta se Debian 12/13 usa socket activation
SOCKET_WAS_ACTIVE=0
if systemctl is-active ssh.socket >/dev/null 2>&1; then
    SOCKET_WAS_ACTIVE=1
fi

# Backup do Firewall
if [ "$FW_ENGINE" = "firewalld" ]; then
    cp -rp /etc/firewalld/zones "$BKP_DIR/" 2>/dev/null || true
elif [ "$FW_ENGINE" = "iptables" ]; then
    iptables-save > "$BKP_DIR/iptables.v4"
fi
ok "Backup armazenado em $BKP_DIR"

# Função universal de reversão
reverter_geral() {
    warn "Restaurando configurações anteriores por segurança..."
    if [ -f "$BKP_DIR/sshd_config" ]; then
        cp -a "$BKP_DIR/sshd_config" /etc/ssh/sshd_config
        if [ -d "$BKP_DIR/sshd_config.d" ]; then
            rm -f /etc/ssh/sshd_config.d/99-magnus-ssh-port.conf 2>/dev/null || true
            cp -rp "$BKP_DIR/sshd_config.d/"* /etc/ssh/sshd_config.d/ 2>/dev/null || true
        fi
        if [ "$SOCKET_WAS_ACTIVE" -eq 1 ]; then
            systemctl disable --now ssh.service >/dev/null 2>&1 || true
            systemctl enable --now ssh.socket >/dev/null 2>&1 || true
            systemctl restart ssh.socket >/dev/null 2>&1 || true
        else
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true
        fi
    fi

    if [ "$FW_ENGINE" = "firewalld" ]; then
        cp -rp "$BKP_DIR/zones/"* /etc/firewalld/zones/ 2>/dev/null || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    elif [ "$FW_ENGINE" = "iptables" ] && [ -f "$BKP_DIR/iptables.v4" ]; then
        iptables-restore < "$BKP_DIR/iptables.v4"
    fi
    ok "Configurações anteriores restauradas com sucesso."
}

# Helper para adicionar rich-rule validando erro (nunca silencia falha real)
adicionar_rich_rule_fw() {
    local RULE="$1"
    local OUT_PERM OUT_RUN

    OUT_PERM=$(firewall-cmd --permanent --zone=public --add-rich-rule="$RULE" 2>&1)
    if [ $? -ne 0 ] && ! echo "$OUT_PERM" | grep -qi "ALREADY_ENABLED"; then
        warn "Falha ao adicionar regra permanente no firewalld: $OUT_PERM"
        reverter_geral
        erro "Abortado antes de remover acesso SSH global para evitar auto-bloqueio."
    fi

    OUT_RUN=$(firewall-cmd --zone=public --add-rich-rule="$RULE" 2>&1)
    if [ $? -ne 0 ] && ! echo "$OUT_RUN" | grep -qi "ALREADY_ENABLED"; then
        warn "Falha ao adicionar regra em runtime no firewalld: $OUT_RUN"
        reverter_geral
        erro "Abortado antes de remover acesso SSH global para evitar auto-bloqueio."
    fi
}

# ---------------------------------------------------------------------
# 4. Aplicação das Regras no Firewall
# ---------------------------------------------------------------------
titulo "2. Aplicando regras no Firewall"

if [ "$FW_ENGINE" = "firewalld" ]; then
    info "Firewall ativo: firewalld"

    # Libera a nova porta (e mantém temporariamente a antiga durante o teste) ANTES de remover portas globais
    for IP_AUTH in $ALLOWED_IPS; do
        info "Liberando TCP $TARGET_SSH_PORT para $IP_AUTH..."
        adicionar_rich_rule_fw "rule family=\"ipv4\" source address=\"$IP_AUTH\" port port=\"$TARGET_SSH_PORT\" protocol=\"tcp\" accept"

        if [ "$TARGET_SSH_PORT" != "$CURRENT_SSH_PORT" ]; then
            adicionar_rich_rule_fw "rule family=\"ipv4\" source address=\"$IP_AUTH\" port port=\"$CURRENT_SSH_PORT\" protocol=\"tcp\" accept"
        fi
    done

    # Remove acesso público global das portas SSH somente após todas as rich-rules estarem ativas
    info "Removendo portas SSH públicas irrestritas da zona pública..."
    for P_REM in 22 22022 "$CURRENT_SSH_PORT" "$TARGET_SSH_PORT"; do
        firewall-cmd --permanent --zone=public --remove-port="${P_REM}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --zone=public --remove-port="${P_REM}/tcp" >/dev/null 2>&1 || true
    done
    firewall-cmd --permanent --zone=public --remove-service=ssh >/dev/null 2>&1 || true
    firewall-cmd --zone=public --remove-service=ssh >/dev/null 2>&1 || true

    ok "Regras do Firewalld ativas em runtime e permanentes."

elif [ "$FW_ENGINE" = "iptables" ]; then
    info "Firewall ativo: iptables"

    iptables -C INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -m state --state ESTABLISHED,RELATED -j ACCEPT

    for IP_AUTH in $ALLOWED_IPS; do
        iptables -I INPUT 2 -p tcp --dport "$TARGET_SSH_PORT" -s "$IP_AUTH" -j ACCEPT || { reverter_geral; erro "Falha ao aplicar regra iptables para $IP_AUTH."; }
        if [ "$TARGET_SSH_PORT" != "$CURRENT_SSH_PORT" ]; then
            iptables -I INPUT 3 -p tcp --dport "$CURRENT_SSH_PORT" -s "$IP_AUTH" -j ACCEPT || { reverter_geral; erro "Falha ao aplicar regra iptables temporária para $IP_AUTH."; }
        fi
    done

    iptables -A INPUT -p tcp --dport "$TARGET_SSH_PORT" -j DROP
    [ "$TARGET_SSH_PORT" != "$CURRENT_SSH_PORT" ] && iptables -A INPUT -p tcp --dport "$CURRENT_SSH_PORT" -j DROP

    ok "Regras do iptables aplicadas."
fi

# ---------------------------------------------------------------------
# 5. Aplicação da Mudança de Porta no SSH (se solicitado)
# ---------------------------------------------------------------------
if [ "$TARGET_SSH_PORT" != "$CURRENT_SSH_PORT" ]; then
    titulo "3. Reconfigurando serviço SSH para a porta $TARGET_SSH_PORT"

    # Garante diretório de privilege separation exigido pelo 'sshd -t' no Debian 12/13
    mkdir -p /run/sshd
    chmod 0755 /run/sshd

    # No Debian 12/13 com socket activation, desativa o ssh.socket para respeitar a porta do sshd_config
    if [ "$SOCKET_WAS_ACTIVE" -eq 1 ]; then
        info "Ajustando systemd (Debian 12/13): desativando ssh.socket e ativando ssh.service..."
        systemctl disable --now ssh.socket >/dev/null 2>&1 || true
        systemctl enable --now ssh.service >/dev/null 2>&1 || true
    fi

    # Atualiza /etc/ssh/sshd_config (evitando adicionar após blocos Match)
    info "Atualizando /etc/ssh/sshd_config com 'Port $TARGET_SSH_PORT'..."
    if grep -qiE "^[[:space:]]*#?[[:space:]]*Port[[:space:]]+[0-9]+" /etc/ssh/sshd_config; then
        sed -i -E "s/^[[:space:]]*#?[[:space:]]*[Pp]ort[[:space:]]+[0-9]+/Port $TARGET_SSH_PORT/" /etc/ssh/sshd_config
    else
        sed -i "1i Port $TARGET_SSH_PORT" /etc/ssh/sshd_config
    fi

    # Atualiza eventuais arquivos drop-in em sshd_config.d
    if [ -d /etc/ssh/sshd_config.d ]; then
        for CONF_D in /etc/ssh/sshd_config.d/*.conf; do
            [ -f "$CONF_D" ] || continue
            if grep -qiE "^[[:space:]]*#?[[:space:]]*Port[[:space:]]+[0-9]+" "$CONF_D"; then
                sed -i -E "s/^[[:space:]]*#?[[:space:]]*[Pp]ort[[:space:]]+[0-9]+/Port $TARGET_SSH_PORT/" "$CONF_D"
            fi
        done
    fi

    # Valida sintaxe antes de reiniciar exibindo o erro real em caso de falha
    SSHD_TEST_OUT=$("$SSHD_BIN" -t 2>&1)
    if [ $? -ne 0 ]; then
        warn "Erro de sintaxe/validação detectado pelo $SSHD_BIN -t:"
        echo -e "  ${VERMELHO}${SSHD_TEST_OUT}${NC}"
        reverter_geral
        erro "Configuração inválida do SSH. Revertido para segurança."
    fi

    # Reinicia o serviço SSH
    info "Reiniciando o serviço SSH..."
    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null; then
        ok "Serviço SSH reiniciado na porta $TARGET_SSH_PORT."
    else
        warn "Falha ao reiniciar o serviço SSH!"
        reverter_geral
        erro "Não foi possível reiniciar o SSH. Revertido."
    fi
fi

# ---------------------------------------------------------------------
# 6. Deadman Switch — Proteção Anti-Bloqueio Acidental (5 minutos)
# ---------------------------------------------------------------------
echo ""
titulo "TESTE DE CONECTIVIDADE (PROTEÇÃO ANTI-BLOQUEIO)"
warn "A blindagem está ativa agora em runtime."
if [ "$TARGET_SSH_PORT" != "$CURRENT_SSH_PORT" ]; then
    echo -e "  ${AMARELO}⚠ ATENÇÃO:${NC} A porta SSH agora é ${NEGRITO}TCP $TARGET_SSH_PORT${NC}."
    echo -e "  Abra uma ${NEGRITO}NOVA JANELA DE TERMINAL${NC} (sem fechar esta) e teste:"
    echo -e "      ${VERDE}${NEGRITO}ssh -p $TARGET_SSH_PORT root@<IP_DO_SERVIDOR>${NC}"
else
    echo -e "  Abra uma ${NEGRITO}NOVA JANELA DE TERMINAL${NC} e confirme que o acesso do IP autorizado continua funcionando."
fi
echo ""

read -t 300 -p "  Você confirma que o acesso SSH continua funcionando normalmente? [s/N] (300s / 5 min timeout): " CONFIRMA_OK || true

if [[ ! "$CONFIRMA_OK" =~ ^[Ss]$ ]]; then
    echo ""
    warn "Tempo esgotado (5 minutos) ou resposta negativa recebida!"
    reverter_geral
    erro "A blindagem foi revertida por segurança. Você não perdeu o acesso."
fi

# Limpeza da regra provisória da porta antiga pós-confirmação
if [ "$TARGET_SSH_PORT" != "$CURRENT_SSH_PORT" ]; then
    info "Removendo regra temporária da porta antiga ($CURRENT_SSH_PORT)..."
    for IP_AUTH in $ALLOWED_IPS; do
        if [ "$FW_ENGINE" = "firewalld" ]; then
            firewall-cmd --permanent --zone=public --remove-rich-rule="rule family=\"ipv4\" source address=\"$IP_AUTH\" port port=\"$CURRENT_SSH_PORT\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
            firewall-cmd --zone=public --remove-rich-rule="rule family=\"ipv4\" source address=\"$IP_AUTH\" port port=\"$CURRENT_SSH_PORT\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        fi
    done
fi

# ---------------------------------------------------------------------
# 7. Conclusão
# ---------------------------------------------------------------------
echo ""
titulo "BLINDAGEM SSH CONCLUÍDA COM SUCESSO"
echo ""
echo -e "  ${VERDE}${NEGRITO}✓ Porta SSH TCP $TARGET_SSH_PORT restrita exclusivamente aos IPs autorizados${NC}"
echo ""
echo "  Firewall ativo: $FW_ENGINE"
echo "  Porta ativa:    TCP $TARGET_SSH_PORT"
echo "  IPs liberados:  $ALLOWED_IPS"
echo "  Demais IPs:     Conexão evitada (bloqueada/dropada no firewall)"
echo "  Backup salvo:   $BKP_DIR"
echo ""
exit 0
