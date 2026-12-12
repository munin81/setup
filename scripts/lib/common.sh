#!/bin/bash
# =====================================================================
# Magnus Utilities — Funções comuns e compartilhadas
# Versão: 2.5 (12/12/2026)
# Função: Prover formatação, cores, funções úteis de validação e
#         detector de mudanças de arquitetura do MagnusBilling 8
# Autor: Comunidade MagnusBilling
# =====================================================================

# Garante /usr/sbin e /sbin no PATH (evita falhas ao entrar via 'su' sem '-')
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/local/bin:/usr/bin:/bin}"

# Cores e logs padronizados
VERDE='\033[0;32m'
AMARELO='\033[1;33m'
VERMELHO='\033[0;31m'
AZUL='\033[0;34m'
NEGRITO='\033[1m'
NC='\033[0m'

ok()     { echo -e "  ${VERDE}✓${NC} $1"; }
warn()   { echo -e "  ${AMARELO}⚠${NC} $1"; }
erro()   { echo -e "  ${VERMELHO}✗ ERRO:${NC} $1"; exit 1; }
info()   { echo -e "  ${AZUL}ℹ${NC} $1"; }
titulo() { echo ""; echo -e "${NEGRITO}${AZUL}═══ $1 ═══${NC}"; }

# Confirmação obrigatória antes de operação destrutiva
confirma() {
  read -p "  $1 [s/N]: " RESP
  [[ "$RESP" =~ ^[Ss]$ ]] || { erro "Operação cancelada pelo usuário."; exit 1; }
}

# Backup antes de modificar arquivo de sistema
backup_arquivo() {
  local ARQ="$1"
  if [ -f "$ARQ" ]; then
    cp -p "$ARQ" "${ARQ}.bak.$(date +%Y%m%d_%H%M%S)"
    ok "Backup de $(basename "$ARQ") realizado."
  else
    warn "Arquivo $ARQ não encontrado para backup."
  fi
}

# =====================================================================
# Detecção Dinâmica da Versão do MagnusBilling 8 (Local vs Oficial Ao Vivo)
# =====================================================================
# Preenche as variáveis globais:
#   MB8_LOCAL_DB_VER, MB8_LIVE_DB_VER, MB8_LIVE_PKG_ETAG, MB8_LIVE_PKG_LAST_MOD,
#   MB8_LAST_APPLIED_ETAG, MB8_UPDATE_STATUS (up_to_date|outdated_db|outdated_pkg|not_installed|offline)
consultar_versao_mb8_ao_vivo() {
  MB8_LOCAL_DB_VER=""
  MB8_LIVE_DB_VER=""
  MB8_LIVE_PKG_ETAG=""
  MB8_LIVE_PKG_LAST_MOD=""
  MB8_LAST_APPLIED_ETAG=""
  MB8_UPDATE_STATUS="offline"

  # 1. Versão instalada localmente no banco (unix_socket ou /root/passwordMysql.log)
  if [ -d "/var/www/html/mbilling" ] && command -v mysql >/dev/null 2>&1; then
    if mysql -u root -e "SELECT 1;" >/dev/null 2>&1; then
      MB8_LOCAL_DB_VER=$(mysql -u root -N mbilling -e "SELECT config_value FROM pkg_configuration WHERE config_key = 'version' LIMIT 1;" 2>/dev/null | tr -d '[:space:]')
    elif [ -f "/root/passwordMysql.log" ]; then
      local _DB_PWD
      _DB_PWD=$(cat /root/passwordMysql.log 2>/dev/null | tr -d '[:space:]')
      MB8_LOCAL_DB_VER=$(MYSQL_PWD="$_DB_PWD" mysql -u root -N mbilling -e "SELECT config_value FROM pkg_configuration WHERE config_key = 'version' LIMIT 1;" 2>/dev/null | tr -d '[:space:]')
    fi
  else
    MB8_UPDATE_STATUS="not_installed"
  fi

  # 2. Estado do último pacote aplicado via atualizar_mb8.sh (se existir)
  local _STATE_FILE="/var/lib/magnus-utils/mb8-last-package.env"
  if [ -f "$_STATE_FILE" ]; then
    MB8_LAST_APPLIED_ETAG=$(grep -m1 '^LAST_APPLIED_ETAG=' "$_STATE_FILE" 2>/dev/null | cut -d'=' -f2- | tr -d '"\r ')
  fi

  # 3. Consulta ao vivo da versão mais recente oficial (UpdateMysqlCommand.php + tarball oficial)
  if command -v curl >/dev/null 2>&1; then
    local _UM_URL="https://raw.githubusercontent.com/${MB8_UPSTREAM_REPO}/${MB8_UPSTREAM_BRANCH}/protected/commands/UpdateMysqlCommand.php"
    MB8_LIVE_DB_VER=$(curl -sSL --max-time 4 -H "User-Agent: MagnusUtils-VersionCheck" "$_UM_URL" 2>/dev/null \
      | grep -oE "'8\.[0-9]+\.[0-9]+\.[0-9]+'" | tr -d "'" | sort -V | tail -n1)

    local _PKG_HEADERS
    _PKG_HEADERS=$(curl -sSI --max-time 4 "https://magnusbilling.org/download/MagnusBilling8-current.tar.gz" 2>/dev/null || true)
    MB8_LIVE_PKG_LAST_MOD=$(echo "$_PKG_HEADERS" | grep -i '^last-modified:' | head -1 | cut -d':' -f2- | tr -d '\r' | sed 's/^ *//')
    MB8_LIVE_PKG_ETAG=$(echo "$_PKG_HEADERS" | grep -i '^etag:' | head -1 | cut -d':' -f2- | tr -d '\r"' | sed 's/^ *//')
  fi

  # 4. Classificação do status
  if [ "$MB8_UPDATE_STATUS" = "not_installed" ] || [ -z "$MB8_LOCAL_DB_VER" ]; then
    [ -z "$MB8_LOCAL_DB_VER" ] && [ ! -d "/var/www/html/mbilling" ] && MB8_UPDATE_STATUS="not_installed"
    return 0
  fi

  local _REF_VER="${MB8_LIVE_DB_VER:-$MB8_HOMOLOGATED_DB_VERSION}"
  if [ -z "$MB8_LIVE_DB_VER" ] && [ -z "$MB8_LIVE_PKG_ETAG" ]; then
    MB8_UPDATE_STATUS="offline"
    return 0
  fi

  # Compara versão local vs versão oficial ao vivo
  if [ -n "$_REF_VER" ]; then
    local _MENOR_VER
    _MENOR_VER=$(printf '%s\n%s\n' "$_REF_VER" "$MB8_LOCAL_DB_VER" | sort -V | head -n1)
    if [ "$_MENOR_VER" != "$_REF_VER" ]; then
      MB8_UPDATE_STATUS="outdated_db"
      return 0
    fi
  fi

  # Mesmo se a versão do banco for igual, verifica se saiu pacote compilado (ETag) mais recente
  if [ -n "$MB8_LAST_APPLIED_ETAG" ] && [ -n "$MB8_LIVE_PKG_ETAG" ] && [ "$MB8_LAST_APPLIED_ETAG" != "$MB8_LIVE_PKG_ETAG" ]; then
    MB8_UPDATE_STATUS="outdated_pkg"
    return 0
  fi

  MB8_UPDATE_STATUS="up_to_date"
  return 0
}

# =====================================================================
# Baseline Homologado do MagnusBilling 8 (Detector de Drift de Arquitetura)
# =====================================================================
MB8_HOMOLOGATED_COMMIT="f67b5ec5e52cc349dbfb631c87feef62573186b8"
MB8_HOMOLOGATED_SHORT="f67b5ec"
MB8_HOMOLOGATED_DATE="2026-12-11"
MB8_HOMOLOGATED_DB_VERSION="8.0.0.27"
MB8_UPSTREAM_REPO="magnussolution/magnusbilling"
MB8_UPSTREAM_BRANCH="source"

# Verifica se houve mudanças significativas na arquitetura do MagnusBilling 8
# (tanto no repositório oficial GitHub quanto nos arquivos locais instalados)
# Uso:
#   verificar_compatibilidade_mb8            # Modo Pre-Flight (pede confirmação se houver risco alto)
#   verificar_compatibilidade_mb8 --audit    # Modo Auditoria (apenas relatório, sem prompt)
verificar_compatibilidade_mb8() {
  local MODO="${1:-preflight}"
  local RISCO_NIVEL=0   # 0=Seguro (Verde), 1=Atenção (Amarelo), 2=Crítico/Arquitetura (Vermelho)
  local ARQUIVOS_CRITICOS_ALTERADOS=""
  local ARQUIVOS_MEDIOS_ALTERADOS=""
  local INCONSISTENCIAS_LOCAIS=""
  local AHEAD_BY="0"
  local ULTIMO_COMMIT_UPSTREAM="$MB8_HOMOLOGATED_SHORT"

  if [ "$MODO" != "--audit" ]; then
    echo ""
    info "Verificando compatibilidade de arquitetura do MagnusBilling 8 (Baseline homologado: ${NEGRITO}${MB8_HOMOLOGATED_SHORT}${NC} de ${MB8_HOMOLOGATED_DATE})..."
  fi

  # -------------------------------------------------------------------
  # Camada 1: Comparação do Baseline Homologado vs Branch Oficial no GitHub
  # -------------------------------------------------------------------
  if command -v curl >/dev/null 2>&1; then
    local COMPARE_URL="https://api.github.com/repos/${MB8_UPSTREAM_REPO}/compare/${MB8_HOMOLOGATED_COMMIT}...${MB8_UPSTREAM_BRANCH}"
    local COMPARE_JSON
    COMPARE_JSON=$(curl -sSL --max-time 6 -H "User-Agent: MagnusUtils-DriftCheck" "$COMPARE_URL" 2>/dev/null || true)

    if echo "$COMPARE_JSON" | grep -q '"ahead_by"'; then
      AHEAD_BY=$(echo "$COMPARE_JSON" | grep -oE '"ahead_by":[[:space:]]*[0-9]+' | head -1 | sed -E 's/.*"ahead_by":[[:space:]]*([0-9]+)/\1/')
      AHEAD_BY=${AHEAD_BY:-0}

      if [ "$AHEAD_BY" -gt 0 ] 2>/dev/null; then
        local CHANGED_FILES
        CHANGED_FILES=$(echo "$COMPARE_JSON" | grep -oE '"filename":[[:space:]]*"[^"]+"' | sed -E 's/.*"filename":[[:space:]]*"([^"]+)"/\1/' | sort -u)

        while IFS= read -r FILE_PATH; do
          [ -z "$FILE_PATH" ] && continue
          case "$FILE_PATH" in
            script/install.sh|script/update.sh|protected/components/AsteriskAccess.php|protected/commands/UpdateMysqlCommand.php|protected/components/Magnus.php|resources/asterisk/mbilling.php)
              RISCO_NIVEL=2
              ARQUIVOS_CRITICOS_ALTERADOS="${ARQUIVOS_CRITICOS_ALTERADOS}    - ${FILE_PATH} (Pilar estrutural do MB8)\n"
              ;;
            protected/commands/*|protected/controllers/*|protected/models/*|protected/config/*|resources/asterisk/*)
              [ "$RISCO_NIVEL" -lt 1 ] && RISCO_NIVEL=1
              ARQUIVOS_MEDIOS_ALTERADOS="${ARQUIVOS_MEDIOS_ALTERADOS}    - ${FILE_PATH}\n"
              ;;
          esac
        done <<< "$CHANGED_FILES"
      fi
    fi
  fi

  # -------------------------------------------------------------------
  # Camada 2: Verificação de Contratos Locais de Arquitetura (se MB8 instalado)
  # -------------------------------------------------------------------
  local MB_DIR="/var/www/html/mbilling"
  if [ -d "$MB_DIR" ]; then
    local AST_ACCESS="$MB_DIR/protected/components/AsteriskAccess.php"
    if [ -f "$AST_ACCESS" ]; then
      # Contrato 1: AsteriskAccess.php deve gerenciar pjsip_magnus
      if ! grep -q "pjsip_magnus" "$AST_ACCESS" 2>/dev/null; then
        RISCO_NIVEL=2
        INCONSISTENCIAS_LOCAIS="${INCONSISTENCIAS_LOCAIS}    - AsteriskAccess.php local não referencia 'pjsip_magnus' (possível instalação MB7 ou mudança drástica no gerador SIP).\n"
      fi

      # Contrato 2: No baseline homologado do MB8, extensions_magnus.conf é estático
      # (AsteriskAccess.php gera apenas extensions_magnus_did.conf). Se passar a escrever extensions_magnus.conf:
      if grep -E "extensions_magnus\.conf" "$AST_ACCESS" 2>/dev/null | grep -vq "extensions_magnus_did\.conf"; then
        RISCO_NIVEL=2
        INCONSISTENCIAS_LOCAIS="${INCONSISTENCIAS_LOCAIS}    - AsteriskAccess.php local passou a manipular 'extensions_magnus.conf' dinamicamente (mudança em relação ao baseline estático).\n"
      fi
    fi
  fi

  # -------------------------------------------------------------------
  # Exibição do Diagnóstico e Decisão
  # -------------------------------------------------------------------
  MB8_ARCH_STATUS="$RISCO_NIVEL"

  if [ "$RISCO_NIVEL" -eq 0 ]; then
    if [ "${AHEAD_BY:-0}" -eq 0 ] 2>/dev/null; then
      ok "Arquitetura MagnusBilling 8 100% compatível com o baseline homologado (${MB8_HOMOLOGATED_SHORT} — 0 commits estruturais novos)."
    else
      ok "Arquitetura MagnusBilling 8 compatível (${AHEAD_BY} commit(s) novos no GitHub apenas em UI/traduções; nenhum arquivo estrutural alterado)."
    fi
    return 0
  elif [ "$RISCO_NIVEL" -eq 1 ]; then
    warn "O repositório oficial do MagnusBilling 8 recebeu ${AHEAD_BY} commit(s) após o baseline homologado (${MB8_HOMOLOGATED_SHORT})."
    info "Os pilares críticos (install.sh, AsteriskAccess.php, UpdateMysqlCommand.php) NÃO sofreram alteração, mas arquivos secundários mudaram:"
    echo -e "$ARQUIVOS_MEDIOS_ALTERADOS" | head -n 8
    return 0
  else
    echo ""
    echo -e "  ${VERMELHO}${NEGRITO}╔══════════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "  ${VERMELHO}${NEGRITO}║  ⚠  ALERTA CRÍTICO: MUDANÇA DE ARQUITETURA DETECTADA NO MAGNUS 8!   ║${NC}"
    echo -e "  ${VERMELHO}${NEGRITO}╚══════════════════════════════════════════════════════════════════════╝${NC}"
    echo -e "  • Baseline homologado por este setup: ${NEGRITO}${MB8_HOMOLOGATED_SHORT}${NC} (${MB8_HOMOLOGATED_DATE})"
    [ "${AHEAD_BY:-0}" -gt 0 ] 2>/dev/null && echo -e "  • Commits novos no repositório oficial desde a homologação: ${NEGRITO}${AHEAD_BY}${NC}"
    echo ""
    if [ -n "$ARQUIVOS_CRITICOS_ALTERADOS" ]; then
      echo -e "  ${AMARELO}${NEGRITO}Arquivos estruturais alterados no GitHub oficial do MagnusBilling 8:${NC}"
      echo -ne "$ARQUIVOS_CRITICOS_ALTERADOS"
      echo ""
    fi
    if [ -n "$INCONSISTENCIAS_LOCAIS" ]; then
      echo -e "  ${AMARELO}${NEGRITO}Divergências de arquitetura detectadas nos arquivos locais:${NC}"
      echo -ne "$INCONSISTENCIAS_LOCAIS"
      echo ""
    fi
    warn "Isso significa que o desenvolvedor do MagnusBilling alterou componentes centrais (PJSIP, Instalador, Dialplan ou Migrations)."
    warn "Recomendação: Revise os novos commits em https://github.com/${MB8_UPSTREAM_REPO}/commits/${MB8_UPSTREAM_BRANCH} antes de aplicar em produção."
    echo ""

    if [ "$MODO" != "--audit" ]; then
      read -p "  Deseja continuar a execução mesmo com divergência de arquitetura? [s/N]: " RESP_DRIFT
      if [[ ! "$RESP_DRIFT" =~ ^[Ss]$ ]]; then
        erro "Execução abortada preventivamente pelo usuário para análise das mudanças do MagnusBilling 8."
      fi
    fi
    return 0
  fi
}
