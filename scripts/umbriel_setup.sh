#!/usr/bin/env bash
# Préparation pour CachyOS ; consulter docs/noctalia.md avant --apply.
set -Eeuo pipefail

MODE=plan
REPLACE=0
# Français (Canada) : disposition ca, sans variante supplémentaire.
KEYBOARD=ca
VARIANT=
BACKUP=
BACKUP_NOTIFIED=0
STAGE=
REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")/.." && pwd)
MACHINE_ENV="$REPO_ROOT/config/machine.env"
if [[ -f $MACHINE_ENV && ! -L $MACHINE_ENV ]]; then
  # shellcheck source=../config/machine.env
  source "$MACHINE_ENV"
  [[ -z ${DEFAULT_KEYBOARD:-} ]] || KEYBOARD=$DEFAULT_KEYBOARD
  VARIANT=${DEFAULT_VARIANT:-$VARIANT}
fi
CONFIG_ITEMS=(umbriel noctalia kitty luciole xdg-desktop-portal gtk-3.0 gtk-4.0 mimeapps.list)
USER_UNITS=(pipewire.socket pipewire-pulse.socket wireplumber.service gnome-keyring-daemon.socket)
HARDWARE_UNITS=(bluetooth.service cups.socket)
# Paquets demandés explicitement, regroupés par fonction. Les dépendances
# supplémentaires restent résolues par pacman pendant la transaction.
PACKAGES_DESKTOP=(umbriel noctalia)
PACKAGES_LOGIN=(greetd noctalia-greeter)
PACKAGES_APPLICATIONS=(kitty firefox firefox-i18n-fr luciole thunar micro zed papers loupe mpv)
PACKAGES_AUDIO=(pipewire pipewire-audio pipewire-pulse pipewire-alsa wireplumber pavucontrol)
PACKAGES_NETWORK=(networkmanager)
PACKAGES_SECRETS=(gnome-keyring seahorse)
PACKAGES_INTEGRATION=(dbus polkit xorg-xwayland xdg-utils wl-clipboard)
PACKAGES_FILES=(gvfs gvfs-smb gvfs-mtp tumbler ffmpegthumbnailer thunar-archive-plugin thunar-volman xarchiver zip unzip)
PACKAGES_PORTALS=(xdg-desktop-portal xdg-desktop-portal-umbriel xdg-desktop-portal-gtk)
PACKAGES_HARDWARE=(brightnessctl upower bluez bluez-utils cups fwupd)
PACKAGES_APPEARANCE=(ttf-dejavu ttf-liberation ttf-jetbrains-mono-nerd noto-fonts-emoji adwaita-icon-theme adw-gtk-theme)
PACKAGES_SETUP=(python)

# Une seule transaction conserve la mise à jour complète et la résolution
# cohérente des dépendances, quelle que soit la catégorie d'affichage.
REPO_PACKAGES=(
  "${PACKAGES_DESKTOP[@]}" "${PACKAGES_LOGIN[@]}"
  "${PACKAGES_APPLICATIONS[@]}" "${PACKAGES_AUDIO[@]}"
  "${PACKAGES_NETWORK[@]}" "${PACKAGES_SECRETS[@]}"
  "${PACKAGES_INTEGRATION[@]}" "${PACKAGES_FILES[@]}"
  "${PACKAGES_PORTALS[@]}" "${PACKAGES_HARDWARE[@]}"
  "${PACKAGES_APPEARANCE[@]}" "${PACKAGES_SETUP[@]}"
)
REPO_TARGETS=()
PACKAGE_SOURCES=()
BLOCKERS=()

die() {
  printf 'Erreur : %s\n' "$*" >&2
  if [[ -n $BACKUP ]]; then
    printf 'Sauvegarde et retour arrière : %s ; voir docs/noctalia.md.\n' "$BACKUP" >&2
    BACKUP_NOTIFIED=1
  fi
  exit 1
}
cleanup_apply() {
  local rc=$?
  if [[ -n $STAGE ]]; then
    rm -rf -- "$STAGE"
  fi
  if ((rc != 0 && BACKUP_NOTIFIED == 0)) && [[ -n $BACKUP ]]; then
    printf 'Interruption/échec. État potentiellement partiel ; sauvegarde : %s. Voir docs/noctalia.md.\n' "$BACKUP" >&2
  fi
}
help_text() {
  cat <<'EOF'
Usage : bash scripts/umbriel_setup.sh [options]
Cible : CachyOS installé avec l'option No Desktop, puis démarré sur le disque.
  --plan                 Aperçu sans modification (défaut, sans sudo ni réseau).
  --apply                Installer/configurer après confirmation interactive.
  --replace-config       Autoriser le remplacement des configurations existantes
                         des profils gérés et des réglages GUI Noctalia sauvegardés.
  --keyboard CODE        Disposition XKB de la session et de Greeter (défaut : ca).
  --variant CODE         Variante XKB (défaut : vide, Français Canada ; multix pour CSA).
  --print-config         Afficher les fichiers locaux, puis sortir (Python 3).
                         Kitty est récupéré depuis CachyOS/main seulement en --apply.
  -h, --help             Afficher cette aide.
Ne pas lancer avec sudo. Aucun redémarrage ni lancement du greeter automatique.
Guide, limites et restauration : docs/noctalia.md
EOF
}
while (($#)); do
  case "$1" in
    --plan|--apply|--print-config) MODE=${1#--}; shift ;;
    --replace-config) REPLACE=1; shift ;;
    --keyboard|--variant)
      (($# >= 2)) || die "Valeur manquante pour $1"
      case "$1" in
        --keyboard) KEYBOARD=$2 ;;
        --variant) VARIANT=$2 ;;
      esac
      shift 2 ;;
    -h|--help) help_text; exit 0 ;;
    *) die "Option inconnue : $1" ;;
  esac
done
[[ $KEYBOARD =~ ^[a-zA-Z0-9_-]+$ ]] || die 'Disposition XKB invalide'
[[ $VARIANT =~ ^[a-zA-Z0-9_-]*$ ]] || die 'Variante XKB invalide'
if [[ $MODE == print-config ]]; then
  python3 -B "$REPO_ROOT/scripts/noctalia_dotfiles.py" --print --keyboard "$KEYBOARD" --variant "$VARIANT"
  exit 0
fi

CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME/.config}
STATE_HOME=${XDG_STATE_HOME:-$HOME/.local/state}
validate_personal_paths() {
  local path
  for path in "$HOME" "$CONFIG_HOME" "$STATE_HOME"; do
    [[ $path == /* && $path != / && $path != */ ]] || die 'Chemins personnels absolus requis, sans barre finale'
    # Refuser les formes ambiguës avant le contrôle de confinement. Les liens
    # symboliques sont ensuite contrôlés par realpath dans preflight.
    case "$path/" in
      *'/../'*|*'/./'*|*'//'*) die 'Chemins personnels non normalisés : composants . ou .. et doubles barres interdits' ;;
    esac
  done
  [[ $CONFIG_HOME == "$HOME/"* && $STATE_HOME == "$HOME/"* ]] || die 'Les dossiers XDG doivent se trouver sous le dossier personnel pour cette procédure.'
  [[ $CONFIG_HOME != "$STATE_HOME" && $CONFIG_HOME != "$STATE_HOME/"* && $STATE_HOME != "$CONFIG_HOME/"* ]] || die "Les dossiers XDG de configuration et d’état doivent être distincts et sans imbrication"
}
validate_personal_paths
USER_CONFIG=$CONFIG_HOME/umbriel/config.toml
GUI_SETTINGS=$STATE_HOME/noctalia/settings.toml

# Le remplacement déplace les profils complets afin qu'aucun ancien module
# ne se mélange à la nouvelle configuration. Le dossier de sauvegarde est privé.
install_user_dotfiles() {
  local prepared=$1 item destination
  mkdir -p -- "$CONFIG_HOME"
  sudo install -d -m 0700 "$BACKUP/replaced-user"
  for item in "${CONFIG_ITEMS[@]}"; do
    destination=$CONFIG_HOME/$item
    if [[ -e $destination || -L $destination ]]; then
      sudo mv -- "$destination" "$BACKUP/replaced-user/$item"
    fi
    cp -pR -- "$prepared/user/$item" "$destination"
  done
  # Les modifications GUI ont priorité sur les modules : les conserver hors
  # du chemin actif, après sauvegarde, pour appliquer réellement le nouveau profil.
  if [[ -e $GUI_SETTINGS ]]; then
    sudo mv -- "$GUI_SETTINGS" "$BACKUP/noctalia-settings-replaced.toml"
  fi
}

validate_profiles() {
  local config_root=$1 log_directory=$2 backup_name=$3 status=0
  python3 -B "$REPO_ROOT/scripts/noctalia_dotfiles.py" --check-native "$config_root" --logs "$log_directory" || status=$?
  # Conserver aussi les diagnostics d'échec avant le nettoyage du temporaire.
  if [[ -d $log_directory ]]; then
    sudo cp -a -- "$log_directory" "$BACKUP/$backup_name"
  fi
  ((status == 0)) || die "Validation interrompue ; consulter $BACKUP/$backup_name avant de poursuivre."
}

# Résolution par pacman uniquement, dans l'ordre des dépôts configurés.
# Les cibles dépôt/paquet conservent cette provenance pendant la transaction.
resolve_packages() {
  REPO_TARGETS=()
  PACKAGE_SOURCES=()
  local pkg metadata repository version field value
  for pkg in "${REPO_PACKAGES[@]}"; do
    if ! metadata=$(LC_ALL=C pacman -Si "$pkg" 2>/dev/null); then
      BLOCKERS+=("Paquet absent des bases locales : $pkg ; vérifier les dépôts CachyOS/Arch et leurs métadonnées. Aucun recours à l'AUR.")
      continue
    fi
    repository=
    version=
    while IFS=: read -r field value; do
      case "${field// /}" in
        Repository)
          [[ -z $repository ]] || break
          read -r repository <<< "$value" ;;
        Version) read -r version <<< "$value" ;;
      esac
    done <<< "$metadata"
    if [[ ! $repository =~ ^[a-zA-Z0-9_.-]+$ || -z $version ]]; then
      BLOCKERS+=("Provenance ou version illisible pour $pkg ; installation refusée.")
      continue
    fi
    REPO_TARGETS+=("$repository/$pkg")
    PACKAGE_SOURCES+=("$pkg | $repository | $version")
  done
}

check_network_backend() {
  local unit state rest active_instances
  # Ne pas activer NetworkManager à côté d'un gestionnaire déjà en service.
  # Aucune connexion, aucun service actif n'est modifié par ce diagnostic.
  for unit in systemd-networkd.service connman.service dhcpcd.service; do
    if systemctl is-active --quiet "$unit"; then
      BLOCKERS+=("Gestionnaire réseau actif : $unit ; migration vers NetworkManager à préparer séparément.")
    fi
  done
  # Une instance lancée manuellement peut être active sans être activée pour
  # le prochain démarrage ; list-unit-files ne suffit pas à la détecter.
  if active_instances=$(systemctl list-units --all --plain --no-legend --no-pager --state=active,activating 'dhcpcd@*.service' 2>/dev/null); then
    while read -r unit rest; do
      [[ -n $unit ]] || continue
      BLOCKERS+=("Gestionnaire réseau actif : $unit ; migration vers NetworkManager à préparer séparément.")
    done <<< "$active_instances"
  else
    BLOCKERS+=("Impossible de vérifier les instances dhcpcd actives ; diagnostic réseau incomplet.")
  fi
  while read -r unit state rest; do
    case "$state" in
      enabled|enabled-runtime|linked|linked-runtime)
        BLOCKERS+=("Autre gestionnaire réseau activé : $unit ; migration à préparer séparément.") ;;
    esac
  done < <(systemctl list-unit-files --no-legend --no-pager 'systemd-networkd.service' 'connman.service' 'dhcpcd*.service' 2>/dev/null || true)
  if ! systemctl is-active --quiet NetworkManager.service && systemctl is-active --quiet iwd.service; then
    BLOCKERS+=("iwd actif sans NetworkManager ; vérifier la gestion Wi-Fi existante avant toute migration.")
  fi
}

# Aucun appel privilégié ni rafraîchissement de base dans ce diagnostic.
preflight() {
  BLOCKERS=()
  REPO_TARGETS=()
  PACKAGE_SOURCES=()
  if [[ $(uname -s) != Linux ]] || [[ ! -r /etc/os-release ]]; then
    BLOCKERS+=("Cible requise : CachyOS installé avec No Desktop, démarré hors de l'ISO.")
    return
  fi
  # os-release est un fichier système de confiance, jamais un fichier téléchargé.
  local ID='' ID_LIKE=''
  source /etc/os-release
  [[ $ID == cachyos ]] || BLOCKERS+=("Distribution détectée : $ID ; CachyOS requis.")
  [[ ! -d /run/archiso ]] || BLOCKERS+=("L'environnement live ISO n'est pas pris en charge.")
  ((EUID != 0)) || BLOCKERS+=("Exécuter en utilisateur ordinaire, sans sudo.")
  [[ -z ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} ]] || BLOCKERS+=("Quitter la session graphique et utiliser une TTY locale.")
  local tool pkg session manager
  for tool in pacman systemctl sudo realpath getent; do
    command -v "$tool" >/dev/null || BLOCKERS+=("Outil requis absent : $tool")
  done
  [[ -d /run/systemd/system ]] || BLOCKERS+=("systemd doit être démarré.")
  [[ -d $REPO_ROOT/dotfiles/user/umbriel && -r $REPO_ROOT/scripts/noctalia_dotfiles.py && -r $REPO_ROOT/scripts/kitty_source.py && -r $REPO_ROOT/scripts/profiles.py ]] ||
    BLOCKERS+=("Modules dotfiles ou outil de préparation absents du dépôt.")
  [[ -z ${NOCTALIA_CONFIG_HOME:-} || $NOCTALIA_CONFIG_HOME == "$CONFIG_HOME" ]] ||
    BLOCKERS+=("NOCTALIA_CONFIG_HOME redirige la configuration hors du profil prévu.")
  [[ -z ${NOCTALIA_STATE_HOME:-} || $NOCTALIA_STATE_HOME == "$STATE_HOME" ]] ||
    BLOCKERS+=("NOCTALIA_STATE_HOME redirige les réglages hors du profil prévu.")
  local cards=(/dev/dri/card*)
  [[ -e ${cards[0]} ]] || BLOCKERS+=("Aucun périphérique graphique /dev/dri/card* ; vérifier les pilotes.")
  if command -v systemctl >/dev/null; then
    check_network_backend
    systemctl --user show-environment >/dev/null 2>&1 || BLOCKERS+=("Gestionnaire systemd utilisateur indisponible pour l'audio.")
    manager=$(systemctl show display-manager.service -p Id --value 2>/dev/null || true)
    [[ -z $manager || $manager == display-manager.service || $manager == greetd.service ]] ||
      BLOCKERS+=("Gestionnaire de connexion existant : $manager ; migration hors périmètre.")
    for manager in display-manager greetd gdm sddm lightdm lxdm ly; do
      if systemctl is-active --quiet "$manager.service"; then
        BLOCKERS+=("Service graphique actif : $manager.service")
      elif [[ $manager != greetd && $manager != display-manager ]] && systemctl is-enabled --quiet "$manager.service" 2>/dev/null; then
        BLOCKERS+=("Autre gestionnaire activé : $manager.service")
      fi
    done
  fi
  for session in /usr/share/wayland-sessions/*.desktop /usr/share/xsessions/*.desktop; do
    [[ -e $session ]] || continue
    [[ ${session##*/} == umbriel.desktop ]] || BLOCKERS+=("Session déjà installée : $session")
  done
  for pkg in "$CONFIG_HOME/mimeapps.list" "$GUI_SETTINGS" /etc/greetd/config.toml; do
    if [[ -e $pkg && ! -f $pkg ]]; then
      BLOCKERS+=("Un fichier ordinaire est attendu : $pkg")
    fi
  done
  for pkg in "$GUI_SETTINGS" /etc/greetd/config.toml; do
    if [[ -e $pkg || -L $pkg ]] && ((REPLACE == 0)); then
      BLOCKERS+=("Configuration existante : $pkg ; examiner puis utiliser --replace-config si voulu.")
    fi
  done
  for pkg in "${CONFIG_ITEMS[@]}"; do
    pkg=$CONFIG_HOME/$pkg
    if [[ -e $pkg || -L $pkg ]] && ((REPLACE == 0)); then
      BLOCKERS+=("Profil existant : $pkg ; examiner puis utiliser --replace-config si voulu.")
    fi
  done
  for pkg in "$CONFIG_HOME" "$STATE_HOME" "$STATE_HOME/noctalia" "$CONFIG_HOME/umbriel" "$CONFIG_HOME/noctalia" "$CONFIG_HOME/kitty" "$CONFIG_HOME/luciole" "$CONFIG_HOME/xdg-desktop-portal" "$CONFIG_HOME/gtk-3.0" "$CONFIG_HOME/gtk-4.0" /etc/greetd /var/lib/noctalia-greeter; do
    [[ ! -e $pkg || -d $pkg ]] || BLOCKERS+=("Un répertoire est attendu : $pkg")
  done
  # Refuser les redirections de chemins, y compris via un parent symbolique.
  if command -v realpath >/dev/null; then
    for pkg in "$HOME" "$CONFIG_HOME" "$STATE_HOME" "$GUI_SETTINGS" "$CONFIG_HOME/umbriel" "$CONFIG_HOME/noctalia" "$CONFIG_HOME/kitty" "$CONFIG_HOME/luciole" "$CONFIG_HOME/xdg-desktop-portal" "$CONFIG_HOME/gtk-3.0" "$CONFIG_HOME/gtk-4.0" "$CONFIG_HOME/mimeapps.list" /etc/greetd /etc/greetd/config.toml /var/lib/noctalia-greeter; do
      [[ $(realpath -m -s -- "$pkg") == "$(realpath -m -- "$pkg")" ]] || BLOCKERS+=("Lien symbolique dans le chemin : $pkg")
    done
  fi
  if command -v pacman >/dev/null; then
    resolve_packages
  fi
}
show_package_category() {
  local title=$1 purpose=$2
  shift 2
  printf '\n%s — %s\n' "$title" "$purpose"
  printf '  %s\n' "$*"
}
show_package_categories() {
  printf '\nPaquets prévus par catégorie (toutes les catégories sont installées) :\n'
  show_package_category 'Bureau Wayland' 'Compositeur et interface du bureau.' "${PACKAGES_DESKTOP[@]}"
  show_package_category 'Écran de connexion' 'Service de connexion et interface Greeter.' "${PACKAGES_LOGIN[@]}"
  show_package_category 'Applications' 'Terminal, Firefox avec langue française, fichiers (Luciole par défaut, Thunar en secours), Micro, Zed, PDF avec Papers, images avec Loupe et médias avec mpv.' "${PACKAGES_APPLICATIONS[@]}"
  show_package_category 'Audio' 'Serveur audio, compatibilité PulseAudio/ALSA, périphériques et réglages détaillés avec Pavucontrol.' "${PACKAGES_AUDIO[@]}"
  show_package_category 'Réseau' 'Contrôles réseau de Noctalia via NetworkManager ; connexions conservées.' "${PACKAGES_NETWORK[@]}"
  show_package_category 'Trousseau de secrets' 'Stockage chiffré et interface de gestion des clés.' "${PACKAGES_SECRETS[@]}"
  show_package_category 'Intégration du bureau' 'Communication, autorisations, applications X11, ouverture des fichiers et presse-papiers.' "${PACKAGES_INTEGRATION[@]}"
  show_package_category 'Services de fichiers' 'Corbeille, volumes, partages SMB, appareils MTP, miniatures vidéo et archives (dont ZIP).' "${PACKAGES_FILES[@]}"
  show_package_category 'Portails XDG' "Partage d’écran, captures et dialogues pour les applications." "${PACKAGES_PORTALS[@]}"
  show_package_category 'Matériel' 'Luminosité, batterie/alimentation, Bluetooth, impression CUPS et mises à jour firmware (fwupd).' "${PACKAGES_HARDWARE[@]}"
  show_package_category 'Polices et icônes' 'Texte, Liberation, JetBrainsMono Nerd Font pour Kitty, emojis, icônes Adwaita et thème sombre GTK.' "${PACKAGES_APPEARANCE[@]}"
  show_package_category 'Préparation des configurations' 'Génération et validation TOML des modules.' "${PACKAGES_SETUP[@]}"
  printf '\n'
}
show_plan() {
  printf 'Installation prévue après le choix No Desktop dans CachyOS ; paquets des dépôts uniquement.\n'
  printf 'Cible : %s ; session détectée : %s\n' "$(uname -s)" "${XDG_CURRENT_DESKTOP:-aucune déclarée}"
  printf 'Compte : %s ; configuration : %s\n' "$(id -un)" "$USER_CONFIG"
  printf 'Clavier Umbriel et Greeter : %s / %s\n' "$KEYBOARD" "${VARIANT:-défaut}"
  printf 'Profils personnels gérés (Kitty depuis le dépôt CachyOS, les autres depuis dotfiles/user) : %s\n' "${CONFIG_ITEMS[*]}"
  printf 'Source Kitty : https://github.com/Masternaka/CachyOS ; branche main ; dossier Dotfiles/kitty/.config/kitty.\n'
  printf 'Après confirmation : récupération de main, commit enregistré, contrôle des inclusions et adaptation des chemins dans les copies.\n'
  printf 'Aucun téléchargement Kitty pendant --plan ou --print-config ; échec de récupération = arrêt avant remplacement des profils.\n'
  show_package_categories
  if ((${#PACKAGE_SOURCES[@]})); then
    printf 'Provenance selon les bases locales : paquet | dépôt | version\n'
    printf ' %s\n' "${PACKAGE_SOURCES[@]}"
    printf 'Mise à jour complète et installation : sudo pacman -Syu --needed'
    printf ' %q' "${REPO_TARGETS[@]}"; printf '\n'
  else
    printf 'La provenance des paquets sera résolue sur CachyOS.\n'
  fi
  cat <<EOF
Sauvegarde privée : /var/lib/cachy-setup/noctalia-<date>-<identifiant>/
Remplacement des profils gérés sous $CONFIG_HOME et de /etc/greetd/config.toml.
Sauvegarde et retrait des réglages GUI prioritaires : $GUI_SETTINGS (si présents).
Assemblage des modules de Greeter dans /var/lib/noctalia-greeter/greeter.toml.
Greeter 1.7.0 minimum requis pour l'horloge : heure sur 24 heures et date au-dessus du panneau.
Activation audio et socket du trousseau pour le compte courant : ${USER_UNITS[*]} (sans --now).
Activation de NetworkManager, Bluetooth et impression (CUPS socket) au prochain démarrage, sans arrêt du réseau actuel.
Activation de greetd au prochain démarrage, sans --now ; cible graphical.target.
Ni pilotes GPU, ni modification des connexions réseau, ni PAM personnalisé.
Trousseau : sa création et son déverrouillage restent interactifs ; aucun mot de passe stocké par le script.
Le portail Umbriel est inclus depuis les dépôts ; son fonctionnement reste à tester.
Les transactions de paquets et leurs hooks peuvent créer des comptes/fichiers système.
EOF
  if ((${#BLOCKERS[@]})); then printf 'Points bloquants :\n'; printf ' - %s\n' "${BLOCKERS[@]}"; fi
  printf '\nRésumé :\n'
  printf '  Paquets : %d | Profils utilisateur : %d | Clavier : %s (%s)\n' "${#REPO_PACKAGES[@]}" "${#CONFIG_ITEMS[@]}" "$KEYBOARD" "${VARIANT:-défaut}"
  if ((${#BLOCKERS[@]})); then
    printf '  Points bloquants : %d — Corriger les points ci-dessus avant --apply.\n' "${#BLOCKERS[@]}"
  else
    printf '  Points bloquants : 0 — Prêt pour --apply.\n'
  fi
}

write_rollback_script() {
  local backup_dir=$1 target_user=$2 config_home=$3 gui_settings=$4
  local default_target greetd_before nm_before item unit unit_before
  default_target=$(sudo cat "$backup_dir/default-target-before.txt" 2>/dev/null || true)
  greetd_before=$(sudo cat "$backup_dir/greetd-enabled-before.txt" 2>/dev/null || true)
  nm_before=$(sudo cat "$backup_dir/NetworkManager.service.before" 2>/dev/null || true)
  {
    printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' \
      '# Script de retour arrière généré automatiquement par umbriel_setup.sh.' \
      '# Examiner ce fichier avant exécution manuelle avec sudo bash depuis une TTY de secours.' \
      '# Ne désinstalle ni ne rétrograde aucun paquet pacman (voir packages-before.txt).'
    printf 'BACKUP=%q\n' "$backup_dir"
    printf 'TARGET_USER=%q\n' "$target_user"
    printf 'CONFIG_HOME=%q\n' "$config_home"
    printf 'GUI_SETTINGS=%q\n' "$gui_settings"
    printf '%s\n' 'RESCUE="$BACKUP/before-rollback-$(date +%Y%m%d-%H%M%S)"' \
      'install -d -m 0700 "$RESCUE" "$RESCUE/user"' \
      'systemctl disable --now greetd.service 2>/dev/null || true'
    if [[ -n $default_target ]]; then
      printf 'systemctl set-default %q\n' "$default_target"
    fi
    printf '%s\n' \
      'restore_path() {' \
      '  local src=$1 absent_marker=$2 dst=$3 rescue_dst=$4' \
      '  if [[ -e $dst || -L $dst ]]; then mv -- "$dst" "$rescue_dst"; fi' \
      '  if [[ -e $src ]]; then cp -a -- "$src" "$dst"; elif [[ ! -e $absent_marker ]]; then printf "Attention : sauvegarde absente pour %s\n" "$dst" >&2; fi' \
      '}' \
      'restore_path "$BACKUP/greetd" "$BACKUP/greetd.absent" /etc/greetd "$RESCUE/greetd"' \
      'restore_path "$BACKUP/greeter-state" "$BACKUP/greeter-state.absent" /var/lib/noctalia-greeter "$RESCUE/greeter-state"' \
      'restore_path "$BACKUP/noctalia-settings" "$BACKUP/noctalia-settings.absent" "$GUI_SETTINGS" "$RESCUE/noctalia-settings.toml"'
    for item in "${CONFIG_ITEMS[@]}"; do
      printf 'restore_path "$BACKUP/user/%s" "$BACKUP/user/%s.absent" "$CONFIG_HOME/%s" "$RESCUE/user/%s"\n' "$item" "$item" "$item" "$item"
    done
    if [[ $greetd_before == enabled ]]; then
      printf 'systemctl enable greetd.service\n'
    fi
    if [[ $nm_before != enabled ]]; then
      printf "# NetworkManager n’était pas activé avant (%s) :\n" "${nm_before:-absent}"
      printf '# systemctl disable NetworkManager.service\n'
    fi
    for unit in "${HARDWARE_UNITS[@]}"; do
      unit_before=$(sudo cat "$backup_dir/$unit.before" 2>/dev/null || true)
      if [[ $unit_before != enabled ]]; then
        printf 'systemctl disable --now %q 2>/dev/null || true\n' "$unit"
      fi
    done
    printf 'printf "Restauration des fichiers et services système terminée. Sauvegarde de secours : %%s\\n" "$RESCUE"\n'
    for unit in "${USER_UNITS[@]}"; do
      unit_before=$(sudo cat "$backup_dir/$unit.before" 2>/dev/null || true)
      if [[ $unit_before != enabled ]]; then
        printf 'printf "Optionnel (en utilisateur %s) : systemctl --user disable %s\\n"\n' "$target_user" "$unit"
      fi
    done
  } | sudo tee "$backup_dir/retour-arriere.sh" >/dev/null
  sudo chmod 0600 "$backup_dir/retour-arriere.sh"
}
preflight
show_plan
[[ $MODE == apply ]] || exit 0
((${#BLOCKERS[@]} == 0)) || die 'Corriger les points bloquants avant application.'
[[ -t 0 && -t 1 && -z ${SSH_CONNECTION:-} ]] || die 'Une console TTY locale interactive est requise.'
[[ $(tty) == /dev/tty[0-9]* ]] || die 'Lancer depuis une console virtuelle locale (ex. Ctrl+Alt+F3).'
printf 'Pour autoriser ces changements et la mise à jour complète, saisir INSTALLER : '
read -r answer
[[ $answer == INSTALLER ]] || die 'Installation annulée.'
# Revalider juste avant la première écriture.
preflight
((${#BLOCKERS[@]} == 0)) || { show_plan; die 'La situation a changé.'; }
sudo -v
sudo install -d -m 0700 /var/lib/cachy-setup
BACKUP=$(sudo mktemp -d /var/lib/cachy-setup/noctalia-"$(date +%Y%m%d-%H%M%S)"-XXXXXX)
trap cleanup_apply EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'Sauvegarde : %s\n' "$BACKUP"
pacman -Q | sudo tee "$BACKUP/packages-before.txt" >/dev/null
printf '%s\n' "${PACKAGE_SOURCES[@]}" | sudo tee "$BACKUP/package-sources.txt" >/dev/null
systemctl is-enabled greetd.service 2>/dev/null | sudo tee "$BACKUP/greetd-enabled-before.txt" >/dev/null || true
systemctl get-default | sudo tee "$BACKUP/default-target-before.txt" >/dev/null
systemctl is-enabled NetworkManager.service 2>/dev/null | sudo tee "$BACKUP/NetworkManager.service.before" >/dev/null || true
for unit in "${HARDWARE_UNITS[@]}"; do
  systemctl is-enabled "$unit" 2>/dev/null | sudo tee "$BACKUP/$unit.before" >/dev/null || true
done
for unit in "${USER_UNITS[@]}"; do
  systemctl --user is-enabled "$unit" 2>/dev/null | sudo tee "$BACKUP/$unit.before" >/dev/null || true
done
sudo install -d -m 0700 "$BACKUP/user"
printf 'CONFIG_HOME=%s\nSTATE_HOME=%s\n' "$CONFIG_HOME" "$STATE_HOME" | sudo tee "$BACKUP/paths.txt" >/dev/null
for item in "${CONFIG_ITEMS[@]}"; do
  if [[ -e $CONFIG_HOME/$item ]]; then
    sudo cp -a -- "$CONFIG_HOME/$item" "$BACKUP/user/$item"
  else
    printf 'absent\n' | sudo tee "$BACKUP/user/$item.absent" >/dev/null
  fi
done
for entry in greetd greeter-state noctalia-settings; do
  case "$entry" in
    greetd) path=/etc/greetd ;;
    greeter-state) path=/var/lib/noctalia-greeter ;;
    noctalia-settings) path=$GUI_SETTINGS ;;
  esac
  if sudo test -e "$path"; then
    sudo cp -a -- "$path" "$BACKUP/$entry"
  else
    printf '%s\n' absent | sudo tee "$BACKUP/$entry.absent" >/dev/null
  fi
done
write_rollback_script "$BACKUP" "$(id -un)" "$CONFIG_HOME" "$GUI_SETTINGS"
printf 'Script de retour arrière (à examiner avant usage) : %s/retour-arriere.sh\n' "$BACKUP"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/cachy-noctalia.XXXXXX")
PREPARED_BEFORE_PACMAN=0
if command -v python3 >/dev/null; then
  # Préparer et contrôler Kitty/TOML avant pacman -Syu pour éviter une mise à jour
  # système inutile si GitHub ou un module bloque la préparation.
  python3 -B "$REPO_ROOT/scripts/noctalia_dotfiles.py" --keyboard "$KEYBOARD" --variant "$VARIANT" --fetch-kitty --check --output "$STAGE/rendered"
  sudo cp -a -- "$STAGE/rendered/system/kitty-source.json" "$BACKUP/kitty-source.json"
  PREPARED_BEFORE_PACMAN=1
fi
sudo pacman -Syu --needed "${REPO_TARGETS[@]}"
# Lecture de la base installée uniquement ; refuser une ancienne version avant
# toute copie d'un profil contenant les réglages d'horloge apparus en 1.7.0.
pacman -T 'noctalia-greeter>=1.7.0' >/dev/null || die 'Greeter 1.7.0 minimum requis pour la section clock ; configurations non remplacées.'
for tool in umbriel start-umbriel noctalia noctalia-greeter-session noctalia-greeter-apply-appearance kitty kitten firefox luciole thunar micro zeditor papers loupe mpv xarchiver zip unzip pavucontrol ffmpegthumbnailer python3 wl-copy brightnessctl bluetoothctl fwupdmgr nmcli gnome-keyring-daemon seahorse; do
  [[ -x /usr/bin/$tool ]] || die "Exécutable du paquet absent : /usr/bin/$tool ; greetd non activé."
done
# Recharger uniquement les définitions d'unités, sans démarrer de service.
systemctl --user daemon-reload
for unit in umbriel.service umbriel-session.target umbriel-shutdown.target "${USER_UNITS[@]}"; do
  systemctl --user cat "$unit" >/dev/null || die "Unité utilisateur du paquet absente : $unit"
done
[[ $(systemctl --user show umbriel.service -p Type --value) == notify ]] || die 'umbriel.service doit assurer la synchronisation Type=notify des portails.'
python3 -B "$REPO_ROOT/scripts/noctalia_dotfiles.py" --check-pam-root /etc/pam.d
getent passwd greeter >/dev/null || die 'Compte système greeter absent ; vérifier les paquets.'
[[ -f /usr/share/wayland-sessions/umbriel.desktop ]] || die 'Session Umbriel du paquet absente.'
for desktop in firefox.desktop dev.noctalia.luciole.desktop thunar.desktop dev.zed.Zed.desktop org.gnome.Papers.desktop org.gnome.Loupe.desktop mpv.desktop; do
  [[ -f /usr/share/applications/$desktop ]] || die "Identifiant d'application absent : $desktop ; associations non appliquées."
done
# Préparer et vérifier les modules avant de remplacer les configurations actives.
if ((PREPARED_BEFORE_PACMAN == 0)); then
  python3 -B "$REPO_ROOT/scripts/noctalia_dotfiles.py" --keyboard "$KEYBOARD" --variant "$VARIANT" --fetch-kitty --check --output "$STAGE/rendered"
  sudo cp -a -- "$STAGE/rendered/system/kitty-source.json" "$BACKUP/kitty-source.json"
fi
validate_profiles "$STAGE/rendered/user" "$STAGE/validation-before-copy" validation-before-copy
sudo cp -a -- "$STAGE/rendered" "$BACKUP/proposed"
if ((REPLACE)); then
  python3 -B "$REPO_ROOT/scripts/profiles.py" compare "$STAGE/rendered/user"
  printf 'Les paquets ont déjà été traités. Pour remplacer les profils affichés et Greeter après sauvegarde, saisir REMPLACER : '
  read -r answer
  [[ $answer == REMPLACER ]] || die 'Remplacement annulé ; les profils sont conservés, la transaction de paquets reste effectuée.'
fi
install_user_dotfiles "$STAGE/rendered"
validate_profiles "$CONFIG_HOME" "$STAGE/validation-installed" validation-installed
sudo install -d -m 0755 /etc/greetd
sudo install -m 0644 "$STAGE/rendered/system/greetd.toml" /etc/greetd/config.toml
sudo env GREETER_USER=greeter /usr/bin/noctalia-greeter-apply-appearance --setup-system
sudo install -o greeter -g "$(id -gn greeter)" -m 0600 "$STAGE/rendered/system/greeter.toml" /var/lib/noctalia-greeter/greeter.toml
systemctl --user enable "${USER_UNITS[@]}"
for unit in "${USER_UNITS[@]}"; do
  systemctl --user is-enabled --quiet "$unit" || die "Activation utilisateur non confirmée : $unit"
done
sudo systemctl enable NetworkManager.service
systemctl is-enabled --quiet NetworkManager.service || die 'Activation de NetworkManager non confirmée.'
for unit in "${HARDWARE_UNITS[@]}"; do
  sudo systemctl enable "$unit"
  systemctl is-enabled --quiet "$unit" || die "Activation système non confirmée : $unit"
done
sudo systemctl enable greetd.service
systemctl is-enabled --quiet greetd.service || die 'Activation de greetd non confirmée.'
sudo systemctl set-default graphical.target
[[ $(systemctl get-default) == graphical.target ]] || die 'Cible graphique non confirmée.'
pacman -Q | sudo tee "$BACKUP/packages-after.txt" >/dev/null
trap - INT TERM
printf 'Préparation terminée. Sauvegarde : %s\n' "$BACKUP"
printf 'Vous pouvez tester start-umbriel depuis cette TTY, puis redémarrer manuellement.\n'
printf 'Au prochain démarrage, choisir Umbriel dans Greeter. Vérifications : docs/noctalia.md\n'
