#!/usr/bin/env bash

# ══════════════════════════════════════════════════════════
#  rotina.sh — Manutenção e segurança do sistema
#
#  Uso: sudo rotina.sh [diaria|semanal|mensal|demanda] [opções]
#       sudo rotina.sh --install
#       sudo rotina.sh --update-hash
# ══════════════════════════════════════════════════════════

set -uo pipefail

# ── Cores ANSI (substitui o `print -P %F{...}%f` do zsh) ───
C_CYAN=$'\033[36m'
C_GREEN=$'\033[32m'
C_YELLOW=$'\033[33m'
C_RED=$'\033[31m'
C_BLUE=$'\033[34m'
C_MAGENTA=$'\033[35m'
C_GREY=$'\033[38;5;240m'
C_RESET=$'\033[0m'

# ── Parsing ───────────────────────────────────────────────
MODO=""
DRY_RUN=false
UPDATE_HASH=false
DO_INSTALL=false
AUTO_DEPS=false
UPDATE_SYSTEM=false

for arg in "$@"; do
  case $arg in
    diaria|semanal|mensal|demanda) MODO=$arg ;;
    --dry-run)     DRY_RUN=true ;;
    --update-hash) UPDATE_HASH=true ;;
    --install)     DO_INSTALL=true ;;
    --auto-deps)   AUTO_DEPS=true ;;
    --update-system) UPDATE_SYSTEM=true ;;
  esac
done

MODO=${MODO:-help}

# ── Configuração ──────────────────────────────────────────
LOG_DIR="/var/log/rotina"
HASH_FILE="/etc/rotina.sha256"
SCRIPT_PATH=$(realpath "$0")
SUID_ANTERIOR="$LOG_DIR/suid-anterior.txt"
BIN_BASELINE="$LOG_DIR/bin-baseline.sha256"
TIMEOUT_LENTO=300
TIMEOUT_MEDIO=120

declare -i PASS=0 FAIL=0 WARN=0 SKIP=0

# ══════════════════════════════════════════════════════════
#  DETECÇÃO DE FORMATOS DE PACOTE
#  Tudo que depende de formato usa estas variáveis.
#  Nenhuma função assume um gerenciador específico.
# ══════════════════════════════════════════════════════════
detect_formats() {
  HAS_PACMAN=false; command -v pacman  &>/dev/null && HAS_PACMAN=true
  HAS_PARU=false;   command -v paru    &>/dev/null && HAS_PARU=true
  HAS_YAY=false;    command -v yay     &>/dev/null && HAS_YAY=true
  HAS_FLATPAK=false; command -v flatpak &>/dev/null && HAS_FLATPAK=true
  HAS_SNAP=false;   command -v snap    &>/dev/null && HAS_SNAP=true

  # AUR helper: paru > yay > nenhum
  AUR_HELPER=""
  $HAS_PARU && AUR_HELPER=paru
  [[ -z "$AUR_HELPER" ]] && $HAS_YAY && AUR_HELPER=yay

  # Comandos de gerenciamento (populados dinamicamente)
  PKG_UPDATE=""; PKG_CLEAN=""; PKG_ORPHANS=""; PKG_REMOVE=""; PKG_INSTALL=""
  if [[ -n "$AUR_HELPER" ]]; then
    PKG_UPDATE="$AUR_HELPER -Syu --noconfirm"
    PKG_CLEAN="$AUR_HELPER -Sc --noconfirm"
    PKG_ORPHANS="$AUR_HELPER -Qtdq"
    PKG_REMOVE="$AUR_HELPER -Rns --noconfirm"
    PKG_INSTALL="$AUR_HELPER -S --needed --noconfirm"
  elif $HAS_PACMAN; then
    PKG_UPDATE="pacman -Syu --noconfirm"
    PKG_CLEAN="pacman -Sc --noconfirm"
    PKG_ORPHANS="pacman -Qtdq"
    PKG_REMOVE="pacman -Rns --noconfirm"
    PKG_INSTALL="pacman -S --needed --noconfirm"
  fi
}

detect_formats

# ── Logging ───────────────────────────────────────────────
if [[ "$MODO" != "help" && "$UPDATE_HASH" == false && "$DO_INSTALL" == false ]]; then
  mkdir -p "$LOG_DIR"
  LOGFILE="$LOG_DIR/$(date +%F)-${MODO}.log"
  exec > >(tee >(sed 's/\x1b\[[0-9;]*m//g' >> "$LOGFILE")) 2>&1
  printf '%b\n' "${C_GREY}► Log: $LOGFILE${C_RESET}"
fi

# ── Helpers ───────────────────────────────────────────────
# ok/warn/err auto-incrementam os contadores para garantir
# consistência — não é necessário incrementar manualmente.

header() {
  printf '%b\n' "\n${C_CYAN}═══════════════════════════════${C_RESET}"
  printf '%b\n' "${C_GREEN}  $1${C_RESET}"
  printf '%b\n' "${C_GREY}  $(date '+%Y-%m-%d %H:%M:%S')${C_RESET}"
  printf '%b\n' "${C_CYAN}═══════════════════════════════${C_RESET}\n"
}

section() { printf '%b\n' "\n${C_YELLOW}► $1 ${C_GREY}[$(date +%H:%M:%S)]${C_RESET}"; }
ok()      { printf '%b\n' "${C_GREEN}  ✔ $1${C_RESET}";  ((PASS++)); }
warn()    { printf '%b\n' "${C_YELLOW}  ⚠ $1${C_RESET}"; ((WARN++)); }
err()     { printf '%b\n' "${C_RED}  ✖ $1${C_RESET}";    ((FAIL++)); }
info()    { printf '%b\n' "${C_BLUE}  ● $1${C_RESET}"; }  # informativo, sem contador

# Comando destrutivo — pulado em dry-run
destrut() {
  local label=$1; shift
  if $DRY_RUN; then
    printf '%b\n' "${C_MAGENTA}  [DRY-RUN]${C_RESET} $*"; ((SKIP++)); return 0
  fi
  "$@"
  local rc=$?
  if [[ $rc -eq 0 ]]; then
    ok "$label"
  else
    err "$label falhou (rc=$rc)"
  fi
  return $rc
}

# Verificação read-only — sempre executa
check() {
  local label=$1; shift
  "$@"
  local rc=$?
  if [[ $rc -eq 0 ]]; then
    ok "$label"
  else
    err "$label falhou (rc=$rc)"
  fi
  return $rc
}

# ══════════════════════════════════════════════════════════
#  INTEGRIDADE DO SCRIPT
# ══════════════════════════════════════════════════════════
cmd_update_hash() {
  sha256sum "$SCRIPT_PATH" > "$HASH_FILE"
  printf '%b\n' "${C_GREEN}Hash atualizado:${C_RESET} $(cat "$HASH_FILE")"
  exit 0
}

check_integrity() {
  if [[ ! -f "$HASH_FILE" ]]; then
    err "Hash de integridade ausente em $HASH_FILE"
    err "Não será criado automaticamente. Revise o script e execute --update-hash conscientemente."
    exit 1
  fi
  if sha256sum --check "$HASH_FILE" --status 2>/dev/null; then
    ok "Integridade do script verificada"
  else
    err "INTEGRIDADE COMPROMETIDA — hash não confere!"
    err "Se editou o script legitimamente: sudo $SCRIPT_PATH --update-hash"
    exit 1
  fi
}

# ══════════════════════════════════════════════════════════
#  DEPENDÊNCIAS COM AUTO-INSTALAÇÃO
#  Deps base por modo + deps condicionais por formato detectado.
#  --auto-deps instala sem perguntar; caso contrário, pergunta.
# ══════════════════════════════════════════════════════════

# Mapeamento comando → pacote (para instalação automática)
declare -A CMD_PKG_MAP=(
  [ausearch]=audit
  [aa-status]=apparmor
  [usbguard]=usbguard
  [aide]=aide
  [sbctl]=sbctl
  [paccache]=pacman-contrib
  [snapper]=snapper
  [zramctl]=util-linux
  [getcap]=libcap
  [mokutil]=mokutil
  [pesign]=pesign
  [lnav]=lnav
  [btop]=btop
  [bandwhich]=bandwhich
  [btrfs]=btrfs-progs
)

# Deps base por modo (formato-agnóstico)
declare -A BASE_DEPS
# Dependências recomendadas por modo. A ausência gera aviso, não aborta.
BASE_DEPS[diaria]="systemctl snapper zramctl ausearch journalctl last ss"
BASE_DEPS[semanal]="paccache aide aa-status pacman ausearch usbguard stat awk systemctl"
BASE_DEPS[mensal]="btrfs sbctl cryptsetup auditctl getcap find aide mokutil"
BASE_DEPS[demanda]="ss lsmod journalctl aa-status mokutil"

build_deps_list() {
  local deps="${BASE_DEPS[$MODO]:-}"

  # AUR helper só se disponível
  [[ -n "$AUR_HELPER" ]] && deps+=" $AUR_HELPER"

  # Deps condicionais por formato detectado
  case $MODO in
    semanal|mensal)
      $HAS_FLATPAK && deps+=" flatpak"
      $HAS_SNAP    && deps+=" snap"
      ;;
  esac

  echo "$deps"
}

install_deps() {
  local deps_str
  deps_str=$(build_deps_list)
  local missing_cmds=() missing_pkgs=()

  for cmd in $deps_str; do
    command -v "$cmd" &>/dev/null && continue
    missing_cmds+=("$cmd")
    missing_pkgs+=("${CMD_PKG_MAP[$cmd]:-$cmd}")
  done

  [[ ${#missing_cmds[@]} -eq 0 ]] && { ok "Dependências disponíveis"; return 0; }

  warn "Ferramentas opcionais ausentes: ${missing_cmds[*]}"
  if ! $AUTO_DEPS; then
    info "Recursos sem ferramenta correspondente serão ignorados; use --auto-deps para solicitar instalação."
    return 0
  fi
  [[ -z "$PKG_INSTALL" ]] && { warn "Nenhum gerenciador disponível para instalar dependências"; return 0; }

  local do_install=false
  if $AUTO_DEPS; then
    do_install=true
  else
    printf '%b\n' "${C_YELLOW}  Instalar agora? [S/n]${C_RESET}"
    read -r resp
    [[ "${resp:-S}" =~ ^[sS]$ ]] && do_install=true
  fi

  if $do_install; then
    if $DRY_RUN; then
      printf '%b\n' "${C_MAGENTA}  [DRY-RUN]${C_RESET} $PKG_INSTALL ${missing_pkgs[*]}"
      ((SKIP++))
    else
      if $PKG_INSTALL "${missing_pkgs[@]}"; then
        ok "Dependências instaladas"
      else
        err "Falha ao instalar dependências"
        exit 1
      fi
    fi
  else
    err "Abortando — dependências necessárias não instaladas"
    exit 1
  fi
}

# ══════════════════════════════════════════════════════════
#  INSTALAÇÃO FACILITADA
# ══════════════════════════════════════════════════════════
cmd_install() {
  local target="/usr/local/sbin/rotina"
  local svc_file="/etc/systemd/system/rotina-diaria.service"
  local tmr_file="/etc/systemd/system/rotina-diaria.timer"

  printf '%b\n' "${C_CYAN}Instalando rotina.sh...${C_RESET}\n"

  # Copia e permissões
  install -o root -g root -m 750 "$SCRIPT_PATH" "$target"
  printf '%b\n' "${C_GREEN}  ✔${C_RESET} Script copiado para $target"

  # Registra hash para o novo caminho
  sha256sum "$target" > "$HASH_FILE"
  printf '%b\n' "${C_GREEN}  ✔${C_RESET} Hash registrado em $HASH_FILE"

  mkdir -p "$LOG_DIR"
  chmod 750 "$LOG_DIR"
  printf '%b\n' "${C_GREEN}  ✔${C_RESET} Diretório de logs: $LOG_DIR"

  # Timer systemd opcional
  printf '%b\n' "\n${C_YELLOW}Criar timer systemd para rotina diária? [s/N]${C_RESET}"
  read -r resp
  if [[ "$resp" =~ ^[sS]$ ]]; then
    cat > "$svc_file" <<EOF
[Unit]
Description=Rotina diária de manutenção e segurança
After=network.target

[Service]
Type=oneshot
ExecStart=$target diaria
StandardOutput=journal
StandardError=journal
EOF

    cat > "$tmr_file" <<EOF
[Unit]
Description=Timer — rotina diária

[Timer]
OnCalendar=daily
RandomizedDelaySec=10min
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now rotina-diaria.timer \
      && printf '%b\n' "${C_GREEN}  ✔${C_RESET} Timer habilitado (rotina-diaria.timer)" \
      || printf '%b\n' "${C_RED}  ✖${C_RESET} Falha ao habilitar timer"
  fi

  printf '%b\n' "\n${C_GREEN}Instalação concluída.${C_RESET}"
  printf '%b\n' "  Uso: ${C_CYAN}sudo rotina [diaria|semanal|mensal|demanda]${C_RESET}"
  printf '%b\n' "  Após editar: ${C_CYAN}sudo rotina --update-hash${C_RESET}\n"
  exit 0
}

# ── Detecção LUKS ─────────────────────────────────────────
detect_luks() {
  lsblk -rno NAME,TYPE | awk '$2=="part"{print $1}' | while read -r dev; do
    cryptsetup isLuks "/dev/$dev" 2>/dev/null && echo "/dev/$dev" && return
  done
}

# ══════════════════════════════════════════════════════════
#  VERIFICAÇÃO DE BINÁRIOS CRÍTICOS
#  Duas camadas: pacman -Qkk (checksum + metadados do banco)
#  + baseline SHA256 próprio (detecta mudanças entre updates).
# ══════════════════════════════════════════════════════════
check_binaries() {
  section "Verificação de binários críticos"

  local critical=(
    /usr/bin/sudo
    /usr/bin/su
    /usr/bin/passwd
    /usr/bin/newgrp
    /usr/bin/ssh
    /usr/bin/login
    /usr/lib/polkit-1/polkitd
    /usr/lib/polkit-1/polkit-agent-helper-1
  )

  # ── Camada 1: pacman -Qkk ─────────────────────────────
  # -Qkk verifica SHA256 + metadados de todos os arquivos do pacote
  info "Checando integridade via pacman -Qkk..."
  local seen_pkgs=()
  for bin in "${critical[@]}"; do
    [[ -f "$bin" ]] || continue

    local pkg
    pkg=$(pacman -Qo "$bin" 2>/dev/null | awk '{print $(NF-1)}')
    if [[ -z "$pkg" ]]; then
      warn "$bin sem pacote dono (não gerenciado pelo pacman)"
      continue
    fi

    # Evita verificar o mesmo pacote duas vezes
    if [[ " ${seen_pkgs[*]} " == *" $pkg "* ]]; then continue; fi
    seen_pkgs+=("$pkg")

    local issues
    issues=$(pacman -Qkk "$pkg" 2>&1 | grep -v "^$pkg: 0 altered files")
    if [[ -z "$issues" ]]; then
      ok "$bin ← $pkg (pacman OK)"
    else
      err "$bin ← $pkg — discrepância detectada:"
      while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$issues"
    fi
  done

  # ── Camada 2: baseline SHA256 próprio ─────────────────
  # Detecta substituições mesmo que o pacman não saiba
  info "Checando contra baseline SHA256..."
  local existing_bins=()
  for bin in "${critical[@]}"; do
    [[ -f "$bin" ]] && existing_bins+=("$bin")
  done

  if [[ ! -f "$BIN_BASELINE" ]]; then
    warn "Sem baseline SHA256 de binários críticos"
    if $DRY_RUN; then
      info "[DRY-RUN] Baseline não será criado."
    else
      info "Criando baseline inicial. Revise a integridade dos pacotes antes de confiar nele."
      sha256sum "${existing_bins[@]}" 2>/dev/null > "$BIN_BASELINE"
      info "Baseline salvo em $BIN_BASELINE"
    fi
  else
    local failed_bins
    failed_bins=$(sha256sum --check "$BIN_BASELINE" 2>/dev/null | grep ": FAILED")
    if [[ -z "$failed_bins" ]]; then
      ok "Hashes batem com baseline ($BIN_BASELINE)"
    else
      err "Binários alterados desde o último baseline:"
      while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$failed_bins"
      warn "Se foi uma atualização legítima: remova $BIN_BASELINE para recriar"
    fi
  fi
}

# ══════════════════════════════════════════════════════════
#  SECURE BOOT + SHIM
#  Extraído como função para ser chamado em mensal e demanda.
#  Detecta automaticamente se shim está em uso ou não.
# ══════════════════════════════════════════════════════════
check_secureboot() {
  section "Secure Boot"

  if ! command -v sbctl &>/dev/null; then
    warn "sbctl não disponível — Secure Boot não verificado"
    return
  fi

  check "sbctl status" sbctl status

  local unsigned
  unsigned=$(sbctl verify 2>&1 | grep "not signed")
  if [[ -z "$unsigned" ]]; then
    ok "Todos os binários EFI assinados"
  else
    warn "Binários EFI não assinados:"
    while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$unsigned"
  fi

  # ── Shim ──────────────────────────────────────────────
  local esp
  esp=$(bootctl -p 2>/dev/null || echo "/boot")
  local shim_files
  shim_files=$(find "$esp" -iname "shim*.efi" 2>/dev/null)

  if [[ -n "$shim_files" ]]; then
    info "Shim detectado:"
    while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$shim_files"

    if command -v mokutil &>/dev/null; then
      printf '%b\n' "\n${C_BLUE}  MOK — chaves matriculadas:${C_RESET}"
      mokutil --list-enrolled 2>/dev/null \
        || warn "Nenhuma chave MOK matriculada"

      printf '%b\n' "\n${C_BLUE}  MOK — pendências de enroll:${C_RESET}"
      local mok_new
      mok_new=$(mokutil --list-new 2>/dev/null)
      if [[ -n "$mok_new" ]]; then
        warn "MOK com enroll pendente no próximo boot!"
        while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$mok_new"
      else
        ok "Sem pendências MOK"
      fi

      printf '%b\n' "\n${C_BLUE}  MOK — estado de deleção pendente:${C_RESET}"
      local mok_del
      mok_del=$(mokutil --list-delete 2>/dev/null)
      if [[ -n "$mok_del" ]]; then
        warn "Deleção MOK pendente:"
        while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$mok_del"
      else
        ok "Sem deleções MOK pendentes"
      fi
    fi

    # Assinatura do shim (requer pesign)
    if command -v pesign &>/dev/null; then
      printf '%b\n' "\n${C_BLUE}  Assinatura do shim:${C_RESET}"
      while IFS= read -r shim; do
        info "$shim"
        pesign --show-signature --in="$shim" 2>/dev/null \
          | grep -iE "subject|issuer|not (before|after)" \
          | sed 's/^/    /'
      done <<< "$shim_files"
    else
      warn "pesign não disponível — assinatura do shim não verificada"
    fi

  else
    ok "Shim não utilizado — cadeia de boot direta (sbctl)"
  fi

  # TPM2
  printf '%b\n' "\n${C_BLUE}  TPM2 — chave pública:${C_RESET}"
  systemd-cryptenroll --tpm2-device=auto --print-pubkey=tpm2 2>/dev/null \
    || warn "TPM2 não configurado (ou systemd-cryptenroll indisponível)"
}

# ══════════════════════════════════════════════════════════
#  ROTINAS
# ══════════════════════════════════════════════════════════


# ══════════════════════════════════════════════════════════
#  AUDITORIA DA SESSÃO HYPRLAND / NOCTALIA
#  Executada pelo root para leitura; serviços do usuário são
#  consultados no contexto do usuário original do sudo.
# ══════════════════════════════════════════════════════════
rotina_sessao() {
  section "Sessão gráfica (Hyprland / Noctalia)"

  local session_user="${SUDO_USER:-}"
  if [[ -z "$session_user" || "$session_user" == "root" ]]; then
    warn "Usuário original não identificado. Execute com sudo a partir da sessão gráfica."
    return 0
  fi

  local passwd_entry user_home user_uid
  passwd_entry=$(getent passwd "$session_user") || {
    warn "Não foi possível resolver o usuário $session_user"
    return 0
  }
  user_home=$(cut -d: -f6 <<< "$passwd_entry")
  user_uid=$(id -u "$session_user")
  local hypr_dir="$user_home/.config/hypr"

  info "Usuário: $session_user (UID $user_uid)"
  info "Configuração Hyprland: $hypr_dir"

  if [[ ! -d "$hypr_dir" ]]; then
    warn "Diretório de configuração Hyprland não encontrado"
    return 0
  fi

  printf '%b\n' "\n${C_BLUE}Arquivos de configuração e permissões:${C_RESET}"
  local config_files=()
  while IFS= read -r -d '' file; do
    config_files+=("$file")
  done < <(find "$hypr_dir" "$user_home/.config/noctalia" \( -type f -o -type l \) \( -name '*.lua' -o -name '*.conf' -o -name '*.sh' -o -name '*.qml' -o -name '*.json' -o -name '*.toml' -o -name '*.js' \) -print0 2>/dev/null)

  if [[ ${#config_files[@]} -eq 0 ]]; then
    warn "Nenhum arquivo Lua, conf ou shell encontrado"
  else
    for file in "${config_files[@]}"; do
      local mode owner
      mode=$(stat -c '%a' "$file" 2>/dev/null || echo "???")
      owner=$(stat -c '%U:%G' "$file" 2>/dev/null || echo "desconhecido")
      if [[ -L "$file" ]]; then
        warn "Link simbólico em configuração: $file"
      elif [[ "$mode" =~ ([2367][0-7]|[0-7][2367])$ ]]; then
        warn "Arquivo gravável por grupo/outros: $file (modo $mode)"
      else
        info "$file ($owner, modo $mode)"
      fi
    done
  fi

  printf '%b\n' "\n${C_BLUE}Autostart declarado:${C_RESET}"
  if grep -RniE 'hl\.exec_cmd|exec-once|noctalia|quickshell|rtorrent-start|wayneko' \
      "$hypr_dir" "$user_home/.config/noctalia" --include='*.lua' --include='*.conf' --include='*.qml' --include='*.json' 2>/dev/null; then
    :
  else
    warn "Nenhuma entrada de autostart conhecida encontrada"
  fi

  printf '%b\n' "\n${C_BLUE}Processos da sessão:${C_RESET}"
  local processes
  processes=$(pgrep -a -u "$user_uid" -f 'Hyprland|noctalia|quickshell|(^|/)qs([[:space:]]|$)|rtorrent|wayneko' 2>/dev/null || true)
  if [[ -n "$processes" ]]; then
    printf '%s\n' "$processes"
  else
    warn "Nenhum processo esperado encontrado (a sessão pode não estar ativa)"
  fi

  printf '%b\n' "\n${C_BLUE}Serviços systemd do usuário:${C_RESET}"
  if [[ -S "/run/user/$user_uid/bus" ]]; then
    local user_failed
    user_failed=$(runuser -u "$session_user" -- env \
      XDG_RUNTIME_DIR="/run/user/$user_uid" \
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$user_uid/bus" \
      systemctl --user --failed --no-legend 2>/dev/null || true)
    if [[ -n "$user_failed" ]]; then
      warn "Serviços do usuário com falha:"
      printf '%s\n' "$user_failed"
    else
      ok "Nenhum serviço do usuário em estado failed"
    fi
    runuser -u "$session_user" -- env \
      XDG_RUNTIME_DIR="/run/user/$user_uid" \
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$user_uid/bus" \
      systemctl --user list-units --type=service --state=running --no-legend 2>/dev/null \
      | sed 's/^/    /'
  else
    warn "Barramento D-Bus do usuário não está disponível"
  fi
}

rotina_diaria() {
  header "ROTINA DIÁRIA"
  section "Sistema"

  # Atualizações são opt-in: auditoria diária não deve alterar o sistema.
  if $UPDATE_SYSTEM; then
    if [[ -n "$PKG_UPDATE" ]]; then
      printf '%b\n' "\n${C_BLUE}Atualização (${AUR_HELPER:-pacman}):${C_RESET}"
      if $DRY_RUN; then
        printf '%b\n' "${C_MAGENTA}  [DRY-RUN]${C_RESET} atualização de pacotes"
        ((SKIP++))
      else
        if [[ -n "$AUR_HELPER" ]]; then
          "$AUR_HELPER" -Syu
        else
          pacman -Syu
        fi
      fi
    fi
    $HAS_FLATPAK && destrut "Flatpak update" flatpak update
    $HAS_SNAP && destrut "Snap refresh" snap refresh
  else
    info "Atualizações automáticas omitidas. Use --update-system para autorizá-las nesta execução."
  fi

  printf '%b\n' "\n${C_BLUE}Serviços com falha:${C_RESET}"
  local failed
  failed=$(systemctl --failed --no-legend 2>/dev/null)
  if [[ -z "$failed" ]]; then
    ok "Nenhum serviço com falha"
  else
    warn "Serviços com falha:"
    echo "$failed"
  fi

  printf '%b\n' "\n${C_BLUE}Últimos snapshots (snapper):${C_RESET}"
  if command -v snapper &>/dev/null; then
    snapper -c root list | tail -3
  else
    warn "snapper não disponível"
  fi

  printf '%b\n' "\n${C_BLUE}ZRAM:${C_RESET}"
  zramctl

  section "Segurança"

  printf '%b\n' "\n${C_BLUE}Falhas de autenticação hoje:${C_RESET}"
  local auth_fail
  auth_fail=$(ausearch -m USER_AUTH,USER_LOGIN -sv no -ts today 2>/dev/null)
  if [[ -z "$auth_fail" ]]; then
    ok "Sem falhas de autenticação"
  else
    warn "Falhas detectadas:"
    echo "$auth_fail"
  fi

  printf '%b\n' "\n${C_BLUE}AppArmor DENIED hoje:${C_RESET}"
  local aa_denied
  aa_denied=$(journalctl -b --since today 2>/dev/null | grep 'apparmor="DENIED"')
  if [[ -z "$aa_denied" ]]; then
    ok "Nenhum DENIED"
  else
    warn "AppArmor DENIED:"
    echo "$aa_denied"
  fi

  printf '%b\n' "\n${C_BLUE}Últimos logins:${C_RESET}"
  last -n 20

  printf '%b\n' "\n${C_BLUE}Tentativas falhas de login:${C_RESET}"
  lastb -n 20 2>/dev/null || warn "lastb indisponível"

  printf '%b\n' "\n${C_BLUE}Portas abertas:${C_RESET}"
  ss -tulnp

  rotina_sessao

  printf '%b\n' "\n${C_BLUE}USBGuard hoje:${C_RESET}"
  if command -v usbguard &>/dev/null; then
    local usb_events
    usb_events=$(journalctl -u usbguard --since today 2>/dev/null \
      | grep -i "block\|reject\|DENY")
    if [[ -z "$usb_events" ]]; then
      ok "Sem eventos USBGuard"
    else
      warn "Eventos USBGuard:"
      echo "$usb_events"
    fi
  else
    warn "USBGuard não instalado"
  fi
}

# ─────────────────────────────────────────────────────────

# ─────────────────────────────────────────────────────────
# O aidecheck.timer é a única agenda responsável por executar
# aide --check. A rotina apenas verifica a configuração e o
# histórico, evitando auditorias duplicadas.
check_aide_scheduler() {
  section "AIDE — agendamento e estado"

  if ! command -v aide &>/dev/null; then
    warn "AIDE não instalado"
    return 0
  fi

  if [[ -s /var/lib/aide/aide.db.gz ]]; then
    ok "Base de referência encontrada: /var/lib/aide/aide.db.gz"
  else
    err "Base de referência ausente: /var/lib/aide/aide.db.gz"
    return 0
  fi

  if ! systemctl cat aidecheck.timer >/dev/null 2>&1; then
    warn "aidecheck.timer não encontrado"
    return 0
  fi

  if systemctl is-enabled --quiet aidecheck.timer && systemctl is-active --quiet aidecheck.timer; then
    ok "aidecheck.timer habilitado e ativo"
  else
    warn "aidecheck.timer não está habilitado e ativo"
  fi

  local timer_info
  timer_info=$(systemctl list-timers --all aidecheck.timer --no-legend 2>/dev/null)
  [[ -n "$timer_info" ]] && info "Agendamento: $timer_info"

  local recent_runs
  recent_runs=$(journalctl -u aidecheck.service --since "7 days ago" -n 20 --no-pager 2>/dev/null)
  if [[ -n "$recent_runs" ]]; then
    info "Registro recente do serviço AIDE:"
    printf '%s\n' "$recent_runs" | sed 's/^/    /'
  else
    warn "Nenhuma execução do aidecheck.service registrada nos últimos 7 dias"
  fi

  info "A verificação é executada pelo systemd; a rotina não chama aide --check nem atualiza a base."
}

# ─────────────────────────────────────────────────────────
rotina_semanal() {
  header "ROTINA SEMANAL"
  section "Sistema"

  printf '%b\n' "\n${C_BLUE}Snapshot pré-manutenção:${C_RESET}"
  if command -v snapper &>/dev/null; then
    destrut "Snapshot" snapper -c root create \
      --description "pre-manutencao-$(date +%F)"
  else
    warn "snapper não disponível — snapshot pulado"
  fi

  # ── Limpeza por formato ────────────────────────────────
  if [[ -n "$PKG_CLEAN" ]]; then
    printf '%b\n' "\n${C_BLUE}Limpeza cache (${AUR_HELPER:-pacman}):${C_RESET}"
    read -r -a pkg_clean_cmd <<< "$PKG_CLEAN"
    destrut "Cache ${AUR_HELPER:-pacman}" "${pkg_clean_cmd[@]}"
  fi

  if command -v paccache &>/dev/null; then
    printf '%b\n' "\n${C_BLUE}Cache de pacotes (manter 2):${C_RESET}"
    destrut "paccache" paccache -rk2
  fi

  if $HAS_FLATPAK; then
    printf '%b\n' "\n${C_BLUE}Flatpak — remover não utilizados:${C_RESET}"
    destrut "Flatpak cleanup" flatpak uninstall --unused -y

    printf '%b\n' "\n${C_BLUE}Flatpak — overrides de permissão:${C_RESET}"
    flatpak override --show 2>/dev/null || ok "Sem overrides"
  fi

  if $HAS_SNAP; then
    printf '%b\n' "\n${C_BLUE}Snap — remover revisões antigas (disabled):${C_RESET}"
    if $DRY_RUN; then
      printf '%b\n' "${C_MAGENTA}  [DRY-RUN]${C_RESET} snap remove <name> --revision=<rev>  (todas disabled)"
      ((SKIP++))
    else
      snap list --all 2>/dev/null \
        | awk 'NR>1 && /disabled/ {print $1, $3}' \
        | while read -r snapname revision; do
            snap remove "$snapname" --revision="$revision" \
              && printf '%b\n' "${C_GREEN}  ✔${C_RESET} Removida revisão $revision de $snapname" \
              || printf '%b\n' "${C_RED}  ✖${C_RESET} Falha ao remover $snapname rev $revision"
          done
      ok "Revisões antigas de snaps removidas"
    fi

    printf '%b\n' "\n${C_BLUE}Snap — confinamento:${C_RESET}"
    local classic_snaps
    classic_snaps=$(snap list 2>/dev/null \
      | awk 'NR>1' \
      | while read -r name _rest; do
          local conf
          conf=$(snap info "$name" 2>/dev/null | awk '/^confinement:/{print $2}')
          [[ "$conf" != "strict" ]] && echo "$name ($conf)"
        done)
    if [[ -z "$classic_snaps" ]]; then
      ok "Todos os snaps com confinamento strict"
    else
      warn "Snaps sem confinamento strict:"
      while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$classic_snaps"
    fi
  fi

  printf '%b\n' "\n${C_BLUE}Órfãos:${C_RESET}"
  if [[ -n "$PKG_ORPHANS" ]]; then
    local orfaos
    orfaos=$(eval "$PKG_ORPHANS" 2>/dev/null)
    if [[ -n "$orfaos" ]]; then
      echo "$orfaos"
      if $DRY_RUN; then
        printf '%b\n' "${C_MAGENTA}  [DRY-RUN]${C_RESET} $PKG_REMOVE <orphans>"
        ((SKIP++))
      else
        read -r -a pkg_remove_cmd <<< "$PKG_REMOVE"
        xargs "${pkg_remove_cmd[@]}" <<< "$orfaos"
        local rc=$?
        if [[ $rc -eq 0 ]]; then
          ok "Órfãos removidos"
        else
          err "Remoção falhou (rc=$rc)"
        fi
      fi
    else
      ok "Sem órfãos"
    fi
  fi

  section "Segurança"

  check_binaries

  check_aide_scheduler

  printf '%b\n' "\n${C_BLUE}AppArmor — perfis em complain:${C_RESET}"
  local complain
  complain=$(aa-status 2>/dev/null | grep complain)
  if [[ -z "$complain" ]]; then
    ok "Nenhum perfil em complain"
  else
    warn "Perfis em complain:"
    echo "$complain"
  fi

  printf '%b\n' "\n${C_BLUE}Arquivos com erros (pacman -Qk):${C_RESET}"
  local qk_erros
  qk_erros=$(pacman -Qk 2>&1 | grep -v "0 missing files")
  if [[ -z "$qk_erros" ]]; then
    ok "Todos os arquivos íntegros"
  else
    warn "Erros encontrados:"
    echo "$qk_erros"
  fi

  printf '%b\n' "\n${C_BLUE}Audit — acessos na semana:${C_RESET}"
  ausearch -k access -ts week 2>/dev/null || ok "Sem eventos registrados"

  if command -v usbguard &>/dev/null; then
    check "USBGuard rules" usbguard list-rules
  fi

  check "stat críticos" stat /etc/passwd /etc/shadow /etc/sudoers

  printf '%b\n' "\n${C_BLUE}Regras Polkit:${C_RESET}"
  ls -la /etc/polkit-1/rules.d/

  printf '%b\n' "\n${C_BLUE}Usuários (UID >= 1000):${C_RESET}"
  awk -F: '$3 >= 1000 {print $1, $3}' /etc/passwd

  printf '%b\n' "\n${C_BLUE}Usuários com UID 0:${C_RESET}"
  local uid0
  uid0=$(awk -F: '$3 == 0 {print $1}' /etc/passwd)
  echo "$uid0"
  if [[ $(echo "$uid0" | wc -l) -gt 1 ]]; then
    warn "Mais de um UID 0 detectado!"
  else
    ok "UID 0 OK (apenas root)"
  fi

  printf '%b\n' "\n${C_BLUE}Cron jobs:${C_RESET}"
  ls -la /etc/cron* /var/spool/cron/ 2>/dev/null || ok "Sem cron jobs"

  printf '%b\n' "\n${C_BLUE}Timers systemd:${C_RESET}"
  systemctl list-timers --all
}

# ─────────────────────────────────────────────────────────

rotina_mensal() {
  header "ROTINA MENSAL"

  local LUKS_DEV
  LUKS_DEV=$(detect_luks)

  section "Sistema"

  printf '%b\n' "\n${C_BLUE}Uso do Btrfs:${C_RESET}"
  check "Btrfs usage" btrfs filesystem usage /

  printf '%b\n' "\n${C_BLUE}Subvolumes:${C_RESET}"
  btrfs subvolume list /

  printf '%b\n' "\n${C_BLUE}Balance Btrfs (data > 85%%):${C_RESET}"
  destrut "Btrfs balance" timeout "$TIMEOUT_LENTO" btrfs balance start -dusage=85 /

  check_secureboot

  section "Segurança"

  if [[ -n "$LUKS_DEV" ]]; then
    check "LUKS dump" cryptsetup luksDump "$LUKS_DEV"

    info "Backup de header LUKS não será criado automaticamente: o arquivo é sensível e deve ser armazenado em mídia protegida, fora do diretório de logs."
  info "Dispositivo detectado: $LUKS_DEV"
  else
    warn "Dispositivo LUKS não detectado automaticamente"
  fi

  check "auditctl" auditctl -l

  printf '%b\n' "\n${C_BLUE}Capabilities atribuídas:${C_RESET}"
  getcap -r / 2>/dev/null | grep -v "^/proc" || ok "Nenhuma capability extra"

  printf '%b\n' "\n${C_BLUE}SUID/SGID — comparando com baseline:${C_RESET}"
  local suid_atual
  suid_atual="/tmp/suid-$(date +%F).txt"
  if $DRY_RUN; then
    info "[DRY-RUN] A coleta SUID/SGID será feita sem atualizar o baseline persistente."
  fi
  timeout "$TIMEOUT_MEDIO" find / -perm /6000 -type f 2>/dev/null | sort > "$suid_atual"
  if [[ -f "$SUID_ANTERIOR" ]]; then
    local diff_out
    diff_out=$(diff "$SUID_ANTERIOR" "$suid_atual")
    if [[ -z "$diff_out" ]]; then
      ok "Sem mudanças em SUID/SGID"
    else
      warn "Mudanças detectadas:"
      echo "$diff_out"
    fi
  else
    warn "Sem baseline anterior — criado agora para próximo mês"
  fi
  if $DRY_RUN; then
    info "[DRY-RUN] Baseline SUID/SGID não será alterado."
  else
    cp "$suid_atual" "$SUID_ANTERIOR"
  fi

  # Renovar baseline de binários críticos (após mês limpo)
  printf '%b\n' "\n${C_BLUE}Atualizar baseline de binários críticos? [s/N]${C_RESET}"
  read -r resp
  if [[ "$resp" =~ ^[sS]$ ]] && ! $DRY_RUN; then
    local critical=(
      /usr/bin/sudo /usr/bin/su /usr/bin/passwd /usr/bin/newgrp
      /usr/bin/ssh /usr/bin/login
      /usr/lib/polkit-1/polkitd
      /usr/lib/polkit-1/polkit-agent-helper-1
    )
    local existing=()
    for b in "${critical[@]}"; do [[ -f "$b" ]] && existing+=("$b"); done
    sha256sum "${existing[@]}" 2>/dev/null > "$BIN_BASELINE"
    ok "Baseline atualizado: $BIN_BASELINE"
  fi


}

# ─────────────────────────────────────────────────────────

rotina_demanda() {
  header "SOB DEMANDA / INVESTIGAÇÃO"
  section "Sistema"

  printf '%b\n' "\n${C_BLUE}Conexões ativas:${C_RESET}"
  ss -tupan

  printf '%b\n' "\n${C_BLUE}Módulos do kernel:${C_RESET}"
  lsmod | sort

  printf '%b\n' "\n${C_BLUE}Forgejo — logs de hoje:${C_RESET}"
  journalctl -u forgejo --since today 2>/dev/null \
    || warn "Forgejo não encontrado como serviço systemd"

  # Status de cada formato de pacote detectado
  section "Inventário de formatos"

  if [[ -n "$AUR_HELPER" ]]; then
    info "AUR helper: $AUR_HELPER"
    if $AUR_HELPER -Qu 2>/dev/null | head -20; then
      info "Pacotes com atualização disponível (acima)"
    else
      ok "Sem atualizações pendentes"
    fi
  fi

  if $HAS_FLATPAK; then
    printf '%b\n' "\n${C_BLUE}Flatpak — instalados:${C_RESET}"
    flatpak list --columns=application,version,installation
  fi

  if $HAS_SNAP; then
    printf '%b\n' "\n${C_BLUE}Snap — instalados:${C_RESET}"
    snap list
  fi

  section "Segurança"

  aa-status --pretty-json 2>/dev/null || aa-status

  pkaction --verbose 2>/dev/null | grep -A5 "implicitany.*yes"

  check_secureboot

  printf '%b\n' ""
  warn "Para análise de PID:     ausearch -p <PID>"
  warn "Para logs de auditoria:  lnav /var/log/audit/audit.log"
  warn "Para monitoramento:      btop"
}

# ══════════════════════════════════════════════════════════
#  RESUMO
# ══════════════════════════════════════════════════════════
resumo() {
  printf '%b\n' "\n${C_CYAN}═══════════════════════════════${C_RESET}"
  printf '%b\n' "${C_GREEN}  RESUMO${C_RESET}"
  printf '%b\n' "${C_CYAN}═══════════════════════════════${C_RESET}"
  printf '%b\n' "  ${C_GREEN}✔ Passou:   $PASS${C_RESET}"
  [[ $FAIL -gt 0 ]] \
    && printf '%b\n' "  ${C_RED}✖ Falhou:   $FAIL${C_RESET}" \
    || printf '%b\n' "  ${C_GREEN}✖ Falhou:   $FAIL${C_RESET}"
  [[ $WARN -gt 0 ]] \
    && printf '%b\n' "  ${C_YELLOW}⚠ Avisos:   $WARN${C_RESET}" \
    || printf '%b\n' "  ${C_GREEN}⚠ Avisos:   $WARN${C_RESET}"
  $DRY_RUN && printf '%b\n' "  ${C_MAGENTA}⊘ Pulados:  $SKIP${C_RESET}"
  [[ -n "${LOGFILE:-}" ]] && printf '%b\n' "  ${C_GREY}Log:        $LOGFILE${C_RESET}"
  printf '%b\n' "${C_CYAN}═══════════════════════════════${C_RESET}\n"
  [[ $FAIL -eq 0 ]]
}

# ── Ajuda ─────────────────────────────────────────────────
uso() {
  printf '%b\n' "\n${C_CYAN}Uso:${C_RESET} sudo rotina [modo] [opções]\n"
  printf '%b\n' "  ${C_GREEN}Modos:${C_RESET}"
  printf '%b\n' "    diaria   — atualização + verificações rápidas"
  printf '%b\n' "    semanal  — diaria + limpeza + integridade + auditoria"
  printf '%b\n' "    mensal   — semanal + Btrfs + LUKS + SUID/SGID + capabilities"
  printf '%b\n' "    demanda  — investigação e ferramentas manuais\n"
  printf '%b\n' "  ${C_GREEN}Opções:${C_RESET}"
  printf '%b\n' "    --dry-run      mostra o que seria feito sem executar destrutivos"
  printf '%b\n' "    --auto-deps    instala ferramentas ausentes sem perguntar"
  printf '%b\n' "    --update-system autoriza atualizações nesta execução"
  printf '%b\n' "    --update-hash  atualiza hash após editar o script"
  printf '%b\n' "    --install      instala em /usr/local/sbin/rotina + timer opcional\n"
  printf '%b\n' "  ${C_GREEN}Formatos detectados:${C_RESET}"
  $HAS_PARU    && printf '%b\n' "    ${C_GREEN}✔${C_RESET} paru"    || printf '%b\n' "    ${C_GREY}–${C_RESET} paru"
  $HAS_YAY     && printf '%b\n' "    ${C_GREEN}✔${C_RESET} yay"     || printf '%b\n' "    ${C_GREY}–${C_RESET} yay"
  $HAS_PACMAN  && printf '%b\n' "    ${C_GREEN}✔${C_RESET} pacman"  || printf '%b\n' "    ${C_GREY}–${C_RESET} pacman"
  $HAS_FLATPAK && printf '%b\n' "    ${C_GREEN}✔${C_RESET} flatpak" || printf '%b\n' "    ${C_GREY}–${C_RESET} flatpak"
  $HAS_SNAP    && printf '%b\n' "    ${C_GREEN}✔${C_RESET} snap"    || printf '%b\n' "    ${C_GREY}–${C_RESET} snap"
  [[ -n "$AUR_HELPER" ]] \
    && printf '%b\n' "    ${C_GREY}AUR helper ativo: $AUR_HELPER${C_RESET}"
  printf '%b\n' ""
}

# ══════════════════════════════════════════════════════════
#  ENTRY POINT
# ══════════════════════════════════════════════════════════
[[ "$UPDATE_HASH" == true ]] && cmd_update_hash
[[ "$DO_INSTALL"  == true ]] && cmd_install

if [[ "$MODO" != "help" ]]; then
  check_integrity
  install_deps
  $DRY_RUN && warn "Modo DRY-RUN ativo — destrutivos não serão executados\n"
fi

case $MODO in
  diaria)  rotina_diaria;                                resumo ;;
  semanal) rotina_diaria; rotina_semanal;                resumo ;;
  mensal)  rotina_diaria; rotina_semanal; rotina_mensal; resumo ;;
  demanda) rotina_demanda;                               resumo ;;
  *)       uso ;;
esac
