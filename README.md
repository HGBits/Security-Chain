# Security-Chain

Auditoria e manutenção para Linux, com foco em Arch Linux. Inclui verificações do sistema e auditoria somente de leitura da sessão Hyprland/Noctalia.

## Instalação

```bash
curl -fsSL https://raw.githubusercontent.com/HGBits/Security-Chain/main/tools/install.sh | bash
```

O instalador verifica o SHA-256 publicado antes de instalar `rotina.sh` em `/usr/local/sbin/rotina`.

## Uso

```bash
sudo rotina [diaria|semanal|mensal|demanda] [opções]
```

| Modo | Escopo |
|---|---|
| `diaria` | Serviços, autenticação, rede, logs, USBGuard e sessão gráfica |
| `semanal` | Rotina diária, limpeza, integridade de pacotes, permissões e auditorias |
| `mensal` | Btrfs, Secure Boot, LUKS, SUID/SGID e capabilities |
| `demanda` | Processos, conexões, módulos, Polkit e Secure Boot |

### Opções

| Opção | Efeito |
|---|---|
| `--dry-run` | Simula ações destrutivas; não atualiza baselines persistentes |
| `--update-system` | Autoriza atualização de pacotes nesta execução |
| `--auto-deps` | Instala ferramentas ausentes sem perguntar |
| `--update-hash` | Atualiza explicitamente o hash local do script |
| `--install` | Instala o script e oferece configurar um timer |

A auditoria diária não atualiza pacotes por padrão. A manutenção e a auditoria são operações distintas, porque misturá-las transforma uma verificação em uma alteração do sistema.

## Hyprland e Noctalia

Quando executado com `sudo` a partir da sessão gráfica, o script identifica o usuário original por `SUDO_USER` e inspeciona:

- Arquivos Lua, conf e shell em `~/.config/hypr`;
- permissões e links simbólicos nos arquivos de configuração;
- declarações de autostart, incluindo `hl.exec_cmd`, `noctalia`, `rtorrent-start` e `wayneko`;
- processos Hyprland, Noctalia/Quickshell e aplicações relacionadas;
- serviços systemd do usuário, consultados pelo barramento D-Bus da sessão.

A auditoria não altera configurações do compositor, não inicia nem encerra processos e não habilita serviços. A ausência de um serviço `noctalia.service` não é considerada falha: Noctalia pode ser iniciado pelo próprio Hyprland.

## AIDE

O pacote Arch Linux é `aide`.

```bash
sudo pacman -S aide
```

A inicialização da base é deliberadamente manual:

```bash
sudo aide --init
```

Revise a configuração e a saída antes de promover a base inicial para o caminho ativo configurado em `/etc/aide.conf`. No Arch, o `aidecheck.timer` executa `aide --check` diariamente. A rotina semanal/mensal apenas verifica a presença da base, o estado do timer e o journal do serviço, evitando uma segunda execução. A rotina nunca atualiza nem substitui a base automaticamente.

## Integridade do próprio script

O hash local fica em `/etc/rotina.sha256`. Se o script foi alterado intencionalmente, revise a alteração e atualize o hash:

```bash
sudo rotina --update-hash
```

Se o hash estiver ausente, a execução interrompe-se em vez de criar uma referência automaticamente.

## Diretórios

| Caminho | Uso |
|---|---|
| `/var/log/rotina/` | Logs de auditoria |
| `/etc/rotina.sha256` | Hash local do script |
| `/var/lib/aide/` | Base de dados AIDE, conforme configuração local |
| `/var/log/rotina/suid-anterior.txt` | Baseline SUID/SGID |

## Princípios de segurança

- Recursos opcionais ausentes geram avisos, não abortam toda a rotina.
- Nenhuma atualização de pacotes ocorre sem `--update-system`.
- AIDE verifica a base existente, mas não a renova automaticamente.
- Backups de cabeçalho LUKS não são despejados no diretório de logs.
- Baselines não são atualizados durante `--dry-run`.
- A auditoria da sessão gráfica é de leitura e não administra Hyprland/Noctalia.

Consulte [Security.md](./Security.md) para a política de reporte de vulnerabilidades e [docs/Diretriz-de-Uso-de-IA.md](./docs/Diretriz-de-Uso-de-IA.md) para a diretriz de uso de IA.
