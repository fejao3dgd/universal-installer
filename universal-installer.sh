#!/usr/bin/env bash
# =============================================================================
# UNIVERSAL INSTALLER - Universal Linux Software Manager
# Arquivo unico (single file). Versao 1.0.0
#
# Gerenciador universal de instalacao e download de softwares para Linux,
# escrito em Bash. Detecta a distribuicao, usa o gerenciador nativo (APT,
# Pacman, DNF/YUM, Zypper, apk, xbps, emerge) e tambem sabe lidar com DEB, RPM,
# AppImage, Flatpak, Snap e arquivos compactados.
#
# Requisitos : Bash >= 4.4, coreutils, awk, sed, grep.
# Opcionais  : curl ou wget (downloads), flatpak, snap, tar, unzip, dpkg, rpm.
#
# Uso rapido:
#   bash universal-installer.sh              # menu interativo
#   bash universal-installer.sh --help       # opcoes e comandos
#   bash universal-installer.sh --selftest   # testes automatizados (com mocks)
#
# Seguranca (resumo): sem eval, nada baixado e executado diretamente, comandos
# montados em arrays, URLs validadas (https), sudo so quando necessario,
# scripts de terceiros so rodam apos inspecao e autorizacao explicita.
# =============================================================================

if [ -z "${BASH_VERSION:-}" ]; then
  echo "Este programa requer Bash 4.4 ou superior. Execute: bash $0" >&2
  exit 1
fi
if [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
  echo "Bash ${BASH_VERSION} e muito antigo. E necessario Bash 4.4 ou superior." >&2
  exit 1
fi

set -uo pipefail
: "${HOME:?A variavel HOME nao esta definida}"

# shellcheck disable=SC2059  # formatos dinamicos sao intencionais (i18n)

# =============================================================================
# 1. CONSTANTES E CONFIGURACAO
# =============================================================================
readonly UI_NAME="Universal Installer"
readonly UI_VERSION="1.0.0"
UI_SELF="${BASH_SOURCE[0]:-$0}"
UI_HOME="${UI_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/universal-installer}"
UI_DOWNLOADS="${UI_DOWNLOADS:-$UI_HOME/downloads}"
UI_LOG_FILE="$UI_HOME/logs/universal-installer.log"
UI_HISTORY="$UI_HOME/history.tsv"
UI_CONFIG="${UI_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/universal-installer/config}"
UI_APPIMAGE_DIR="${UI_APPIMAGE_DIR:-$HOME/Applications}"
UI_BIN_USER="${UI_BIN_USER:-$HOME/.local/bin}"
UI_BIN_SYSTEM="${UI_BIN_SYSTEM:-/usr/local/bin}"
UI_LANG="${UI_LANG:-pt_BR}"
UI_ASSUME_YES=0
UI_DRY_RUN=0
UI_COLOR=auto
UI_ALLOW_HTTP=0
UI_ASCII=0
UI_PREFER="native,flatpak,snap,script"
UI_UPDATE_URL="${UI_UPDATE_URL:-}"
UI_EUID="${UI_EUID:-$EUID}"
UI_HIDE_CMDS="${UI_HIDE_CMDS:-}" # usado nos testes para simular comandos ausentes

# Estado do sistema real e efetivo (apos selecao manual)
REAL_ID="" REAL_LIKE="" REAL_VER="" REAL_NAME="" REAL_FAMILY="" REAL_PM=""
OS_ID="" OS_NAME="" OS_FAMILY="" PM="" ARCH=""
MANUAL_SELECTION=0

# =============================================================================
# 2. NUCLEO: cores, mensagens, i18n, utilidades
# =============================================================================
C_RST='' C_RED='' C_GRN='' C_YEL='' C_BLU='' C_CYN='' C_BLD='' C_DIM=''

have() {
  [[ " $UI_HIDE_CMDS " == *" $1 "* ]] && return 1
  command -v "$1" >/dev/null 2>&1
}

setup_colors() {
  if [[ $UI_COLOR == never || -n ${NO_COLOR:-} || ${TERM:-dumb} == dumb ||
    ( ! -t 1 && $UI_COLOR != always ) ]]; then
    C_RST='' C_RED='' C_GRN='' C_YEL='' C_BLU='' C_CYN='' C_BLD='' C_DIM=''
  else
    C_RST=$'\033[0m' C_RED=$'\033[31m' C_GRN=$'\033[32m' C_YEL=$'\033[33m'
    C_BLU=$'\033[34m' C_CYN=$'\033[36m' C_BLD=$'\033[1m' C_DIM=$'\033[2m'
  fi
}

detect_ascii_mode() {
  local loc=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
  case ${loc,,} in *utf-8* | *utf8*) ;; *) UI_ASCII=1 ;; esac
}

# i18n: as mensagens-fonte estao em pt_BR. Para outro idioma, preencha
# I18N["en|texto em portugues"]="translated text" e use UI_LANG=en.
declare -A I18N=()
ASCII_MAP=(á a à a â a ã a ä a é e ê e í i ó o ô o õ o ú u ü u ç c Á A À A Â A
  Ã A É E Ê E Í I Ó O Ô O Õ O Ú U Ç C ª a º o)

T() {
  local s=$1 i k
  if [[ $UI_LANG != pt_BR ]]; then
    k="$UI_LANG|$1"
    [[ -n ${I18N[$k]:-} ]] && s=${I18N[$k]}
  fi
  if ((UI_ASCII)); then
    for ((i = 0; i < ${#ASCII_MAP[@]}; i += 2)); do
      s=${s//"${ASCII_MAP[i]}"/${ASCII_MAP[i + 1]}}
    done
  fi
  printf '%s' "$s"
}

out() {
  local f
  f=$(T "$1")
  shift
  printf -- "$f" "$@"
}

_say() {
  local c=$1 tag=$2 f
  f=$(T "$3")
  shift 3
  printf '%s%s%s ' "$c" "$tag" "$C_RST"
  printf -- "$f\n" "$@"
}
info() { _say "$C_BLU" "[i]" "$@"; }
ok() { _say "$C_GRN" "[ok]" "$@"; }
warn() { _say "$C_YEL" "[!]" "$@" >&2; }
err() { _say "$C_RED" "[x]" "$@" >&2; }
die() {
  err "$@"
  exit 1
}

line() { printf '%s\n' "----------------------------------------------------------------"; }

# confirm_strict ignora --yes (usado para sobrescrever arquivos e executar scripts)
confirm_strict() {
  local f ans
  f=$(T "$1")
  shift
  [[ -t 0 ]] || return 1
  read -r -p "$(printf -- "$f" "$@") [s/N] " ans || return 1
  [[ ${ans,,} =~ ^(s|sim|y|yes)$ ]]
}
confirm() {
  ((UI_ASSUME_YES)) && return 0
  confirm_strict "$@"
}
pause() { [[ -t 0 ]] && { read -r -p "$(T 'Pressione Enter para continuar...') " _ || true; }; }

# =============================================================================
# 3. LOGGER
# =============================================================================
redact() {
  sed -E 's/(([Pp][Aa][Ss][Ss]([Ww][Oo][Rr][Dd])?|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Aa][Pp][Ii]_?[Kk][Ee][Yy])[=: ]+)[^ ]+/\1[REDACTED]/g' <<<"$1"
}

init_dirs() {
  local old
  old=$(umask)
  umask 077
  mkdir -p -- "$UI_HOME/logs" "$UI_DOWNLOADS" 2>/dev/null || true
  umask "$old"
}

log_write() {
  local level=$1
  shift
  [[ -d ${UI_LOG_FILE%/*} ]] || return 0
  printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$(redact "$*")" \
    >>"$UI_LOG_FILE" 2>/dev/null || true
}

# record_result OPERACAO SOFTWARE METODO RESULTADO CODIGO [DETALHE]
record_result() {
  local detail=${6:-}
  detail=${detail//$'\t'/ }
  detail=${detail//$'\n'/ }
  [[ -d $UI_HOME ]] || return 0
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" \
    "${OS_ID:-?}" "$1" "$2" "$3" "$4" "$5" "$(redact "$detail")" \
    >>"$UI_HISTORY" 2>/dev/null || true
  log_write INFO "distro=${OS_ID:-?} op=$1 sw=$2 method=$3 result=$4 exit=$5 $detail"
}

# =============================================================================
# 4. SEGURANCA: validacao de entradas, privilegios, execucao de comandos
# =============================================================================
validate_id() { [[ ${1:-} =~ ^[a-z0-9][a-z0-9._+-]{0,63}$ ]]; }
validate_pkg_name() { [[ ${1:-} =~ ^[A-Za-z0-9][A-Za-z0-9._+:@/-]{0,127}$ ]]; }
validate_sha256() { [[ ${1:-} =~ ^[A-Fa-f0-9]{64}$ ]]; }

validate_url() {
  local u=${1:-} re_s='^https://[A-Za-z0-9][A-Za-z0-9._~:/?#@&=+,%-]*$'
  local re_p='^http://[A-Za-z0-9][A-Za-z0-9._~:/?#@&=+,%-]*$' rest auth
  [[ -n $u && ${#u} -le 2048 ]] || return 1
  if [[ $u =~ $re_s ]]; then :
  elif ((UI_ALLOW_HTTP)) && [[ $u =~ $re_p ]]; then :
  else return 1; fi
  rest=${u#*://}
  auth=${rest%%[/?#]*}
  [[ $auth != *@* ]] # credenciais embutidas sao proibidas
}

safe_filename() {
  local n=${1%%[?#]*}
  n=${n##*/}
  n=${n//[^A-Za-z0-9._+-]/_}
  while [[ $n == .* ]]; do n=${n#.}; done
  [[ -n $n ]] || n="download.bin"
  printf '%s' "${n:0:150}"
}

validate_dest_dir() {
  local d=${1:-}
  [[ -n $d && $d == /* && $d != *$'\n'* ]] || return 1
  case "/$d/" in */../*) return 1 ;; esac
  case $d in
    / | /bin | /bin/* | /sbin | /sbin/* | /usr | /usr/bin | /usr/bin/* | /usr/sbin | /usr/sbin/* | \
      /usr/lib | /usr/lib/* | /etc | /etc/* | /boot | /boot/* | /lib | /lib/* | /lib64 | /lib64/* | \
      /proc | /proc/* | /sys | /sys/* | /dev | /dev/*)
      return 1
      ;;
  esac
  return 0
}

PRIV=()
priv_setup() {
  PRIV=()
  ((UI_EUID == 0)) && return 0
  if have sudo; then PRIV=(sudo --)
  elif have doas; then PRIV=(doas)
  else return 1; fi
}

run_priv() {
  if ! priv_setup; then
    err "Privilégios administrativos são necessários, mas 'sudo'/'doas' não foi encontrado."
    return 127
  fi
  "${PRIV[@]}" "$@"
}

show_cmd() {
  local a
  printf '    $'
  for a in "$@"; do printf ' %q' "$a"; done
  printf '\n'
}

# exec_cmd [--priv] comando args...   (nunca usa eval; sempre arrays)
exec_cmd() {
  local use_priv=0
  if [[ ${1:-} == --priv ]]; then
    use_priv=1
    shift
  fi
  if ((UI_DRY_RUN)); then
    local -a shown=("$@")
    ((use_priv && UI_EUID != 0)) && shown=(sudo -- "$@")
    printf '%s[simulacao]%s' "$C_DIM" "$C_RST"
    show_cmd "${shown[@]}"
    return 0
  fi
  log_write CMD "$(printf '%q ' "$@")"
  if ((use_priv)); then run_priv "$@"; else "$@"; fi
}

sha256_of() { sha256sum -- "$1" 2>/dev/null | awk '{print $1}'; }

verify_sha256() { # arquivo esperado
  local got
  validate_sha256 "$2" || { err "SHA-256 informado é inválido."; return 1; }
  got=$(sha256_of "$1")
  if [[ ${got,,} == "${2,,}" ]]; then
    ok "Integridade verificada (SHA-256)."
    return 0
  fi
  err "SHA-256 não confere! Esperado %s, obtido %s." "$2" "${got:-?}"
  return 1
}

# =============================================================================
# 5. DETECCAO DO SISTEMA
# =============================================================================
parse_os_release() {
  local f=${UI_OS_RELEASE:-} k v
  if [[ -z $f ]]; then
    if [[ -r /etc/os-release ]]; then f=/etc/os-release
    elif [[ -r /usr/lib/os-release ]]; then f=/usr/lib/os-release; fi
  fi
  REAL_ID="" REAL_LIKE="" REAL_VER="" REAL_NAME=""
  [[ -n $f && -r $f ]] || return 1
  while IFS='=' read -r k v; do
    v=${v%\"}
    v=${v#\"}
    v=${v%\'}
    v=${v#\'}
    case $k in
      ID) REAL_ID=${v,,} ;;
      ID_LIKE) REAL_LIKE=${v,,} ;;
      VERSION_ID) REAL_VER=$v ;;
      PRETTY_NAME) REAL_NAME=$v ;;
    esac
  done <"$f"
  [[ -n $REAL_ID ]]
}

family_of_token() {
  case $1 in
    debian | ubuntu | linuxmint | mint | lmde | pop | zorin | elementary | neon | mx | kali | raspbian | \
      devuan | pureos | parrot | deepin | tuxedo) echo debian ;;
    arch | archarm | manjaro | manjaro-arm | endeavouros | garuda | cachyos | arcolinux | artix | \
      archcraft | steamos) echo arch ;;
    fedora | nobara | rocky | almalinux | rhel | centos | ol | amzn | redhat) echo fedora ;;
    opensuse* | suse* | sles | sled | sle*) echo suse ;;
    alpine | postmarketos) echo alpine ;;
    void) echo void ;;
    gentoo | funtoo | calculate) echo gentoo ;;
    *) return 1 ;;
  esac
}

detect_family_from_ids() {
  local t f
  REAL_FAMILY=""
  if f=$(family_of_token "$REAL_ID"); then
    REAL_FAMILY=$f
    return 0
  fi
  for t in $REAL_LIKE; do # ID_LIKE: lista separada por espacos (divisao intencional)
    if f=$(family_of_token "$t"); then
      REAL_FAMILY=$f
      return 0
    fi
  done
  return 1
}

detect_pm_for_family() {
  case $1 in
    debian) have apt-get && echo apt ;;
    arch) have pacman && echo pacman ;;
    fedora) if have dnf; then echo dnf; elif have yum; then echo yum; else return 1; fi ;;
    suse) have zypper && echo zypper ;;
    alpine) have apk && echo apk ;;
    void) have xbps-install && echo xbps ;;
    gentoo) have emerge && echo emerge ;;
    *) return 1 ;;
  esac
}

family_of_pm() {
  case $1 in
    apt) echo debian ;; pacman) echo arch ;; dnf | yum) echo fedora ;; zypper) echo suse ;;
    apk) echo alpine ;; xbps) echo void ;; emerge) echo gentoo ;; *) return 1 ;;
  esac
}

detect_system() {
  ARCH=$(uname -m 2>/dev/null || echo desconhecida)
  REAL_FAMILY="" REAL_PM=""
  if parse_os_release; then detect_family_from_ids; fi
  if [[ -z $REAL_FAMILY ]]; then # fallback: procurar gerenciadores de pacotes
    local p
    for p in apt pacman dnf yum zypper apk xbps emerge; do
      local bin=$p
      [[ $p == apt ]] && bin=apt-get
      [[ $p == xbps ]] && bin=xbps-install
      if have "$bin"; then
        REAL_FAMILY=$(family_of_pm "$p")
        [[ -n $REAL_ID ]] || REAL_ID="desconhecida"
        [[ -n $REAL_NAME ]] || REAL_NAME="Distribuição não identificada (detectada via $p)"
        break
      fi
    done
  fi
  [[ -n $REAL_FAMILY ]] && REAL_PM=$(detect_pm_for_family "$REAL_FAMILY" 2>/dev/null)
  [[ -n $REAL_NAME ]] || REAL_NAME=${REAL_ID:-desconhecida}
  OS_ID=$REAL_ID OS_NAME=$REAL_NAME OS_FAMILY=$REAL_FAMILY PM=$REAL_PM
  MANUAL_SELECTION=0
  [[ -n $PM ]]
}

pm_label() {
  case $PM in
    apt) echo "APT" ;; pacman) echo "Pacman" ;; dnf) echo "DNF" ;; yum) echo "YUM" ;;
    zypper) echo "Zypper" ;; apk) echo "apk" ;; xbps) echo "xbps" ;; emerge) echo "Portage (emerge)" ;;
    *) echo "não identificado" ;;
  esac
}

# =============================================================================
# 6. SELECAO MANUAL DE DISTRIBUICAO (com validacao contra o sistema real)
# =============================================================================
SEL_PM=""
validate_selection() { # familia
  local fam=$1 pm
  if [[ -n $REAL_FAMILY && $REAL_FAMILY != "$fam" ]]; then
    err "Incompatível: este sistema pertence à família '%s' (gerenciador: %s), mas foi selecionada '%s'." \
      "$REAL_FAMILY" "${REAL_PM:-?}" "$fam"
    err "Comandos de uma distribuição não são executados em outra. Operação interrompida."
    return 1
  fi
  if ! pm=$(detect_pm_for_family "$fam"); then
    err "O gerenciador de pacotes da família '%s' não foi encontrado neste sistema. Nada será executado." "$fam"
    return 1
  fi
  if [[ -n $REAL_PM && $REAL_PM != "$pm" ]]; then
    err "Incompatível: gerenciador esperado '%s', mas o sistema usa '%s'." "$pm" "$REAL_PM"
    return 1
  fi
  if ((UI_EUID != 0)) && ! have sudo && ! have doas; then
    warn "Nem 'sudo' nem 'doas' foram encontrados: operações administrativas vão falhar."
  fi
  SEL_PM=$pm
}

apply_selection() { # familia id rotulo
  validate_selection "$1" || return 1
  OS_FAMILY=$1 OS_ID=$2 OS_NAME=$3 PM=$SEL_PM
  MANUAL_SELECTION=1
  ok "Distribuição selecionada: %s (gerenciador: %s)" "$OS_NAME" "$(pm_label)"
}

pick_distro() { # familia item... (item = id|rotulo)
  local fam=$1 i=1 item c
  shift
  for item in "$@"; do
    out '  [%d] %s\n' "$i" "${item#*|}"
    i=$((i + 1))
  done
  out '  [0] Voltar\n'
  read -r -p "> " c || return 1
  [[ $c =~ ^[0-9]+$ ]] && ((c >= 1 && c <= $#)) || return 1
  item=${!c}
  apply_selection "$fam" "${item%%|*}" "${item#*|}"
}

pick_other() {
  local pm fam
  out 'Gerenciadores suportados: apt, pacman, dnf, yum, zypper, apk, xbps, emerge\n'
  read -r -p "$(T 'Informe o gerenciador de pacotes: ') " pm || return 1
  fam=$(family_of_pm "${pm,,}") || { err "Gerenciador não suportado: %s" "$pm"; return 1; }
  apply_selection "$fam" "outra" "Outra distribuição (${pm,,})"
}

select_distro_manual() {
  local c
  while :; do
    out '\nSelecione a família da distribuição:\n'
    out '  [1] Debian e derivados\n  [2] Arch e derivados\n  [3] Ubuntu e derivados\n  [4] Fedora e derivados\n'
    out '  [5] openSUSE e derivados\n  [6] Alpine\n  [7] Void Linux\n  [8] Gentoo\n  [9] Outra distribuição\n  [0] Voltar\n'
    read -r -p "> " c || return 1
    case $c in
      1) pick_distro debian "debian|Debian" "linuxmint|Linux Mint" "pop|Pop!_OS" "zorin|Zorin OS" \
        "elementary|elementary OS" "neon|KDE neon" "mx|MX Linux" "kali|Kali Linux" \
        "raspbian|Raspberry Pi OS" && return 0 ;;
      2) pick_distro arch "arch|Arch Linux" "manjaro|Manjaro" "endeavouros|EndeavourOS" \
        "garuda|Garuda Linux" "cachyos|CachyOS" "arcolinux|ArcoLinux" && return 0 ;;
      3) pick_distro debian "ubuntu|Ubuntu" "linuxmint|Linux Mint" "pop|Pop!_OS" "zorin|Zorin OS" \
        "elementary|elementary OS" "neon|KDE neon" && return 0 ;;
      4) pick_distro fedora "fedora|Fedora" "nobara|Nobara" "rocky|Rocky Linux" "almalinux|AlmaLinux" \
        "rhel|Red Hat Enterprise Linux" "centos|CentOS Stream" && return 0 ;;
      5) pick_distro suse "opensuse-leap|openSUSE Leap" "opensuse-tumbleweed|openSUSE Tumbleweed" \
        "sles|SUSE Linux Enterprise" && return 0 ;;
      6) apply_selection alpine alpine "Alpine Linux" && return 0 ;;
      7) apply_selection void void "Void Linux" && return 0 ;;
      8) apply_selection gentoo gentoo "Gentoo Linux" && return 0 ;;
      9) pick_other && return 0 ;;
      0) return 1 ;;
      *) warn "Opção inválida." ;;
    esac
  done
}

# =============================================================================
# 7. ADAPTADORES DE GERENCIADORES DE PACOTES
#    Cada adaptador conhece apenas os comandos do seu gerenciador.
#    Os comandos sao montados em arrays (CMD) - nunca em strings.
# =============================================================================
CMD=()
declare -A INST_CACHE=() INST_FP=() INST_SNAP=()
INST_READY=0 INST_NATIVE=0

pm_index() { # coluna do catalogo correspondente ao gerenciador
  case $PM in
    apt) echo 4 ;; pacman) echo 5 ;; dnf | yum) echo 6 ;; zypper) echo 7 ;;
    apk) echo 8 ;; xbps) echo 9 ;; emerge) echo 10 ;; *) return 1 ;;
  esac
}

pm_yes_flag() { # flag de "assumir sim" (usada so quando o usuario passou --yes)
  ((UI_ASSUME_YES)) || return 0
  case $PM in
    apt | dnf | yum | xbps) echo "-y" ;; pacman) echo "--noconfirm" ;; zypper) echo "--non-interactive" ;;
  esac
}

pm_cmd_install() {
  CMD=()
  case $PM in
    apt) CMD=(apt-get install -y "$@") ;;
    pacman) CMD=(pacman -S --needed --noconfirm "$@") ;;
    dnf | yum) CMD=("$PM" install -y "$@") ;;
    zypper) CMD=(zypper --non-interactive install "$@") ;;
    apk) CMD=(apk add "$@") ;;
    xbps) CMD=(xbps-install -S -y "$@") ;;
    emerge) CMD=(emerge --noreplace --verbose "$@") ;;
    *) return 1 ;;
  esac
}

pm_cmd_refresh() { # indice de pacotes (nunca 'pacman -Sy' isolado: causa atualizacao parcial)
  CMD=()
  case $PM in
    apt) CMD=(apt-get update) ;;
    apk) CMD=(apk update) ;;
    *) return 1 ;;
  esac
}

pm_cmd_remove() { # nunca usa autoremove/--recursive: dependencias nao sao removidas automaticamente
  local y
  y=$(pm_yes_flag)
  CMD=()
  case $PM in
    apt) CMD=(apt-get remove ${y:+"$y"} "$@") ;;
    pacman) CMD=(pacman -R ${y:+"$y"} "$@") ;;
    dnf | yum) CMD=("$PM" remove ${y:+"$y"} "$@") ;;
    zypper) CMD=(zypper ${y:+"$y"} remove "$@") ;;
    apk) CMD=(apk del "$@") ;;
    xbps) CMD=(xbps-remove ${y:+"$y"} "$@") ;;
    emerge) CMD=(emerge --depclean "$@") ;;
    *) return 1 ;;
  esac
}

pm_cmd_upgrade_pkgs() {
  CMD=()
  case $PM in
    apt) CMD=(apt-get install --only-upgrade -y "$@") ;;
    dnf | yum) CMD=("$PM" upgrade -y "$@") ;;
    zypper) CMD=(zypper --non-interactive update "$@") ;;
    apk) CMD=(apk add -u "$@") ;;
    xbps) CMD=(xbps-install -S -u -y "$@") ;;
    emerge) CMD=(emerge --update --oneshot "$@") ;;
    *) return 1 ;; # pacman: atualizar pacote isolado e inseguro; use "Atualizar sistema"
  esac
}

pm_cmd_info() {
  CMD=()
  case $PM in
    apt) CMD=(apt-cache show "$1") ;;
    pacman) CMD=(pacman -Si "$1") ;;
    dnf | yum) CMD=("$PM" info "$1") ;;
    zypper) CMD=(zypper info "$1") ;;
    apk) CMD=(apk info "$1") ;;
    xbps) CMD=(xbps-query -R "$1") ;;
    emerge) CMD=(emerge --search "$1") ;;
    *) return 1 ;;
  esac
}

pm_pkg_available() {
  local p=$1
  case $PM in
    apt) LC_ALL=C apt-cache policy "$p" 2>/dev/null |
      awk '/Candidate:/ {c=$2} END {exit !(c != "" && c != "(none)")}' ;;
    pacman) pacman -Si "$p" >/dev/null 2>&1 ;;
    dnf | yum) "$PM" -q list --available "$p" >/dev/null 2>&1 ;;
    zypper) zypper --non-interactive --quiet info "$p" >/dev/null 2>&1 ;;
    apk) [[ -n $(apk search -e -q "$p" 2>/dev/null) ]] ;;
    xbps) xbps-query -R "$p" >/dev/null 2>&1 ;;
    emerge) portageq best_visible / "$p" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

pm_pkg_installed() {
  local p=$1
  if ((INST_NATIVE)); then
    [[ -n ${INST_CACHE[$p]:-} ]]
    return
  fi
  case $PM in
    apt) dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null | grep -q '^ii' ;;
    pacman) pacman -Qq "$p" >/dev/null 2>&1 ;;
    dnf | yum | zypper) rpm -q "$p" >/dev/null 2>&1 ;;
    apk) apk info -e "$p" >/dev/null 2>&1 ;;
    xbps) xbps-query "$p" >/dev/null 2>&1 ;;
    emerge) portageq has_version / "$p" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

inst_cache_reset() {
  INST_CACHE=() INST_FP=() INST_SNAP=()
  INST_READY=0 INST_NATIVE=0
}

build_inst_cache() {
  local name st pv
  inst_cache_reset
  case $PM in
    apt) while read -r st name _; do
      [[ $st == ii ]] && INST_CACHE["${name%%:*}"]=1
    done < <(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null); INST_NATIVE=1 ;;
    pacman) while read -r name; do INST_CACHE[$name]=1; done < <(pacman -Qq 2>/dev/null); INST_NATIVE=1 ;;
    dnf | yum | zypper) while read -r name; do INST_CACHE[$name]=1; done \
      < <(rpm -qa --qf '%{NAME}\n' 2>/dev/null); INST_NATIVE=1 ;;
    apk) while read -r name; do INST_CACHE[$name]=1; done < <(apk info 2>/dev/null); INST_NATIVE=1 ;;
    xbps) while read -r _ pv _; do INST_CACHE[${pv%-*}]=1; done < <(xbps-query -l 2>/dev/null); INST_NATIVE=1 ;;
    *) INST_NATIVE=0 ;; # emerge: consulta direta (portageq)
  esac
  if have flatpak; then
    while read -r name; do [[ -n $name ]] && INST_FP[$name]=1; done \
      < <(flatpak list --app --columns=application 2>/dev/null)
  fi
  if have snap; then
    while read -r name _; do [[ -n $name ]] && INST_SNAP[$name]=1; done \
      < <(snap list 2>/dev/null | awk 'NR>1')
  fi
  INST_READY=1
}
ensure_inst_cache() { ((INST_READY)) || build_inst_cache; }

# Retorna 0 se ha indice de pacotes utilizavel (apt/apk sem listas => alerta)
pm_index_ok() {
  case $PM in
    apt) [[ -n $(ls -A /var/lib/apt/lists 2>/dev/null) ]] ;;
    *) return 0 ;;
  esac
}

# =============================================================================
# 8. CATALOGO (200 entradas, embutido no proprio arquivo)
#    Campos separados por '|':
#    id|nome|categoria|descricao|apt|pacman|dnf|zypper|apk|xbps|emerge|flatpak|snap|script|site
#    '-' = indisponivel por esse metodo | '=' = mesmo nome do id
#    ',' separa alternativas (a primeira disponivel no repositorio e usada)
#    snap: 'nome:classic' => --classic | script: URL oficial (so apos inspecao)
#    Os nomes de pacote sao validados em tempo de execucao pelo gerenciador do
#    sistema; se um nome nao existir naquela versao da distro, o item e marcado
#    como indisponivel (nunca ha tentativa as cegas).
# =============================================================================
catalog_data() {
  cat <<'CATALOG'
# --- Navegadores e internet (15) ---
google-chrome|Google Chrome|nav|Navegador do Google (proprietário)|-|-|-|-|-|-|-|com.google.Chrome|-|-|https://www.google.com/chrome
firefox|Mozilla Firefox|nav|Navegador livre da Mozilla|firefox,firefox-esr|=|=|MozillaFirefox|=|=|www-client/firefox,www-client/firefox-bin|org.mozilla.firefox|firefox|-|https://www.mozilla.org/firefox
chromium|Chromium|nav|Navegador livre, base do Chrome|chromium,chromium-browser|=|=|=|=|=|www-client/chromium|org.chromium.Chromium|chromium|-|https://www.chromium.org
brave|Brave|nav|Navegador focado em privacidade|-|-|-|-|-|-|-|com.brave.Browser|brave|-|https://brave.com
opera|Opera|nav|Navegador Opera (proprietário)|-|-|-|-|-|-|-|com.opera.Opera|opera|-|https://www.opera.com
vivaldi|Vivaldi|nav|Navegador altamente personalizável|-|=|-|-|-|-|-|com.vivaldi.Vivaldi|-|-|https://vivaldi.com
tor-browser|Tor Browser (launcher)|nav|Navegação anônima pela rede Tor|torbrowser-launcher|torbrowser-launcher|torbrowser-launcher|-|-|-|-|org.torproject.torbrowser-launcher|-|-|https://www.torproject.org
microsoft-edge|Microsoft Edge|nav|Navegador da Microsoft (proprietário)|-|-|-|-|-|-|-|com.microsoft.Edge|-|-|https://www.microsoft.com/edge
librewolf|LibreWolf|nav|Firefox endurecido para privacidade|-|-|-|-|-|-|-|io.gitlab.librewolf-community|-|-|https://librewolf.net
falkon|Falkon|nav|Navegador leve do KDE|=|=|=|=|=|=|www-client/falkon|org.kde.falkon|-|-|https://apps.kde.org/falkon
epiphany|GNOME Web (Epiphany)|nav|Navegador do GNOME|epiphany-browser|epiphany|epiphany|epiphany|epiphany|epiphany|www-client/epiphany|org.gnome.Epiphany|-|-|https://apps.gnome.org/Epiphany
qutebrowser|qutebrowser|nav|Navegador controlado pelo teclado|=|=|=|=|=|=|www-client/qutebrowser|org.qutebrowser.qutebrowser|-|-|https://qutebrowser.org
lynx|Lynx|nav|Navegador de texto|=|=|=|=|=|=|www-client/lynx|-|-|-|https://lynx.invisible-island.net
w3m|w3m|nav|Navegador de texto para o terminal|=|=|=|=|=|=|www-client/w3m|-|-|-|-
floorp|Floorp|nav|Navegador baseado em Firefox|-|-|-|-|-|-|-|one.ablaze.floorp|-|-|https://floorp.app
# --- Desenvolvimento e programação (30) ---
vscode|Visual Studio Code|dev|Editor/IDE da Microsoft|-|-|-|-|-|-|-|com.visualstudio.code|code:classic|-|https://code.visualstudio.com
vscodium|VSCodium|dev|Build livre do VS Code, sem telemetria|-|-|-|-|-|-|-|com.vscodium.codium|codium:classic|-|https://vscodium.com
git|Git|dev|Controle de versão distribuído|=|=|=|=|=|=|dev-vcs/git|-|-|-|https://git-scm.com
gh|GitHub CLI|dev|CLI oficial do GitHub|=|github-cli|=|=|github-cli|github-cli|dev-util/github-cli|-|-|-|https://cli.github.com
gcc|GCC|dev|Compilador C (GNU)|=|=|=|=|=|=|sys-devel/gcc|-|-|-|https://gcc.gnu.org
g++|G++ (compilador C++)|dev|Compilador C++ (GNU)|g++|gcc|gcc-c++|gcc-c++|g++|gcc|sys-devel/gcc|-|-|-|https://gcc.gnu.org
clang|Clang/LLVM|dev|Compilador C/C++ do projeto LLVM|=|=|=|=|=|=|sys-devel/clang|-|-|-|https://clang.llvm.org
cmake|CMake|dev|Sistema de build multiplataforma|=|=|=|=|=|=|dev-build/cmake,dev-util/cmake|-|cmake:classic|-|https://cmake.org
make|GNU Make|dev|Automação de compilação|=|=|=|=|=|=|dev-build/make,sys-devel/make|-|-|-|https://www.gnu.org/software/make
ninja|Ninja|dev|Sistema de build rápido|ninja-build|ninja|ninja-build|ninja|ninja,samurai|ninja|dev-build/ninja,dev-util/ninja|-|-|-|https://ninja-build.org
gdb|GDB|dev|Depurador GNU|=|=|=|=|=|=|dev-debug/gdb,sys-devel/gdb|-|-|-|https://www.sourceware.org/gdb
valgrind|Valgrind|dev|Análise de memória e desempenho|=|=|=|=|=|=|dev-debug/valgrind,dev-util/valgrind|-|-|-|https://valgrind.org
neovim|Neovim|dev|Editor de texto modal moderno|=|=|=|=|=|=|app-editors/neovim|io.neovim.nvim|nvim:classic|-|https://neovim.io
vim|Vim|dev|Editor de texto modal|=|=|vim-enhanced|=|=|=|app-editors/vim|-|-|-|https://www.vim.org
emacs|GNU Emacs|dev|Editor extensível|=|=|=|=|=|=|app-editors/emacs|org.gnu.emacs|emacs:classic|-|https://www.gnu.org/software/emacs
android-studio|Android Studio|dev|IDE oficial para Android|-|-|-|-|-|-|-|com.google.AndroidStudio|android-studio:classic|-|https://developer.android.com/studio
intellij-idea|IntelliJ IDEA Community|dev|IDE Java/Kotlin da JetBrains|-|-|-|-|-|-|-|com.jetbrains.IntelliJ-IDEA-Community|intellij-idea-community:classic|-|https://www.jetbrains.com/idea
pycharm|PyCharm Community|dev|IDE Python da JetBrains|-|-|-|-|-|-|-|com.jetbrains.PyCharm-Community|pycharm-community:classic|-|https://www.jetbrains.com/pycharm
eclipse|Eclipse IDE|dev|IDE Eclipse para Java|-|-|-|-|-|-|-|org.eclipse.Java|eclipse:classic|-|https://www.eclipse.org
qtcreator|Qt Creator|dev|IDE para Qt/C++|=|=|qt-creator|qt-creator,qt6-creator,libqt5-creator|qt-creator|qtcreator|dev-qt/qt-creator|org.qt.QtCreator|-|-|https://www.qt.io/product/development-tools
codeblocks|Code::Blocks|dev|IDE C/C++ leve|=|=|=|=|-|=|dev-util/codeblocks|-|-|-|https://www.codeblocks.org
geany|Geany|dev|Editor/IDE leve|=|=|=|=|=|=|dev-util/geany|org.geany.Geany|-|-|https://www.geany.org
sublime-text|Sublime Text|dev|Editor de texto (proprietário)|-|-|-|-|-|-|-|com.sublimetext.three|sublime-text:classic|-|https://www.sublimetext.com
docker|Docker Engine|dev|Containers (motor Docker)|docker.io|=|moby-engine|=|=|=|app-containers/docker|-|docker|https://get.docker.com|https://www.docker.com
podman|Podman|dev|Containers sem daemon|=|=|=|=|=|=|app-containers/podman|-|-|-|https://podman.io
distrobox|Distrobox|dev|Contêineres integrados ao sistema|=|=|=|=|=|=|-|-|-|-|https://distrobox.it
kubectl|kubectl|dev|CLI do Kubernetes|-|=|kubernetes-client|kubernetes-client|=|=|sys-cluster/kubectl|-|kubectl:classic|-|https://kubernetes.io/docs/reference/kubectl
terraform|Terraform|dev|Infraestrutura como código (HashiCorp)|-|=|-|-|=|-|app-admin/terraform|-|terraform:classic|-|https://developer.hashicorp.com/terraform
ansible|Ansible|dev|Automação de TI|=|=|=|=|=|=|app-admin/ansible|-|-|-|https://www.ansible.com
postman|Postman|dev|Cliente para testar APIs|-|-|-|-|-|-|-|com.getpostman.Postman|postman|-|https://www.postman.com
# --- Linguagens, runtimes e bancos (20) ---
python|Python 3|lang|Interpretador Python 3|python3|=|python3|python3|python3|python3|dev-lang/python|-|-|-|https://www.python.org
nodejs|Node.js|lang|Runtime JavaScript|=|=|=|nodejs-default,nodejs|=|=|net-libs/nodejs|-|-|-|https://nodejs.org
deno|Deno|lang|Runtime seguro de JavaScript/TypeScript|-|=|-|-|-|-|-|-|deno|https://deno.land/install.sh|https://deno.com
bun|Bun|lang|Runtime e toolkit JavaScript rápido|-|-|-|-|-|-|-|-|-|https://bun.sh/install|https://bun.sh
openjdk|Java (OpenJDK)|lang|JDK de código aberto|default-jdk,openjdk-21-jdk,openjdk-17-jdk|jdk-openjdk|java-latest-openjdk-devel,java-21-openjdk-devel|java-21-openjdk-devel,java-17-openjdk-devel|openjdk21,openjdk17|openjdk21,openjdk17|dev-java/openjdk,dev-java/openjdk-bin|-|-|-|https://openjdk.org
php|PHP|lang|Linguagem PHP (CLI)|php-cli|php|php-cli|php8,php|php84,php83,php82|php|dev-lang/php|-|-|-|https://www.php.net
ruby|Ruby|lang|Linguagem Ruby|=|=|=|=|=|=|dev-lang/ruby|-|-|-|https://www.ruby-lang.org
go|Go|lang|Linguagem e toolchain Go|golang-go,golang|go|golang|go|go|go|dev-lang/go|-|go:classic|-|https://go.dev
rust|Rust|lang|Toolchain Rust (rustup)|rustup,rustc|rustup|rustup,rust|rustup,rust|rustup,rust|rustup,rust|dev-lang/rust,dev-lang/rust-bin|-|-|https://sh.rustup.rs|https://www.rust-lang.org
kotlin|Kotlin|lang|Compilador Kotlin|-|=|-|-|-|-|dev-lang/kotlin-bin|-|kotlin:classic|-|https://kotlinlang.org
dart|Dart SDK|lang|SDK da linguagem Dart|-|-|-|-|-|-|-|-|-|-|https://dart.dev
dotnet-sdk|.NET SDK|lang|SDK .NET (Microsoft)|dotnet-sdk-8.0|=|dotnet-sdk-9.0,dotnet-sdk-8.0|dotnet-sdk-8.0|dotnet9-sdk,dotnet8-sdk|-|dev-dotnet/dotnet-sdk-bin|-|dotnet-sdk:classic|https://dot.net/v1/dotnet-install.sh|https://dotnet.microsoft.com
mono|Mono|lang|Runtime .NET de código aberto|mono-complete|mono|mono-complete|mono-complete|mono|-|dev-lang/mono|-|-|-|https://www.mono-project.com
perl|Perl|lang|Linguagem Perl|=|=|=|=|=|=|dev-lang/perl|-|-|-|https://www.perl.org
lua|Lua|lang|Linguagem Lua|lua5.4,lua5.3|lua|lua|lua54,lua53|lua5.4|lua|dev-lang/lua|-|-|-|https://www.lua.org
r-base|R|lang|Ambiente estatístico R|=|r|R|R-base|R|R|dev-lang/R|-|-|-|https://www.r-project.org
gcc-runtime|GCC Runtime (libstdc++)|lang|Bibliotecas de runtime do GCC|libstdc++6|gcc-libs|libstdc++|libstdc++6|libstdc++|libstdc++|sys-devel/gcc|-|-|-|https://gcc.gnu.org
postgresql|PostgreSQL|lang|Banco de dados relacional|=|=|postgresql-server|postgresql-server|=|=|dev-db/postgresql|-|-|-|https://www.postgresql.org
mariadb|MariaDB|lang|Servidor de banco de dados MariaDB|mariadb-server|mariadb|mariadb-server|mariadb|mariadb|mariadb|dev-db/mariadb|-|-|-|https://mariadb.org
ghc|Haskell (GHC)|lang|Compilador Haskell|=|=|=|=|=|=|dev-lang/ghc|-|-|-|https://www.haskell.org/ghc
# --- Jogos e plataformas (15) ---
steam|Steam|game|Plataforma de jogos da Valve|steam-installer,steam|=|=|=|-|=|games-util/steam-launcher|com.valvesoftware.Steam|steam|-|https://store.steampowered.com
lutris|Lutris|game|Gerenciador de jogos|=|=|=|=|-|=|games-util/lutris|net.lutris.Lutris|-|-|https://lutris.net
heroic|Heroic Games Launcher|game|Cliente para Epic, GOG e Amazon Games|-|-|-|-|-|-|-|com.heroicgameslauncher.hgl|-|-|https://heroicgameslauncher.com
bottles|Bottles|game|Gerenciador de prefixos Wine|-|-|-|-|-|-|-|com.usebottles.bottles|-|-|https://usebottles.com
wine|Wine|game|Camada de compatibilidade com programas Windows|=|=|=|=|=|=|app-emulation/wine-vanilla,app-emulation/wine-staging|-|-|-|https://www.winehq.org
protonup-qt|ProtonUp-Qt|game|Gerencia Proton-GE e Wine-GE|-|-|-|-|-|-|-|net.davidotek.pupgui2|-|-|https://davidotek.github.io/protonup-qt
prism-launcher|Prism Launcher|game|Launcher de Minecraft|-|prismlauncher|-|-|-|-|-|org.prismlauncher.PrismLauncher|-|-|https://prismlauncher.org
luanti|Luanti (Minetest)|game|Motor de jogos voxel|luanti,minetest|luanti,minetest|luanti,minetest|luanti,minetest|luanti,minetest|luanti,minetest|games-action/luanti,games-action/minetest|org.luanti.luanti,net.minetest.Minetest|-|-|https://www.luanti.org
retroarch|RetroArch|game|Frontend de emuladores|=|=|=|=|=|=|games-emulation/retroarch|org.libretro.RetroArch|retroarch|-|https://www.retroarch.com
mangohud|MangoHud|game|Overlay de desempenho Vulkan/OpenGL|=|=|=|=|-|MangoHud|games-util/mangohud|org.freedesktop.Platform.VulkanLayer.MangoHud|-|-|https://github.com/flightlessmango/MangoHud
gamescope|Gamescope|game|Micro-compositor para jogos|=|=|=|=|-|=|gui-wm/gamescope|-|-|-|https://github.com/ValveSoftware/gamescope
gamemode|GameMode|game|Otimizações de desempenho sob demanda|=|=|=|=|-|=|games-util/gamemode|-|-|-|https://github.com/FeralInteractive/gamemode
obs-vkcapture|OBS Vulkan/OpenGL Capture|game|Captura de jogos para o OBS Studio|-|-|-|-|-|-|-|com.obsproject.Studio.Plugin.OBSVkCapture|-|-|https://github.com/nowrep/obs-vkcapture
itch|itch.io app|game|Cliente da loja itch.io|-|-|-|-|-|-|-|io.itch.itch|-|-|https://itch.io/app
dolphin-emu|Dolphin Emulator|game|Emulador de GameCube e Wii|=|=|=|=|-|=|games-emulation/dolphin|org.DolphinEmu.dolphin-emu|-|-|https://dolphin-emu.org
# --- Multimídia e edição (20) ---
vlc|VLC|media|Reprodutor multimídia|=|=|=|=|=|=|media-video/vlc|org.videolan.VLC|vlc|-|https://www.videolan.org
mpv|mpv|media|Reprodutor de vídeo minimalista|=|=|=|=|=|=|media-video/mpv|io.mpv.Mpv|mpv|-|https://mpv.io
obs-studio|OBS Studio|media|Gravação e transmissão ao vivo|=|=|=|=|=|=|media-video/obs-studio|com.obsproject.Studio|obs-studio|-|https://obsproject.com
kdenlive|Kdenlive|media|Editor de vídeo|=|=|=|=|=|=|kde-apps/kdenlive|org.kde.kdenlive|kdenlive|-|https://kdenlive.org
shotcut|Shotcut|media|Editor de vídeo|=|=|=|=|-|=|media-video/shotcut|org.shotcut.Shotcut|shotcut:classic|-|https://shotcut.org
blender|Blender|media|Suíte de modelagem e animação 3D|=|=|=|=|=|=|media-gfx/blender|org.blender.Blender|blender:classic|-|https://www.blender.org
gimp|GIMP|media|Editor de imagens|=|=|=|=|=|=|media-gfx/gimp|org.gimp.GIMP|gimp|-|https://www.gimp.org
krita|Krita|media|Pintura digital|=|=|=|=|=|=|media-gfx/krita|org.kde.krita|krita|-|https://krita.org
inkscape|Inkscape|media|Editor de gráficos vetoriais|=|=|=|=|=|=|media-gfx/inkscape|org.inkscape.Inkscape|inkscape|-|https://inkscape.org
darktable|darktable|media|Revelação de fotos RAW|=|=|=|=|=|=|media-gfx/darktable|org.darktable.Darktable|darktable|-|https://www.darktable.org
audacity|Audacity|media|Editor de áudio|=|=|=|=|=|=|media-sound/audacity|org.audacityteam.Audacity|audacity|-|https://www.audacityteam.org
ardour|Ardour|media|Estação de trabalho de áudio digital|=|=|ardour8,ardour|=|=|=|media-sound/ardour|org.ardour.Ardour|-|-|https://ardour.org
handbrake|HandBrake|media|Conversor de vídeo|=|=|HandBrake-gui|-|-|=|media-video/handbrake|fr.handbrake.ghb|-|-|https://handbrake.fr
ffmpeg|FFmpeg|media|Conversão e processamento de mídia|=|=|ffmpeg,ffmpeg-free|=|=|=|media-video/ffmpeg|-|-|-|https://ffmpeg.org
imagemagick|ImageMagick|media|Manipulação de imagens por linha de comando|=|=|ImageMagick|ImageMagick|=|ImageMagick|media-gfx/imagemagick|-|-|-|https://imagemagick.org
losslesscut|LosslessCut|media|Corte de vídeo sem recodificar|-|-|-|-|-|-|-|no.mifi.losslesscut|losslesscut|-|https://github.com/mifi/lossless-cut
lmms|LMMS|media|Produção musical|=|=|=|=|=|=|media-sound/lmms|io.lmms.LMMS|-|-|https://lmms.io
musescore|MuseScore|media|Notação musical|musescore3,musescore|=|=|=|=|-|media-sound/musescore|org.musescore.MuseScore|musescore|-|https://musescore.org
rawtherapee|RawTherapee|media|Processador de fotos RAW|=|=|=|=|=|=|media-gfx/rawtherapee|com.rawtherapee.RawTherapee|-|-|https://rawtherapee.com
simplescreenrecorder|SimpleScreenRecorder|media|Gravador de tela|=|-|-|-|-|-|media-video/simplescreenrecorder|-|-|-|https://www.maartenbaert.be/simplescreenrecorder
# --- Escritório e produtividade (15) ---
libreoffice|LibreOffice|office|Suíte de escritório|=|libreoffice-fresh|=|=|=|=|app-office/libreoffice,app-office/libreoffice-bin|org.libreoffice.LibreOffice|libreoffice|-|https://www.libreoffice.org
onlyoffice|ONLYOFFICE Desktop Editors|office|Suíte de escritório compatível com MS Office|-|-|-|-|-|-|-|org.onlyoffice.desktopeditors|onlyoffice-desktopeditors|-|https://www.onlyoffice.com
thunderbird|Mozilla Thunderbird|office|Cliente de e-mail|=|=|=|MozillaThunderbird|=|=|mail-client/thunderbird,mail-client/thunderbird-bin|org.mozilla.Thunderbird|thunderbird|-|https://www.thunderbird.net
evolution|Evolution|office|E-mail, agenda e contatos (GNOME)|=|=|=|=|=|=|mail-client/evolution|org.gnome.Evolution|-|-|https://wiki.gnome.org/Apps/Evolution
okular|Okular|office|Leitor de documentos (KDE)|=|=|=|=|=|=|kde-apps/okular|org.kde.okular|-|-|https://okular.kde.org
evince|Evince|office|Leitor de PDF (GNOME)|=|=|=|=|=|=|app-text/evince|org.gnome.Evince|-|-|https://wiki.gnome.org/Apps/Evince
calibre|calibre|office|Gerenciador de e-books|=|=|=|=|=|=|app-text/calibre|com.calibre_ebook.calibre|-|-|https://calibre-ebook.com
joplin|Joplin|office|Anotações em Markdown|-|-|-|-|-|-|-|net.cozic.joplin_desktop|joplin-desktop|-|https://joplinapp.org
obsidian|Obsidian|office|Base de conhecimento em Markdown|-|-|-|-|-|-|-|md.obsidian.Obsidian|obsidian:classic|-|https://obsidian.md
zettlr|Zettlr|office|Editor Markdown acadêmico|-|-|-|-|-|-|-|com.zettlr.Zettlr|-|-|https://www.zettlr.com
zotero|Zotero|office|Gerenciador de referências|-|-|-|-|-|-|-|org.zotero.Zotero|-|-|https://www.zotero.org
xournalpp|Xournal++|office|Anotações manuscritas e em PDF|=|=|=|=|=|=|app-text/xournalpp|com.github.xournalpp.xournalpp|-|-|https://xournalpp.github.io
foliate|Foliate|office|Leitor de e-books|=|=|=|=|=|=|-|com.github.johnfactotum.Foliate|-|-|https://johnfactotum.github.io/foliate
wps-office|WPS Office|office|Suíte de escritório (proprietária)|-|-|-|-|-|-|-|com.wps.Office|-|-|https://www.wps.com
standard-notes|Standard Notes|office|Notas criptografadas|-|-|-|-|-|-|-|org.standardnotes.standardnotes|standard-notes|-|https://standardnotes.com
# --- Sistema e utilitários (25) ---
htop|htop|sys|Monitor de processos interativo|=|=|=|=|=|=|sys-process/htop|-|-|-|https://htop.dev
btop|btop|sys|Monitor de recursos com interface de terminal|=|=|=|=|=|=|sys-process/btop|-|btop|-|https://github.com/aristocratos/btop
fastfetch|fastfetch|sys|Informações do sistema no terminal|=|=|=|=|=|=|app-misc/fastfetch|-|-|-|https://github.com/fastfetch-cli/fastfetch
neofetch|neofetch|sys|Informações do sistema (descontinuado)|=|=|=|=|=|=|app-misc/neofetch|-|-|-|https://github.com/dylanaraps/neofetch
curl|curl|sys|Transferência de dados por URL|=|=|=|=|=|=|net-misc/curl|-|-|-|https://curl.se
wget|GNU Wget|sys|Download de arquivos|=|=|=|=|=|=|net-misc/wget|-|-|-|https://www.gnu.org/software/wget
jq|jq|sys|Processador de JSON|=|=|=|=|=|=|app-misc/jq|-|-|-|https://jqlang.github.io/jq
unzip|unzip|sys|Extrator de arquivos ZIP|=|=|=|=|=|=|app-arch/unzip|-|-|-|https://infozip.sourceforge.net
p7zip|p7zip / 7-Zip|sys|Compactador 7z|p7zip-full,7zip|p7zip,7zip|p7zip,7zip|7zip,p7zip|7zip,p7zip|p7zip|app-arch/p7zip|-|-|-|https://www.7-zip.org
rsync|rsync|sys|Sincronização e cópia de arquivos|=|=|=|=|=|=|net-misc/rsync|-|-|-|https://rsync.samba.org
timeshift|Timeshift|sys|Snapshots do sistema|=|=|=|=|=|=|app-backup/timeshift|-|-|-|https://github.com/linuxmint/timeshift
gparted|GParted|sys|Editor de partições|=|=|=|=|=|=|sys-block/gparted|-|-|-|https://gparted.org
kde-partition-manager|KDE Partition Manager|sys|Gerenciador de partições do KDE|partitionmanager|partitionmanager|kde-partitionmanager|partitionmanager|partitionmanager|partitionmanager|kde-apps/partitionmanager|org.kde.partitionmanager|-|-|https://apps.kde.org/partitionmanager
bleachbit|BleachBit|sys|Limpeza de arquivos temporários|=|=|=|=|=|=|app-admin/bleachbit|org.bleachbit.BleachBit|-|-|https://www.bleachbit.org
stacer|Stacer|sys|Otimizador e monitor do sistema|=|-|-|-|-|-|-|-|-|-|https://github.com/oguzhaninan/Stacer
flatseal|Flatseal|sys|Permissões de aplicativos Flatpak|-|=|=|-|-|-|-|com.github.tchx84.Flatseal|-|-|https://github.com/tchx84/Flatseal
mission-center|Mission Center|sys|Monitor de desempenho do sistema|-|-|-|-|-|-|-|io.missioncenter.MissionCenter|-|-|https://missioncenter.io
ncdu|ncdu|sys|Uso de disco no terminal|=|=|=|=|=|=|sys-fs/ncdu|-|-|-|https://dev.yorhel.nl/ncdu
tree|tree|sys|Lista diretórios em árvore|=|=|=|=|=|=|app-text/tree|-|-|-|-
screen|GNU Screen|sys|Multiplexador de terminal|=|=|=|=|=|=|app-misc/screen|-|-|-|https://www.gnu.org/software/screen
tmux|tmux|sys|Multiplexador de terminal|=|=|=|=|=|=|app-misc/tmux|-|-|-|https://github.com/tmux/tmux
fzf|fzf|sys|Busca difusa interativa|=|=|=|=|=|=|app-shells/fzf|-|-|-|https://github.com/junegunn/fzf
ripgrep|ripgrep|sys|Busca rápida em texto|=|=|=|=|=|=|sys-apps/ripgrep|-|-|-|https://github.com/BurntSushi/ripgrep
fd|fd|sys|Alternativa moderna ao find|fd-find|=|fd-find|=|=|=|sys-apps/fd|-|-|-|https://github.com/sharkdp/fd
bat|bat|sys|cat com realce de sintaxe|=|=|=|=|=|=|sys-apps/bat|-|-|-|https://github.com/sharkdp/bat
# --- Redes e segurança (20) ---
wireshark|Wireshark|net|Analisador de protocolos de rede|=|wireshark-qt|=|=|=|=|net-analyzer/wireshark|org.wireshark.Wireshark|-|-|https://www.wireshark.org
nmap|Nmap|net|Scanner de rede e portas|=|=|=|=|=|=|net-analyzer/nmap|-|-|-|https://nmap.org
tcpdump|tcpdump|net|Captura de pacotes em linha de comando|=|=|=|=|=|=|net-analyzer/tcpdump|-|-|-|https://www.tcpdump.org
traceroute|traceroute|net|Rastreamento de rotas|=|=|=|=|=|=|net-analyzer/traceroute|-|-|-|-
mtr|mtr|net|Diagnóstico de rotas (traceroute + ping)|=|=|=|=|=|=|net-analyzer/mtr|-|-|-|-
netcat|Netcat (OpenBSD)|net|Conexões TCP/UDP arbitrárias|netcat-openbsd|openbsd-netcat|nmap-ncat|netcat-openbsd|netcat-openbsd|netcat|net-analyzer/openbsd-netcat|-|-|-|-
openssh|OpenSSH (cliente)|net|Cliente SSH|openssh-client|openssh|openssh-clients|openssh-clients,openssh|openssh-client|openssh|net-misc/openssh|-|-|-|https://www.openssh.com
openvpn|OpenVPN|net|Cliente/servidor VPN|=|=|=|=|=|=|net-vpn/openvpn|-|-|-|https://openvpn.net
wireguard|WireGuard (ferramentas)|net|VPN moderna|wireguard-tools,wireguard|wireguard-tools|wireguard-tools|wireguard-tools|wireguard-tools|wireguard-tools|net-vpn/wireguard-tools|-|-|-|https://www.wireguard.com
tailscale|Tailscale|net|VPN em malha baseada em WireGuard|-|=|-|-|=|=|net-vpn/tailscale|-|-|https://tailscale.com/install.sh|https://tailscale.com
rustscan|RustScan|net|Scanner de portas rápido|=|-|-|-|-|-|-|-|-|-|https://github.com/RustScan/RustScan
nikto|Nikto|net|Scanner de vulnerabilidades web|=|-|-|-|-|-|net-analyzer/nikto|-|-|-|https://cirt.net/Nikto2
zaproxy|OWASP ZAP|net|Teste de segurança de aplicações web|=|-|-|-|-|-|-|org.zaproxy.ZAP|zaproxy:classic|-|https://www.zaproxy.org
lynis|Lynis|net|Auditoria de segurança|=|=|=|=|=|=|app-forensics/lynis|-|-|-|https://cisofy.com/lynis
fail2ban|Fail2ban|net|Proteção contra ataques de força bruta|=|=|=|=|=|=|net-analyzer/fail2ban|-|-|-|https://www.fail2ban.org
ufw|UFW|net|Firewall simplificado|=|=|=|=|=|=|net-firewall/ufw|-|-|-|https://launchpad.net/ufw
firewalld|firewalld|net|Firewall dinâmico|=|=|=|=|-|-|net-firewall/firewalld|-|-|-|https://firewalld.org
testssl|testssl.sh|net|Testa a configuração TLS/SSL de servidores|testssl.sh|testssl.sh|testssl,testssl.sh|-|-|-|net-analyzer/testssl|-|-|-|https://testssl.sh
dnsutils|DNS Utils (dig, nslookup)|net|Ferramentas de consulta DNS|dnsutils,bind9-dnsutils|bind|bind-utils|bind-utils|bind-tools|bind-utils|net-dns/bind-tools|-|-|-|-
whois|whois|net|Consulta WHOIS|=|=|=|=|=|=|net-misc/whois|-|-|-|-
# --- Comunicação (15) ---
discord|Discord|comm|Chat de voz e texto|-|=|-|-|-|-|-|com.discordapp.Discord|discord|-|https://discord.com
telegram|Telegram Desktop|comm|Mensageiro Telegram|telegram-desktop|telegram-desktop|telegram-desktop|telegram-desktop|telegram-desktop|telegram-desktop|net-im/telegram-desktop,net-im/telegram-desktop-bin|org.telegram.desktop|telegram-desktop|-|https://desktop.telegram.org
signal|Signal Desktop|comm|Mensageiro Signal|-|-|-|-|-|-|-|org.signal.Signal|signal-desktop|-|https://signal.org
element|Element|comm|Cliente Matrix|-|element-desktop|-|-|-|-|-|im.riot.Riot|element-desktop|-|https://element.io
slack|Slack|comm|Comunicação para equipes|-|-|-|-|-|-|-|com.slack.Slack|slack:classic|-|https://slack.com
zoom|Zoom|comm|Videoconferência|-|-|-|-|-|-|-|us.zoom.Zoom|zoom-client|-|https://zoom.us
jitsi|Jitsi Meet (desktop)|comm|Videoconferência aberta|-|-|-|-|-|-|-|org.jitsi.jitsi-meet|-|-|https://jitsi.org
qbittorrent|qBittorrent|comm|Cliente BitTorrent|=|=|=|=|=|=|net-p2p/qbittorrent|org.qbittorrent.qBittorrent|-|-|https://www.qbittorrent.org
transmission|Transmission|comm|Cliente BitTorrent leve|transmission-gtk|transmission-gtk|transmission-gtk,transmission|transmission-gtk|transmission-gtk,transmission|transmission-gtk,transmission|net-p2p/transmission|com.transmissionbt.Transmission|-|-|https://transmissionbt.com
kdeconnect|KDE Connect|comm|Integra celular e computador|=|=|=|kdeconnect-kde|=|=|kde-misc/kdeconnect|org.kde.kdeconnect|-|-|https://kdeconnect.kde.org
warpinator|Warpinator|comm|Transferência de arquivos na rede local|=|-|=|-|-|-|-|org.x.Warpinator|-|-|https://github.com/linuxmint/warpinator
localsend|LocalSend|comm|Compartilhamento local de arquivos|-|-|-|-|-|-|-|org.localsend.localsend_app|-|-|https://localsend.org
pidgin|Pidgin|comm|Mensageiro multiprotocolo|=|=|=|=|=|=|net-im/pidgin|im.pidgin.Pidgin|-|-|https://pidgin.im
hexchat|HexChat|comm|Cliente IRC|=|=|=|=|=|=|net-irc/hexchat|io.github.Hexchat|-|-|https://hexchat.github.io
vesktop|Vesktop|comm|Cliente alternativo do Discord|-|-|-|-|-|-|-|dev.vencord.Vesktop|-|-|https://github.com/Vencord/Vesktop
# --- Drivers e hardware (10) ---
mesa-utils|Mesa Utilities|hw|Ferramentas Mesa (glxinfo, glxgears)|=|=|mesa-demos|Mesa-demo-x|mesa-demos|glxinfo|x11-apps/mesa-progs|-|-|-|https://www.mesa3d.org
vulkan-tools|Vulkan Tools|hw|vulkaninfo e utilitários Vulkan|=|=|=|=|=|vulkan-tools,Vulkan-Tools|dev-util/vulkan-tools|-|-|-|https://www.vulkan.org
amd-firmware|AMD GPU firmware|hw|Firmware para GPUs AMD|firmware-amd-graphics,linux-firmware|linux-firmware-amdgpu,linux-firmware|amd-gpu-firmware,linux-firmware|kernel-firmware-amdgpu,kernel-firmware|linux-firmware-amdgpu|linux-firmware-amd|sys-kernel/linux-firmware|-|-|-|https://gitlab.com/kernel-firmware/linux-firmware
nvidia-drivers|NVIDIA Drivers|hw|Driver proprietário NVIDIA|nvidia-driver|nvidia|akmod-nvidia|-|-|nvidia|x11-drivers/nvidia-drivers|-|-|-|https://www.nvidia.com/drivers
nvidia-container-toolkit|NVIDIA Container Toolkit|hw|GPU NVIDIA dentro de containers|=|=|=|-|-|-|app-containers/nvidia-container-toolkit|-|-|-|https://github.com/NVIDIA/nvidia-container-toolkit
lm-sensors|lm_sensors|hw|Sensores de temperatura e tensão|lm-sensors|lm_sensors|lm_sensors|sensors|lm-sensors|lm_sensors|sys-apps/lm-sensors|-|-|-|https://github.com/lm-sensors/lm-sensors
smartmontools|smartmontools|hw|Saúde de discos (S.M.A.R.T.)|=|=|=|=|=|=|sys-apps/smartmontools|-|-|-|https://www.smartmontools.org
fwupd|fwupd|hw|Atualização de firmware|=|=|=|=|=|=|sys-apps/fwupd|-|-|-|https://fwupd.org
inxi|inxi|hw|Informações detalhadas de hardware|=|=|=|=|=|=|sys-apps/inxi|-|-|-|https://smxi.org
lshw|lshw|hw|Lista de hardware|=|=|=|=|=|=|sys-apps/lshw|-|-|-|https://github.com/lyonel/lshw
# --- Compactação e armazenamento (10) ---
ark|Ark|arch|Gerenciador de arquivos compactados (KDE)|=|=|=|=|=|=|kde-apps/ark|org.kde.ark|-|-|https://apps.kde.org/ark
file-roller|File Roller|arch|Gerenciador de arquivos compactados (GNOME)|=|=|=|=|=|=|app-arch/file-roller|-|-|-|https://wiki.gnome.org/Apps/FileRoller
peazip|PeaZip|arch|Compactador/extrator multiformato|-|-|-|-|-|-|-|io.github.peazip.PeaZip|-|-|https://peazip.github.io
xarchiver|Xarchiver|arch|Gerenciador de arquivos compactados leve|=|=|=|=|=|=|app-arch/xarchiver|-|-|-|https://github.com/ib/xarchiver
borgbackup|BorgBackup|arch|Backup com deduplicação|=|borg|=|=|=|borg|app-backup/borgbackup|-|-|-|https://www.borgbackup.org
restic|restic|arch|Backup criptografado e rápido|=|=|=|=|=|=|app-backup/restic|-|-|-|https://restic.net
rclone|Rclone|arch|Sincronização com serviços de nuvem|=|=|=|=|=|=|net-misc/rclone|-|rclone|-|https://rclone.org
duplicati|Duplicati|arch|Backup para nuvem com criptografia|-|-|-|-|-|-|-|-|-|-|https://duplicati.com
cryptomator|Cryptomator|arch|Criptografia de arquivos na nuvem|-|-|-|-|-|-|-|org.cryptomator.Cryptomator|-|-|https://cryptomator.org
veracrypt|VeraCrypt|arch|Volumes criptografados|=|=|-|-|-|=|app-crypt/veracrypt|-|-|-|https://veracrypt.io
# --- Virtualização, containers e servidores (5) ---
qemu|QEMU|virt|Emulador e virtualizador|qemu-system-x86,qemu-system|qemu-desktop,qemu-full|qemu-kvm|qemu|qemu-system-x86_64|qemu|app-emulation/qemu|-|-|-|https://www.qemu.org
kvm|KVM (libvirt)|virt|Pilha KVM via libvirt (KVM é módulo do kernel)|libvirt-daemon-system,libvirt-daemon|libvirt|libvirt|libvirt|libvirt-daemon|libvirt|app-emulation/libvirt|-|-|-|https://www.linux-kvm.org
virtualbox|VirtualBox|virt|Virtualização da Oracle|=|=|VirtualBox|=|-|virtualbox-ose|app-emulation/virtualbox|-|-|-|https://www.virtualbox.org
virt-manager|virt-manager|virt|Interface gráfica para libvirt|=|=|=|=|=|=|app-emulation/virt-manager|-|-|-|https://virt-manager.org
lxd|LXD|virt|Gerenciador de containers de sistema|=|=|-|=|=|-|app-containers/lxd|-|lxd|-|https://canonical.com/lxd
CATALOG
}

declare -A CAT=()
CAT_IDS=()
CATALOG_BAD=0
CAT_ORDER=(nav dev lang game media office sys net comm hw arch virt)
declare -A CAT_NAMES=(
  [nav]="Navegadores e internet" [dev]="Desenvolvimento e programação"
  [lang]="Linguagens, runtimes e bancos" [game]="Jogos e plataformas"
  [media]="Multimídia e edição" [office]="Escritório e produtividade"
  [sys]="Sistema e utilitários" [net]="Redes e segurança" [comm]="Comunicação"
  [hw]="Drivers e hardware" [arch]="Compactação e armazenamento"
  [virt]="Virtualização, containers e servidores"
)

catalog_load() {
  local line n id
  local -a f
  CAT=() CAT_IDS=() CATALOG_BAD=0
  while IFS= read -r line; do
    [[ -z $line || $line == \#* ]] && continue
    IFS='|' read -r -a f <<<"$line"
    id=${f[0]}
    if ((${#f[@]} != 15)) || ! validate_id "$id" || [[ -n ${CAT[$id|0]:-} ]]; then
      CATALOG_BAD=$((CATALOG_BAD + 1))
      continue
    fi
    CAT_IDS+=("$id")
    for n in "${!f[@]}"; do CAT["$id|$n"]=${f[n]}; done
  done < <(catalog_data)
}

cat_field() { local k="$1|$2"; printf '%s' "${CAT[$k]:-}"; }
cat_name() { cat_field "$1" 1; }
cat_has() { [[ -n ${CAT["$1|0"]:-} ]]; }

SEARCH_RESULTS=()
catalog_search() { # termo (vazio = tudo). Busca em id, nome, descricao, categoria e pacotes
  local term=${1,,} id n hay k
  SEARCH_RESULTS=()
  for id in "${CAT_IDS[@]}"; do
    hay=""
    for n in 0 1 3 4 5 6 7 8 9 10 11 12; do
      k="$id|$n"
      hay+="${CAT[$k]:-} "
    done
    k="$id|2"
    hay+="${CAT_NAMES[${CAT[$k]}]}"
    hay=${hay,,}
    if [[ -z $term || $hay == *"$term"* ]]; then SEARCH_RESULTS+=("$id"); fi
  done
}

catalog_by_category() { # codigo -> SEARCH_RESULTS
  local id k
  SEARCH_RESULTS=()
  for id in "${CAT_IDS[@]}"; do
    k="$id|2"
    [[ ${CAT[$k]} == "$1" ]] && SEARCH_RESULTS+=("$id")
  done
}

sort_ids_by_name() { # ids... -> SEARCH_RESULTS ordenado alfabeticamente
  local id
  SEARCH_RESULTS=()
  while IFS='|' read -r _ id; do
    [[ -n $id ]] && SEARCH_RESULTS+=("$id")
  done < <(for id in "$@"; do printf '%s|%s\n' "$(cat_name "$id")" "$id"; done | LC_ALL=C sort -f)
}

# =============================================================================
# 9. RESOLUCAO DE NOMES DE PACOTES E PLANEJAMENTO DE METODOS
# =============================================================================
RESOLVED_PKG="" RESOLVED_STATE=""
resolve_native() { # id -> RESOLVED_PKG / RESOLVED_STATE (installed|available)
  local id=$1 raw idx cand
  local -a cands
  RESOLVED_PKG="" RESOLVED_STATE=""
  idx=$(pm_index) || return 1
  raw=$(cat_field "$id" "$idx")
  [[ -n $raw && $raw != - ]] || return 1
  IFS=, read -r -a cands <<<"$raw"
  for cand in "${cands[@]}"; do
    [[ $cand == = ]] && cand=$id
    validate_pkg_name "$cand" || continue
    if pm_pkg_installed "$cand"; then
      RESOLVED_PKG=$cand RESOLVED_STATE=installed
      return 0
    fi
  done
  for cand in "${cands[@]}"; do
    [[ $cand == = ]] && cand=$id
    validate_pkg_name "$cand" || continue
    if pm_pkg_available "$cand"; then
      RESOLVED_PKG=$cand RESOLVED_STATE=available
      return 0
    fi
  done
  return 1
}

INSTALLED_M=()
installed_methods() { # id -> INSTALLED_M=("native:pkg" "flatpak:id" "snap:nome")
  local id=$1 raw idx cand f s
  local -a cands
  INSTALLED_M=()
  ensure_inst_cache
  if idx=$(pm_index); then
    raw=$(cat_field "$id" "$idx")
    if [[ -n $raw && $raw != - ]]; then
      IFS=, read -r -a cands <<<"$raw"
      for cand in "${cands[@]}"; do
        [[ $cand == = ]] && cand=$id
        validate_pkg_name "$cand" || continue
        pm_pkg_installed "$cand" && INSTALLED_M+=("native:$cand")
      done
    fi
  fi
  f=$(cat_field "$id" 11)
  if [[ -n $f && $f != - ]]; then
    IFS=, read -r -a cands <<<"$f"
    for cand in "${cands[@]}"; do [[ -n ${INST_FP[$cand]:-} ]] && INSTALLED_M+=("flatpak:$cand"); done
  fi
  s=$(cat_field "$id" 12)
  s=${s%%:*}
  if [[ -n $s && $s != - && -n ${INST_SNAP[$s]:-} ]]; then INSTALLED_M+=("snap:$s"); fi
  ((${#INSTALLED_M[@]} > 0))
}
is_installed() { installed_methods "$1"; }

PLAN_METHOD="" PLAN_PKG="" PLAN_NOTE=""
plan_item() { # id -> PLAN_METHOD (installed|native|flatpak|snap|script|none)
  local id=$1 m f s u home
  local -a order
  PLAN_METHOD=none PLAN_PKG="" PLAN_NOTE=""
  if is_installed "$id"; then
    PLAN_METHOD=installed
    return 0
  fi
  IFS=, read -r -a order <<<"$UI_PREFER"
  f=$(cat_field "$id" 11)
  s=$(cat_field "$id" 12)
  u=$(cat_field "$id" 13)
  for m in "${order[@]}"; do
    case $m in
      native)
        if resolve_native "$id"; then
          PLAN_METHOD=native PLAN_PKG=$RESOLVED_PKG
          return 0
        fi ;;
      flatpak)
        if [[ -n $f && $f != - ]]; then
          PLAN_METHOD=flatpak PLAN_PKG=$f
          have flatpak || PLAN_NOTE="requer instalar o Flatpak"
          return 0
        fi ;;
      snap)
        if [[ -n $s && $s != - ]] && have snap; then
          PLAN_METHOD=snap PLAN_PKG=$s
          return 0
        fi ;;
      script)
        if [[ -n $u && $u != - ]] && validate_url "$u"; then
          PLAN_METHOD=script PLAN_PKG=$u
          PLAN_NOTE="script oficial: será baixado e exibido para revisão"
          return 0
        fi ;;
    esac
  done
  PLAN_NOTE="sem pacote para ${OS_NAME:-este sistema} (${PM:-?})"
  if [[ -n $s && $s != - ]] && ! have snap; then PLAN_NOTE+="; existe via Snap (Snap não instalado)"; fi
  home=$(cat_field "$id" 14)
  if [[ -n $home && $home != - ]]; then PLAN_NOTE+="; site oficial: $home"; fi
  return 0
}

# =============================================================================
# 10. DOWNLOAD UNIVERSAL
# =============================================================================
DL_FILE="" DL_SHA="" DL_DIR=""

remote_size() { # url proto
  have curl || return 1
  curl -sIL --max-time 15 --proto "$2" --proto-redir "$2" "$1" 2>/dev/null |
    awk 'tolower($1)=="content-length:" {v=$2} END {gsub(/\r/,"",v); print v}'
}

detect_format() {
  local f=$1 hex
  case ${f,,} in
    *.deb) echo deb; return ;;
    *.rpm) echo rpm; return ;;
    *.appimage) echo appimage; return ;;
    *.tar.gz | *.tgz) echo tar.gz; return ;;
    *.tar.xz | *.txz) echo tar.xz; return ;;
    *.tar.bz2 | *.tbz2 | *.tbz) echo tar.bz2; return ;;
    *.tar) echo tar; return ;;
    *.zip) echo zip; return ;;
    *.sh) echo script; return ;;
  esac
  [[ -r $f ]] || { echo desconhecido; return; }
  hex=$(od -An -tx1 -N8 -- "$f" 2>/dev/null | tr -d ' \n')
  case $hex in
    7f454c46*) echo elf ;;
    504b0304*) echo zip ;;
    1f8b*) echo gz ;;
    fd377a585a*) echo xz ;;
    425a68*) echo bz2 ;;
    213c617263683e*) echo deb ;;
    edabeedb*) echo rpm ;;
    2321*) echo script ;;
    *) echo desconhecido ;;
  esac
}

dl_fetch() { # url [diretorio] [sha256] [nome-do-arquivo]
  local url=$1 dir=${2:-$UI_DOWNLOADS} sha=${3:-} name=${4:-} dest part size avail rc proto='=https'
  local -a cmd
  DL_FILE=""
  if ! validate_url "$url"; then
    err "URL inválida ou insegura (somente https:// é aceito): %s" "$url"
    return 1
  fi
  if [[ -n $sha ]] && ! validate_sha256 "$sha"; then
    err "O SHA-256 informado é inválido."
    return 1
  fi
  dir=${dir/#\~/$HOME}
  if ! validate_dest_dir "$dir"; then
    err "Diretório de destino inválido ou protegido: %s" "$dir"
    return 1
  fi
  [[ -n $name ]] || name=$(safe_filename "${url#*://}")
  name=$(safe_filename "$name")
  dest="$dir/$name"
  part="$dest.part"
  if ((UI_DRY_RUN)); then
    info "[simulação] baixaria %s para %s" "$url" "$dest"
    DL_FILE=$dest
    return 0
  fi
  mkdir -p -- "$dir" || { err "Não foi possível criar %s" "$dir"; return 1; }
  if [[ -e $dest ]]; then
    confirm_strict "O arquivo %s já existe. Sobrescrever?" "$dest" || {
      warn "Download cancelado: o arquivo existente foi preservado."
      return 1
    }
  fi
  ((UI_ALLOW_HTTP)) && proto='=http,https'
  size=$(remote_size "$url" "$proto")
  if [[ $size =~ ^[0-9]+$ ]]; then
    avail=$(df -Pk -- "$dir" 2>/dev/null | awk 'NR==2 {print $4}')
    if [[ $avail =~ ^[0-9]+$ ]] && ((avail * 1024 < size + 1048576)); then
      err "Espaço insuficiente em %s (necessário ~%d KB, livre %d KB)." "$dir" "$((size / 1024))" "$avail"
      return 1
    fi
  else
    warn "Tamanho do arquivo desconhecido: não foi possível verificar o espaço livre."
  fi
  if have curl; then
    cmd=(curl --fail --location --proto "$proto" --proto-redir "$proto" --retry 3 --retry-connrefused
      --connect-timeout 15 --output "$part")
    if [[ -t 2 ]]; then cmd+=(--progress-bar); else cmd+=(--silent --show-error); fi
    cmd+=("$url")
  elif have wget; then
    cmd=(wget -O "$part")
    if wget --help 2>&1 | grep -q -- '--https-only'; then ((UI_ALLOW_HTTP)) || cmd+=(--https-only); fi
    cmd+=("$url")
  else
    err "Nem 'curl' nem 'wget' foram encontrados. Instale um deles para baixar arquivos."
    return 1
  fi
  info "Baixando %s" "$url"
  rm -f -- "$part"
  log_write CMD "download $url -> $dest"
  (
    trap 'rm -f -- "$part"; exit 130' INT TERM
    "${cmd[@]}"
  )
  rc=$?
  if ((rc != 0)); then
    rm -f -- "$part"
    err "Falha no download (código %d). Verifique a conexão e a URL." "$rc"
    record_result download "$name" download FAIL "$rc" "$url"
    return 1
  fi
  if [[ -n $sha ]] && ! verify_sha256 "$part" "$sha"; then
    rm -f -- "$part"
    record_result download "$name" download FAIL 1 "sha256 divergente"
    return 1
  fi
  [[ -n $sha ]] || warn "Nenhum checksum informado: a integridade do arquivo não foi verificada."
  mv -f -- "$part" "$dest" && chmod 0644 -- "$dest"
  DL_FILE=$dest
  ok "Arquivo salvo em %s (formato: %s)" "$dest" "$(detect_format "$dest")"
  record_result download "$name" download OK 0 "$url"
}

# =============================================================================
# 11. FORMATOS: DEB, RPM, AppImage, arquivos compactados, scripts
# =============================================================================
install_deb() {
  local f=$1 pkg parch arch ver
  if [[ $OS_FAMILY != debian || $PM != apt ]]; then
    err "Arquivos .deb só podem ser instalados em sistemas da família Debian (APT). Sistema atual: %s." "$OS_NAME"
    return 1
  fi
  if ! have dpkg-deb || ! have dpkg; then err "Ferramentas dpkg/dpkg-deb não encontradas."; return 1; fi
  pkg=$(dpkg-deb -f "$f" Package 2>/dev/null)
  parch=$(dpkg-deb -f "$f" Architecture 2>/dev/null)
  ver=$(dpkg-deb -f "$f" Version 2>/dev/null)
  [[ -n $pkg && -n $parch ]] || { err "O arquivo não é um pacote .deb válido."; return 1; }
  arch=$(dpkg --print-architecture)
  if [[ $parch != all && $parch != "$arch" ]]; then
    if dpkg --print-foreign-architectures 2>/dev/null | grep -qx "$parch"; then
      warn "Pacote de arquitetura estrangeira (%s), mas ela está habilitada no sistema." "$parch"
    else
      err "Arquitetura incompatível: o pacote é %s e o sistema é %s." "$parch" "$arch"
      return 1
    fi
  fi
  info "Pacote: %s %s (%s). Dependências serão resolvidas pelo APT." "$pkg" "$ver" "$parch"
  out 'Comando que será executado (administrador):\n'
  show_cmd apt-get install -y "$f"
  confirm "Prosseguir com a instalação?" || return 1
  exec_cmd --priv apt-get install -y "$f"
}

install_rpm() {
  local f=$1 rarch march sig
  case $PM in
    dnf | yum | zypper) ;;
    *)
      err "Arquivos .rpm só são suportados com DNF, YUM ou Zypper. Gerenciador atual: %s." "$(pm_label)"
      return 1
      ;;
  esac
  have rpm || { err "O comando 'rpm' não está instalado."; return 1; }
  rarch=$(rpm -qp --qf '%{ARCH}' "$f" 2>/dev/null) || { err "O arquivo não é um pacote .rpm válido."; return 1; }
  march=$(uname -m)
  if [[ $rarch != noarch && $rarch != "$march" ]]; then
    err "Arquitetura incompatível: o pacote é %s e o sistema é %s." "$rarch" "$march"
    return 1
  fi
  sig=$(rpm -K "$f" 2>&1 | head -n1)
  info "Verificação de assinatura/integridade: %s" "$sig"
  case $PM in
    dnf | yum) CMD=("$PM" install -y "$f") ;;
    zypper) CMD=(zypper --non-interactive install "$f") ;;
  esac
  out 'Comando que será executado (administrador):\n'
  show_cmd "${CMD[@]}"
  warn "Pacotes sem assinatura confiável podem ser recusados; esta ferramenta não desativa a verificação de GPG."
  confirm "Prosseguir com a instalação?" || return 1
  exec_cmd --priv "${CMD[@]}"
}

install_appimage() {
  local f=$1 hex ai name target base desk
  hex=$(od -An -tx1 -N4 -- "$f" 2>/dev/null | tr -d ' \n')
  [[ $hex == 7f454c46 ]] || { err "O arquivo não é um executável ELF/AppImage válido."; return 1; }
  ai=$(od -An -tx1 -j8 -N3 -- "$f" 2>/dev/null | tr -d ' \n')
  [[ $ai == 414901 || $ai == 414902 ]] ||
    warn "A assinatura AppImage não foi encontrada: o arquivo pode ser um ELF comum."
  name=$(safe_filename "$f")
  [[ ${name,,} == *.appimage ]] || name+=".AppImage"
  target="$UI_APPIMAGE_DIR/$name"
  if [[ -e $target ]]; then
    confirm_strict "%s já existe. Sobrescrever?" "$target" || return 1
  fi
  info "AppImage será instalado em %s (permissão 0755, sem root)." "$target"
  confirm "Prosseguir?" || return 1
  exec_cmd mkdir -p -- "$UI_APPIMAGE_DIR" || return 1
  exec_cmd install -m 0755 -- "$f" "$target" || return 1
  if confirm_strict "Criar atalho no menu de aplicativos?"; then
    base=${name%.[Aa]pp[Ii]mage}
    desk="${XDG_DATA_HOME:-$HOME/.local/share}/applications/ui-$base.desktop"
    if [[ -e $desk ]] && ! confirm_strict "%s já existe. Sobrescrever?" "$desk"; then return 0; fi
    if ((UI_DRY_RUN)); then
      info "[simulação] criaria %s" "$desk"
    else
      mkdir -p -- "${desk%/*}"
      printf '[Desktop Entry]\nType=Application\nName=%s\nExec="%s"\nTerminal=false\nCategories=Utility;\n' \
        "$base" "${target//%/%%}" >"$desk"
      ok "Atalho criado: %s" "$desk"
    fi
  fi
}

archive_entries_safe() { # le caminhos da entrada padrao; falha se houver caminho perigoso
  local p
  while IFS= read -r p; do
    [[ -z $p ]] && continue
    case $p in /* | ../* | */../* | */.. | ..) return 1 ;; esac
  done
  return 0
}

extract_archive() { # arquivo [formato]
  local f=$1 fmt=${2:-} base dest listing n
  local -a tar_opts=()
  [[ -n $fmt ]] || fmt=$(detect_format "$f")
  base=$(safe_filename "$f")
  case ${base,,} in
    *.tar.gz | *.tar.xz | *.tar.bz2) base=${base%.*}; base=${base%.*} ;;
    *.tgz | *.txz | *.tbz2 | *.tbz | *.tar | *.zip) base=${base%.*} ;;
  esac
  dest="$UI_HOME/extracted/$base"
  if [[ -e $dest ]] && [[ -n $(ls -A -- "$dest" 2>/dev/null) ]]; then
    dest="$dest-$(date +%Y%m%d%H%M%S)"
    info "O destino padrão já existe; será usado: %s" "$dest"
  fi
  case $fmt in
    zip)
      have unzip || { err "O comando 'unzip' não está instalado."; return 1; }
      listing=$(unzip -Z1 -- "$f" 2>/dev/null) ;;
    tar | tar.gz | tar.xz | tar.bz2 | gz | xz | bz2)
      have tar || { err "O comando 'tar' não está instalado."; return 1; }
      listing=$(tar -tf "$f" 2>/dev/null) ;;
    *) err "Formato de arquivo compactado não suportado: %s" "$fmt"; return 1 ;;
  esac
  [[ -n $listing ]] || { err "Arquivo vazio, corrompido ou não é um pacote compactado (talvez falte xz/bzip2)."; return 1; }
  if ! archive_entries_safe <<<"$listing"; then
    err "O arquivo contém caminhos perigosos (absolutos ou com '..'). Extração recusada."
    return 1
  fi
  n=$(wc -l <<<"$listing")
  info "%d entrada(s). Destino: %s" "$n" "$dest"
  confirm "Extrair agora? (nada será executado; apenas extraído)" || return 1
  exec_cmd mkdir -p -- "$dest" || return 1
  if [[ $fmt == zip ]]; then
    exec_cmd unzip -q -- "$f" -d "$dest"
  else
    tar --version 2>/dev/null | grep -q GNU && tar_opts=(--no-same-owner)
    exec_cmd tar -xf "$f" -C "$dest" "${tar_opts[@]}"
  fi || return 1
  ok "Extraído em %s. Revise o conteúdo antes de executar qualquer coisa." "$dest"
}

review_script() { # exige revisao interativa: --yes NAO autoriza scripts
  local f=$1 c
  [[ -t 0 ]] || { err "Scripts só podem ser executados com revisão interativa."; return 1; }
  info "Script: %s (%s bytes, sha256 %s)" "$f" "$(wc -c <"$f")" "$(sha256_of "$f")"
  out '--- primeiras 40 linhas ---\n'
  sed -n '1,40p' -- "$f"
  out '--- fim da prévia ---\n'
  while :; do
    out '[1] Ver o arquivo completo  [2] Executar (como usuário comum)  [3] Cancelar\n'
    read -r -p "> " c || return 1
    case $c in
      1) if have less; then less -- "$f"; else cat -- "$f"; fi ;;
      2) return 0 ;;
      3 | "") return 1 ;;
    esac
  done
}

run_official_script() { # id url
  local id=$1 url=$2
  if ((UI_DRY_RUN)); then
    info "[simulação] baixaria %s, exibiria para revisão e só então executaria." "$url"
    return 0
  fi
  dl_fetch "$url" "$UI_DOWNLOADS" "" "$id-install.sh" || return 1
  review_script "$DL_FILE" || { warn "Execução do script cancelada."; return 1; }
  exec_cmd bash "$DL_FILE"
}

install_file() { # arquivo local (ja baixado)
  local f=$1 fmt sha=${DL_SHA:-} rc
  [[ -f $f && -r $f ]] || { err "Arquivo não encontrado ou ilegível: %s" "$f"; return 1; }
  f=$(realpath -- "$f")
  fmt=$(detect_format "$f")
  info "Formato identificado: %s" "$fmt"
  if [[ -z $sha && -t 0 ]] && ((!UI_ASSUME_YES)) && [[ $fmt =~ ^(deb|rpm|appimage|elf)$ ]]; then
    read -r -p "$(T 'SHA-256 esperado (Enter para pular): ') " sha || sha=""
  fi
  if [[ -n $sha ]]; then verify_sha256 "$f" "$sha" || return 1; fi
  case $fmt in
    deb) install_deb "$f" ;;
    rpm) install_rpm "$f" ;;
    appimage | elf) install_appimage "$f" ;;
    zip | tar | tar.gz | tar.xz | tar.bz2 | gz | xz | bz2) extract_archive "$f" "$fmt" ;;
    script)
      if ((UI_DRY_RUN)); then
        info "[simulação] exibiria o script para revisão antes de executar."
      else
        review_script "$f" && exec_cmd bash "$f"
      fi ;;
    *) err "Formato não suportado: %s" "$fmt"; return 1 ;;
  esac
  rc=$?
  record_result install-file "${f##*/}" "$fmt" "$((rc == 0 ? 0 : 1))" "$rc" ""
  return $rc
}

# =============================================================================
# 12. CARRINHO, PLANO E INSTALACAO EM LOTE
# =============================================================================
CART=()
cart_has() { local x; for x in "${CART[@]}"; do [[ $x == "$1" ]] && return 0; done; return 1; }
cart_add() {
  local id
  for id in "$@"; do
    if cat_has "$id" && ! cart_has "$id"; then CART+=("$id"); fi
  done
}
cart_remove() {
  local x id skip
  local -a keep=()
  for x in "${CART[@]}"; do
    skip=0
    for id in "$@"; do [[ $x == "$id" ]] && skip=1; done
    ((skip)) || keep+=("$x")
  done
  CART=("${keep[@]}")
}
show_cart() {
  local id i=1
  if ((${#CART[@]} == 0)); then info "O carrinho está vazio."; return; fi
  out 'Carrinho (%d item(ns)):\n' "${#CART[@]}"
  for id in "${CART[@]}"; do
    printf '  %2d) %s (%s)\n' "$i" "$(cat_name "$id")" "$id"
    i=$((i + 1))
  done
}

declare -a P_NAT_IDS=() P_NAT_PKGS=() P_FP_IDS=() P_FP_APPS=() P_SNAP_IDS=() P_SNAP_NAMES=()
declare -a P_SCR_IDS=() P_SCR_URLS=() P_SKIP=() P_NONE=()

build_plan() {
  local id
  P_NAT_IDS=() P_NAT_PKGS=() P_FP_IDS=() P_FP_APPS=() P_SNAP_IDS=() P_SNAP_NAMES=()
  P_SCR_IDS=() P_SCR_URLS=() P_SKIP=() P_NONE=()
  inst_cache_reset
  ensure_inst_cache
  for id in "$@"; do
    plan_item "$id"
    case $PLAN_METHOD in
      installed) P_SKIP+=("$id") ;;
      native) P_NAT_IDS+=("$id") P_NAT_PKGS+=("$PLAN_PKG") ;;
      flatpak) P_FP_IDS+=("$id") P_FP_APPS+=("$PLAN_PKG") ;;
      snap) P_SNAP_IDS+=("$id") P_SNAP_NAMES+=("$PLAN_PKG") ;;
      script) P_SCR_IDS+=("$id") P_SCR_URLS+=("$PLAN_PKG") ;;
      *) P_NONE+=("$id|$PLAN_NOTE") ;;
    esac
  done
}

unique_native_pkgs() { mapfile -t UNIQ_PKGS < <(printf '%s\n' "${P_NAT_PKGS[@]}" | awk 'NF && !s[$0]++'); }
UNIQ_PKGS=()

plan_actionable() { echo $((${#P_NAT_IDS[@]} + ${#P_FP_IDS[@]} + ${#P_SNAP_IDS[@]} + ${#P_SCR_IDS[@]})); }

estimate_native() { # so APT oferece simulacao confiavel sem privilegios
  [[ $PM == apt ]] || { out '  Espaço estimado: n/d para %s\n' "$(pm_label)"; return; }
  local o sz news
  o=$(LC_ALL=C apt-get -s install "${UNIQ_PKGS[@]}" 2>/dev/null)
  sz=$(grep -m1 'After this operation' <<<"$o")
  news=$(grep -c '^Inst ' <<<"$o")
  if [[ -n $sz ]]; then
    out '  Estimativa (APT): %s Pacotes a instalar (com dependências): %s\n' "$sz" "$news"
  else
    out '  Espaço estimado: n/d (índice do APT desatualizado? use Configurações > Atualizar índice)\n'
  fi
}

show_plan() {
  local i
  line
  out 'RESUMO DA INSTALAÇÃO\n'
  line
  if ((${#P_NAT_IDS[@]})); then
    unique_native_pkgs
    out '\nNativo via %s [requer privilégios administrativos]:\n' "$(pm_label)"
    for i in "${!P_NAT_IDS[@]}"; do
      printf '  - %s  (pacote: %s)\n' "$(cat_name "${P_NAT_IDS[i]}")" "${P_NAT_PKGS[i]}"
    done
    estimate_native
    pm_cmd_refresh && { out '  Antes: atualizar o índice de pacotes:\n'; show_cmd "${CMD[@]}"; }
    pm_cmd_install "${UNIQ_PKGS[@]}"
    out '  Comando em lote:\n'
    show_cmd "${CMD[@]}"
    out '  Dependências: resolvidas pelo gerenciador nativo.\n'
  fi
  if ((${#P_FP_IDS[@]})); then
    out '\nFlatpak (Flathub, instalação por usuário, sem root):\n'
    for i in "${!P_FP_IDS[@]}"; do
      printf '  - %s  (app: %s)\n' "$(cat_name "${P_FP_IDS[i]}")" "${P_FP_APPS[i]%%,*}"
    done
    have flatpak || out '  Atenção: o Flatpak não está instalado; será pedida autorização para instalá-lo.\n'
  fi
  if ((${#P_SNAP_IDS[@]})); then
    out '\nSnap [requer privilégios administrativos]:\n'
    for i in "${!P_SNAP_IDS[@]}"; do
      printf '  - %s  (snap: %s)\n' "$(cat_name "${P_SNAP_IDS[i]}")" "${P_SNAP_NAMES[i]}"
    done
  fi
  if ((${#P_SCR_IDS[@]})); then
    out '\nScripts oficiais (baixados, exibidos e só executados com sua autorização):\n'
    for i in "${!P_SCR_IDS[@]}"; do
      printf '  - %s  (%s)\n' "$(cat_name "${P_SCR_IDS[i]}")" "${P_SCR_URLS[i]}"
    done
  fi
  if ((${#P_SKIP[@]})); then
    out '\nJá instalados (serão ignorados):\n'
    for i in "${P_SKIP[@]}"; do printf '  - %s\n' "$(cat_name "$i")"; done
  fi
  if ((${#P_NONE[@]})); then
    out '\nIndisponíveis neste sistema:\n'
    for i in "${P_NONE[@]}"; do printf '  - %s: %s\n' "$(cat_name "${i%%|*}")" "${i#*|}"; done
  fi
  line
}

RES=()
RUN_FAILS=0
add_result() { # status id metodo codigo [detalhe]
  RES+=("$1|$2|$3|${5:-}")
  [[ $1 == FALHOU ]] && RUN_FAILS=$((RUN_FAILS + 1))
  record_result install "$2" "$3" "$1" "$4" "${5:-}"
}

post_note() {
  case $1 in
    docker) info "Docker: habilite o serviço (systemctl enable --now docker) e, se quiser usar sem sudo, adicione seu usuário ao grupo 'docker'. Nada disso foi feito automaticamente." ;;
    postgresql | mariadb) info "%s: pode ser necessário inicializar o banco e habilitar o serviço antes do primeiro uso (veja a documentação da sua distribuição)." "$1" ;;
    nvidia-drivers) info "NVIDIA: reinicie o sistema após a instalação. Em Debian/Fedora pode ser necessário habilitar repositórios non-free/RPM Fusion (não alterados por esta ferramenta)." ;;
    kvm | virtualbox | qemu) info "Virtualização: pode ser necessário habilitar serviços, adicionar seu usuário a grupos (libvirt/vboxusers) e reiniciar." ;;
    steam) info "Steam: em Arch é preciso habilitar o repositório multilib; em Debian, os repositórios non-free/i386 (não alterados automaticamente)." ;;
    ufw | firewalld | fail2ban) info "%s: o serviço não é ativado automaticamente; revise a configuração antes de habilitá-lo." "$1" ;;
    tailscale) info "Tailscale: execute 'sudo tailscale up' para autenticar este dispositivo." ;;
  esac
}

install_flatpak_app() { # lista de ids separados por virgula
  local a
  local -a alts
  IFS=, read -r -a alts <<<"$1"
  for a in "${alts[@]}"; do
    [[ $a =~ ^[A-Za-z0-9._-]+$ ]] || continue
    if [[ ${FP_SCOPE:-user} == system ]]; then
      exec_cmd --priv flatpak install --system -y flathub "$a" && return 0
    else
      exec_cmd flatpak install --user -y flathub "$a" && return 0
    fi
  done
  return 1
}

FP_SCOPE=user
ensure_flatpak() {
  local pkg=flatpak
  [[ $PM == emerge ]] && pkg=sys-apps/flatpak
  if ((UI_DRY_RUN)); then
    info "[simulação] verificaria/instalaria o Flatpak e o repositório Flathub (com sua autorização)."
    return 0
  fi
  if ! have flatpak; then
    warn "O Flatpak não está instalado."
    confirm "Instalar o pacote '%s' pelo gerenciador nativo (%s)?" "$pkg" "$(pm_label)" || return 1
    pm_cmd_install "$pkg" && exec_cmd --priv "${CMD[@]}" || return 1
    inst_cache_reset
    have flatpak || { err "O Flatpak continua indisponível após a instalação."; return 1; }
  fi
  if flatpak remotes --system --columns=name 2>/dev/null | grep -qx flathub; then
    FP_SCOPE=system
    return 0
  fi
  FP_SCOPE=user
  if ! flatpak remotes --user --columns=name 2>/dev/null | grep -qx flathub; then
    confirm "Adicionar o repositório oficial Flathub (https://flathub.org) à sua conta de usuário?" || return 1
    exec_cmd flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || return 1
  fi
}

exec_native() {
  local i rc pkgs_n
  ((${#P_NAT_IDS[@]})) || return 0
  unique_native_pkgs
  pkgs_n=${#UNIQ_PKGS[@]}
  if ! pm_index_ok; then warn "O índice de pacotes parece vazio; a instalação pode falhar. Atualize o índice se necessário."; fi
  if pm_cmd_refresh; then
    info "Atualizando o índice de pacotes..."
    exec_cmd --priv "${CMD[@]}" || warn "Não foi possível atualizar o índice (continuando)."
  fi
  pm_cmd_install "${UNIQ_PKGS[@]}"
  info "Instalando %d pacote(s) nativo(s) em lote..." "$pkgs_n"
  if exec_cmd --priv "${CMD[@]}"; then
    for i in "${!P_NAT_IDS[@]}"; do add_result "$([[ $UI_DRY_RUN == 1 ]] && echo SIMULADO || echo OK)" "${P_NAT_IDS[i]}" "native:${P_NAT_PKGS[i]}" 0; done
    return 0
  fi
  if ((pkgs_n == 1)); then
    for i in "${!P_NAT_IDS[@]}"; do add_result FALHOU "${P_NAT_IDS[i]}" "native:${P_NAT_PKGS[i]}" 1 "falha na instalação"; done
    return 1
  fi
  warn "O lote falhou; tentando um pacote por vez para isolar o problema."
  for i in "${!P_NAT_IDS[@]}"; do
    pm_cmd_install "${P_NAT_PKGS[i]}"
    exec_cmd --priv "${CMD[@]}"
    rc=$?
    if ((rc == 0)); then add_result OK "${P_NAT_IDS[i]}" "native:${P_NAT_PKGS[i]}" 0
    else add_result FALHOU "${P_NAT_IDS[i]}" "native:${P_NAT_PKGS[i]}" "$rc" "o gerenciador retornou erro"; fi
  done
}

exec_flatpak() {
  local i
  ((${#P_FP_IDS[@]})) || return 0
  if ! ensure_flatpak; then
    for i in "${!P_FP_IDS[@]}"; do add_result FALHOU "${P_FP_IDS[i]}" flatpak 1 "Flatpak indisponível"; done
    return 1
  fi
  for i in "${!P_FP_IDS[@]}"; do
    info "Flatpak: %s" "$(cat_name "${P_FP_IDS[i]}")"
    if install_flatpak_app "${P_FP_APPS[i]}"; then
      add_result "$([[ $UI_DRY_RUN == 1 ]] && echo SIMULADO || echo OK)" "${P_FP_IDS[i]}" "flatpak:${P_FP_APPS[i]%%,*}" 0
    else add_result FALHOU "${P_FP_IDS[i]}" "flatpak:${P_FP_APPS[i]%%,*}" 1 "falha no Flatpak"; fi
  done
}

exec_snap() {
  local i s name rc
  local -a args
  for i in "${!P_SNAP_IDS[@]}"; do
    s=${P_SNAP_NAMES[i]}
    name=${s%%:*}
    args=(snap install "$name")
    [[ $s == *:classic ]] && args+=(--classic)
    info "Snap: %s" "$name"
    exec_cmd --priv "${args[@]}"
    rc=$?
    if ((rc == 0)); then add_result "$([[ $UI_DRY_RUN == 1 ]] && echo SIMULADO || echo OK)" "${P_SNAP_IDS[i]}" "snap:$name" 0
    else add_result FALHOU "${P_SNAP_IDS[i]}" "snap:$name" "$rc" "falha no snap"; fi
  done
}

exec_scripts() {
  local i rc
  for i in "${!P_SCR_IDS[@]}"; do
    run_official_script "${P_SCR_IDS[i]}" "${P_SCR_URLS[i]}"
    rc=$?
    if ((rc == 0)); then add_result "$([[ $UI_DRY_RUN == 1 ]] && echo SIMULADO || echo OK)" "${P_SCR_IDS[i]}" "script" 0
    else add_result FALHOU "${P_SCR_IDS[i]}" script "$rc" "cancelado ou falhou"; fi
  done
}

show_results() {
  local r st id m d okc=0
  line
  out 'RESULTADOS\n'
  line
  for r in "${RES[@]}"; do
    IFS='|' read -r st id m d <<<"$r"
    case $st in
      FALHOU) printf '  %s[FALHOU]%s   %s (%s) %s\n' "$C_RED" "$C_RST" "$(cat_name "$id")" "$m" "$d" ;;
      *) printf '  %s[%s]%s %s (%s)\n' "$C_GRN" "$st" "$C_RST" "$(cat_name "$id")" "$m"; okc=$((okc + 1)); post_note "$id" ;;
    esac
  done
  line
  out 'Concluídos: %d | Falhas: %d | Ignorados (já instalados): %d | Indisponíveis: %d\n' \
    "$okc" "$RUN_FAILS" "${#P_SKIP[@]}" "${#P_NONE[@]}"
  out 'Registro detalhado: %s\n' "$UI_LOG_FILE"
}

execute_plan() {
  RES=()
  RUN_FAILS=0
  exec_native
  exec_flatpak
  exec_snap
  exec_scripts
  inst_cache_reset
  show_results
  ((RUN_FAILS == 0))
}

require_ready() {
  if [[ -z $PM ]]; then
    err "Sistema não identificado. Use a seleção manual de distribuição (Configurações)."
    return 1
  fi
}

# checkout [ids...] : usa o carrinho se nenhum id for informado
checkout() {
  local c rc
  local -a ids
  require_ready || return 1
  if (($#)); then ids=("$@"); else ids=("${CART[@]}"); fi
  if ((${#ids[@]} == 0)); then warn "O carrinho está vazio."; return 1; fi
  if ! pm_index_ok; then
    warn "O índice de pacotes de %s está vazio: pacotes nativos podem aparecer como indisponíveis." "$(pm_label)"
    if ((!UI_DRY_RUN)) && confirm "Atualizar o índice de pacotes agora (administrador)?"; then refresh_index; fi
  fi
  build_plan "${ids[@]}"
  show_plan
  if (($(plan_actionable) == 0)); then
    info "Nada a instalar."
    CART=()
    return 0
  fi
  if ((UI_DRY_RUN)); then
    info "Modo simulação: nenhum comando será executado."
  elif ((!UI_ASSUME_YES)); then
    while :; do
      out '\n[1] Confirmar instalação\n[2] Voltar ao catálogo\n[3] Cancelar operação\n'
      read -r -p "> " c || return 1
      case $c in
        1) break ;;
        2) return 2 ;;
        3) CART=(); info "Operação cancelada."; return 3 ;;
        *) warn "Opção inválida." ;;
      esac
    done
  fi
  execute_plan
  rc=$?
  CART=()
  return $rc
}

# =============================================================================
# 13. GERENCIAMENTO: instalados, desinstalar, atualizar, historico, limpeza
# =============================================================================
PROTECTED_IDS=(gcc-runtime python perl curl wget openssh nvidia-drivers amd-firmware)

list_installed() {
  local id n=0 m
  inst_cache_reset
  ensure_inst_cache
  out 'Softwares do catálogo instalados neste sistema:\n'
  for id in "${CAT_IDS[@]}"; do
    if installed_methods "$id"; then
      m=${INSTALLED_M[*]}
      printf '  %-26s %s\n' "$(cat_name "$id")" "$m"
      n=$((n + 1))
    fi
  done
  out '\nTotal: %d\n' "$n"
}

uninstall_item() {
  local id=$1 m kind target scope p rc
  local -a yesf=()
  cat_has "$id" || { err "Software desconhecido no catálogo: %s" "$id"; return 1; }
  for p in "${PROTECTED_IDS[@]}"; do
    if [[ $p == "$id" ]]; then
      err "'%s' é um componente essencial do sistema e não será removido por esta ferramenta. Use o gerenciador nativo manualmente, se tiver certeza." "$id"
      return 1
    fi
  done
  inst_cache_reset
  if ! installed_methods "$id"; then
    info "%s não está instalado." "$(cat_name "$id")"
    return 0
  fi
  ((UI_ASSUME_YES)) && yesf=(-y)
  for m in "${INSTALLED_M[@]}"; do
    kind=${m%%:*}
    target=${m#*:}
    confirm "Remover %s (%s: %s)? Dependências NÃO serão removidas automaticamente." \
      "$(cat_name "$id")" "$kind" "$target" || { info "Remoção cancelada."; continue; }
    rc=0
    case $kind in
      native) pm_cmd_remove "$target" && exec_cmd --priv "${CMD[@]}"; rc=$? ;;
      flatpak)
        scope=$(flatpak list --app --columns=application,installation 2>/dev/null |
          awk -v a="$target" '$1==a {print $2; exit}')
        if [[ $scope == system ]]; then exec_cmd --priv flatpak uninstall --system "${yesf[@]}" "$target"
        else exec_cmd flatpak uninstall --user "${yesf[@]}" "$target"; fi
        rc=$? ;;
      snap) exec_cmd --priv snap remove "$target"; rc=$? ;;
    esac
    if ((rc == 0)); then ok "Removido: %s" "$target"; record_result remove "$id" "$kind" OK 0 "$target"
    else err "Falha ao remover %s (código %d)." "$target" "$rc"; record_result remove "$id" "$kind" FALHOU "$rc" "$target"; fi
  done
  inst_cache_reset
}

upgrade_item() {
  local id=$1 m kind target
  cat_has "$id" || { err "Software desconhecido no catálogo: %s" "$id"; return 1; }
  inst_cache_reset
  installed_methods "$id" || { info "%s não está instalado." "$(cat_name "$id")"; return 0; }
  for m in "${INSTALLED_M[@]}"; do
    kind=${m%%:*}
    target=${m#*:}
    case $kind in
      native)
        if pm_cmd_upgrade_pkgs "$target"; then exec_cmd --priv "${CMD[@]}"
        else warn "No %s, atualizar pacotes isolados pode causar atualização parcial. Use 'Atualizar sistema'." "$(pm_label)"; fi ;;
      flatpak) exec_cmd flatpak update --user -y "$target" ;;
      snap) exec_cmd --priv snap refresh "$target" ;;
    esac
  done
  inst_cache_reset
}

system_update() {
  local y
  require_ready || return 1
  confirm "Atualizar todo o sistema com %s? (operação administrativa)" "$(pm_label)" || return 1
  y=$(pm_yes_flag)
  case $PM in
    apt) exec_cmd --priv apt-get update && exec_cmd --priv apt-get upgrade ${y:+"$y"} ;;
    pacman) exec_cmd --priv pacman -Syu ${y:+"$y"} ;;
    dnf | yum) exec_cmd --priv "$PM" upgrade ${y:+"$y"} ;;
    zypper) exec_cmd --priv zypper refresh && exec_cmd --priv zypper ${y:+"$y"} update ;;
    apk) exec_cmd --priv apk update && exec_cmd --priv apk upgrade ;;
    xbps) exec_cmd --priv xbps-install -S -u ${y:+"$y"} ;;
    emerge)
      confirm "No Gentoo isto sincroniza a árvore e recompila pacotes (pode demorar muito). Continuar?" || return 1
      exec_cmd --priv emerge --sync && exec_cmd --priv emerge --update --deep --newuse @world ;;
  esac
  local rc=$?
  if have flatpak && confirm "Atualizar também os aplicativos Flatpak?"; then exec_cmd flatpak update -y; fi
  if have snap && confirm "Atualizar também os Snaps?"; then exec_cmd --priv snap refresh; fi
  record_result update-system sistema "$PM" "$((rc == 0 ? 0 : 1))" "$rc" ""
  return $rc
}

refresh_index() {
  require_ready || return 1
  if pm_cmd_refresh; then exec_cmd --priv "${CMD[@]}"
  else
    case $PM in
      pacman) info "No Pacman o índice só deve ser sincronizado junto com a atualização completa (pacman -Syu); use 'Atualizar sistema'." ;;
      *) info "%s atualiza o índice automaticamente a cada operação." "$(pm_label)" ;;
    esac
  fi
}

show_info() { # id
  local id=$1 i name x
  local -a pms=(apt pacman dnf zypper apk xbps emerge)
  cat_has "$id" || { err "Software desconhecido: %s" "$id"; return 1; }
  line
  printf '%s%s%s  (%s)\n' "$C_BLD" "$(cat_name "$id")" "$C_RST" "$id"
  printf '%s\n' "$(cat_field "$id" 3)"
  out 'Categoria: %s\n' "${CAT_NAMES[$(cat_field "$id" 2)]}"
  x=$(cat_field "$id" 14)
  [[ $x != - ]] && out 'Fonte oficial: %s\n' "$x"
  out '\nIdentificadores de pacote por família:\n'
  for i in "${!pms[@]}"; do
    name=$(cat_field "$id" $((i + 4)))
    [[ $name == = ]] && name="$id"
    printf '  %-8s %s\n' "${pms[i]}" "$name"
  done
  printf '  %-8s %s\n' flatpak "$(cat_field "$id" 11)"
  printf '  %-8s %s\n' snap "$(cat_field "$id" 12)"
  printf '  %-8s %s\n' script "$(cat_field "$id" 13)"
  if [[ -n $PM ]]; then
    inst_cache_reset
    plan_item "$id"
    case $PLAN_METHOD in
      installed) out '\nEstado: INSTALADO (%s)\n' "${INSTALLED_M[*]}" ;;
      none) out '\nEstado: indisponível neste sistema. %s\n' "$PLAN_NOTE" ;;
      *) out '\nEstado: não instalado. Método previsto: %s (%s) %s\n' "$PLAN_METHOD" "$PLAN_PKG" "$PLAN_NOTE" ;;
    esac
    if [[ $PLAN_METHOD == native ]] && pm_cmd_info "$PLAN_PKG"; then
      out '\nInformações do gerenciador nativo (resumo):\n'
      "${CMD[@]}" 2>/dev/null | head -n 12
    fi
  fi
  line
}

show_history() {
  [[ -s $UI_HISTORY ]] || { info "Nenhuma operação registrada ainda."; return 0; }
  out 'Últimas operações (data, distro, operação, software, método, resultado, código):\n'
  tail -n 30 -- "$UI_HISTORY" | awk -F'\t' '{printf "  %s  %-10s %-14s %-22s %-18s %-8s %s\n", $1,$2,$3,$4,$5,$6,$7}'
}

clean_downloads() {
  local n size
  [[ -d $UI_DOWNLOADS ]] || { info "Nada para limpar."; return 0; }
  n=$(find "$UI_DOWNLOADS" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | wc -l)
  size=$(du -sk -- "$UI_DOWNLOADS" 2>/dev/null | awk '{print $1}')
  if ((n == 0)); then info "A pasta de downloads já está vazia."; return 0; fi
  info "%d arquivo(s) em %s (~%s KB)." "$n" "$UI_DOWNLOADS" "${size:-?}"
  confirm "Apagar esses arquivos baixados?" || return 1
  find "$UI_DOWNLOADS" -mindepth 1 -maxdepth 1 -type f -delete
  ok "Downloads temporários removidos."
}

# =============================================================================
# 14. CONFIGURACAO PERSISTENTE E AUTO-INSTALACAO
# =============================================================================
config_load() {
  local k v
  [[ -r $UI_CONFIG ]] || return 0
  while IFS='=' read -r k v; do # leitura segura: o arquivo NUNCA e executado
    case $k in
      prefer) [[ $v =~ ^(native|flatpak|snap|script)(,(native|flatpak|snap|script))*$ ]] && UI_PREFER=$v ;;
      color) [[ $v =~ ^(auto|never|always)$ ]] && UI_COLOR=$v ;;
      lang) [[ $v =~ ^[a-z]{2}(_[A-Z]{2})?$ ]] && UI_LANG=$v ;;
      update_url) validate_url "$v" && UI_UPDATE_URL=$v ;;
    esac
  done <"$UI_CONFIG"
  return 0
}

config_save() {
  mkdir -p -- "${UI_CONFIG%/*}" 2>/dev/null || return 1
  {
    printf 'prefer=%s\ncolor=%s\nlang=%s\n' "$UI_PREFER" "$UI_COLOR" "$UI_LANG"
    [[ -n $UI_UPDATE_URL ]] && printf 'update_url=%s\n' "$UI_UPDATE_URL"
  } >"$UI_CONFIG"
}

self_path() { realpath -- "$UI_SELF" 2>/dev/null || printf '%s' "$UI_SELF"; }
is_our_script() { head -n 8 -- "$1" 2>/dev/null | grep -q 'UNIVERSAL INSTALLER - Universal Linux Software Manager'; }

self_install() { # [system]
  local src dst dir
  src=$(self_path)
  [[ -r $src ]] || { err "Não foi possível localizar o próprio script."; return 1; }
  if [[ ${1:-} == system ]]; then dir=$UI_BIN_SYSTEM; else dir=$UI_BIN_USER; fi
  dst="$dir/universal-installer"
  if [[ $src == "$dst" ]]; then info "Já está instalado em %s" "$dst"; return 0; fi
  if [[ -e $dst ]]; then confirm_strict "%s já existe. Sobrescrever?" "$dst" || return 1; fi
  if [[ ${1:-} == system ]]; then exec_cmd --priv install -D -m 0755 -- "$src" "$dst"
  else exec_cmd install -D -m 0755 -- "$src" "$dst"; fi || return 1
  ok "Instalado em %s" "$dst"
  case ":$PATH:" in *":$dir:"*) ;; *) warn "%s não está no seu PATH; adicione-o para executar 'universal-installer' de qualquer lugar." "$dir" ;; esac
}

self_uninstall() {
  local dst d
  for d in "$UI_BIN_USER" "$UI_BIN_SYSTEM"; do
    dst="$d/universal-installer"
    [[ -e $dst ]] || continue
    if ! is_our_script "$dst"; then warn "%s não parece ser este programa; ignorado." "$dst"; continue; fi
    confirm "Remover %s?" "$dst" || continue
    if [[ -w $d ]]; then exec_cmd rm -f -- "$dst"; else exec_cmd --priv rm -f -- "$dst"; fi
  done
  if [[ -d $UI_HOME && $UI_HOME == */universal-installer && $UI_HOME != "$HOME" ]]; then
    if confirm_strict "Apagar também logs, histórico e downloads em %s? (AppImages em %s NÃO são apagados)" "$UI_HOME" "$UI_APPIMAGE_DIR"; then
      rm -rf -- "$UI_HOME"
      ok "Dados removidos."
    fi
  fi
}

self_update() {
  local url=${UI_UPDATE_URL:-} sha=${DL_SHA:-} src ver cur
  if [[ -z $url ]]; then
    err "Nenhuma URL de atualização foi configurada (nenhuma URL é presumida)."
    err "Defina UI_UPDATE_URL=https://... (e use --sha256) ou 'update_url=' no arquivo de configuração."
    return 1
  fi
  dl_fetch "$url" "$UI_DOWNLOADS" "$sha" "universal-installer.new.sh" || return 1
  ((UI_DRY_RUN)) && return 0
  bash -n "$DL_FILE" 2>/dev/null || { err "O arquivo baixado tem erros de sintaxe; atualização abortada."; return 1; }
  is_our_script "$DL_FILE" || { err "O arquivo baixado não parece ser o Universal Installer; abortado."; return 1; }
  ver=$(sed -n 's/^readonly UI_VERSION="\(.*\)"$/\1/p' "$DL_FILE" | head -n1)
  cur=$UI_VERSION
  info "Versão atual: %s | versão baixada: %s" "$cur" "${ver:-?}"
  src=$(self_path)
  confirm_strict "Substituir %s pela versão baixada? (será criado um backup .bak)" "$src" || return 1
  cp -p -- "$src" "$src.bak" && install -m 0755 -- "$DL_FILE" "$src" && ok "Atualizado. Backup em %s.bak" "$src"
}

# =============================================================================
# 15. INTERFACE DO TERMINAL
# =============================================================================
print_header() {
  if [[ -t 1 && ${UI_NO_CLEAR:-0} != 1 ]] && have clear; then clear; fi
  printf '%s%s%s\n' "$C_BLD$C_CYN" "UNIVERSAL INSTALLER" "$C_RST"
  printf 'Universal Linux Software Manager  v%s\n' "$UI_VERSION"
  line
  out 'Distribuição:  %s%s\nGerenciador:   %s\nArquitetura:   %s\n' "${OS_NAME:-?}" \
    "$([[ $MANUAL_SELECTION == 1 ]] && echo ' (seleção manual)')" "$(pm_label)" "${ARCH:-?}"
  line
}

SEL_IDX=()
parse_selection() { # "1 3 5-8" total -> SEL_IDX
  local tok a b i total=$2
  local -a toks
  SEL_IDX=()
  read -r -a toks <<<"$1"
  for tok in "${toks[@]}"; do
    if [[ $tok =~ ^[0-9]+$ ]]; then a=$tok b=$tok
    elif [[ $tok =~ ^([0-9]+)-([0-9]+)$ ]]; then a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]}
    else return 1; fi
    ((a >= 1 && b >= a && b <= total)) || return 1
    for ((i = a; i <= b; i++)); do SEL_IDX+=("$i"); done
  done
  ((${#SEL_IDX[@]} > 0))
}

show_item_line() { # numero id
  local mark=" " st=""
  cart_has "$2" && mark="*"
  installed_methods "$2" && st=" ${C_GRN}[instalado]${C_RST}"
  printf '%3d [%s] %-26.26s %-.38s%s\n' "$1" "$mark" "$(cat_name "$2")" "$(cat_field "$2" 3)" "$st"
}

browse_list() { # titulo ids...
  local title=$1 page=0 per=12 total pages cmd arg i start end n
  local -a ids
  shift
  ids=("$@")
  total=${#ids[@]}
  if ((total == 0)); then warn "Nenhum resultado."; pause; return 0; fi
  pages=$(((total + per - 1) / per))
  ensure_inst_cache
  while :; do
    print_header
    printf '%s%s%s\n\n' "$C_BLD" "$title" "$C_RST"
    start=$((page * per))
    end=$((start + per))
    ((end > total)) && end=$total
    for ((i = start; i < end; i++)); do show_item_line $((i + 1)) "${ids[i]}"; done
    out '\nPágina %d/%d | %d item(ns) | Carrinho: %d   (* = no carrinho)\n' "$((page + 1))" "$pages" "$total" "${#CART[@]}"
    out 'Comandos: números/intervalos (ex: 1 3 5-8) selecionam | a = todos | d N = detalhes\n'
    out '          r N = remover do carrinho | n/p = página | v = carrinho | i = instalar | q = voltar\n'
    read -r -p "> " cmd arg || return 0
    case $cmd in
      "") ;;
      q) return 0 ;;
      n) ((page + 1 < pages)) && page=$((page + 1)) ;;
      p) ((page > 0)) && page=$((page - 1)) ;;
      a) cart_add "${ids[@]}" ;;
      v) show_cart; pause ;;
      i) checkout; pause; inst_cache_reset; ensure_inst_cache ;;
      d)
        if [[ $arg =~ ^[0-9]+$ ]] && ((arg >= 1 && arg <= total)); then show_info "${ids[arg - 1]}"; pause
        else warn "Informe o número do item (ex: d 3)."; pause; fi ;;
      r)
        if parse_selection "$arg" "$total"; then
          for n in "${SEL_IDX[@]}"; do cart_remove "${ids[n - 1]}"; done
        else warn "Seleção inválida."; pause; fi ;;
      *)
        if parse_selection "$cmd $arg" "$total"; then
          for n in "${SEL_IDX[@]}"; do cart_add "${ids[n - 1]}"; done
        else warn "Comando ou seleção inválida."; pause; fi ;;
    esac
  done
}

RESOLVED_ID=""
resolve_term() { # termo -> RESOLVED_ID (id exato, unico resultado ou nome exato)
  local t=${1,,} id nm
  RESOLVED_ID=""
  if cat_has "$t"; then RESOLVED_ID=$t; return 0; fi
  catalog_search "$t"
  case ${#SEARCH_RESULTS[@]} in
    0) warn "Nenhum software encontrado para '%s'." "$1"; return 1 ;;
    1) RESOLVED_ID=${SEARCH_RESULTS[0]}; return 0 ;;
  esac
  for id in "${SEARCH_RESULTS[@]}"; do
    nm=$(cat_name "$id")
    if [[ ${nm,,} == "$t" ]]; then RESOLVED_ID=$id; return 0; fi
  done
  warn "'%s' é ambíguo (%d resultados). Use o ID exato; ex.: %s" "$1" "${#SEARCH_RESULTS[@]}" \
    "${SEARCH_RESULTS[0]}, ${SEARCH_RESULTS[1]}"
  return 1
}

menu_quick_install() {
  local line_in t
  local -a amb=()
  print_header
  out 'Digite nomes ou IDs separados por espaço (ex: firefox vlc git). Enter volta.\n'
  read -r -p "> " line_in || return 0
  [[ -n $line_in ]] || return 0
  for t in $line_in; do # divisao por palavras intencional; cada termo e validado
    if resolve_term "$t"; then cart_add "$RESOLVED_ID"
    else
      catalog_search "$t"
      amb+=("${SEARCH_RESULTS[@]}")
    fi
  done
  if ((${#amb[@]})); then
    sort_ids_by_name "${amb[@]}"
    browse_list "Resultados para escolher" "${SEARCH_RESULTS[@]}"
  fi
  if ((${#CART[@]})); then
    checkout
    pause
  fi
}

menu_categories() {
  local c i code
  while :; do
    print_header
    out 'Categorias do catálogo (%d softwares):\n' "${#CAT_IDS[@]}"
    i=1
    for code in "${CAT_ORDER[@]}"; do
      catalog_by_category "$code"
      printf '  [%2d] %s (%d)\n' "$i" "${CAT_NAMES[$code]}" "${#SEARCH_RESULTS[@]}"
      i=$((i + 1))
    done
    printf '  [%2d] %s\n' 13 "$(T 'Todos (ordem alfabética)')"
    out '  [ 0] Voltar\n'
    read -r -p "> " c || return 0
    if [[ $c == 0 || $c == q ]]; then return 0
    elif [[ $c == 13 ]]; then
      sort_ids_by_name "${CAT_IDS[@]}"
      browse_list "Todos os softwares" "${SEARCH_RESULTS[@]}"
    elif [[ $c =~ ^[0-9]+$ ]] && ((c >= 1 && c <= 12)); then
      code=${CAT_ORDER[c - 1]}
      catalog_by_category "$code"
      sort_ids_by_name "${SEARCH_RESULTS[@]}"
      browse_list "${CAT_NAMES[$code]}" "${SEARCH_RESULTS[@]}"
    else warn "Opção inválida."; fi
  done
}

menu_search() {
  local term
  print_header
  out 'Pesquisar por nome, categoria, descrição ou identificador de pacote (Enter lista tudo):\n'
  read -r -p "> " term || return 0
  catalog_search "$term"
  sort_ids_by_name "${SEARCH_RESULTS[@]}"
  browse_list "Resultados da pesquisa: ${term:-todos}" "${SEARCH_RESULTS[@]}"
}

menu_cart() {
  local c n
  while :; do
    print_header
    show_cart
    out '\n[1] Finalizar (instalar)  [2] Remover item  [3] Esvaziar  [0] Voltar\n'
    read -r -p "> " c || return 0
    case $c in
      1) checkout; pause ;;
      2) read -r -p "$(T 'Número do item: ') " n || return 0
        if [[ $n =~ ^[0-9]+$ ]] && ((n >= 1 && n <= ${#CART[@]})); then cart_remove "${CART[n - 1]}"; else warn "Número inválido."; fi ;;
      3) CART=() ;;
      0 | q) return 0 ;;
      *) warn "Opção inválida." ;;
    esac
  done
}

menu_downloads() {
  local c url dir sha f
  while :; do
    print_header
    out 'DOWNLOADS\n[1] Baixar arquivo por URL (https)\n[2] Instalar/abrir arquivo local (.deb, .rpm, AppImage, .zip, .tar.*)\n'
    out '[3] Limpar downloads temporários\n[4] Histórico de operações\n[0] Voltar\n'
    read -r -p "> " c || return 0
    case $c in
      1)
        read -r -p "$(T 'URL: ') " url || return 0
        read -r -p "$(T 'Diretório de destino [Enter = pasta padrão]: ') " dir || return 0
        read -r -p "$(T 'SHA-256 esperado (opcional): ') " sha || return 0
        if dl_fetch "$url" "${dir:-$UI_DOWNLOADS}" "$sha"; then
          if [[ $(detect_format "$DL_FILE") =~ ^(deb|rpm|appimage|zip|tar|tar\.gz|tar\.xz|tar\.bz2)$ ]] &&
            confirm_strict "Instalar/extrair o arquivo agora?"; then
            DL_SHA=$sha install_file "$DL_FILE"
          fi
        fi
        pause ;;
      2)
        read -r -e -p "$(T 'Caminho do arquivo: ') " f || return 0
        f=${f/#\~/$HOME}
        install_file "$f"
        pause ;;
      3) clean_downloads; pause ;;
      4) show_history; pause ;;
      0 | q) return 0 ;;
      *) warn "Opção inválida." ;;
    esac
  done
}

menu_uninstall() {
  local t
  print_header
  out 'Desinstalar software. Digite o nome/ID (Enter lista os instalados):\n'
  read -r -p "> " t || return 0
  if [[ -z $t ]]; then list_installed; pause; return 0; fi
  if resolve_term "$t"; then uninstall_item "$RESOLVED_ID"; fi
  pause
}

check_deps() {
  local c miss=0 n
  out 'Verificação de dependências\n'
  line
  printf '  %-14s %s\n' bash "${BASH_VERSION%%[^0-9.]*} (requer >= 4.4) OK"
  for c in awk sed grep sort df sha256sum realpath od tr find; do
    if have "$c"; then printf '  %-14s OK\n' "$c"
    else printf '  %-14s %sAUSENTE (obrigatório)%s\n' "$c" "$C_RED" "$C_RST"; miss=$((miss + 1)); fi
  done
  if have curl || have wget; then printf '  %-14s OK\n' "curl/wget"
  else printf '  %-14s %sausente: downloads indisponíveis%s\n' "curl/wget" "$C_YEL" "$C_RST"; fi
  if have sudo || have doas || ((UI_EUID == 0)); then printf '  %-14s OK\n' "sudo/doas/root"
  else printf '  %-14s %sausente: operações administrativas falharão%s\n' "sudo/doas" "$C_YEL" "$C_RST"; fi
  for c in tar unzip gzip xz bzip2 dpkg rpm flatpak snap git systemctl; do
    if have "$c"; then printf '  %-14s OK (opcional)\n' "$c"
    else printf '  %-14s não encontrado (opcional)\n' "$c"; fi
  done
  for n in jq dialog whiptail zenity; do
    if have "$n"; then printf '  %-14s presente (não necessário nesta edição)\n' "$n"; fi
  done
  line
  ((miss == 0))
}

menu_settings() {
  local c p
  while :; do
    print_header
    out 'CONFIGURAÇÕES\n[1] Alternar cores (atual: %s)\n[2] Ordem dos métodos de instalação (atual: %s)\n' "$UI_COLOR" "$UI_PREFER"
    out '[3] Atualizar índice de pacotes\n[4] Redefinir distribuição (automática/manual)\n[5] Verificar dependências\n'
    out '[6] Salvar configurações\n[7] Instalar este programa no sistema do usuário (~/.local/bin)\n[0] Voltar\n'
    read -r -p "> " c || return 0
    case $c in
      1) if [[ $UI_COLOR == never ]]; then UI_COLOR=auto; else UI_COLOR=never; fi; setup_colors ;;
      2)
        out '  [1] nativo > flatpak > snap > script (padrão)\n  [2] flatpak > nativo > snap > script\n'
        out '  [3] somente nativo\n  [4] nativo > snap > flatpak > script\n'
        read -r -p "> " p || return 0
        case $p in
          1) UI_PREFER="native,flatpak,snap,script" ;;
          2) UI_PREFER="flatpak,native,snap,script" ;;
          3) UI_PREFER="native" ;;
          4) UI_PREFER="native,snap,flatpak,script" ;;
          *) warn "Opção inválida." ;;
        esac ;;
      3) refresh_index; pause ;;
      4) startup_screen force; pause ;;
      5) check_deps; pause ;;
      6) config_save && ok "Configurações salvas em %s" "$UI_CONFIG"; pause ;;
      7) self_install; pause ;;
      0 | q) return 0 ;;
      *) warn "Opção inválida." ;;
    esac
  done
}

startup_screen() { # tela inicial: detectar automaticamente ou selecionar manualmente
  local c
  [[ ${1:-} == force || -t 0 ]] || return 0
  while :; do
    print_header
    if [[ -n $REAL_PM ]]; then out 'Sistema detectado: %s (%s)\n\n' "$REAL_NAME" "$(pm_label)"
    else warn "Não foi possível identificar o gerenciador de pacotes deste sistema."; fi
    out '[1] Detectar automaticamente\n[2] Selecionar distribuição manualmente\n'
    read -r -p "> " c || return 0
    case $c in
      1) detect_system && return 0
        warn "Detecção automática falhou. Use a seleção manual."; pause ;;
      2) select_distro_manual && return 0
        pause ;;
      *) warn "Opção inválida." ;;
    esac
  done
}

menu_main() {
  local c
  while :; do
    print_header
    out '[1] Instalar aplicativos\n[2] Explorar catálogo\n[3] Pesquisar software\n[4] Downloads\n'
    out '[5] Instalação em lote (carrinho: %d)\n[6] Softwares instalados\n[7] Atualizar sistema\n' "${#CART[@]}"
    out '[8] Desinstalar software\n[9] Configurações\n[0] Sair\n'
    read -r -p "> " c || {
      printf '\n'
      return 0
    }
    case $c in
      1) require_ready && menu_quick_install ;;
      2) menu_categories ;;
      3) menu_search ;;
      4) menu_downloads ;;
      5) menu_cart ;;
      6) require_ready && { list_installed; pause; } ;;
      7) system_update; pause ;;
      8) require_ready && menu_uninstall ;;
      9) menu_settings ;;
      0 | q) return 0 ;;
      *) warn "Opção inválida." ;;
    esac
  done
}

# =============================================================================
# 16. CLI (linha de comando)
# =============================================================================
usage() {
  cat <<EOF
$UI_NAME $UI_VERSION - gerenciador universal de software para Linux

Uso: $(basename "$UI_SELF") [opções] [comando] [argumentos]

Sem comando, abre o menu interativo.

Comandos:
  detect                 mostra a distribuição, família e gerenciador detectados
  list [categoria]       lista o catálogo (categorias: ${CAT_ORDER[*]})
  search TERMO           pesquisa por nome, categoria, descrição ou pacote
  info ID                detalhes de um software e método previsto
  install ID|NOME...     instala em lote (mostra o plano e pede confirmação)
  remove ID|NOME...      desinstala (sem remover dependências automaticamente)
  upgrade ID|NOME...     atualiza aplicativos específicos
  update-system          atualiza o sistema com o gerenciador nativo
  installed              lista o que do catálogo está instalado
  download URL           baixa um arquivo (https) com verificação opcional
  install-file ARQUIVO   instala .deb, .rpm, AppImage ou extrai .zip/.tar.*
  history                histórico de operações
  clean                  limpa downloads temporários
  deps                   verifica dependências
  selftest               executa os testes automatizados (com mocks)
  install-self           instala este script em ~/.local/bin (--system: /usr/local/bin)
  uninstall-self         remove este script do sistema
  update-self            atualiza a partir de UI_UPDATE_URL (+ --sha256)
  docs                   documentação resumida (segurança, distros, limitações)

Opções:
  -y, --yes              assume "sim" nas confirmações do plano (não autoriza scripts nem sobrescrita)
  -n, --dry-run          simula: mostra os comandos sem executar
      --distro FAMILIA   seleção manual: debian|arch|fedora|suse|alpine|void|gentoo
      --sha256 HEX       checksum esperado (download, install-file, update-self)
      --dir DIR          diretório de destino do download
      --system           com install-self: instala em /usr/local/bin
      --no-color         desativa cores        --ascii   saída sem acentos
      --allow-http       permite http:// (inseguro; padrão: apenas https)
  -h, --help             esta ajuda            -V, --version   versão
EOF
}

show_docs() {
  cat <<'EOF'
UNIVERSAL INSTALLER - resumo de documentação

FUNCIONALIDADES
  Detecção por /etc/os-release (ID, ID_LIKE) com fallback por gerenciador;
  seleção manual validada contra o sistema real; catálogo de 200 softwares em
  12 categorias; pesquisa; carrinho; instalação em lote com isolamento de falhas;
  downloads com checksum; DEB, RPM, AppImage, Flatpak, Snap, ZIP/TAR; remoção,
  atualização, histórico, logs e testes automatizados com mocks.

FAMÍLIAS RECONHECIDAS
  Debian (apt): Debian, Ubuntu, Mint, Pop!_OS, Zorin, elementary, KDE neon, MX,
    Kali, Raspberry Pi OS.   Arch (pacman): Arch, Manjaro, EndeavourOS, Garuda,
    CachyOS, ArcoLinux.   Fedora/RHEL (dnf/yum): Fedora, Nobara, Rocky, Alma,
    RHEL, CentOS Stream.   SUSE (zypper): Leap, Tumbleweed, SLE.
    Alpine (apk), Void (xbps), Gentoo (emerge).

SEGURANÇA
  Sem eval; comandos em arrays; URLs validadas (https, sem credenciais embutidas);
  sudo apenas nos comandos que precisam; nada baixado é executado diretamente:
  scripts são salvos, exibidos e só rodam com autorização interativa (--yes NÃO
  autoriza scripts nem sobrescrita de arquivos); não adiciona repositórios de
  terceiros sem pedir (Flathub exige confirmação); não usa permissão 777;
  desinstalações nunca removem dependências automaticamente; logs sem segredos.

LIMITAÇÕES (leia antes de confiar)
  * O suporte a cada distribuição vem do mapeamento de pacotes do catálogo e da
    lógica dos adaptadores. Os testes automatizados usam MOCKS (nenhum pacote
    real é instalado) e a execução real foi verificada apenas em Ubuntu.
    Não declare suporte funcional a uma distro sem testá-la nela.
  * Nomes de pacote variam por versão; cada nome é validado pelo gerenciador em
    tempo de execução e, se ausente, o item aparece como indisponível.
  * Softwares proprietários (Chrome, Discord, Steam...) dependem de Flatpak/Snap
    ou de repositórios que esta ferramenta NÃO adiciona sozinha.
  * Nenhuma URL de download direta é embutida: apenas scripts oficiais
    (rustup, bun, deno, docker, tailscale, dotnet) e o repositório Flathub.
  * Pacman: não há 'pacman -Sy' isolado (evita atualização parcial).
  * Snap exige snapd ativo; esta ferramenta não instala o snapd.
  * Arquitetura: verificada em .deb/.rpm; o catálogo não registra arquitetura
    por item (o gerenciador do sistema recusa pacotes incompatíveis).
EOF
}

cli_apply_distro() {
  case $1 in
    debian | arch | fedora | suse | alpine | void | gentoo) apply_selection "$1" "$1" "Seleção manual ($1)" ;;
    *) err "Família desconhecida: %s (use debian|arch|fedora|suse|alpine|void|gentoo)" "$1"; return 1 ;;
  esac
}

cli_resolve_all() { # termos... -> CLI_IDS
  local t rc=0
  CLI_IDS=()
  for t in "$@"; do
    if resolve_term "$t"; then CLI_IDS+=("$RESOLVED_ID"); else rc=1; fi
  done
  return $rc
}
CLI_IDS=()

cmd_detect() {
  out 'Distribuição: %s\nID: %s | ID_LIKE: %s | Versão: %s\nFamília: %s\nGerenciador: %s\nArquitetura: %s\n' \
    "$OS_NAME" "${OS_ID:-?}" "${REAL_LIKE:--}" "${REAL_VER:--}" "${OS_FAMILY:-?}" "$(pm_label)" "$ARCH"
  [[ -n $PM ]]
}

cmd_list() {
  local id code=${1:-}
  if [[ -n $code ]]; then
    [[ -n ${CAT_NAMES[$code]:-} ]] || { err "Categoria desconhecida: %s" "$code"; return 1; }
    catalog_by_category "$code"
  else catalog_search ""; fi
  sort_ids_by_name "${SEARCH_RESULTS[@]}"
  for id in "${SEARCH_RESULTS[@]}"; do
    printf '%-26s %-28.28s %-6s %s\n' "$id" "$(cat_name "$id")" "$(cat_field "$id" 2)" "$(cat_field "$id" 3)"
  done
  out '\n%d item(ns)\n' "${#SEARCH_RESULTS[@]}"
}

main() {
  local cmd="" system_flag=0 distro="" id
  local -a args=()
  while (($#)); do
    case $1 in
      -h | --help) CMD_HELP=1 ;;
      -V | --version) printf '%s %s\n' "$UI_NAME" "$UI_VERSION"; exit 0 ;;
      -y | --yes) UI_ASSUME_YES=1 ;;
      -n | --dry-run) UI_DRY_RUN=1 ;;
      --no-color) UI_COLOR=never ;;
      --ascii) UI_ASCII=2 ;;
      --allow-http) UI_ALLOW_HTTP=1 ;;
      --system) system_flag=1 ;;
      --distro) shift; distro=${1:-} ;;
      --sha256) shift; DL_SHA=${1:-} ;;
      --dir) shift; DL_DIR=${1:-} ;;
      --) shift; args+=("$@"); break ;;
      -*) err "Opção desconhecida: %s" "$1"; usage >&2; exit 2 ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  setup_colors
  catalog_load
  if ((CMD_HELP)); then usage; exit 0; fi
  cmd=${args[0]:-}
  [[ -n $cmd ]] && args=("${args[@]:1}")
  case $cmd in
    docs) show_docs; exit 0 ;;
    selftest) run_selftest; exit $? ;;
  esac
  if ((UI_ASCII == 0)); then detect_ascii_mode; fi
  config_load
  setup_colors
  init_dirs
  trap 'printf "\n"; warn "Interrompido pelo usuário."; exit 130' INT
  detect_system
  [[ -n $distro ]] && { cli_apply_distro "$distro" || exit 1; }
  case $cmd in
    "")
      if [[ ! -t 0 ]]; then usage >&2; exit 2; fi
      startup_screen
      menu_main ;;
    detect) cmd_detect ;;
    list) cmd_list "${args[0]:-}" ;;
    search)
      catalog_search "${args[*]:-}"
      sort_ids_by_name "${SEARCH_RESULTS[@]}"
      for id in "${SEARCH_RESULTS[@]}"; do printf '%-26s %s\n' "$id" "$(cat_name "$id")"; done ;;
    info) ((${#args[@]})) || die "Informe o ID."; resolve_term "${args[0]}" && show_info "$RESOLVED_ID" ;;
    install)
      ((${#args[@]})) || die "Informe ao menos um software."
      cli_resolve_all "${args[@]}" || exit 1
      checkout "${CLI_IDS[@]}" ;;
    remove)
      ((${#args[@]})) || die "Informe ao menos um software."
      require_ready || exit 1
      cli_resolve_all "${args[@]}" || exit 1
      for id in "${CLI_IDS[@]}"; do uninstall_item "$id"; done ;;
    upgrade)
      require_ready || exit 1
      cli_resolve_all "${args[@]}" || exit 1
      for id in "${CLI_IDS[@]}"; do upgrade_item "$id"; done ;;
    update-system) system_update ;;
    installed) require_ready && list_installed ;;
    download)
      ((${#args[@]})) || die "Informe a URL."
      dl_fetch "${args[0]}" "${DL_DIR:-$UI_DOWNLOADS}" "$DL_SHA" ;;
    install-file)
      ((${#args[@]})) || die "Informe o arquivo."
      require_ready || exit 1
      install_file "${args[0]}" ;;
    history) show_history ;;
    clean) clean_downloads ;;
    deps) check_deps ;;
    install-self) if ((system_flag)); then self_install system; else self_install; fi ;;
    uninstall-self) self_uninstall ;;
    update-self) self_update ;;
    *) err "Comando desconhecido: %s" "$cmd"; usage >&2; exit 2 ;;
  esac
}
CMD_HELP=0

# =============================================================================
# 17. TESTES AUTOMATIZADOS (mocks: nenhum pacote real e instalado)
#     Execute: bash universal-installer.sh selftest
# =============================================================================
T_PASS=0 T_FAIL=0 ST_DIR=""

t_report() { # ok|fail descricao [detalhe]
  if [[ $1 == ok ]]; then
    T_PASS=$((T_PASS + 1))
    printf '  %s[ok]%s    %s\n' "$C_GRN" "$C_RST" "$2"
  else
    T_FAIL=$((T_FAIL + 1))
    printf '  %s[FALHA]%s %s %s\n' "$C_RED" "$C_RST" "$2" "${3:-}"
  fi
}
t_ok() { local d=$1; shift; if "$@" >/dev/null 2>&1; then t_report ok "$d"; else t_report fail "$d" "(esperava sucesso)"; fi; }
t_fail() { local d=$1; shift; if "$@" >/dev/null 2>&1; then t_report fail "$d" "(esperava falha)"; else t_report ok "$d"; fi; }
t_eq() { if [[ $2 == "$3" ]]; then t_report ok "$1"; else t_report fail "$1" "(esperado '$2', obtido '$3')"; fi; }
t_has() { local d=$1 needle=$2 x; shift 2; for x in "$@"; do [[ $x == "$needle" ]] && { t_report ok "$d"; return; }; done; t_report fail "$d" "('$needle' ausente)"; }
src_has() { grep -vE '^[[:space:]]*#' "$(self_path)" | grep -qE "$1"; }
log_has() { grep -q -- "$1" "$ST_DIR/log"; }
log_count() { grep -c -- "$1" "$ST_DIR/log"; }

make_mocks() { # diretorio
  local d=$1 n
  mkdir -p "$d/bin"
  cat >"$d/bin/mock" <<'MOCK'
#!/bin/sh
n=$(basename "$0"); d="$MOCK_DIR"
echo "$n $*" >> "$d/log"
has() { grep -Fxq -- "$1" "$d/$2" 2>/dev/null; }
last() { for a in "$@"; do :; done; printf '%s' "$a"; }
pkgs_of() { for a in "$@"; do case "$a" in -*|install|add|update|upgrade|remove|del|refresh) ;; *) echo "$a";; esac; done; }
failing() { for a in "$@"; do if has "$a" fail; then return 0; fi; done; return 1; }
case "$n" in
  sudo) shift; [ "$1" = "--" ] && shift; exec "$@" ;;
  apt-cache) p=$(last "$@"); if has "$p" avail; then echo "  Candidate: 1.0"; else echo "  Candidate: (none)"; fi ;;
  dpkg-query) p=$(last "$@")
    case "$p" in -f*) while read -r l; do echo "ii  $l"; done < "$d/installed" ;;
      *) if has "$p" installed; then printf 'ii '; else exit 1; fi ;; esac ;;
  apt-get) if failing "$@"; then exit 100; fi
    case "$*" in *install*) pkgs_of "$@" >> "$d/installed" ;; esac ;;
  pacman) case "$1" in
      -Si) has "$2" avail || exit 1 ;;
      -Qq) if [ $# -ge 2 ]; then has "$2" installed || exit 1; else cat "$d/installed"; fi ;;
      -S) if failing "$@"; then exit 1; fi; pkgs_of "$@" >> "$d/installed" ;; esac ;;
  dnf|yum) case "$*" in
      *"list --available"*) has "$(last "$@")" avail || exit 1 ;;
      *install*) if failing "$@"; then exit 1; fi; pkgs_of "$@" >> "$d/installed" ;; esac ;;
  rpm) case "$1" in -q) has "$2" installed || exit 1 ;; -qa) cat "$d/installed" ;; esac ;;
  zypper) case "$*" in
      *" info "*) has "$(last "$@")" avail || exit 1 ;;
      *install*) if failing "$@"; then exit 1; fi; pkgs_of "$@" >> "$d/installed" ;; esac ;;
  apk) case "$1" in
      search) p=$(last "$@"); has "$p" avail && echo "$p-1.0" ;;
      info) if [ "$2" = "-e" ]; then has "$3" installed || exit 1; else cat "$d/installed"; fi ;;
      add) if failing "$@"; then exit 1; fi; pkgs_of "$@" >> "$d/installed" ;; esac ;;
  xbps-query) case "$1" in
      -R) has "$2" avail || exit 1 ;;
      -l) while read -r l; do echo "ii $l-1.0_1 desc"; done < "$d/installed" ;;
      *) has "$1" installed || exit 1 ;; esac ;;
  xbps-install) if failing "$@"; then exit 1; fi; pkgs_of "$@" >> "$d/installed" ;;
  portageq) case "$1" in best_visible) has "$3" avail || exit 1 ;; has_version) has "$3" installed || exit 1 ;; esac ;;
  emerge) if failing "$@"; then exit 1; fi; pkgs_of "$@" >> "$d/installed" ;;
  curl) case "$*" in
      *-sIL*) printf 'HTTP/2 200\r\nContent-Length: 13\r\n\r\n' ;;
      *) o=""; while [ $# -gt 0 ]; do if [ "$1" = "--output" ]; then o="$2"; fi; shift; done
         printf 'mock-content\n' > "$o" ;; esac ;;
esac
exit 0
MOCK
  chmod +x "$d/bin/mock"
  for n in apt-get apt-cache dpkg-query pacman dnf yum rpm zypper apk xbps-install xbps-query \
    xbps-remove portageq emerge sudo curl; do ln -sf mock "$d/bin/$n"; done
  : >"$d/avail"; : >"$d/installed"; : >"$d/fail"; : >"$d/log"
}

selftest_body() {
  local d row rid rlike rfam rpm id n code pm exp got f good bad
  ST_DIR=$(mktemp -d) || return 1
  d=$ST_DIR
  export MOCK_DIR="$d"
  make_mocks "$d"
  export HOME="$d/home"
  mkdir -p "$HOME"
  UI_HOME="$d/ui" UI_DOWNLOADS="$d/ui/downloads" UI_LOG_FILE="$d/ui/logs/universal-installer.log"
  UI_HISTORY="$d/ui/history.tsv" UI_CONFIG="$d/cfg/config" UI_APPIMAGE_DIR="$d/Apps"
  UI_BIN_USER="$d/bin-user" UI_BIN_SYSTEM="$d/sys-bin"
  UI_NO_CLEAR=1 UI_COLOR=never UI_ASSUME_YES=0 UI_DRY_RUN=0 UI_EUID=0 UI_ASCII=0
  setup_colors
  init_dirs
  PATH="$d/bin:$PATH"
  catalog_load
  out '\nUniversal Installer - testes automatizados (mocks)\n'
  line

  out '\n[Detecção de distribuições]\n'
  local -a rows=(
    "debian||debian|apt" "ubuntu|debian|debian|apt" "linuxmint|ubuntu debian|debian|apt"
    "pop|ubuntu debian|debian|apt" "zorin|ubuntu debian|debian|apt" "elementary|ubuntu|debian|apt"
    "neon|ubuntu debian|debian|apt" "mx|debian|debian|apt" "kali|debian|debian|apt"
    "raspbian|debian|debian|apt" "arch||arch|pacman" "manjaro|arch|arch|pacman"
    "endeavouros|arch|arch|pacman" "garuda|arch|arch|pacman" "cachyos|arch|arch|pacman"
    "arcolinux|arch|arch|pacman" "fedora||fedora|dnf" "nobara|rhel centos fedora|fedora|dnf"
    "rocky|rhel centos fedora|fedora|dnf" "almalinux|rhel centos fedora|fedora|dnf"
    "rhel|fedora|fedora|dnf" "centos|rhel fedora|fedora|dnf" "opensuse-leap|suse opensuse|suse|zypper"
    "opensuse-tumbleweed|suse opensuse|suse|zypper" "sles|suse|suse|zypper" "alpine||alpine|apk"
    "void||void|xbps" "gentoo||gentoo|emerge" "distro-desconhecida|arch|arch|pacman"
  )
  for row in "${rows[@]}"; do
    IFS='|' read -r rid rlike rfam rpm <<<"$row"
    printf 'ID=%s\nID_LIKE="%s"\nVERSION_ID="1"\nPRETTY_NAME="Teste %s"\n' "$rid" "$rlike" "$rid" >"$d/os-release"
    UI_OS_RELEASE="$d/os-release" detect_system
    t_eq "detecta $rid" "$rfam/$rpm" "$OS_FAMILY/$PM"
  done
  UI_OS_RELEASE="$d/inexistente" detect_system
  t_eq "fallback por gerenciador (sem os-release)" "debian/apt" "$OS_FAMILY/$PM"
  UI_HIDE_CMDS="dnf" REAL_FAMILY=fedora
  t_eq "fedora usa yum quando dnf ausente" "yum" "$(UI_HIDE_CMDS=dnf detect_pm_for_family fedora)"
  UI_HIDE_CMDS=""

  out '\n[Seleção manual]\n'
  REAL_FAMILY=debian REAL_PM=apt
  t_ok "manual: debian em sistema debian" validate_selection debian
  t_fail "manual: arch bloqueado em sistema debian" validate_selection arch
  REAL_FAMILY="" REAL_PM=""
  UI_HIDE_CMDS="pacman"
  t_fail "manual: gerenciador ausente bloqueia" validate_selection arch
  UI_HIDE_CMDS=""
  apply_selection arch arch "Arch Linux (teste)" >/dev/null 2>&1
  t_eq "manual: aplica família/gerenciador" "arch/pacman/1" "$OS_FAMILY/$PM/$MANUAL_SELECTION"
  t_fail "família desconhecida rejeitada" cli_apply_distro "inventada"

  out '\n[Catálogo]\n'
  t_eq "200 entradas" 200 "${#CAT_IDS[@]}"
  t_eq "sem linhas inválidas ou duplicadas" 0 "$CATALOG_BAD"
  t_eq "ids únicos" 200 "$(printf '%s\n' "${CAT_IDS[@]}" | sort -u | wc -l)"
  local -A want=([nav]=15 [dev]=30 [lang]=20 [game]=15 [media]=20 [office]=15 [sys]=25 [net]=20 [comm]=15 [hw]=10 [arch]=10 [virt]=5)
  for code in "${CAT_ORDER[@]}"; do
    catalog_by_category "$code"
    t_eq "categoria $code" "${want[$code]}" "${#SEARCH_RESULTS[@]}"
  done
  n=0
  for id in "${CAT_IDS[@]}"; do
    f=0
    for pm in 4 5 6 7 8 9 10 11 12 13; do [[ $(cat_field "$id" "$pm") != - ]] && f=1; done
    [[ $(cat_field "$id" 14) != - ]] && f=1
    ((f)) || n=$((n + 1))
  done
  t_eq "toda entrada tem método de instalação ou fonte oficial" 0 "$n"
  n=0
  for id in "${CAT_IDS[@]}"; do
    f=$(cat_field "$id" 13)
    [[ $f == - ]] || validate_url "$f" || n=$((n + 1))
  done
  t_eq "URLs de scripts são https válidas" 0 "$n"
  for id in google-chrome firefox chromium brave opera vivaldi tor-browser vscode vscodium git gh gcc 'g++' clang \
    cmake make ninja gdb valgrind neovim vim emacs android-studio intellij-idea pycharm eclipse qtcreator codeblocks \
    geany sublime-text docker podman distrobox kubectl terraform ansible postman python nodejs deno bun openjdk php \
    ruby go rust kotlin dart dotnet-sdk mono perl lua r-base gcc-runtime postgresql mariadb steam lutris heroic bottles \
    wine protonup-qt prism-launcher luanti retroarch mangohud gamescope gamemode itch vlc mpv obs-studio kdenlive \
    shotcut blender gimp krita inkscape darktable audacity ardour handbrake ffmpeg imagemagick losslesscut lmms \
    musescore rawtherapee simplescreenrecorder libreoffice onlyoffice thunderbird evolution okular evince calibre \
    joplin obsidian zettlr zotero xournalpp foliate wps-office standard-notes htop btop fastfetch neofetch curl wget \
    jq unzip p7zip rsync timeshift gparted kde-partition-manager bleachbit stacer flatseal mission-center ncdu tree \
    screen tmux fzf ripgrep fd bat wireshark nmap tcpdump traceroute mtr netcat openssh openvpn wireguard tailscale \
    rustscan nikto zaproxy lynis fail2ban ufw firewalld testssl dnsutils whois discord telegram signal element slack \
    zoom jitsi qbittorrent transmission kdeconnect warpinator localsend pidgin hexchat vesktop mesa-utils \
    vulkan-tools amd-firmware nvidia-drivers nvidia-container-toolkit lm-sensors smartmontools fwupd inxi lshw ark \
    file-roller peazip xarchiver borgbackup restic rclone duplicati cryptomator veracrypt qemu kvm virtualbox \
    virt-manager lxd; do
    cat_has "$id" || t_report fail "entrada obrigatória ausente: $id"
  done
  t_report ok "entradas sugeridas pelo projeto presentes"

  out '\n[Pesquisa]\n'
  catalog_search firefox; t_has "pesquisa por nome" firefox "${SEARCH_RESULTS[@]}"
  catalog_search "docker.io"; t_has "pesquisa por identificador de pacote" docker "${SEARCH_RESULTS[@]}"
  catalog_search "NAVEGADORES"; t_eq "pesquisa por categoria (sem diferenciar maiúsculas)" 15 "${#SEARCH_RESULTS[@]}"
  catalog_search "editor de vídeo"; t_has "pesquisa por descrição" kdenlive "${SEARCH_RESULTS[@]}"
  catalog_search "zzz-inexistente"; t_eq "pesquisa sem resultado" 0 "${#SEARCH_RESULTS[@]}"
  parse_selection "1 3 5-7" 10; t_eq "seleção múltipla com intervalo" "1 3 5 6 7" "${SEL_IDX[*]}"
  t_fail "seleção fora do intervalo rejeitada" parse_selection "11" 10
  t_fail "seleção maliciosa rejeitada" parse_selection '1;rm' 10

  out '\n[Mapeamento de pacotes por distribuição]\n'
  printf 'firefox-esr\ngit\nhtop\ndev-vcs/git\nMozillaFirefox\n' >"$d/avail"
  : >"$d/installed"
  PM=apt; inst_cache_reset; resolve_native firefox
  t_eq "apt: alternativa firefox-esr quando firefox não existe" "firefox-esr" "$RESOLVED_PKG"
  PM=zypper; inst_cache_reset; resolve_native firefox
  t_eq "zypper: nome próprio MozillaFirefox" "MozillaFirefox" "$RESOLVED_PKG"
  PM=zypper; resolve_native htop; t_eq "'=' vira o próprio id" "htop" "$RESOLVED_PKG"
  PM=emerge; resolve_native git; t_eq "emerge: átomo categoria/pacote" "dev-vcs/git" "$RESOLVED_PKG"
  PM=apt; t_fail "'-' = sem pacote nativo (google-chrome)" resolve_native google-chrome
  printf 'firefox\n' >"$d/installed"; inst_cache_reset
  resolve_native firefox; t_eq "já instalado tem prioridade" "firefox/installed" "$RESOLVED_PKG/$RESOLVED_STATE"
  : >"$d/installed"; inst_cache_reset

  out '\n[Adaptadores dos gerenciadores]\n'
  local -A ex=([apt]="apt-get install -y a b" [pacman]="pacman -S --needed --noconfirm a b" [dnf]="dnf install -y a b"
    [yum]="yum install -y a b" [zypper]="zypper --non-interactive install a b" [apk]="apk add a b"
    [xbps]="xbps-install -S -y a b" [emerge]="emerge --noreplace --verbose a b")
  for pm in apt pacman dnf yum zypper apk xbps emerge; do
    PM=$pm; pm_cmd_install a b; t_eq "comando de instalação: $pm" "${ex[$pm]}" "${CMD[*]}"
    pm_cmd_remove a; got="${CMD[*]}"
    if [[ $got =~ (autoremove|purge|-Rs|-Rns|--recursive|--unmerge| -C ) ]]; then t_report fail "remoção segura: $pm" "($got)"
    else t_report ok "remoção não leva dependências: $pm"; fi
  done
  PM=pacman; t_fail "pacman: sem 'upgrade' de pacote isolado" pm_cmd_upgrade_pkgs a
  t_fail "pacman: sem refresh isolado (-Sy)" pm_cmd_refresh

  out '\n[Segurança]\n'
  t_ok "https válido" validate_url "https://example.org/a/b.tar.gz?x=1"
  t_fail "http recusado" validate_url "http://example.org/a"
  t_fail "file:// recusado" validate_url "file:///etc/passwd"
  t_fail "espaço na URL recusado" validate_url "https://example.org/a b"
  t_fail "substituição de comando recusada" validate_url 'https://example.org/$(id)'
  t_fail "ponto-e-vírgula recusado" validate_url 'https://example.org/a;rm'
  t_fail "credenciais embutidas recusadas" validate_url "https://user:pw@example.org/"
  UI_ALLOW_HTTP=1; t_ok "http só com --allow-http" validate_url "http://example.org/a"; UI_ALLOW_HTTP=0
  t_ok "id válido" validate_id "g++"
  t_fail "id com .. recusado" validate_id "../x"
  t_fail "id com maiúsculas/espaço recusado" validate_id "A b"
  t_ok "nome de pacote válido" validate_pkg_name "dev-vcs/git"
  t_fail "nome de pacote com opção recusado" validate_pkg_name "--force"
  t_eq "safe_filename remove caminho" "passwd" "$(safe_filename '../../etc/passwd')"
  [[ $(safe_filename 'a b$(x);.sh') =~ ^[A-Za-z0-9._+-]+$ ]] && t_report ok "safe_filename sem caracteres perigosos" || t_report fail "safe_filename"
  t_fail "destino /etc recusado" validate_dest_dir /etc
  t_fail "destino relativo recusado" validate_dest_dir relativo/dir
  t_fail "destino com .. recusado" validate_dest_dir /tmp/x/../etc
  t_ok "destino em /home aceito" validate_dest_dir /home/usuario/Downloads
  t_ok "sha256 válido" validate_sha256 "$(printf 'a%.0s' {1..64})"
  t_fail "sha256 curto recusado" validate_sha256 abc
  t_fail "o código não usa eval" src_has '(^|[^[:alnum:]_])ev''al[[:space:]]'
  t_fail "o código não envia conteúdo baixado para um shell" src_has '\|[[:space:]]*(ba|z)?sh([[:space:]]|$)'
  t_fail "o código não usa permissão 777" src_has 'chmod[[:space:]]+(-R[[:space:]]+)?777'
  t_eq "mensagens iniciadas por '--' não quebram o printf" "--- x ---" "$(out '--- x ---\n')"
  t_eq "redact oculta segredos" "x password=[REDACTED] y" "$(redact 'x password=abc123 y')"
  UI_EUID=1000; : >"$d/log"; run_priv true
  t_ok "não-root usa sudo apenas no comando" log_has 'sudo -- true'
  UI_EUID=0; : >"$d/log"; run_priv true
  t_fail "root não chama sudo" log_has 'sudo'
  UI_DRY_RUN=1; : >"$d/log"; exec_cmd --priv apt-get install -y x >/dev/null
  t_fail "dry-run não executa comandos" log_has 'apt-get install'
  UI_DRY_RUN=0

  out '\n[Instalação em lote (mocks)]\n'
  OS_FAMILY=debian OS_NAME="Teste" OS_ID=teste PM=apt UI_ASSUME_YES=1 UI_PREFER="native"
  printf 'git\nhtop\ntmux\n' >"$d/avail"; : >"$d/installed"; : >"$d/fail"; : >"$d/log"
  checkout git htop google-chrome >/dev/null 2>&1
  t_ok "APT: lote único com git e htop" log_has 'apt-get install -y git htop'
  t_eq "indisponível não gera comando" 0 "$(log_count 'google-chrome')"
  : >"$d/log"; checkout git htop >/dev/null 2>&1
  t_fail "já instalados são ignorados" log_has 'apt-get install'
  : >"$d/installed"; : >"$d/log"; printf 'htop\n' >"$d/fail"; printf 'git\nhtop\ntmux\n' >"$d/avail"
  checkout git htop tmux >/dev/null 2>&1; got=$?
  t_ok "falha em lote isola o item (git instalado)" grep -qx git "$d/installed"
  t_ok "falha em lote isola o item (tmux instalado)" grep -qx tmux "$d/installed"
  t_fail "item com falha não é registrado como instalado" grep -qx htop "$d/installed"
  t_eq "código de saída indica falha parcial" 1 "$((got != 0))"
  t_ok "falha registrada no histórico" grep -q "FALHOU" "$UI_HISTORY"
  : >"$d/fail"; : >"$d/installed"; : >"$d/log"; UI_DRY_RUN=1
  checkout git >/dev/null 2>&1; UI_DRY_RUN=0
  t_fail "dry-run do lote não instala" log_has 'apt-get install'
  PM=pacman OS_FAMILY=arch; printf 'gcc\n' >"$d/avail"; : >"$d/log"; inst_cache_reset
  checkout gcc 'g++' >/dev/null 2>&1
  t_ok "pacman: pacotes duplicados são unificados" grep -qx 'pacman -S --needed --noconfirm gcc' "$d/log"
  CART=(); cart_add git git inexistente-xyz
  t_eq "carrinho ignora duplicado e id inválido" 1 "${#CART[@]}"
  cart_remove git; t_eq "carrinho remove item" 0 "${#CART[@]}"
  PM=apt OS_FAMILY=debian; printf 'htop\n' >"$d/installed"; : >"$d/log"; inst_cache_reset
  uninstall_item htop >/dev/null 2>&1
  t_ok "remoção usa 'remove' (sem purge/autoremove)" log_has 'apt-get remove -y htop'
  t_fail "componentes essenciais protegidos" uninstall_item python

  out '\n[Downloads e formatos]\n'
  UI_ASSUME_YES=0
  dl_fetch "https://example.org/a/file.tar.gz" "$UI_DOWNLOADS" "" >/dev/null 2>&1 </dev/null
  t_ok "download concluído" test -s "$UI_DOWNLOADS/file.tar.gz"
  good=$(sha256sum "$UI_DOWNLOADS/file.tar.gz" | awk '{print $1}')
  bad=$(printf '0%.0s' {1..64})
  dl_fetch "https://example.org/a/file.tar.gz" "$UI_DOWNLOADS" "$good" >/dev/null 2>&1 </dev/null
  t_fail "não sobrescreve sem autorização" dl_fetch "https://example.org/a/file.tar.gz" "$UI_DOWNLOADS" "$good" </dev/null
  rm -f "$UI_DOWNLOADS/file.tar.gz"
  t_ok "checksum correto aceito" dl_fetch "https://example.org/a/file.tar.gz" "$UI_DOWNLOADS" "$good" </dev/null
  rm -f "$UI_DOWNLOADS/file.tar.gz"
  t_fail "checksum errado rejeitado" dl_fetch "https://example.org/a/file.tar.gz" "$UI_DOWNLOADS" "$bad" </dev/null
  t_fail "checksum errado não deixa arquivo" test -e "$UI_DOWNLOADS/file.tar.gz"
  t_fail "download via http recusado" dl_fetch "http://example.org/x.zip" "$UI_DOWNLOADS" "" </dev/null
  t_fail "destino protegido recusado" dl_fetch "https://example.org/x.zip" /etc "" </dev/null
  printf '!<arch>\n' >"$d/f1.bin"; printf '\xed\xab\xee\xdb' >"$d/f2.bin"
  printf '\x7fELF\0\0\0\0AI\x02' >"$d/f3.bin"; printf 'PK\x03\x04' >"$d/f4.bin"
  printf '\x1f\x8b' >"$d/f5.bin"; printf '#!/bin/sh\n' >"$d/f6.bin"
  t_eq "formato deb (magic)" deb "$(detect_format "$d/f1.bin")"
  t_eq "formato rpm (magic)" rpm "$(detect_format "$d/f2.bin")"
  t_eq "formato elf (magic)" elf "$(detect_format "$d/f3.bin")"
  t_eq "formato zip (magic)" zip "$(detect_format "$d/f4.bin")"
  t_eq "formato gzip (magic)" gz "$(detect_format "$d/f5.bin")"
  t_eq "formato script (magic)" script "$(detect_format "$d/f6.bin")"
  t_eq "formato por extensão" tar.xz "$(detect_format "x.TAR.XZ")"
  t_ok "caminhos seguros no arquivo" archive_entries_safe <<<$'a/b\nc/d.txt'
  t_fail "caminho com .. recusado" archive_entries_safe <<<$'a/b\n../evil'
  t_fail "caminho absoluto recusado" archive_entries_safe <<<$'/etc/passwd'
  t_fail "caminho que termina em .. recusado" archive_entries_safe <<<$'a/b/..'
  OS_FAMILY=arch PM=pacman
  t_fail ".deb recusado fora da família Debian" install_deb "$d/f1.bin"
  t_fail ".rpm recusado com pacman" install_rpm "$d/f2.bin"
  UI_ASSUME_YES=1
  printf '\x7fELF\0\0\0\0AI\x02payload' >"$d/app.AppImage"
  install_appimage "$d/app.AppImage" >/dev/null 2>&1 </dev/null
  t_eq "AppImage instalado com 0755" 755 "$(stat -c %a "$UI_APPIMAGE_DIR/app.AppImage" 2>/dev/null)"
  printf 'nao-elf' >"$d/fake.AppImage"
  t_fail "AppImage inválido recusado" install_appimage "$d/fake.AppImage"
  if have tar && tar --version 2>/dev/null | grep -q GNU; then
    mkdir -p "$d/src/pasta" && printf 'oi\n' >"$d/src/pasta/a.txt"
    tar -czf "$d/pkg.tar.gz" -C "$d/src" pasta
    extract_archive "$d/pkg.tar.gz" tar.gz >/dev/null 2>&1
    t_ok "tar.gz extraído sem executar nada" test -f "$UI_HOME/extracted/pkg/pasta/a.txt"
  fi
  UI_ASSUME_YES=0
  t_fail "scripts não executam sem terminal interativo" review_script "$d/f6.bin" </dev/null

  out '\n[Configuração, logs e auto-instalação]\n'
  mkdir -p "$d/cfg"
  printf 'prefer=native;rm -rf /\ncolor=bogus\n' >"$UI_CONFIG"
  UI_PREFER="native,flatpak,snap,script" UI_COLOR=auto; config_load
  t_eq "config inválida é ignorada (prefer)" "native,flatpak,snap,script" "$UI_PREFER"
  t_eq "config inválida é ignorada (color)" auto "$UI_COLOR"
  printf 'prefer=flatpak,native\ncolor=never\n' >"$UI_CONFIG"; config_load
  t_eq "config válida é aplicada" "flatpak,native/never" "$UI_PREFER/$UI_COLOR"
  UI_ASCII=1; t_eq "modo ASCII remove acentos" "Acao e Informacao" "$(T 'Ação e Informação')"; UI_ASCII=0
  record_result teste sw metodo OK 0 "ok"
  t_ok "histórico registrado" grep -q $'\tteste\t' "$UI_HISTORY"
  t_ok "log gravado" test -s "$UI_LOG_FILE"
  UI_ASSUME_YES=1; self_install >/dev/null 2>&1
  t_ok "auto-instalação em diretório do usuário" test -x "$UI_BIN_USER/universal-installer"
  self_uninstall >/dev/null 2>&1 </dev/null
  t_fail "auto-desinstalação remove o programa" test -e "$UI_BIN_USER/universal-installer"
  t_ok "sintaxe válida (bash -n)" bash -n "$(self_path)"
  if have shellcheck; then t_ok "ShellCheck sem alertas" shellcheck -S warning "$(self_path)"
  else out '  [aviso] shellcheck não instalado: análise estática ignorada.\n'; fi

  line
  out 'Resultado: %d teste(s) ok, %d falha(s)\n' "$T_PASS" "$T_FAIL"
  [[ -n $ST_DIR && -d $ST_DIR && $ST_DIR == /tmp/* || $ST_DIR == "${TMPDIR:-/tmp}"/* ]] && rm -rf -- "$ST_DIR"
  ((T_FAIL == 0))
}

run_selftest() { (selftest_body); }

main "$@"
