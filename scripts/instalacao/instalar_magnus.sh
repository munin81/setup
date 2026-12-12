#!/bin/bash
# =====================================================================
# Magnus Utilities — instalar_magnus.sh
# Versão: 3.1 (12 de dezembro de 2026)
# Função: Baixar e executar o script de instalação oficial do MagnusBilling 8
#         (Asterisk 20 + PJSIP). Suporte ao MagnusBilling 7 descontinuado.
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos:
#   - Servidor limpo recém-instalado (Debian 11, 12, 13 ou Ubuntu LTS)
#   - Rodar como root
#
# Uso:
#   bash instalar_magnus.sh              # instala MagnusBilling 8
#   bash instalar_magnus.sh --mb8        # alias compatível (MagnusBilling 8)
#
# Idempotência: NÃO (instalação de sistema operacional base)
# Modifica estado do servidor: SIM (banco, web, Asterisk, PHP)
# Requer janela de manutenção: SIM (servidor limpo)
# =====================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
if [ -f "$SCRIPT_DIR/../lib/common.sh" ]; then
  source "$SCRIPT_DIR/../lib/common.sh"
else
  VERDE='\033[0;32m'; AMARELO='\033[1;33m'; VERMELHO='\033[0;31m'; AZUL='\033[0;34m'; NEGRITO='\033[1m'; NC='\033[0m'
  ok()     { echo -e "  ${VERDE}✓${NC} $1"; }
  warn()   { echo -e "  ${AMARELO}⚠${NC} $1"; }
  erro()   { echo -e "  ${VERMELHO}✗ ERRO:${NC} $1"; exit 1; }
  info()   { echo -e "  ${AZUL}➜${NC} $1"; }
  titulo() { echo ""; echo -e "${NEGRITO}${AZUL}═══ $1 ═══${NC}"; }
  confirma() {
    read -p "  $1 [s/N]: " RESP
    [[ "$RESP" =~ ^[Ss]$ ]] || { erro "Operação cancelada pelo usuário."; exit 1; }
  }
fi

[ "$EUID" -ne 0 ] && erro "Este script deve ser executado como root."

clear
titulo "Instalação Oficial do MagnusBilling 8"

for ARG in "$@"; do
  case "$ARG" in
    --mb7)
      echo ""
      warn "O suporte ao MagnusBilling 7 foi descontinuado no Magnus Utilities."
      info "Apenas o MagnusBilling 8 (Asterisk 20 + PJSIP) é suportado para novas instalações."
      info "Para migrar um servidor MB7 existente para MB8, utilize a Opção 7 do menu (migrar_mb7_para_mb8.sh)."
      erro "Instalação do MagnusBilling 7 não é mais suportada."
      ;;
  esac
done

echo ""
info "Versão alvo: ${NEGRITO}MagnusBilling 8${NC} (Asterisk 20 + PJSIP, PHP 8.x)"
warn "Nota: o suporte ao MagnusBilling 7 foi descontinuado (mantida apenas a migração MB7 ➔ MB8)."
echo ""

# Valida distribuição do Linux
if [ -f /etc/os-release ]; then
  . /etc/os-release
  DISTRO="$ID"
  VERSAO_SO="$VERSION_ID"
else
  DISTRO="desconhecida"
  VERSAO_SO="desconhecida"
fi

TITULO_VERSAO="MagnusBilling 8 (Asterisk 20 + PJSIP)"
URL_INSTALLER="https://raw.githubusercontent.com/magnussolution/magnusbilling/source/script/install.sh"

info "Validando compatibilidade para MagnusBilling 8..."
case "$DISTRO" in
  debian)
    case "${VERSAO_SO%%.*}" in
      11|12|13) ok "Debian $VERSAO_SO detectado — suportado pelo instalador oficial do MB8." ;;
      *) warn "Debian $VERSAO_SO — o instalador do MB8 recomenda Debian 11, 12 ou 13." ;;
    esac
    ;;
  ubuntu)
    case "$VERSAO_SO" in
      22.04|24.04|26.04) ok "Ubuntu $VERSAO_SO LTS detectado — suportado pelo instalador oficial do MB8." ;;
      *) warn "Ubuntu $VERSAO_SO — o instalador do MB8 recomenda Ubuntu 22.04, 24.04 ou 26.04." ;;
    esac
    ;;
  *)
    warn "Distribuição '$PRETTY_NAME' não testada oficialmente para o MB8."
    ;;
esac

# Verifica se houve alterações na arquitetura do instalador/repositório oficial do MB8
if declare -f verificar_compatibilidade_mb8 >/dev/null 2>&1; then
  verificar_compatibilidade_mb8
fi

echo ""
warn "ATENÇÃO: A instalação do $TITULO_VERSAO substitui serviços de rede e banco."
warn "Execute EXCLUSIVAMENTE em um servidor limpo recém-formatado."
confirma "Deseja prosseguir com o download e execução do instalador oficial?"

# Pré-tratamento APT: desativa repositórios cdrom:// deixados por instalação via ISO DVD (Debian 11/12/13)
CDROM_REMOVIDO=0
for APT_SRC in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
  [ -f "$APT_SRC" ] || continue
  if grep -qE "^[[:space:]]*deb(-src)?[[:space:]]+cdrom:" "$APT_SRC" 2>/dev/null; then
    cp -p "$APT_SRC" "${APT_SRC}.bak.cdrom" 2>/dev/null || true
    sed -i -E 's|^([[:space:]]*deb(-src)?[[:space:]]+cdrom:)|# \1|' "$APT_SRC"
    CDROM_REMOVIDO=1
  fi
done
for APT_DEB822 in /etc/apt/sources.list.d/*.sources; do
  [ -f "$APT_DEB822" ] || continue
  if grep -qiE "^URIs:.*cdrom:" "$APT_DEB822" 2>/dev/null; then
    mv "$APT_DEB822" "${APT_DEB822}.disabled.cdrom"
    CDROM_REMOVIDO=1
  fi
done
if [ "$CDROM_REMOVIDO" -eq 1 ]; then
  ok "Repositório 'cdrom://' desativado automaticamente no APT (evita falha no apt-get update em servidores instalados via ISO)."
fi

info "Acessando diretório /usr/src/..."
cd /usr/src/ || erro "Falha ao acessar /usr/src/"

info "Baixando script install.sh oficial de $URL_INSTALLER..."
if wget -qO install.sh "$URL_INSTALLER"; then
  ok "Download concluído com sucesso."
else
  erro "Falha ao baixar o instalador oficial. Verifique sua conexão com a internet."
fi

info "Configurando permissão de execução..."
chmod +x install.sh

info "Iniciando instalação oficial do $TITULO_VERSAO..."
echo ""
if ./install.sh; then
  ok "Processo do instalador finalizado com sucesso."
else
  erro "O instalador oficial retornou erro (código $?). Verifique as mensagens acima."
fi
exit 0
