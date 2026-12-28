# Magnus Utilities (`setup`)

> [!CAUTION]
> **⚠ SOFTWARE EM ALFA — USE POR SUA CONTA E RISCO.**
> Estes scripts realizam alterações profundas no sistema (banco de dados MariaDB/MySQL, Asterisk, Apache, SSH, rede e firewall). O autor **não se responsabiliza** por perda de dados ou indisponibilidade.
> Utilize preferencialmente em **ambientes de homologação/testes**. Em produção, execute **somente** com backup prévio validado, console KVM/Proxmox aberto e janela de manutenção.

> [!IMPORTANT]
> **Fim do suporte ao MagnusBilling 7 (Descontinuado):**
> Este projeto não oferece mais suporte operacional ao **MagnusBilling 7** (Asterisk 13 + `chan_sip`). Os scripts exclusivos de MB7 (instalação, SSL legado, health check, iptables clássico e migração `MB7 ➔ MB7`) foram removidos.
> Mantemos apenas as ferramentas de **migração `MB7 ➔ MB8`** (`migrar_mb7_para_mb8.sh`, `trocar_ip_servidor.sh` e `liberar_ip_firewall.sh`) para viabilizar a transição para o **MagnusBilling 8**.

---

## Sobre (About)

**Magnus Utilities** é uma suíte interativa de scripts focada em servidores **MagnusBilling 8** (Asterisk 20 + PJSIP) em Debian 11/12/13 e Ubuntu LTS — cobrindo instalação limpa, migração side-by-side (`MB7 ➔ MB8`), blindagem de segurança, ativação de WebRTC/WSS, cutover de IP e manutenção operacional.

---

## Execução Rápida (Menu Interativo)

Execute diretamente em qualquer servidor como `root`:

```bash
bash <(curl -sSL https://raw.githubusercontent.com/munin81/setup/main/setup.sh)
```

> Na primeira execução, o utilitário clona o repositório em `/opt/magnus-utils` e mantém-se sincronizado automaticamente a cada inicialização.

---

## Passo a Passo Rápido: Migração MB7 ➔ MB8

> **Antes de começar:** tenha o **console KVM/Proxmox aberto** nos dois servidores e um servidor **NOVO (Debian 12)** com IP temporário.

| Etapa | Onde fazer | Opção no menu | O que acontece |
| :---: | :--- | :---: | :--- |
| **1** | **MB8 (Novo)** | `1` → `2` | Instala o MagnusBilling 8 limpo e garante o fuso horário do Brasil. |
| **2** | **MB7 (Antigo)** | `11` | Libera o IP temporário do servidor novo no firewall para permitir a cópia via SSH. |
| **3** | **MB8 (Novo)** | `8` | Copia banco e áudios, converte para PJSIP e **já salva a foto dos ramais SIP online no antigo**. |
| **4** | **MB8 (Novo)** | Painel Web | Valida login, troncos PJSIP e DIDs no IP temporário *(e configura SSH `3`, SSL + WSS `4`, URL limpa `5`, Web `6` e Auditoria `7`)*. |
| **5** | **MB8 (Novo)** | `10` | Inicia a **Troca de IP segura**: atualiza a foto dos ramais **com o antigo ainda ligado**, configura o **relógio de 10 min**, pede para **desligar o MB7 antigo** e aplica o IP de produção. |
| **6** | **MB8 (Novo IP)** | `confirmar-cutover` | Reconecte via SSH no IP de produção e digite `confirmar-cutover` para ver o placar **Antes vs Agora** dos ramais voltando. |

**Na tela `confirmar-cutover` (durante o período de teste):**
- **`[+]`** → Soma **+5 minutos** no relógio de segurança *(pode repetir quantas vezes precisar)*.
- **`[L]`** → Mostra a lista exata de quem já registrou e de quem ainda falta.
- **`[C]`** → Digite **`CONFIRMAR`** quando os ramais e ligações estiverem OK *(desliga a reversão automática)*.
- **`[R]`** → Reverte o IP na hora *(se não fizer nada, ao acabar o tempo o servidor volta sozinho para o IP temporário e você pode religar o MB7 antigo sem conflito)*.

---

## Catálogo de Ferramentas — MagnusBilling 8 (Asterisk 20 + PJSIP)

### Instalação e Primeiros Passos (Ordem Recomendada: `1 → 7`)
| Opção | Script | Descrição |
| :---: | :--- | :--- |
| **1** | `instalar_magnus.sh` | Instalação limpa oficial do MagnusBilling 8 (Asterisk 20 + PJSIP, Apache e `firewalld`). |
| **2** | `configurar_horario_brasil.sh` | Verifica e sincroniza o fuso horário do Brasil (Brasília, Cuiabá, Manaus, Rio Branco, Noronha) em 4 camadas: Linux (`timedatectl`), PHP (`php.ini` + override `/etc/php/*/mods-available/magnusbilling.ini`), MariaDB e Asterisk, com opção de corrigir CDRs gravados com `+3h` (UTC). |
| **3** | `blindar_ssh_magnus.sh` | Altera a porta SSH para uma porta customizada, restringe o acesso apenas aos IPs/blocos autorizados no `firewalld`/`iptables` e inclui *Deadman Switch* de 300s contra auto-bloqueio. |
| **4** | `configurar_ssl_mb8.sh` | Emite certificado SSL Let's Encrypt no Apache, bloqueia acesso direto por IP puro (HTTP e HTTPS), configura renovação automática e **já ativa o WebRTC / WSS (`:8089`) no Asterisk 20**. |
| **5** | `limpar_url_magnus.sh` | Remove o sufixo `/mbilling` da URL, fazendo o painel responder diretamente na raiz (`https://dominio/`) mantendo compatibilidade retroativa com `/mbilling`. |
| **6** | `blindar_web_magnus.sh` | Restringe o painel web no Apache apenas aos IPs/blocos administrativos autorizados (com página customizada ou `403 Forbidden` discreto para visitantes externos). |
| **7** | `verificar_seguranca_magnus.sh` | Auditoria completa (read-only) de porta SSH, restrição por IP no SSH/Web, teste real anti-IP puro, SSL, WebRTC/WSS (`:8089`), versão MB8 **ao vivo**, baseline homologado e firewall. |

### Migração, Atualização e Firewall
| Opção | Script | Descrição |
| :---: | :--- | :--- |
| **8** | `migrar_mb7_para_mb8.sh` | Migração automatizada `MB7 ➔ MB8` via SSH: modo não-invasivo na origem, dump e importação do banco, preservação de tabelas novas do MB8, execução do `UpdateMysql.php`, sanitização de `fromuser` em contas SIP dinâmicas, auto-healing de `extensions_magnus.conf`, sincronização de fuso horário e transferência de áudios/gravações via `rsync`. |
| **9** | `atualizar_mb8.sh` | Atualização segura do MagnusBilling 8 via pacote oficial (`MagnusBilling8-current.tar.gz` / `update.sh`), com backup prévio completo, `UpdateMysql`, proteção de `extensions_magnus.conf`, ajuste de timezone do PHP, permissões corretas e smoke test pós-update. |
| **10** | `trocar_ip_servidor.sh` | Cutover seguro de produção: captura baseline de ramais SIP online no servidor antigo, transfere o IP público para o servidor novo com **Deadman Switch real (mínimo 10 minutos, extensível em degraus de +5 min)** e painel comparativo em tempo real de ramais SIP e troncos (`confirmar-cutover`) antes de tornar a troca definitiva. |
| **11** | `liberar_ip_firewall.sh` | Libera rapidamente um IP/CIDR no `firewalld`/`iptables`, `fail2ban` e/ou **Painel Web/API do Apache** (`magnus-blindagem.conf`, preservando os IPs existentes) — ideal para HUB, N8N, novo escritório e migrações. |
| **12** | `desfazer_bloqueios_magnus.sh` | Reverte restrições de IP no painel Web e no SSH (com opção de restaurar a porta 22 ou manter a porta customizada). |

### WebRTC (Auxiliar), Manutenção de Banco, CDR e Sistema
| Opção | Script | Descrição |
| :---: | :--- | :--- |
| **13** | `ativar_webrtc_mb8.sh` | Utilitário auxiliar para ativar/revalidar isoladamente o servidor HTTPS/WSS do Asterisk 20 na porta `8089` (`/etc/asterisk/http.conf`), `[transport-wss]` no `pjsip.conf`, certificados SSL e `8089/tcp` *(a Opção 4 já realiza isso em novas instalações)*. |
| **14** | `alterar_bloco_did.sh` | Repasse em massa de faixas de DIDs entre clientes com atualização automática das rotas em `pkg_did` e `pkg_did_destination`. |
| **15** | `deletar_cdr_oferta.sh` | Limpeza seletiva de histórico de CDRs (`pkg_cdr`, `pkg_cdr_failed`) e consumo de pacotes (`pkg_offer_cdr`) de usuários inativos/cancelados. |
| **16** | `criar_usuario_db.sh` | Criação segura de usuário MySQL/MariaDB remoto restrito por IP (para DBeaver, BI ou automações) com `mysql_native_password` e liberação no firewall. |
| **17** | `gerar_csv_cdr.sh` | Exportação rápida de relatórios CSV de CDR filtrados por cliente e período. |
| **18** | `alterar_senha_web.sh` | Alteração direta e segura da senha de qualquer usuário do painel web (`pkg_user`) via banco de dados. |
| **19** | `gerenciar_fail2ban_magnus.sh` | Gerenciador completo do Fail2ban SIP: detecta automaticamente todos os blocos `/24` dos clientes SIP registrados (e avisa no banner do `setup.sh` sempre que surgir um bloco novo), grava na Lista Branca permanente `/etc/fail2ban/jail.d/99-provedores-ignoreip.local` (à prova do cron do Magnus) e facilita incluir/remover bloqueios (`banip`/`unbanip`) com proteção contra auto-bloqueio. |

---

## Estrutura do Repositório

```text
setup/
├── README.md                          # Documentação principal
├── CHANGELOG.md                       # Histórico de versões e melhorias
├── LICENSE                            # Licença MIT
├── setup.sh                           # Painel interativo principal (MagnusBilling 8)
└── scripts/
    ├── lib/common.sh                  # Funções compartilhadas de log, cores e validação
    ├── diagnostico/                   # Auditoria de segurança e compatibilidade MB8
    ├── instalacao/                    # Instalação MB8, SSL, WebRTC (WSS :8089), blindagem SSH/Web
    ├── manutencao/                    # Atualização MB8, fuso horário, DIDs, CDR, senhas e DB
    ├── migracao/                      # Migração MB7->MB8 e Cutover seguro de IP
    └── relatorios/                    # Exportação CSV de CDR
```

---

## Diretrizes de Segurança e Arquitetura

1. **Zero Senhas Expostas em Processos (`ps aux`):** Todas as conexões MySQL/MariaDB e SSH utilizam variáveis de ambiente (`MYSQL_PWD` e `SSHPASS`) ou autenticação socket local.
2. **Idempotência:** Todos os scripts verificam o estado atual antes de aplicar mudanças, podendo ser reexecutados com segurança.
3. **Proteção contra Auto-Bloqueio (*Deadman Switch*):** Alterações críticas de firewall, SSH e troca de IP contam com reversão automática programada caso a sessão não seja confirmada pelo operador.
4. **Auto-Healing para MagnusBilling 8:** Os scripts de migração e atualização protegem o arquivo estático `/etc/asterisk/extensions_magnus.conf` (contexto `[billing]`), higienizam `fromuser` em contas SIP dinâmicas para preservar o CallerID no PJSIP e garantem permissões `asterisk:asterisk` (`chmod 664`) nos arquivos `*_magnus*.conf`.
5. **Detector de Mudanças de Arquitetura (*Pre-Flight Drift Check*):** Antes de rodar instalações, migrações, updates ou ativação de WebRTC no MB8, a função `verificar_compatibilidade_mb8` compara automaticamente o commit homologado (`f67b5ec` / `8.0.0.27`) com o repositório oficial `magnussolution/magnusbilling` (via GitHub Compare API) e inspeciona contratos locais (`AsteriskAccess.php`), pausando com um alerta crítico caso arquivos estruturais (`install.sh`, `update.sh`, `AsteriskAccess.php`, `UpdateMysqlCommand.php`, `mbilling.php`) tenham sofrido alterações.
