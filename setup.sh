#!/bin/bash
# =====================================================================
# Magnus Utilities — setup.sh
# Versão: 4.3 (12 de dezembro de 2026)
# Função: Painel de Controle Interativo para MagnusBilling 8 (Asterisk 20 + PJSIP)
#         com suporte mantido apenas à migração MB7 -> MB8
# Autor: Comunidade MagnusBilling
# =====================================================================

# Garante /usr/sbin e /sbin no PATH (evita falhas ao entrar via 'su' sem '-')
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/local/bin:/usr/bin:/bin}"

# Verifica se o diretório do projeto já existe
PROJECT_DIR="/opt/magnus-utils"
REPO_URL="https://github.com/munin81/setup.git" # Repositório no GitHub

# Verifica se o git está instalado
if ! command -v git >/dev/null 2>&1; then
    echo "Instalando pacote 'git' necessário para baixar os utilitários..."
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y >/dev/null 2>&1
        apt-get install -y git ca-certificates >/dev/null 2>&1
    fi
    if ! command -v git >/dev/null 2>&1; then
        echo "Erro: O git não está instalado e não pôde ser instalado automaticamente."
        echo "Execute manualmente: apt update && apt install -y git"
        exit 1
    fi
fi

# Auto-update resiliente
if [ ! -d "$PROJECT_DIR/.git" ]; then
    echo "Baixando Magnus Utilities de $REPO_URL para $PROJECT_DIR..."
    rm -rf "$PROJECT_DIR"
    if ! git clone "$REPO_URL" "$PROJECT_DIR"; then
        echo "Erro: Falha ao clonar o repositório $REPO_URL"
        exit 1
    fi
else
    cd "$PROJECT_DIR" || exit 1
    git fetch origin >/dev/null 2>&1
    if ! git reset --hard origin/main >/dev/null 2>&1; then
        echo "Atualização normal falhou — re-clonando do zero..."
        cd / && rm -rf "$PROJECT_DIR"
        if ! git clone "$REPO_URL" "$PROJECT_DIR"; then
            echo "Erro: Falha ao clonar o repositório $REPO_URL"
            exit 1
        fi
    fi
fi

# Garante auto-reload se executado externamente
SELF_PATH="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
if [ "$SELF_PATH" != "$PROJECT_DIR/setup.sh" ] && [ "$1" != "--no-reload" ]; then
    if [ -f "$PROJECT_DIR/setup.sh" ]; then
        exec bash "$PROJECT_DIR/setup.sh" --no-reload
    else
        echo "Erro: $PROJECT_DIR/setup.sh não foi encontrado."
        exit 1
    fi
fi

# Importa biblioteca de cores e funções
if [ -f "$PROJECT_DIR/scripts/lib/common.sh" ]; then
    source "$PROJECT_DIR/scripts/lib/common.sh"
else
    VERDE='\033[0;32m'; AMARELO='\033[1;33m'; VERMELHO='\033[0;31m'; AZUL='\033[0;34m'; NEGRITO='\033[1m'; NC='\033[0m'
    ok() { echo -e "  ${VERDE}✓${NC} $1"; }
    info() { echo -e "  ${AZUL}➜${NC} $1"; }
    warn() { echo -e "  ${AMARELO}⚠${NC} $1"; }
    erro() { echo -e "  ${VERMELHO}✗ ERRO:${NC} $1"; exit 1; }
    titulo() { echo ""; echo -e "${NEGRITO}${AZUL}═══ $1 ═══${NC}"; }
fi

# Consulta ao vivo a versão local vs oficial do MB8 ao iniciar o painel (sem travar se offline)
atualizar_status_versao_menu() {
    if declare -f consultar_versao_mb8_ao_vivo >/dev/null 2>&1; then
        consultar_versao_mb8_ao_vivo
    fi
}

# Verifica periodicamente (ao abrir o setup) se há novos blocos /24 de clientes SIP fora do ignoreip .local
atualizar_status_fail2ban_menu() {
    F2B_TOTAL_BLOCOS=0; F2B_NOVOS_BLOCOS=0; F2B_BANIDOS_CLIENTES=0; F2B_LOCAL_OK=0
    if [ -f "$PROJECT_DIR/scripts/manutencao/gerenciar_fail2ban_magnus.sh" ] && command -v fail2ban-client >/dev/null 2>&1 && command -v asterisk >/dev/null 2>&1; then
        local _OUT
        _OUT=$(timeout 4 bash "$PROJECT_DIR/scripts/manutencao/gerenciar_fail2ban_magnus.sh" --check-menu 2>/dev/null || true)
        if [[ "$_OUT" == *"F2B_TOTAL_BLOCOS="* ]]; then
            eval "$_OUT" 2>/dev/null || true
        fi
    fi
}

atualizar_status_versao_menu
atualizar_status_fail2ban_menu

show_header() {
    clear
    echo -e "${NEGRITO}${AZUL}"
    cat << "EOF_ASCII"
  __  __                             _    _ _   _ _     
 |  \/  |                           | |  | | | (_) |    
 | \  / | __ _  __ _ _ __  _   _ ___| |  | | |_ _| |___ 
 | |\/| |/ _` |/ _` | '_ \| | | / __| |  | | __| | / __|
 | |  | | (_| | (_| | | | | |_| \__ \ |__| | |_| | \__ \
 |_|  |_|\__,_|\__, |_| |_|\__,_|___/\____/ \__|_|_|___/
                __/ |                                   
               |___/                                    
EOF_ASCII
    echo -e "${NC}"
    echo -e "  ${NEGRITO}Bem-vindo ao Magnus Utils${NC} — Automação e Gerenciamento VoIP (MagnusBilling 8)"
    echo -e "  ${AMARELO}⚠ Aviso: Suporte ao MagnusBilling 7 descontinuado (mantida apenas migração MB7 ➔ MB8).${NC}"
    case "${MB8_UPDATE_STATUS:-}" in
        up_to_date)
            echo -e "  ${VERDE}✓ MagnusBilling 8: v${MB8_LOCAL_DB_VER}${NC} (atualizado com o oficial${MB8_LIVE_DB_VER:+ v$MB8_LIVE_DB_VER})"
            ;;
        outdated_db)
            echo -e "  ${VERMELHO}${NEGRITO}⚠ ATUALIZAÇÃO DISPONÍVEL:${NC} Local ${NEGRITO}v${MB8_LOCAL_DB_VER}${NC} ➔ Oficial ${VERDE}${NEGRITO}v${MB8_LIVE_DB_VER}${NC} (use a Opção 9)"
            ;;
        outdated_pkg)
            echo -e "  ${AMARELO}${NEGRITO}⚠ NOVO PACOTE OFICIAL DISPONÍVEL:${NC} v${MB8_LOCAL_DB_VER} (${MB8_LIVE_PKG_LAST_MOD:-mais recente} — use a Opção 9)"
            ;;
        not_installed)
            echo -e "  ${AZUL}ℹ MagnusBilling 8 não detectado neste servidor${NC}${MB8_LIVE_DB_VER:+ (versão oficial mais recente: v$MB8_LIVE_DB_VER — use a Opção 1)}"
            ;;
        offline)
            [ -n "${MB8_LOCAL_DB_VER:-}" ] && echo -e "  ${AZUL}ℹ MagnusBilling 8 local: v${MB8_LOCAL_DB_VER}${NC} (sem consulta remota no momento)"
            ;;
    esac
    if [ "${F2B_BANIDOS_CLIENTES:-0}" -gt 0 ] 2>/dev/null; then
        echo -e "  ${VERMELHO}${NEGRITO}⚠ FAIL2BAN ALERTA:${NC} ${F2B_BANIDOS_CLIENTES} IP(s) banido(s) em blocos de clientes ativos + ${F2B_NOVOS_BLOCOS} bloco(s) novo(s) (use a Opção 19)"
    elif [ "${F2B_NOVOS_BLOCOS:-0}" -gt 0 ] 2>/dev/null; then
        echo -e "  ${AMARELO}${NEGRITO}⚠ Fail2ban SIP:${NC} ${F2B_NOVOS_BLOCOS} bloco(s) /24 de clientes registrados ainda fora da Lista Branca (use a Opção 19)"
    elif [ "${F2B_TOTAL_BLOCOS:-0}" -gt 0 ] 2>/dev/null && [ "${F2B_LOCAL_OK:-0}" -eq 1 ]; then
        echo -e "  ${VERDE}✓ Fail2ban SIP:${NC} Todos os ${F2B_TOTAL_BLOCOS} bloco(s) /24 de clientes registrados estão na Lista Branca permanente"
    fi
    echo ""
}

show_menu() {
    show_header
    echo -e "${NEGRITO}${VERDE}▶ MAGNUSBILLING 8 (ASTERISK 20 + PJSIP)${NC}"
    echo "=================================================================="
    echo -e "${NEGRITO}${AZUL}     [ INSTALAÇÃO E PRIMEIROS PASSOS — ORDEM RECOMENDADA ]${NC}"
    echo "=================================================================="
    echo -e " ${NEGRITO}1.${NC} Instalação Limpa do MagnusBilling 8 Oficial"
    echo -e "    ${AZUL}↳${NC} Instalação oficial do MB8 (Asterisk 20, PJSIP, Apache e firewalld)."
    echo -e " ${NEGRITO}2.${NC} Verificar e Ajustar Fuso Horário do Brasil (Linux, PHP e MariaDB)"
    echo -e "    ${AZUL}↳${NC} Corrige horário +3h UTC nos CDRs e sincroniza Brasília/Cuiabá/Manaus/Acre."
    echo -e " ${NEGRITO}3.${NC} Blindar Acesso SSH no Firewall (por IP e Porta customizada)"
    echo -e "    ${AZUL}↳${NC} Altera para porta customizada, restringe aos seus IPs e remove a porta 22."
    echo -e " ${NEGRITO}4.${NC} Configurar Certificado SSL + WebRTC/WSS (:8089) — Let's Encrypt"
    echo -e "    ${AZUL}↳${NC} Emite SSL no Apache, bloqueia IP puro e já ativa WSS/WebRTC no Asterisk 20."
    echo -e " ${NEGRITO}5.${NC} Limpar URL do Painel (Remover /mbilling)"
    echo -e "    ${AZUL}↳${NC} Faz o painel responder na raiz (https://dominio/) mantendo compatibilidade."
    echo -e " ${NEGRITO}6.${NC} Blindar Acesso Web do Painel (por IP)"
    echo -e "    ${AZUL}↳${NC} Restringe painel aos seus IPs (visitantes externos recebem 403 Forbidden)."
    echo -e " ${NEGRITO}7.${NC} Auditoria de Segurança e Blindagem (Checkup Completo)"
    echo -e "    ${AZUL}↳${NC} Valida SSH, Web, IP puro, SSL, WSS :8089, versão MB8 ao vivo e firewall."
    echo ""
    echo "=================================================================="
    echo -e "${NEGRITO}${AZUL}          [ MIGRAÇÃO, ATUALIZAÇÃO E FIREWALL ]${NC}"
    echo "=================================================================="
    echo -e " ${NEGRITO}8.${NC} Migrar MagnusBilling 7 para MagnusBilling 8"
    echo -e "    ${AZUL}↳${NC} Conecta via SSH no MB7, migra dados, converte PJSIP e executa UpdateMysql."
    echo -e " ${NEGRITO}9.${NC} Atualizar MagnusBilling 8 Oficial"
    echo -e "    ${AZUL}↳${NC} Backup pré-update, pacote oficial, UpdateMysql e correção de permissões."
    echo -e " ${NEGRITO}10.${NC} Trocar IP do Servidor (Cutover Seguro c/ Deadman 10 min + Monitor SIP)"
    echo -e "    ${AZUL}↳${NC} Assume IP de produção com reversão automática (10 min, +5 min/degrau) e placar de ramais SIP."
    echo -e " ${NEGRITO}11.${NC} Liberar IP no Firewall e Painel Web/API (HUB / SSH / Migração)"
    echo -e "    ${AZUL}↳${NC} Libera IP no firewalld/iptables, Fail2ban e/ou Apache (sem apagar IPs antigos)."
    echo -e " ${NEGRITO}12.${NC} Desfazer Bloqueios de Segurança (Reabrir Web e SSH)"
    echo -e "    ${AZUL}↳${NC} Remove restrições de IP e restaura o acesso global se necessário."
    echo ""
    echo "=================================================================="
    echo -e "${NEGRITO}${AZUL}          [ WEBRTC, MANUTENÇÃO DE BANCO E SISTEMA ]${NC}"
    echo "=================================================================="
    echo -e " ${NEGRITO}13.${NC} Ativar/Revalidar WebRTC / WebPhone na Porta 8089 (Asterisk 20 WSS)"
    echo -e "    ${AZUL}↳${NC} Utilitário auxiliar (a Opção 4 já ativa o WSS; use aqui para revalidar/reparar)."
    echo -e " ${NEGRITO}14.${NC} Repasse em Massa de DIDs"
    echo -e "    ${AZUL}↳${NC} Transfere DIDs para outro cliente e atualiza as rotas SIP."
    echo -e " ${NEGRITO}15.${NC} Limpeza Profunda de Inativos (CDR e Ofertas)"
    echo -e "    ${AZUL}↳${NC} Exclui histórico de usuários cancelados por período."
    echo -e " ${NEGRITO}16.${NC} Criar Usuário de Banco (DBeaver / N8N / acesso remoto)"
    echo -e "    ${AZUL}↳${NC} Cria usuário MySQL por IP com senha oculta fora do ps aux."
    echo -e " ${NEGRITO}17.${NC} Gerar Relatório CSV de CDR"
    echo -e "    ${AZUL}↳${NC} Exporta histórico de chamadas (CDR) por usuário e período."
    echo -e " ${NEGRITO}18.${NC} Trocar Senha do Painel Web (root / usuário)"
    echo -e "    ${AZUL}↳${NC} Altera com segurança a senha de acesso web do MagnusBilling."
    echo -e " ${NEGRITO}19.${NC} Gerenciar Fail2ban SIP (Sincronizar Clientes, Whitelist, Ban/Unban)"
    echo -e "    ${AZUL}↳${NC} Libera blocos /24 dos clientes registrados (.local) e facilita banir/desbanir IPs."
    echo ""
    echo "=================================================================="
    echo -e " ${NEGRITO}[0]${NC} Sair"
    echo "=================================================================="
    read -p "Opção [1-19 ou 0]: " OPTION
}

while true; do
    show_menu

    case $OPTION in
        # --- MENU PRINCIPAL: MAGNUSBILLING 8 ---
        1)
            bash "$PROJECT_DIR/scripts/instalacao/instalar_magnus.sh"
            atualizar_status_versao_menu
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        2)
            bash "$PROJECT_DIR/scripts/manutencao/configurar_horario_brasil.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        3)
            bash "$PROJECT_DIR/scripts/instalacao/blindar_ssh_magnus.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        4)
            bash "$PROJECT_DIR/scripts/instalacao/configurar_ssl_mb8.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        5)
            bash "$PROJECT_DIR/scripts/instalacao/limpar_url_magnus.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        6)
            bash "$PROJECT_DIR/scripts/instalacao/blindar_web_magnus.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        7)
            bash "$PROJECT_DIR/scripts/diagnostico/verificar_seguranca_magnus.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        8)
            bash "$PROJECT_DIR/scripts/migracao/migrar_mb7_para_mb8.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        9)
            bash "$PROJECT_DIR/scripts/manutencao/atualizar_mb8.sh"
            atualizar_status_versao_menu
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        10)
            bash "$PROJECT_DIR/scripts/migracao/trocar_ip_servidor.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        11)
            bash "$PROJECT_DIR/scripts/manutencao/liberar_ip_firewall.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        12)
            bash "$PROJECT_DIR/scripts/manutencao/desfazer_bloqueios_magnus.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        13)
            bash "$PROJECT_DIR/scripts/instalacao/ativar_webrtc_mb8.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        14)
            bash "$PROJECT_DIR/scripts/manutencao/alterar_bloco_did.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        15)
            bash "$PROJECT_DIR/scripts/manutencao/deletar_cdr_oferta.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        16)
            bash "$PROJECT_DIR/scripts/manutencao/criar_usuario_db.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        17)
            bash "$PROJECT_DIR/scripts/relatorios/gerar_csv_cdr.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        18)
            bash "$PROJECT_DIR/scripts/manutencao/alterar_senha_web.sh"
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;
        19)
            bash "$PROJECT_DIR/scripts/manutencao/gerenciar_fail2ban_magnus.sh"
            atualizar_status_fail2ban_menu
            echo ""
            read -p "Pressione ENTER para voltar ao menu..."
            ;;

        0)
            echo "Saindo..."
            exit 0
            ;;
        *)
            echo "Opção inválida!"
            sleep 2
            ;;
    esac
done
