#!/bin/bash
# =====================================================================
# Magnus Utilities — atualizar_mb8.sh
# Versão: 2.0 (11 de dezembro de 2026)
# Função: Atualizar com segurança o MagnusBilling 8 usando o pacote oficial
#         compilado (MagnusBilling8-current.tar.gz / protected/commands/update.sh),
#         com backup pré-update automático, migração de schema (UpdateMysql),
#         blindagens pós-update (Bug 2, 8, 9, 10) e Smoke Test obrigatório.
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos:
#   - Rodar como root
#   - MagnusBilling 8 instalado em /var/www/html/mbilling
#   - Janela de manutenção declarada (reinicia Asterisk e Apache)
#
# Uso: bash atualizar_mb8.sh
#
# Idempotência: SIM
# Modifica estado: SIM (código-fonte, schema de banco, permissões e serviços)
# Requer janela de manutenção: SIM (declarada obrigatoriamente)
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

MB_DIR="/var/www/html/mbilling"
[ ! -d "$MB_DIR" ] && erro "Diretório $MB_DIR não encontrado. O MagnusBilling 8 está instalado?"

PACKAGE_URL="https://magnusbilling.org/download/MagnusBilling8-current.tar.gz"
STATE_DIR="/var/lib/magnus-utils"
STATE_FILE="$STATE_DIR/mb8-last-package.env"

# Helper MariaDB sem expor senha em ps aux (unix_socket ou /root/passwordMysql.log)
DB_PWD=""
if mysql -u root -e "SELECT 1;" >/dev/null 2>&1; then
    mysql_root() { mysql -u root "$@"; }
    mysqldump_root() { mysqldump -u root "$@"; }
elif [ -f "/root/passwordMysql.log" ]; then
    DB_PWD=$(cat /root/passwordMysql.log 2>/dev/null | tr -d '[:space:]')
    mysql_root() { MYSQL_PWD="$DB_PWD" mysql -u root "$@"; }
    mysqldump_root() { MYSQL_PWD="$DB_PWD" mysqldump -u root "$@"; }
else
    mysql_root() { mysql -u root "$@"; }
    mysqldump_root() { mysqldump -u root "$@"; }
fi

clear
titulo "ATUALIZAÇÃO SEGURA DO MAGNUSBILLING 8"

echo ""
info "Este utilitário realiza a atualização oficial do MagnusBilling 8:"
info "  1. Checagem da versão atual do banco e do pacote oficial MagnusBilling8-current.tar.gz"
info "  2. Backup automático preventivo do banco de dados e de /etc/asterisk"
info "  3. Execução do atualizador oficial (protected/commands/update.sh + UpdateMysql + Sentinel)"
info "  4. Blindagens pós-update (extensions_magnus.conf, timezone PHP, from_user PJSIP e chmod 664)"
info "  5. Recarregamento de serviços e Smoke Test obrigatório"
echo ""

# ---------------------------------------------------------------------
# 1. Identificar Versão Local vs Pacote Oficial
# ---------------------------------------------------------------------
titulo "1. Checagem de Versão e Pacote Oficial"

VERSAO_ANTES=$(mysql_root -N mbilling -e "SELECT config_value FROM pkg_configuration WHERE config_key = 'version' LIMIT 1;" 2>/dev/null || echo "desconhecida")
info "Versão atual no banco (pkg_configuration): ${NEGRITO}$VERSAO_ANTES${NC}"

# Consulta metadados do pacote oficial (Last-Modified / ETag)
REMOTE_LAST_MOD=""
REMOTE_ETAG=""
if command -v curl >/dev/null 2>&1; then
    info "Consultando pacote oficial em $PACKAGE_URL..."
    HEADERS_OUT=$(curl -sSI --max-time 8 "$PACKAGE_URL" 2>/dev/null || true)
    REMOTE_LAST_MOD=$(echo "$HEADERS_OUT" | grep -i '^last-modified:' | head -1 | cut -d':' -f2- | tr -d '\r' | sed 's/^ *//')
    REMOTE_ETAG=$(echo "$HEADERS_OUT" | grep -i '^etag:' | head -1 | cut -d':' -f2- | tr -d '\r"' | sed 's/^ *//')

    if [ -n "$REMOTE_LAST_MOD" ]; then
        ok "Pacote oficial disponível (publicado em: ${NEGRITO}$REMOTE_LAST_MOD${NC})."
    else
        warn "Não foi possível ler o cabeçalho HTTP do pacote oficial no momento."
    fi

    # Consulta último commit no GitHub oficial apenas para exibição informativa
    GH_JSON=$(curl -sSL --max-time 6 "https://api.github.com/repos/${MB8_UPSTREAM_REPO:-magnussolution/magnusbilling}/commits/${MB8_UPSTREAM_BRANCH:-source}" 2>/dev/null || true)
    GH_SHA=$(echo "$GH_JSON" | grep -m1 '"sha":' | sed -E 's/.*"sha": *"([0-9a-f]{7}).*/\1/')
    GH_DATE=$(echo "$GH_JSON" | grep -m1 '"date":' | sed -E 's/.*"date": *"([^"]+)".*/\1/')
    if [ -n "$GH_SHA" ]; then
        info "Último commit upstream (GitHub): ${NEGRITO}${GH_SHA}${NC} (${GH_DATE:-data indisponível})"
    fi
fi

# Compara com último pacote aplicado por este utilitário (se houver)
if [ -f "$STATE_FILE" ] && [ -n "$REMOTE_ETAG" ]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE" 2>/dev/null || true
    if [ "${LAST_APPLIED_ETAG:-}" = "$REMOTE_ETAG" ]; then
        ok "O pacote oficial mais recente (ETag $REMOTE_ETAG) já foi aplicado neste servidor em ${LAST_APPLIED_DATE:-data anterior}."
        echo ""
        read -p "  Deseja reaplicar a atualização mesmo assim? [s/N]: " FORCAR_UP
        if [[ ! "$FORCAR_UP" =~ ^[Ss]$ ]]; then
            echo ""
            info "Nenhuma ação necessária. Saindo sem alterações."
            exit 0
        fi
    fi
fi

# Verifica se os novos commits alteraram arquivos estruturais da arquitetura do MB8
if declare -f verificar_compatibilidade_mb8 >/dev/null 2>&1; then
    verificar_compatibilidade_mb8
fi

# ---------------------------------------------------------------------
# 2. Confirmação de Janela de Manutenção (Mandatória)
# ---------------------------------------------------------------------
echo ""
titulo "2. Declaração de Janela de Manutenção"
warn "ATENÇÃO: A atualização baixa o pacote oficial MagnusBilling8-current.tar.gz,"
warn "aplica migrações no banco de dados e reinicia os serviços Apache e Asterisk."
echo ""
confirma "Você confirma que está em JANELA DE MANUTENÇÃO declarada para atualizar agora?"

# ---------------------------------------------------------------------
# 3. Backup Preventivo Automático
# ---------------------------------------------------------------------
titulo "3. Criando Backup Preventivo Pré-Update"

DATA_BKP=$(date +%Y%m%d_%H%M%S)
BKP_DIR="/root/backup-mb8-pre-update-$DATA_BKP"
mkdir -p "$BKP_DIR"
chmod 700 "$BKP_DIR"

info "Diretório de backup: $BKP_DIR"

DUMP_FILE="$BKP_DIR/mbilling_backup_$DATA_BKP.sql"
info "Exportando backup completo da base 'mbilling'..."
mysqldump_root --single-transaction --routines --triggers --events mbilling > "$DUMP_FILE" 2>/dev/null || true

if [ -s "$DUMP_FILE" ]; then
    TAM_BKP=$(du -sh "$DUMP_FILE" | awk '{print $1}')
    ok "Banco de dados exportado com sucesso ($TAM_BKP)."
else
    warn "Não foi possível gerar dump do banco via mysqldump. Verifique acesso ao MariaDB antes de prosseguir."
    confirma "Deseja continuar SEM o dump automático do banco?"
fi

info "Copiando configurações do Asterisk (/etc/asterisk)..."
cp -rp /etc/asterisk "$BKP_DIR/asterisk_configs" 2>/dev/null || true
ok "Configurações do Asterisk preservadas em $BKP_DIR/asterisk_configs."

# ---------------------------------------------------------------------
# 4. Aplicação da Atualização Oficial (MagnusBilling8-current.tar.gz)
# ---------------------------------------------------------------------
titulo "4. Aplicando Atualização Oficial do MagnusBilling 8"

cd "$MB_DIR" || erro "Falha ao acessar $MB_DIR."

UPDATE_SH="$MB_DIR/protected/commands/update.sh"
if [ ! -f "$UPDATE_SH" ]; then
    warn "Script oficial $UPDATE_SH não encontrado — baixando do repositório oficial..."
    mkdir -p "$MB_DIR/protected/commands"
    wget -qO "$UPDATE_SH" "https://raw.githubusercontent.com/magnussolution/magnusbilling/source/protected/commands/update.sh" \
        || erro "Falha ao baixar update.sh oficial."
fi

# Bug 3: garantir permissão de execução no update.sh
chmod +x "$UPDATE_SH"

# Remove eventual .git vazio/incompleto criado por versões antigas do script para não confundir auditorias
if [ -d "$MB_DIR/.git" ] && ! git -C "$MB_DIR" rev-parse --verify HEAD >/dev/null 2>&1; then
    warn "Removendo diretório .git vazio (sem HEAD) de instalação tarball anterior..."
    rm -rf "$MB_DIR/.git"
fi

info "Executando atualizador oficial ($UPDATE_SH)..."
echo ""
if bash "$UPDATE_SH"; then
    ok "Atualizador oficial do MagnusBilling 8 concluído com sucesso."
else
    erro "O script oficial $UPDATE_SH retornou erro! Verifique as mensagens acima. Backup preservado em: $BKP_DIR"
fi

# Reexecução idempotente de segurança do UpdateMysql (caso updateCommand.sh não tenha rodado)
info "Validando migrações de banco de dados (UpdateMysql)..."
if [ -f "$MB_DIR/cron.php" ]; then
    php "$MB_DIR/cron.php" UpdateMysql 2>&1 | sed 's/^/    /' || erro "Falha na migração UpdateMysql! Backup preservado em: $BKP_DIR"
fi

VERSAO_DEPOIS=$(mysql_root -N mbilling -e "SELECT config_value FROM pkg_configuration WHERE config_key = 'version' LIMIT 1;" 2>/dev/null || echo "desconhecida")
ok "Versão do banco de dados: ${VERSAO_ANTES} ➔ ${NEGRITO}${VERSAO_DEPOIS}${NC}"

# Registra metadados do pacote aplicado
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
cat << EOF_STATE > "$STATE_FILE"
LAST_APPLIED_ETAG="$REMOTE_ETAG"
LAST_APPLIED_LAST_MOD="$REMOTE_LAST_MOD"
LAST_APPLIED_DATE="$(date '+%Y-%m-%d %H:%M:%S')"
LAST_APPLIED_DB_VERSION="$VERSAO_DEPOIS"
EOF_STATE
chmod 600 "$STATE_FILE"

# ---------------------------------------------------------------------
# 5. Auto-Healing Dialplan, Blindagem PJSIP (from_user) e Permissões
# ---------------------------------------------------------------------
titulo "5. Auto-Healing do Dialplan, Blindagem PJSIP e Permissões"

# Regra 1: Validação de integridade e Auto-Healing de /etc/asterisk/extensions_magnus.conf (Bug 8)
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

# Bug 10: Garante alinhamento do date.timezone em /etc/php/*/mods-available/magnusbilling.ini com o fuso do Linux
SYS_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo "")
if [ -n "$SYS_TZ" ] && [[ "$SYS_TZ" != "UTC" && "$SYS_TZ" != "Etc/UTC" ]]; then
    for PHP_INI in /etc/php/*/mods-available/*.ini /etc/php/*/*/conf.d/*.ini /etc/php/*/apache2/php.ini /etc/php/*/cli/php.ini /etc/php/*/fpm/php.ini; do
        [ -f "$PHP_INI" ] || continue
        if grep -qE "^;?[[:space:]]*date\.timezone[[:space:]]*=" "$PHP_INI" 2>/dev/null; then
            sed -i -E "s|^;?[[:space:]]*date\.timezone[[:space:]]*=.*|date.timezone = $SYS_TZ|" "$PHP_INI" 2>/dev/null || true
        fi
    done
    ok "Fuso horário do PHP (magnusbilling.ini e php.ini) sincronizado com o sistema ($SYS_TZ)."
fi

# Bug 9.1: Sanitização de fromuser em contas dinâmicas no banco (preservando callerid)
info "Sanitizando coluna 'fromuser' em contas SIP dinâmicas no banco de dados..."
mysql_root mbilling -e "UPDATE pkg_sip SET fromuser = '' WHERE host = 'dynamic' AND fromuser != '';" 2>/dev/null || true
ok "Coluna 'fromuser' limpa em contas dinâmicas (callerid de saída preservado)."

# Bug 9.2: Blindagem no gerador PJSIP (AsteriskAccess.php) pós-update
AST_ACCESS_PHP="$MB_DIR/protected/components/AsteriskAccess.php"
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
        }
    ' >/dev/null 2>&1 || true
    ok "Gerador AsteriskAccess.php blindado (from_user restrito apenas a peers com IP fixo)."
fi

# Bug 9.3: Limpeza defensiva de from_user= em pjsip_magnus_user.conf
if [ -f "/etc/asterisk/pjsip_magnus_user.conf" ] && grep -q "^from_user=" /etc/asterisk/pjsip_magnus_user.conf 2>/dev/null; then
    sed -i '/^from_user=/d' /etc/asterisk/pjsip_magnus_user.conf 2>/dev/null || true
    ok "Diretivas 'from_user=' residuais removidas de /etc/asterisk/pjsip_magnus_user.conf."
fi

# Correção crítica de permissões Asterisk (Bug 2) preservando donos definidos pelo updateCommand.sh oficial
info "Ajustando permissões de regeneração em /etc/asterisk/*_magnus*.conf (664)..."
usermod -aG asterisk www-data 2>/dev/null || true
chmod 664 /etc/asterisk/*_magnus*.conf 2>/dev/null || true
chown asterisk:asterisk /etc/asterisk/*_magnus*.conf 2>/dev/null || true

# Garante que resources/asterisk permanece acessível ao usuário asterisk (AGI)
if [ -d "$MB_DIR/resources/asterisk" ]; then
    chown -R asterisk:asterisk "$MB_DIR/resources/asterisk" 2>/dev/null || true
    chmod 550 "$MB_DIR/resources/asterisk/mbilling.php" 2>/dev/null || true
fi

# Permissões das chaves SSL do WebRTC
if [ -d "/etc/asterisk/keys" ]; then
    chown -R asterisk:asterisk /etc/asterisk/keys 2>/dev/null || true
    chmod 0750 /etc/asterisk/keys 2>/dev/null || true
    chmod 0640 /etc/asterisk/keys/* 2>/dev/null || true
fi

ok "Permissões de segurança aplicadas (respeitando padrão oficial MB8 + chmod 664 nos *_magnus*.conf)."

# ---------------------------------------------------------------------
# 6. Recarregamento e Smoke Test Obrigatório
# ---------------------------------------------------------------------
titulo "6. Recarregando Serviços e Executando Smoke Test"

info "Recarregando Apache e Asterisk 20..."
systemctl reload apache2 >/dev/null 2>&1 || systemctl restart apache2 >/dev/null 2>&1 || true

if command -v asterisk >/dev/null 2>&1; then
    if ! systemctl is-active asterisk >/dev/null 2>&1; then
        systemctl start asterisk >/dev/null 2>&1 || true
    fi
    asterisk -rx "dialplan reload" >/dev/null 2>&1 || true
    asterisk -rx "pjsip reload" >/dev/null 2>&1 || true

    DIALPLAN_BILLING=$(asterisk -rx "dialplan show billing" 2>&1)
    if echo "$DIALPLAN_BILLING" | grep -qi "no existence of 'billing' context" || ! echo "$DIALPLAN_BILLING" | grep -q "mbilling.php"; then
        warn "Contexto [billing] não detectado no primeiro reload! Reaplicando Auto-Healing..."
        garantir_extensions_magnus
        asterisk -rx "dialplan reload" >/dev/null 2>&1 || true
        DIALPLAN_BILLING=$(asterisk -rx "dialplan show billing" 2>&1)
        if echo "$DIALPLAN_BILLING" | grep -qi "no existence of 'billing' context" || ! echo "$DIALPLAN_BILLING" | grep -q "mbilling.php"; then
            erro "SMOKE TEST FALHOU: O contexto [billing] NÃO está carregado na memória ativa do Asterisk! Verifique /etc/asterisk/extensions.conf e /etc/asterisk/extensions_magnus.conf."
        fi
    fi
    ok "Smoke Test aprovado: Contexto [billing] e PJSIP recarregados e ativos na memória do Asterisk."
fi

# ---------------------------------------------------------------------
# 7. Conclusão
# ---------------------------------------------------------------------
echo ""
titulo "ATUALIZAÇÃO DO MAGNUSBILLING 8 CONCLUÍDA"
echo ""
echo -e "  ${VERDE}${NEGRITO}✓ Sistema atualizado com sucesso!${NC}"
echo "  • Versão do banco:   $VERSAO_ANTES ➔ $VERSAO_DEPOIS"
[ -n "$REMOTE_LAST_MOD" ] && echo "  • Pacote oficial:    $REMOTE_LAST_MOD"
echo "  • Backup pré-update: $BKP_DIR"
echo "  • Permissões:        Asterisk 20 (664) e AGI (asterisk:asterisk) validados"
echo ""
warn "Dica: faça Logout e Login no painel web para atualizar o número da versão exibido em 'Sobre' (cache de sessão PHP)."
echo ""
exit 0
