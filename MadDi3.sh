#!/bin/bash
# Post-instalación de Debian 13 (Trixie) con i3 + LXDM.
# Perfil de portátil Intel (EliteBook 840 G6: Whiskey Lake, UHD 620, 16 GB):
# systemd-zram-generator (lz4), TLP, modesetting, VA-API y Docker CE.

configure_memory() {
	local ram_gb zram_size swap_gb root_fs
	while true; do
		read -r -p "RAM instalada en GB (2, 4, 8 o más): " ram_gb
		case "$ram_gb" in
			2) zram_size="ram / 2"; swap_gb=2; break ;;
			4) zram_size="ram / 2"; swap_gb=4; break ;;
			8) zram_size="ram / 2"; swap_gb=4; break ;;
			*[!0-9]*|'') echo "Ingrese 2, 4, 8 o una cantidad entera mayor." ;;
			*)
				if [ "$ram_gb" -gt 8 ]; then
					# 16 GB o más: zram al 50% (~7.7 GiB) con lz4 y swap de disco solo como red.
					zram_size="ram / 2"
					swap_gb=4
					break
				fi
				echo "Ingrese 2, 4, 8 o una cantidad entera mayor."
				;;
		esac
	done

	echo "Configurando systemd-zram-generator (${zram_size}, lz4)..."
	sudo tee /etc/systemd/zram-generator.conf >/dev/null <<EOF
[zram0]
zram-size = ${zram_size}
compression-algorithm = lz4
swap-priority = 100
fs-type = swap
EOF

	sudo tee /etc/sysctl.d/99-elitebook-zram.conf >/dev/null <<'EOF'
vm.swappiness = 150
vm.page-cluster = 0
vm.vfs_cache_pressure = 75
vm.dirty_background_ratio = 5
vm.dirty_ratio = 15
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
EOF
	sudo sysctl --system >/dev/null

	# Solo crea /swapfile si no existe ya una partición o archivo swap activo ni Btrfs
	if [ ! -e /swapfile ] && ! swapon --show | grep -q '^/'; then
		root_fs=$(findmnt -n -o FSTYPE /)
		if [ "$root_fs" = btrfs ]; then
			echo "Raíz en Btrfs detectada: omitiendo /swapfile automático."
		else
			echo "Creando /swapfile de ${swap_gb} GiB..."
			if sudo fallocate -l "${swap_gb}G" /swapfile 2>/dev/null ||
				sudo dd if=/dev/zero of=/swapfile bs=1M count=$((swap_gb * 1024)) status=progress; then
				sudo chmod 600 /swapfile &&
				sudo mkswap /swapfile &&
				sudo swapon -p -2 /swapfile
				if ! grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab; then
					echo '/swapfile none swap defaults,pri=-2 0 0' | sudo tee -a /etc/fstab >/dev/null
				fi
			else
				sudo swapoff /swapfile 2>/dev/null || true
				sudo rm -f /swapfile
				echo "No se pudo activar /swapfile."
			fi
		fi
	else
		echo "Ya existe swap configurado en el sistema; se conserva."
	fi
}

write_hardware_tuning() {
	echo "Aplicando ajustes de UHD 620, TLP y cierre de tapa..."

	sudo tee /etc/modprobe.d/i915.conf >/dev/null <<'EOF'
# UHD 620 (Whiskey Lake). HuC para video, FBC para consumo, PSR apagado por parpadeo del panel.
options i915 enable_guc=2 enable_fbc=1 enable_psr=0
EOF

	sudo install -d /etc/tlp.d
	sudo tee /etc/tlp.d/01-elitebook.conf >/dev/null <<'EOF'
CPU_SCALING_GOVERNOR_ON_AC=performance
CPU_SCALING_GOVERNOR_ON_BAT=powersave
CPU_ENERGY_PERF_POLICY_ON_AC=balance_performance
CPU_ENERGY_PERF_POLICY_ON_BAT=power
CPU_BOOST_ON_AC=1
CPU_BOOST_ON_BAT=0
CPU_HWP_DYN_BOOST_ON_AC=1
CPU_HWP_DYN_BOOST_ON_BAT=0
PLATFORM_PROFILE_ON_AC=performance
PLATFORM_PROFILE_ON_BAT=balanced
WIFI_PWR_ON_AC=off
WIFI_PWR_ON_BAT=on
USB_AUTOSUSPEND=1
EOF

	if compgen -G '/sys/class/power_supply/BAT*/charge_control_end_threshold' >/dev/null; then
		sudo tee -a /etc/tlp.d/01-elitebook.conf >/dev/null <<'EOF'
START_CHARGE_THRESH_BAT0=75
STOP_CHARGE_THRESH_BAT0=80
EOF
		echo "Umbral de carga 75-80 % activo en batería."
	else
		echo "Esta máquina no expone umbrales de carga. TLP no limitará el 100 %."
	fi

	local tmp
	tmp=$(mktemp)
	cat >"$tmp" <<'EOF'
%sudo ALL=(ALL) NOPASSWD: /usr/sbin/tlp ac, /usr/sbin/tlp bat, /usr/sbin/tlp start, /usr/sbin/tlp performance, /usr/sbin/tlp balanced, /usr/sbin/tlp power-saver
EOF
	if sudo visudo -cf "$tmp" >/dev/null; then
		sudo install -m 440 "$tmp" /etc/sudoers.d/tlp-modes
	else
		echo "No se instaló /etc/sudoers.d/tlp-modes: visudo rechazó la sintaxis."
	fi
	rm -f "$tmp"

	# En Debian systemd-logind gestiona la tapa y suspensión
	sudo install -d /etc/systemd/logind.conf.d
	sudo tee /etc/systemd/logind.conf.d/lid.conf >/dev/null <<'EOF'
[Login]
HandleLidSwitch=suspend
HandleLidSwitchExternalPower=suspend
IdleAction=suspend
IdleActionSec=20min
EOF

	if ! grep -q '^LIBVA_DRIVER_NAME=' /etc/environment 2>/dev/null; then
		echo 'LIBVA_DRIVER_NAME=iHD' | sudo tee -a /etc/environment >/dev/null
	fi
}

enable_nonfree_firmware() {
	echo "Habilitando contrib, non-free y non-free-firmware en APT..."
	if [ -f /etc/apt/sources.list.d/debian.sources ]; then
		sudo sed -i 's/^Components: main.*/Components: main contrib non-free non-free-firmware/' /etc/apt/sources.list.d/debian.sources
	elif [ -f /etc/apt/sources.list ]; then
		sudo sed -i -E 's/^(deb(-src)?[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+)main([[:space:]]|$)/\1main contrib non-free non-free-firmware\3/' /etc/apt/sources.list
	fi
}

setup_groups() {
	local g have=""
	for g in audio video storage netdev bluetooth input; do
		if getent group "$g" >/dev/null; then
			have="${have:+$have,}$g"
		fi
	done
	if [ -n "$have" ]; then
		sudo usermod -aG "$have" "$USER"
		echo "Grupos de $USER: $have"
	fi
}

setup_fish_shell() {
	local fish_bin=/usr/bin/fish user uid home
	if [ ! -x "$fish_bin" ]; then
		echo "fish no quedó instalado; las cuentas siguen con su shell actual."
		return
	fi
	if ! grep -qx "$fish_bin" /etc/shells; then
		echo "$fish_bin" | sudo tee -a /etc/shells >/dev/null
	fi
	while IFS=: read -r user _ uid _ _ home _; do
		if [ "$uid" -ge 1000 ] && [ "$uid" -lt 65534 ] && [ -d "$home" ]; then
			sudo chsh -s "$fish_bin" "$user"
			echo "Shell de $user: $fish_bin"
		fi
	done < /etc/passwd
}

write_firefox_policy() {
	sudo install -d /etc/firefox/policies /etc/firefox-esr/policies
	local policy='{
  "policies": {
    "Preferences": {
      "media.ffmpeg.vaapi.enabled": {
        "Value": true,
        "Status": "default"
      },
      "gfx.webrender.all": {
        "Value": true,
        "Status": "default"
      }
    }
  }
}'
	echo "$policy" | sudo tee /etc/firefox/policies/policies.json >/dev/null
	echo "$policy" | sudo tee /etc/firefox-esr/policies/policies.json >/dev/null
}

install_docker_ce() {
	echo "Configurando repositorio oficial de Docker CE para Debian..."
	sudo apt-get update
	sudo apt-get install -y ca-certificates curl
	sudo install -m 0755 -d /etc/apt/keyrings

	local base_url="https://download.docker.com/linux/debian"
	sudo curl -fsSL "${base_url}/gpg" -o /etc/apt/keyrings/docker.asc
	sudo chmod a+r /etc/apt/keyrings/docker.asc

	local codename
	codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
	echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] ${base_url} ${codename} stable" |
		sudo tee /etc/apt/sources.list.d/docker.list >/dev/null

	sudo apt-get update
	sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
	sudo usermod -aG docker "$USER"

	# Limita tamaño de logs de Docker para cuidar el SSD NVMe de 256 GB
	sudo install -d /etc/docker
	sudo tee /etc/docker/daemon.json >/dev/null <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
	sudo systemctl enable --now docker
}

rt=$(pwd)
enable_bt=0
install_firefox=0

clear
echo "***********************************************"
echo " Post-Instalación de Debian 13 (Trixie)"
echo " Escritorio i3 + LXDM - HP EliteBook 840 G6"
echo " El usuario debe pertenecer al grupo sudo"
echo "***********************************************"
echo ""
sleep 2s
echo "Introduzca contraseña para continuar"
sudo -k
if sudo true; then
	clear
	echo "Iniciando Instalación..."
	sleep 1s
else
	clear
	echo "Debe introducir contraseña para continuar"
	exit 1
fi

enable_nonfree_firmware

echo "Actualizando índices y sistema..."
if ! sudo apt-get update && sudo apt-get upgrade -y; then
	echo "Falló la actualización del sistema."
	exit 1
fi

echo "Instalando paquetes base, escritorio y soporte del EliteBook..."
echo "lxdm shared/default-x-display-manager select lxdm" | sudo debconf-set-selections
base_pkgs=(
	at-spi2-core xdg-user-dirs network-manager network-manager-gnome gvfs
	7zip nano htop fastfetch lm-sensors
	systemd-zram-generator tlp tlp-rdw thermald
	intel-microcode firmware-linux firmware-iwlwifi firmware-sof-signed
	intel-media-va-driver-non-free vainfo
	brightnessctl xserver-xorg-input-libinput bolt fwupd nvme-cli smartmontools
	xorg xinit x11-xserver-utils lxdm mousepad xarchiver lxpolkit
	i3-wm i3blocks i3lock i3status rofi dunst imagemagick feh
	fonts-font-awesome fonts-noto-core fonts-noto-color-emoji
	alsa-utils pipewire pipewire-audio pipewire-pulse wireplumber libspa-0.2-bluetooth
	pamixer bluez pavucontrol upower picom playerctl
	xterm lxappearance pcmanfm xss-lock papirus-icon-theme scrot
	stterm sysstat alacritty systemd-timesyncd fish curl git
)

if ! sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${base_pkgs[@]}"; then
	echo "Falló la instalación de paquetes base. Revise los nombres en APT."
	exit 1
fi

# Quita driver legacy de Intel si existiera para usar modesetting de Xorg
if dpkg -l xserver-xorg-video-intel >/dev/null 2>&1; then
	sudo apt-get remove -y xserver-xorg-video-intel || true
fi

configure_memory
write_hardware_tuning
setup_groups
setup_fish_shell
sudo update-initramfs -u -k all

# Ofimática
clear
echo "Paquetes de Oficina"
echo "-------------------"
echo "1. Abiword + Gnumeric"
echo "2. LibreOffice"
echo "3. Sin Paquetes de Oficina"
read -r o
spell="aspell hunspell-es"
case $o in
	1) o="abiword gnumeric $spell" ;;
	2) o="libreoffice libreoffice-l10n-es $spell" ;;
	*) echo "Se ha omitido la instalación de paquetes de Oficina"; o="" ;;
esac

# Navegadores
clear
echo "Navegadores"
echo "-------------------"
echo "1. Firefox ESR - recomendado"
echo "2. Chromium"
echo "3. Epiphany (GNOME Web)"
read -r w
case $w in
	1) w="firefox-esr firefox-esr-l10n-es-ar"; install_firefox=1 ;;
	2) w="chromium chromium-l10n" ;;
	3) w="epiphany-browser" ;;
	*) echo "Se ha omitido la instalación del navegador"; w="" ;;
esac

# Multimedia
clear
echo "Multimedia"
echo "-------------------"
echo "1. VLC"
echo "2. mpv + audacious"
read -r m
case $m in
1) m="vlc" ;;
2) m="mpv audacious" ;;
*) echo "Se ha omitido la instalación de reproductores multimedia"; m="" ;;
esac
if [ -n "${o}${w}${m}" ]; then
echo "Instalando los paquetes seleccionados..."
# shellcheck disable=SC2086
sudo apt-get install -y $o $w $m
fi
if [ "$install_firefox" -eq 1 ]; then
write_firefox_policy
fi

Impresoras

clear
echo "Impresoras"
echo "Instalar soporte de impresión CUPS?"
echo "-----------------------------------------------------------------"
echo "1. Si"
echo "2. No"
read -r m
case $m in
1)
sudo apt-get install -y cups cups-filters printer-driver-gutenprint foomatic-db avahi-daemon hplip printer-driver-brlaser libnss-mdns system-config-printer
sudo systemctl enable --now cups avahi-daemon
;;
*) echo "Se ha omitido la instalación de CUPS" ;;
esac

Bluetooth

clear
echo "Bluetooth"
echo "Activar bluetooth al arranque e instalar blueman?"
echo "-----------------------------------------------------------------"
echo "1. Si"
echo "2. No"
read -r m
case $m in
1)
sudo apt-get install -y blueman
enable_bt=1
;;
*) echo "bluetooth no se activará al arranque." ;;
esac

Docker

clear
echo "Instalamos Docker CE + Compose? (ingresar 1 para instalar)"
read -r d
case $d in
1) install_docker_ce ;;
*) echo "Se ha omitido la instalación de Docker" ;;
esac
echo "Copiando archivos de configuración..."
cd "$rt" || exit 1
xdg-user-dirs-update
[ -f lxdm.conf ] && sudo cp lxdm.conf /etc/lxdm/lxdm.conf
mkdir -p ~/Fondosvs ~/.config
cp bg* ~/Fondosvs/ 2>/dev/null || true
sudo mkdir -p /usr/share/backgrounds
sudo cp bg* /usr/share/backgrounds/ 2>/dev/null || true
[ -f nanorc ] && cp nanorc ~/.nanorc
[ -f "$rt/config/picom.conf" ] && cp "$rt/config/picom.conf" ~/.config/picom.conf
[ -f Xresources ] && cp Xresources ~/.Xresources
[ -d Scripts ] && cp -R Scripts ~/
for dir in i3 rofi clearine gtk-3.0; do
[ -d "config/$dir" ] && cp -R "config/$dir" ~/.config/
done
chmod +x ~/.config/i3/scripts/power-profiles ~/.config/i3/scripts/ppd-status 2>/dev/null || true

# LXDM usa rutas distintas para su greeter según la distribución.
lxdm_greeter=""
for candidate in /usr/lib/lxdm/lxdm-greeter-gtk /usr/libexec/lxdm-greeter-gtk /usr/libexec/lxdm/lxdm-greeter-gtk; do
	if [ -x "$candidate" ]; then
		lxdm_greeter=$candidate
		break
	fi
done
if [ -z "$lxdm_greeter" ]; then
	echo "No se encontró el greeter de LXDM; revise la instalación del paquete lxdm."
	exit 1
fi
sudo sed -i "s|^greeter=.*|greeter=$lxdm_greeter|" /etc/lxdm/lxdm.conf

Ajusta sudo en scripts de i3 si usaban wheel en vez de sudo

if [ -d ~/.config/i3/scripts ]; then
sed -i 's|/usr/bin/tlp|/usr/sbin/tlp|g' ~/.config/i3/scripts/* 2>/dev/null || true
fi
echo "Activando servicios systemd..."
sudo systemctl daemon-reload
sudo systemctl enable NetworkManager
if ! sudo dpkg-reconfigure -f noninteractive lxdm; then
	echo "No se pudo seleccionar LXDM como gestor de pantalla predeterminado."
	exit 1
fi
sudo systemctl set-default graphical.target
if ! sudo systemctl enable --now lxdm.service; then
	echo "No se pudo habilitar o iniciar LXDM. Estado del servicio:"
	sudo systemctl status lxdm --no-pager || true
	 exit 1
fi
sudo systemctl enable tlp
sudo systemctl enable thermald
sudo systemctl enable systemd-timesyncd
sudo systemctl enable fstrim.timer
sudo systemctl start /dev/zram0 2>/dev/null || true
if [ "$enable_bt" -eq 1 ]; then
sudo systemctl enable --now bluetooth
else
sudo systemctl disable bluetooth 2>/dev/null || true
fi
echo ""
echo "Instalación en Debian 13 completada."
echo ""
echo "Reinicie para cargar microcódigo, grupos, TLP e i915."
echo "Compruebe video con: vainfo"
echo "Compruebe energía con: sudo tlp-stat -s"
echo "Compruebe ZRAM con: sudo /usr/sbin/zramctl"
echo ""
read -r -p "Pulse Enter para finalizar..."
clear