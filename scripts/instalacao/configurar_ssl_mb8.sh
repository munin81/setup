#!/bin/bash
# =====================================================================
# Magnus Utilities — configurar_ssl_mb8.sh
# Versão: 1.2 (12 de dezembro de 2026)
# Função: Instalação e configuração de SSL Let's Encrypt para MagnusBilling 8
#         (Apache 2.4 + Debian 12 + integração Asterisk 20 WebRTC/PJSIP)
# Autor: Comunidade MagnusBilling
#
# Pré-requisitos:
#   - Rodar como root no MagnusBilling 8 (Debian 12)
#   - Domínio (Registro A) já apontado para o IP público deste servidor
#   - Portas 80 e 443 liberadas no firewall
#
# Uso: bash configurar_ssl_mb8.sh
# =====================================================================

set -o pipefail

# Carrega biblioteca compartilhada de formatação e cores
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
command -v apache2ctl >/dev/null 2>&1 || erro "Apache2 não encontrado. Verifique a instalação do servidor web."

clear
titulo "CONFIGURAÇÃO DE SSL LET'S ENCRYPT — MAGNUSBILLING 8"

echo ""
info "Este utilitário realiza a emissão de certificado SSL gratuito para o MagnusBilling 8:"
echo "    • Configuração automática de VirtualHost e redirecionamento HTTPS no Apache"
echo "    • Prevenção de falhas de renovação (liberação permanente de ACME Challenge)"
echo "    • Sincronização de certificados para o Asterisk 20 (suporte a WebRTC / WSS)"
echo "    • Ativação do systemd timer para renovação automática perpétua"
echo ""

# ---------------------------------------------------------------------
# 1. Coleta e Validação de Parâmetros
# ---------------------------------------------------------------------
read -p "  Informe o domínio ou subdomínio (ex: painel.seudominio.com): " DOMAIN
DOMAIN=$(echo "$DOMAIN" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
[ -z "$DOMAIN" ] && erro "O domínio não pode ficar vazio."

read -p "  Informe o e-mail para avisos do Let's Encrypt: " EMAIL_ADMIN
EMAIL_ADMIN=$(echo "$EMAIL_ADMIN" | tr -d ' ')
[ -z "$EMAIL_ADMIN" ] && erro "O e-mail do administrador não pode ficar vazio."

# ---------------------------------------------------------------------
# 2. Verificação Prévia de Apontamento DNS
# ---------------------------------------------------------------------
info "Verificando resolução de DNS para o domínio $DOMAIN..."

SERVER_PUBLIC_IP=$(curl -s4 --max-time 5 https://ifconfig.me 2>/dev/null || curl -s4 --max-time 5 https://icanhazip.com 2>/dev/null || hostname -I | awk '{print $1}')
RESOLVED_IP=$(getent ahosts "$DOMAIN" 2>/dev/null | awk '{print $1}' | head -1)

if [ -n "$RESOLVED_IP" ]; then
    if [ "$RESOLVED_IP" = "$SERVER_PUBLIC_IP" ]; then
        ok "DNS validado com sucesso: $DOMAIN aponta para este servidor ($RESOLVED_IP)."
    else
        warn "Divergência de IP detectada:"
        warn "  IP resolvido para $DOMAIN: $RESOLVED_IP"
        warn "  IP público deste servidor: $SERVER_PUBLIC_IP"
        warn "Se o DNS ainda não propagou, a emissão do certificado falhará."
        echo ""
        confirma "Deseja continuar mesmo assim?"
    fi
else
    warn "Não foi possível resolver o domínio '$DOMAIN' via DNS local."
    warn "Certifique-se de que o Registro A foi criado no seu provedor de domínio."
    echo ""
    confirma "Deseja continuar mesmo assim?"
fi

# ---------------------------------------------------------------------
# 3. Preparação do Apache (Módulos e VirtualHost Base)
# ---------------------------------------------------------------------
titulo "1. Preparação do Apache 2.4"

info "Habilitando módulos essenciais do Apache (ssl, rewrite, headers)..."
a2enmod ssl rewrite headers >/dev/null 2>&1
ok "Módulos do Apache habilitados."

DEFAULT_CONF="/etc/apache2/sites-available/000-default.conf"
if [ -f "$DEFAULT_CONF" ]; then
    info "Ajustando ServerName em $DEFAULT_CONF para identificação precisa do Certbot..."
    cp -p "$DEFAULT_CONF" "${DEFAULT_CONF}.bak.ssl"
    
    # Adiciona ou atualiza ServerName e ServerAdmin no VirtualHost :80
    if grep -qE "^\s*ServerName\s+" "$DEFAULT_CONF"; then
        sed -i -r "s|^\s*ServerName\s+.*|    ServerName $DOMAIN|g" "$DEFAULT_CONF"
    else
        sed -i "/<VirtualHost \*:80>/a \    ServerName $DOMAIN" "$DEFAULT_CONF"
    fi

    if grep -qE "^\s*ServerAdmin\s+" "$DEFAULT_CONF"; then
        sed -i -r "s|^\s*ServerAdmin\s+.*|    ServerAdmin $EMAIL_ADMIN|g" "$DEFAULT_CONF"
    else
        sed -i "/<VirtualHost \*:80>/a \    ServerAdmin $EMAIL_ADMIN" "$DEFAULT_CONF"
    fi
    ok "VirtualHost HTTP pré-configurado."
fi

# Garantir exceção do ACME challenge para não conflitar com blindagens de IP
ACME_CONF="/etc/apache2/conf-available/letsencrypt-acme.conf"
cat << 'EOF_ACME' > "$ACME_CONF"
<Location "/.well-known/acme-challenge">
    Require all granted
</Location>
EOF_ACME
a2enconf letsencrypt-acme >/dev/null 2>&1
ok "Configuração de bypass ACME ativada para renovação contínua."

# Reiniciar Apache para carregar módulos e confs
systemctl restart apache2 || erro "Falha ao reiniciar o Apache após ajustes prévios."

# ---------------------------------------------------------------------
# 4. Instalação do Certbot e Emissão do Certificado
# ---------------------------------------------------------------------
titulo "2. Emissão do Certificado via Certbot"

info "Instalando/atualizando Certbot e plugin Apache..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y >/dev/null 2>&1
apt-get install -y certbot python3-certbot-apache >/dev/null 2>&1
ok "Certbot pronto."

info "Solicitando certificado SSL para $DOMAIN..."
certbot --apache \
    -d "$DOMAIN" \
    --non-interactive \
    --agree-tos \
    -m "$EMAIL_ADMIN" \
    --redirect

CERTBOT_STATUS=$?

if [ $CERTBOT_STATUS -ne 0 ]; then
    echo ""
    erro "A emissão do certificado falhou (código de erro: $CERTBOT_STATUS). Verifique mensagens do Certbot acima."
fi

ok "Certificado SSL emitido e vinculado ao Apache com sucesso!"

# ---------------------------------------------------------------------
# Prevenção de Acesso por IP Puro (Forçar Domínio Canônico)
# ---------------------------------------------------------------------
info "Configurando Apache para impedir navegação direta por IP puro..."

# Normaliza vhosts habilitados:
# - remove RewriteCond %{SERVER_NAME} (torna redirect :80 incondicional)
# - garante RewriteEngine On dentro de todo <VirtualHost> (inclusive :443 SSL),
#   exigido pelo Apache 2.4 para herdar RewriteOptions InheritDownBefore!
for VH in /etc/apache2/sites-enabled/*.conf; do
    [ -e "$VH" ] || continue
    REAL_VH=$(readlink -f "$VH")
    [ -f "$REAL_VH" ] || continue
    if grep -q "RewriteCond %{SERVER_NAME}" "$REAL_VH"; then
        sed -i '/RewriteCond %{SERVER_NAME}/d' "$REAL_VH"
    fi
    if grep -qi "<VirtualHost" "$REAL_VH" && ! grep -qiE "^[[:space:]]*RewriteEngine[[:space:]]+On" "$REAL_VH"; then
        sed -i -E "/<VirtualHost[^>]*>/a\\    RewriteEngine On" "$REAL_VH"
    fi
done

# Cria regra para redirecionar qualquer acesso por IP direto (HTTP/HTTPS) para o domínio oficial
# RewriteOptions InheritDownBefore é OBRIGATÓRIO no Apache 2.4 para que regras em conf-enabled
# sejam herdadas e aplicadas dentro de todos os blocos <VirtualHost> (:80 e :443).
BLOCK_IP_CONF="/etc/apache2/conf-available/magnus-forcar-dominio.conf"
cat << EOF_REDIRECT > "$BLOCK_IP_CONF"
# Magnus Utilities — Bloqueio de IP direto e redirecionamento para domínio canônico
<IfModule mod_rewrite.c>
    RewriteEngine On
    RewriteOptions InheritDownBefore
    # Se o host acessado não for o domínio oficial (nem loopback local), redireciona para HTTPS do domínio
    RewriteCond %{HTTP_HOST} !^${DOMAIN//./\\.}(:443|:80)?$ [NC]
    RewriteCond %{HTTP_HOST} !^(127\.0\.0\.1|localhost)(:[0-9]+)?$ [NC]
    RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
    RewriteRule ^ https://${DOMAIN}%{REQUEST_URI} [L,R=301]
</IfModule>
EOF_REDIRECT

a2enconf magnus-forcar-dominio >/dev/null 2>&1
ok "Acesso web por IP puro bloqueado via RewriteOptions InheritDownBefore (redirecionado para https://$DOMAIN)."

# ---------------------------------------------------------------------
# 5. Integração com Asterisk 20 (WebRTC / PJSIP WSS)
# ---------------------------------------------------------------------
titulo "3. Integração de Certificados e WebRTC (WSS :8089) com Asterisk 20"

LE_LIVE_DIR="/etc/letsencrypt/live/$DOMAIN"
AST_KEYS_DIR="/etc/asterisk/keys"

if [ -d "$LE_LIVE_DIR" ]; then
    info "Exportando chaves criptográficas para o Asterisk ($AST_KEYS_DIR)..."
    mkdir -p "$AST_KEYS_DIR"
    
    cp "$LE_LIVE_DIR/fullchain.pem" "$AST_KEYS_DIR/asterisk.pem"
    cp "$LE_LIVE_DIR/fullchain.pem" "$AST_KEYS_DIR/asterisk.crt"
    cp "$LE_LIVE_DIR/privkey.pem" "$AST_KEYS_DIR/asterisk.key"
    
    chown -R asterisk:asterisk "$AST_KEYS_DIR" 2>/dev/null || true
    chmod 0750 "$AST_KEYS_DIR"
    chmod 0600 "$AST_KEYS_DIR"/* 2>/dev/null || true
    ok "Certificados integrados em $AST_KEYS_DIR (asterisk:asterisk, chmod 600)."

    # Ativa o servidor HTTP/WSS do Asterisk na porta 8089 (/etc/asterisk/http.conf)
    if [ -d /etc/asterisk ]; then
        [ -f /etc/asterisk/http.conf ] && cp -p /etc/asterisk/http.conf "/etc/asterisk/http.conf.bak.ssl"
        cat << 'EOF_HTTP' > /etc/asterisk/http.conf
[general]
enabled=yes
bindaddr=0.0.0.0
bindport=8088
tlsenable=yes
tlsbindaddr=0.0.0.0:8089
tlscertfile=/etc/asterisk/keys/asterisk.pem
tlsprivatekey=/etc/asterisk/keys/asterisk.key
EOF_HTTP
        chown asterisk:asterisk /etc/asterisk/http.conf 2>/dev/null || true
        chmod 640 /etc/asterisk/http.conf 2>/dev/null || true
        ok "Servidor HTTP/WSS do Asterisk ativado na porta 8089 (/etc/asterisk/http.conf)."
    fi

    # Garante o transporte WSS no PJSIP (se ainda não existir)
    if [ -f /etc/asterisk/pjsip.conf ] && ! grep -q "\[transport-wss\]" /etc/asterisk/pjsip.conf; then
        cat << 'EOF_WSS' >> /etc/asterisk/pjsip.conf

[transport-wss]
type=transport
protocol=wss
bind=0.0.0.0
EOF_WSS
        chown asterisk:asterisk /etc/asterisk/pjsip.conf 2>/dev/null || true
        ok "Transporte [transport-wss] adicionado em /etc/asterisk/pjsip.conf."
    fi

    # Libera a porta 8089/TCP no Firewall (firewalld e iptables)
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
        firewall-cmd --zone=public --add-port=8089/tcp >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=public --add-port=8089/tcp >/dev/null 2>&1 || true
    fi
    if command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p tcp --dport 8089 -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport 8089 -j ACCEPT
        if [ -f /etc/iptables/rules.v4 ] && ! systemctl is-active firewalld >/dev/null 2>&1; then
            iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
        fi
    fi
    ok "Porta 8089/TCP (WSS) liberada no Firewall."

    # Carrega módulos WebSocket e recarrega o Asterisk
    if command -v asterisk >/dev/null 2>&1 && systemctl is-active asterisk >/dev/null 2>&1; then
        asterisk -rx "module load res_http_websocket.so" >/dev/null 2>&1 || true
        asterisk -rx "module load res_pjsip_transport_websocket.so" >/dev/null 2>&1 || true
        ACTIVE_CALLS=$(asterisk -rx "core show calls" 2>/dev/null | grep -i "active call" | awk '{print $1}')
        if [[ "${ACTIVE_CALLS:-0}" =~ ^[0-9]+$ ]] && [ "${ACTIVE_CALLS:-0}" -eq 0 ]; then
            asterisk -rx "core restart now" >/dev/null 2>&1 || true
            sleep 2
        else
            asterisk -rx "module reload http" >/dev/null 2>&1 || true
            asterisk -rx "pjsip reload" >/dev/null 2>&1 || true
        fi
        ok "Módulos WebSocket e transporte WSS ativados no Asterisk 20."
    fi

    # Hook de renovação automática do Certbot
    HOOK_DIR="/etc/letsencrypt/renewal-hooks/deploy"
    mkdir -p "$HOOK_DIR"
    HOOK_FILE="$HOOK_DIR/sync-asterisk-certs.sh"
    
    cat << EOF_HOOK > "$HOOK_FILE"
#!/bin/bash
# Sincronização automática pós-renovação de certificado para o Asterisk 20 (WebRTC/WSS)
CERT_DIR="/etc/letsencrypt/live/$DOMAIN"
AST_KEYS="/etc/asterisk/keys"
if [ -d "\$CERT_DIR" ]; then
    mkdir -p "\$AST_KEYS"
    cp "\$CERT_DIR/fullchain.pem" "\$AST_KEYS/asterisk.pem"
    cp "\$CERT_DIR/fullchain.pem" "\$AST_KEYS/asterisk.crt"
    cp "\$CERT_DIR/privkey.pem" "\$AST_KEYS/asterisk.key"
    chown -R asterisk:asterisk "\$AST_KEYS" 2>/dev/null || true
    chmod 0750 "\$AST_KEYS"
    chmod 0600 "\$AST_KEYS"/* 2>/dev/null || true
    if command -v asterisk >/dev/null 2>&1 && systemctl is-active asterisk >/dev/null 2>&1; then
        asterisk -rx "module reload http" >/dev/null 2>&1 || asterisk -rx "core reload" >/dev/null 2>&1 || true
    fi
fi
EOF_HOOK
    chmod +x "$HOOK_FILE"
    ok "Hook de renovação automática para Asterisk instalado em $HOOK_FILE."
fi

# ---------------------------------------------------------------------
# 6. Ativação do Timer de Renovação Automática do Systemd
# ---------------------------------------------------------------------
info "Garantindo timer do systemd para renovações periódicas..."
systemctl enable certbot.timer >/dev/null 2>&1 || true
systemctl start certbot.timer >/dev/null 2>&1 || true
ok "Timer certbot.timer ativo."

# Reiniciar Apache com configuração final
info "Reiniciando servidor web Apache..."
systemctl restart apache2
ok "Apache 2.4 reiniciado."

# Validação real de redirecionamento anti-IP puro (HTTP :80 e HTTPS :443)
if command -v curl >/dev/null 2>&1 && [ -n "$SERVER_PUBLIC_IP" ]; then
    TEST_IP_HDR=$(curl -sSI --max-time 4 -H "Host: $SERVER_PUBLIC_IP" "http://127.0.0.1/" 2>/dev/null || true)
    TEST_IP_CODE=$(echo "$TEST_IP_HDR" | head -1 | awk '{print $2}')
    TEST_IP_LOC=$(echo "$TEST_IP_HDR" | grep -i '^location:' | head -1 | cut -d':' -f2- | tr -d '\r' | sed 's/^ *//')
    if [[ "$TEST_IP_CODE" =~ ^30[1278]$ ]] && echo "$TEST_IP_LOC" | grep -qi "https://${DOMAIN}"; then
        ok "Teste real anti-IP (HTTP) aprovado: http://${SERVER_PUBLIC_IP}/ ➔ HTTP ${TEST_IP_CODE} (${TEST_IP_LOC})."
    else
        warn "Atenção: teste local HTTP contra Host: ${SERVER_PUBLIC_IP} retornou HTTP ${TEST_IP_CODE:-?} (${TEST_IP_LOC:-sem Location})."
    fi

    TEST_IPS_HDR=$(curl -skI --max-time 4 -H "Host: $SERVER_PUBLIC_IP" "https://127.0.0.1/" 2>/dev/null || true)
    TEST_IPS_CODE=$(echo "$TEST_IPS_HDR" | head -1 | awk '{print $2}')
    TEST_IPS_LOC=$(echo "$TEST_IPS_HDR" | grep -i '^location:' | head -1 | cut -d':' -f2- | tr -d '\r' | sed 's/^ *//')
    if [[ "$TEST_IPS_CODE" =~ ^30[1278]$ ]] && echo "$TEST_IPS_LOC" | grep -qi "https://${DOMAIN}"; then
        ok "Teste real anti-IP (HTTPS) aprovado: https://${SERVER_PUBLIC_IP}/ ➔ HTTP ${TEST_IPS_CODE} (${TEST_IPS_LOC})."
    else
        warn "Atenção: teste local HTTPS contra Host: ${SERVER_PUBLIC_IP} retornou HTTP ${TEST_IPS_CODE:-?} (${TEST_IPS_LOC:-sem Location})."
    fi
fi

# ---------------------------------------------------------------------
# 7. Resumo e Validação Final
# ---------------------------------------------------------------------
echo ""
titulo "CONFIGURAÇÃO DE SSL CONCLUÍDA COM SUCESSO"
echo ""
echo -e "  ${VERDE}${NEGRITO}✓ CERTIFICADO ATIVO E VINCULADO AO APACHE E ASTERISK 20${NC}"
echo ""
echo "  Domínio configurado:  https://$DOMAIN"
echo "  E-mail do Certbot:    $EMAIL_ADMIN"
echo "  Redirecionamento:     HTTP (porta 80) ➔ HTTPS (porta 443) permanente"
echo "  Chaves do Asterisk:   $AST_KEYS_DIR (suporte a WebRTC / WSS pronto)"
echo ""
echo -e "${NEGRITO}TESTE DE ACESSO:${NC}"
echo "  Acesse no seu navegador: https://$DOMAIN"
echo "  (ou https://$DOMAIN/mbilling se a URL ainda não tiver sido limpa)"
echo ""
exit 0
