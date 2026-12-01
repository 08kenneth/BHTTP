#!/usr/bin/env bash
# ===================================================================
# INSTALADOR AUTOMÁTICO BTUN / BHTTP - REPOSITORIO 08kenneth/BHTTP
# ===================================================================

set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "❌ Error: Este instalador debe ejecutarse como root (sudo)." >&2
    exit 1
fi

echo "================================================================="
echo "   🚀 INICIANDO INSTALACIÓN AUTOMÁTICA DE BHTTP / BTUN / V2RAY  "
echo "   📦 Repositorio: https://github.com/08kenneth/BHTTP.git       "
echo "================================================================="

# Liberar puerto 53 de systemd-resolved por si el usuario decide agregarlo manualmente
if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    sed -i 's/#DNSStubListener=yes/DNSStubListener=no/' /etc/systemd/resolved.conf 2>/dev/null || true
    sed -i 's/DNSStubListener=yes/DNSStubListener=no/' /etc/systemd/resolved.conf 2>/dev/null || true
    systemctl restart systemd-resolved 2>/dev/null || true
fi

# 1. Actualizar e instalar dependencias del sistema
echo "1/7 🔄 Instalando dependencias del sistema..."
apt update -y
apt install -y golang git libpam0g-dev iptables build-essential nano ufw curl net-tools shadow-utils || apt install -y golang git libpam0g-dev iptables build-essential nano ufw curl net-tools passwd

# 2. Clonar o actualizar el repositorio
REPO_DIR="/root/BHTTP"
if [[ ! -d "$REPO_DIR" ]]; then
    echo "2/7 ⬇️ Clonando repositorio desde GitHub..."
    git clone https://github.com/08kenneth/BHTTP.git "$REPO_DIR"
else
    echo "2/7 ⬇️ Actualizando repositorio desde GitHub..."
    cd "$REPO_DIR" && git pull || true
fi

cd "$REPO_DIR"

# 3. Dar permisos y compilar
echo "3/7 ⚙️ Compilando binarios de Go (btun-server, bilola-server, xhttp)..."
chmod +x build-btun.sh deploy/btun/install.sh

CGO_ENABLED=1 ./build-btun.sh
ARCH=$(go env GOARCH)
go build -trimpath -ldflags="-s -w" -o build/bilola-server-linux-$ARCH ./cmd/bilola-server
go build -trimpath -ldflags="-s -w" -o build/bilola-xhttp-server-linux-$ARCH ./cmd/xhttp-server

# 4. Desplegar servicios systemd
echo "4/7 🚀 Desplegando servicios systemd de BTUN..."
./deploy/btun/install.sh

# Habilitar autenticación por contraseña en OpenSSH
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
grep -q "^UseDNS" /etc/ssh/sshd_config || echo "UseDNS no" >> /etc/ssh/sshd_config
systemctl restart sshd || systemctl restart ssh

# Habilitar IP Forwarding
sysctl -w net.ipv4.ip_forward=1
grep -q "^net.ipv4.ip_forward=1" /etc/sysctl.conf || echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf

# 5. Abrir puertos base en UFW y IPTABLES Firewall (BTUN 7300 y X-UI 54321)
echo "5/7 🛡️ Configurando Firewall (UFW & IPTABLES)..."
for p in 7300 54321; do
    ufw allow "$p"/tcp >/dev/null 2>&1 || true
    ufw allow "$p"/udp >/dev/null 2>&1 || true
    iptables -I INPUT -p tcp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
    iptables -I INPUT -p udp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
done

# 6. Crear menú de administración /usr/local/bin/ktun
echo "6/7 🎮 Instalando menú de administración 'ktun'..."
cat << 'MENU_EOF' > /usr/local/bin/ktun
#!/usr/bin/env bash
set -euo pipefail
if [[ "${EUID}" -ne 0 ]]; then echo "❌ Ejecutar como root." >&2; exit 1; fi

VERSION="1.4.5"
REPO_URL="https://github.com/08kenneth/BHTTP.git"
REPO_DIR="/root/BHTTP"
BHTTP_SERVICE="/etc/systemd/system/btun-bhttp.service"
BTUN_ENV="/etc/btun/server.env"
LIMITS_FILE="/etc/security/limits.conf"

# Colores ANSI Estilo Azul Profesional
CYAN='\033[0;36m'
BLUE='\033[1;34m'
LBLUE='\033[1;36m'
GREEN='\033[1;32m'
RED='\033[1;31m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m' # No Color

get_bhttp_ports() {
    local ports=""
    if [[ -f "$BHTTP_SERVICE" ]]; then
        ports=$(grep -E '--listen' "$BHTTP_SERVICE" 2>/dev/null | sed -n 's/.*--listen \([^ ]*\).*/\1/p' | tr ',' ' ' | sed -E 's/0\.0\.0\.0://g' | xargs || true)
    fi
    [[ -z "$ports" ]] && ports=$(ss -tulpn 2>/dev/null | grep -E 'LISTEN' | grep -E 'bilola-server|bilola|bhttp' | awk '{print $5}' | grep -oP '\d+$' | sort -n -u | xargs || true)
    [[ -z "$ports" ]] && echo "Ninguno (Usa la Opción 1 para agregar)" || echo "$ports"
}

get_btun_ports() {
    local ports=""
    ports=$(ss -tulpn 2>/dev/null | grep -E 'LISTEN|UNCONN' | grep -E 'btun-server|btun' | awk '{print $5}' | grep -oP '\d+$' | sort -n -u | xargs || true)
    if [[ -z "$ports" && -f "$BTUN_ENV" ]]; then
        ports=$(grep -E '^BTUN_TCP_LISTEN=' "$BTUN_ENV" 2>/dev/null | cut -d'=' -f2 | tr -d '"' | tr -d "'" || true)
    fi
    ports_clean=$(echo "$ports" | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+://g' | tr ',' ' ' | xargs)
    [[ -z "$ports_clean" ]] && echo "7300" || echo "$ports_clean"
}

get_xray_ports() {
    local ports=""
    # Solo mostrar sockets en estado LISTEN del servidor (sin sockets cliente efímeros ni puerto web 54321)
    ports=$(ss -tulpn 2>/dev/null | grep -E 'LISTEN' | grep -E 'xray|v2ray' | awk '{print $5}' | grep -oP '\d+$' | grep -v '54321' | sort -n -u | xargs || true)
    ports_clean=$(echo "$ports" | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+://g' | tr ',' ' ' | xargs)
    [[ -z "$ports_clean" ]] && echo "Ninguno" || echo "$ports_clean"
}

get_bhttp_target() {
    local target=""
    # 1. Consultar systemd directamente en vivo
    target=$(systemctl show -p ExecStart btun-bhttp 2>/dev/null | sed -n 's/.*--target[ =]\([^ ]*\).*/\1/p' | tr -d '\\' | head -n 1 | xargs || true)

    # 2. Si systemd no lo retorna, leer el archivo .service en disco
    if [[ -z "$target" && -f "$BHTTP_SERVICE" ]]; then
        target=$(grep -E '--target' "$BHTTP_SERVICE" 2>/dev/null | sed -n 's/.*--target[ =]\([^ ]*\).*/\1/p' | tr -d '\\' | head -n 1 | xargs || true)
    fi
    [[ -z "$target" ]] && echo "127.0.0.1:22" || echo "$target"
}

get_xui_status() {
    if systemctl is-active --quiet x-ui 2>/dev/null; then
        echo -e "${GREEN}ACTIVO (Puerto 54321)${NC}"
    else
        echo -e "${RED}INACTIVO${NC}"
    fi
}

show_menu() {
    clear
    echo -e "${BLUE}========================================================================${NC}"
    echo -e "${LBLUE}       ██╗  ██╗████████╗██╗   ██╗███╗   ██╗                              ${NC}"
    echo -e "${LBLUE}       ██║ ██╔╝╚══██╔══╝██║   ██║████╗  ██║                              ${NC}"
    echo -e "${LBLUE}       █████═╝    ██║   ██║   ██║██╔██╗ ██║                              ${NC}"
    echo -e "${LBLUE}       ██╔═██╗    ██║   ██║   ██║██║╚██╗██║                              ${NC}"
    echo -e "${LBLUE}       ██║  ██╗   ██║   ╚██████╔╝██║ ╚████║                              ${NC}"
    echo -e "${LBLUE}       ╚═╝  ╚═╝   ╚═╝    ╚═════╝ ╚═╝  ╚═══╝                              ${NC}"
    echo -e "${BLUE}========================================================================${NC}"
    echo -e "${CYAN}          🚀 PANEL DE ADMINISTRACIÓN KTUN v${VERSION}                            ${NC}"
    echo -e "${CYAN}             📦 Repositorio: @Jenken_code                            ${NC}"
    echo -e "${BLUE}========================================================================${NC}"

    bhttp_clean=$(get_bhttp_ports)
    target_raw=$(get_bhttp_target)
    btun_clean=$(get_btun_ports)
    xray_ports=$(get_xray_ports)
    xui_st=$(get_xui_status)

    echo -e "  ${YELLOW}📡 PUERTOS BHTTP ${NC} : ${BOLD}${bhttp_clean}${NC}"
    echo -e "  ${YELLOW}⚡ PUERTOS XRAY  ${NC} : ${BOLD}${xray_ports}${NC} | ${BOLD}BTUN: ${btun_clean}${NC}"
    echo -e "  ${YELLOW}🎯 DESTINO BHTTP ${NC} : ${GREEN}${BOLD}${target_raw}${NC}"
    echo -e "  ${YELLOW}💻 PANEL X-UI    ${NC} : ${BOLD}${xui_st}${NC}"
    echo -e "${BLUE}========================================================================${NC}"
    echo -e " ${LBLUE}1)${NC} 🌐 Configurar Puertos de Escucha BHTTP"
    echo -e " ${LBLUE}2)${NC} 🔄 Redirigir Tráfico BHTTP (Selección Directa de Puerto)"
    echo -e " ${LBLUE}3)${NC} 📡 Cambiar Puerto Nativo BTUN"
    echo -e " ${LBLUE}4)${NC} 🔍 Ver Puertos y Sockets Escuchando en Tiempo Real"
    echo -e "${BLUE}------------------------------------------------------------------------${NC}"
    echo -e " ${LBLUE}5)${NC} 👤 Crear Usuario ${CYAN}(con Días de Expiración y Límite)${NC}"
    echo -e " ${LBLUE}6)${NC} 📅 Modificar Días de Expiración de Usuario"
    echo -e " ${LBLUE}7)${NC} 🔒 Modificar Límite de Conexiones Simultáneas"
    echo -e " ${LBLUE}8)${NC} 🔑 Cambiar Contraseña de Usuario"
    echo -e " ${LBLUE}9)${NC} ❌ Eliminar Usuario"
    echo -e " ${LBLUE}10)${NC} 📋 Listar Usuarios ${CYAN}(con Cronómetro y Días Restantes)${NC}"
    echo -e "${BLUE}------------------------------------------------------------------------${NC}"
    echo -e " ${LBLUE}11)${NC} 🚀 Instalar Panel X-UI Automático ${CYAN}(admin / 54321)${NC}"
    echo -e " ${LBLUE}12)${NC} 🔑 Cambiar Usuario/Password/Puerto de X-UI"
    echo -e " ${LBLUE}13)${NC} 🔄 Actualizar Menú y Servicios desde GitHub ${CYAN}(Auto-Update)${NC}"
    echo -e " ${LBLUE}14)${NC} 🧹 Reiniciar / Descartar Cambios Locales ${CYAN}(git reset)${NC}"
    echo -e " ${LBLUE}15)${NC} 📊 Ver Estado de Servicios y Logs"
    echo -e " ${LBLUE}16)${NC} 🔄 Reiniciar Servicios"
    echo -e " ${LBLUE}0)${NC} 🚪 Salir"
    echo -e "${BLUE}========================================================================${NC}"
    read -p "Selecciona una opción [0-16]: " option
    echo ""
}

pause() {
    echo ""
    read -p "Presiona ENTER para volver al menú principal..." _
}

show_active_ports() {
    echo -e "${BLUE}========================================================================${NC}"
    echo -e "${LBLUE}   📡 PUERTOS Y SOCKETS ACTUALMENTE ESCUCHANDO                          ${NC}"
    echo -e "${BLUE}========================================================================${NC}"
    if command -v ss >/dev/null 2>&1; then
        ss -tulpn | grep -E 'LISTEN|UNCONN' || ss -tulpn
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tulpn
    fi
    pause
}

add_bhttp_ports() {
    echo -e "${CYAN}=== CONFIGURAR PUERTOS DE ESCUCHA BHTTP ===${NC}"
    echo -e "Puertos actualmente guardados: ${BOLD}$(get_bhttp_ports)${NC}"
    echo ""
    read -p "Ingresa los puertos BHTTP separados por espacio (ejemplo: 53 80 90 443 7080 7443 8080 8082 8880): " ports

    if [[ -z "$ports" ]]; then
        echo -e "${YELLOW}⚠️ No ingresaste ningún puerto. Conservando configuración actual.${NC}"
        pause; return
    fi

    listen_arg=""
    ports_clean=$(echo "$ports" | tr ',' ' ')
    for p in $ports_clean; do
        p=$(echo "$p" | xargs)
        if [[ "$p" =~ ^[0-9]+$ ]]; then
            [[ -z "$listen_arg" ]] && listen_arg="0.0.0.0:$p" || listen_arg="$listen_arg,0.0.0.0:$p"
            command -v ufw >/dev/null 2>&1 && ufw allow "$p"/tcp >/dev/null 2>&1 || true
            command -v ufw >/dev/null 2>&1 && ufw allow "$p"/udp >/dev/null 2>&1 || true
            iptables -I INPUT -p tcp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
            iptables -I INPUT -p udp --dport "$p" -j ACCEPT >/dev/null 2>&1 || true
        fi
    done

    if [[ -n "$listen_arg" && -f "$BHTTP_SERVICE" ]]; then
        sed -i -E "s|--listen [^ \\\\]+|--listen $listen_arg|g" "$BHTTP_SERVICE"
        systemctl daemon-reload && systemctl restart btun-bhttp
        echo -e "${GREEN}✅ Puertos de BHTTP guardados e iniciados exitosamente en:${NC}"
        echo -e "   ${BOLD}$listen_arg${NC}"
    else
        echo -e "${RED}❌ Puertos no válidos.${NC}"
    fi
    pause
}

toggle_bhttp_target() {
    echo -e "${CYAN}=== REDIRIGIR TRÁFICO BHTTP ===${NC}"
    cur_tgt=$(get_bhttp_target)
    echo -e "🎯 ${YELLOW}Destino BHTTP actual:${NC} ${GREEN}${BOLD}${cur_tgt}${NC}"
    echo ""
    echo -e "⚡ ${YELLOW}Puertos LISTEN activos detectados en la VPS:${NC}"

    declare -A target_map
    idx=1

    # 1) SSH
    echo -e "   ${LBLUE}${idx})${NC} SSH   : 22"
    target_map["$idx"]="127.0.0.1:22"
    idx=$((idx + 1))

    # 2) BTUN
    btun_p=$(get_btun_ports)
    echo -e "   ${LBLUE}${idx})${NC} BTUN  : ${btun_p}"
    target_map["$idx"]="127.0.0.1:${btun_p}"
    idx=$((idx + 1))

    # Puertos XRAY LISTEN detectados
    xray_ports_str=$(get_xray_ports)
    if [[ "$xray_ports_str" != "Ninguno" ]]; then
        for xp in $xray_ports_str; do
            echo -e "   ${LBLUE}${idx})${NC} XRAY  : ${xp}"
            target_map["$idx"]="127.0.0.1:${xp}"
            idx=$((idx + 1))
        done
    fi

    # Opción manual
    echo -e "   ${LBLUE}${idx})${NC} Ingresar Otro Puerto Manualmente"
    manual_idx=$idx

    echo ""
    read -p "Selecciona una opción [1-${idx}]: " target_opt

    selected_tgt=""
    if [[ -n "${target_map[$target_opt]:-}" ]]; then
        selected_tgt="${target_map[$target_opt]}"
    elif [[ "$target_opt" == "$manual_idx" ]]; then
        read -p "Ingresa el puerto de destino (ejemplo: 18935): " custom_p
        if [[ -n "$custom_p" && "$custom_p" =~ ^[0-9]+$ ]]; then
            selected_tgt="127.0.0.1:$custom_p"
        fi
    fi

    if [[ -n "$selected_tgt" && -f "$BHTTP_SERVICE" ]]; then
        sed -i -E "s|--target [0-9a-zA-Z\.:_-]+|--target $selected_tgt|g" "$BHTTP_SERVICE"
        systemctl daemon-reload
        systemctl restart btun-bhttp
        echo -e "${GREEN}✅ Destino BHTTP guardado y cambiado exitosamente a:${NC} ${BOLD}${selected_tgt}${NC}"
    else
        echo -e "${RED}❌ Opción o puerto no válido.${NC}"
    fi
    pause
}

install_xui_v2ray() {
    echo -e "${CYAN}=== INSTALACIÓN AUTOMÁTICA DE PANEL X-UI (V2RAY / XRAY) ===${NC}"
    echo "Instalando X-UI..."
    bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3-ui/master/install.sh) || bash <(curl -Ls https://raw.githubusercontent.com/vaxilu/x-ui/master/install.sh)

    # Abrir puerto 54321 en firewall
    command -v ufw >/dev/null 2>&1 && ufw allow 54321/tcp >/dev/null 2>&1 || true
    command -v iptables >/dev/null 2>&1 && iptables -I INPUT -p tcp --dport 54321 -j ACCEPT >/dev/null 2>&1 || true

    # Configurar credenciales fijas por defecto (admin / admin / 54321)
    if [[ -f "/usr/local/x-ui/x-ui" ]]; then
        /usr/local/x-ui/x-ui setting -username admin -password admin -port 54321 || true
        systemctl restart x-ui || true
    fi

    # Detectar y preguntar puerto para redirigir BHTTP
    xray_ports_str=$(get_xray_ports)
    echo ""
    echo -e "⚡ Puertos LISTEN activos detectados en Xray: ${BOLD}${xray_ports_str}${NC}"
    read -p "Ingresa el puerto de la Inbound creada en X-UI para redirigir BHTTP (ej: 18935 o 10085): " target_p
    if [[ -n "$target_p" && "$target_p" =~ ^[0-9]+$ && -f "$BHTTP_SERVICE" ]]; then
        sed -i -E "s|--target [0-9a-zA-Z\.:_-]+|--target 127.0.0.1:$target_p|g" "$BHTTP_SERVICE"
        systemctl daemon-reload && systemctl restart btun-bhttp
        echo -e "${GREEN}✅ BHTTP redirigido a Xray/V2Ray (127.0.0.1:$target_p).${NC}"
    fi

    ip_pub=$(curl -s4 ifconfig.me || curl -s4 api.ipify.org || echo "TU_IP_VPS")
    echo -e "${GREEN}========================================================================${NC}"
    echo -e "${GREEN}  🎉 PANEL X-UI INSTALADO CORRECTAMENTE                                ${NC}"
    echo -e "  🌐 Acceso Web  : http://${ip_pub}:54321"
    echo -e "  👤 Usuario     : admin"
    echo -e "  🔑 Contraseña  : admin"
    echo -e "${GREEN}========================================================================${NC}"
    pause
}

manage_xui_credentials() {
    echo -e "${CYAN}=== GESTIONAR CREDENCIALES Y PUERTO DE X-UI ===${NC}"
    if [[ ! -f "/usr/local/x-ui/x-ui" ]]; then
        echo -e "${RED}❌ X-UI no está instalado. Utiliza la opción 11 para instalarlo.${NC}"
        pause; return
    fi
    read -p "Nuevo Usuario de X-UI (ej: admin): " xuser
    read -p "Nueva Contraseña de X-UI (ej: admin): " xpass
    read -p "Nuevo Puerto de X-UI (ej: 54321): " xport

    [[ -z "$xuser" ]] && xuser="admin"
    [[ -z "$xpass" ]] && xpass="admin"
    [[ -z "$xport" || ! "$xport" =~ ^[0-9]+$ ]] && xport="54321"

    /usr/local/x-ui/x-ui setting -username "$xuser" -password "$xpass" -port "$xport"
    command -v ufw >/dev/null 2>&1 && ufw allow "$xport"/tcp >/dev/null 2>&1 || true
    systemctl restart x-ui

    echo -e "${GREEN}✅ Credenciales y puerto de X-UI actualizados exitosamente.${NC}"
    echo -e "🌐 Acceso Web  : http://TU_IP_VPS:${xport}"
    echo -e "👤 Usuario     : ${xuser}"
    echo -e "🔑 Contraseña  : ${xpass}"
    pause
}

change_btun_port() {
    echo -e "${CYAN}=== CAMBIAR PUERTO NATIVO BTUN ===${NC}"
    read -p "Nuevo puerto BTUN (ej: 7300): " new_port
    if [[ "$new_port" =~ ^[0-9]+$ ]]; then
        sed -i -E "s|^BTUN_TCP_LISTEN=.*|BTUN_TCP_LISTEN=0.0.0.0:$new_port|g" "$BTUN_ENV"
        sed -i -E "s|^BTUN_UDP_LISTEN=.*|BTUN_UDP_LISTEN=0.0.0.0:$new_port|g" "$BTUN_ENV"
        command -v ufw >/dev/null 2>&1 && ufw allow "$new_port"/tcp >/dev/null 2>&1 && ufw allow "$new_port"/udp >/dev/null 2>&1 || true
        systemctl restart btun-protocol
        echo -e "${GREEN}✅ Puerto BTUN actualizado a $new_port.${NC}"
    else
        echo -e "${RED}❌ Error: El puerto debe ser un número.${NC}"
    fi
    pause
}

add_user() {
    echo -e "${CYAN}=== CREAR NUEVO USUARIO ===${NC}"
    read -p "Nombre de usuario: " username
    [[ -z "$username" ]] && { pause; return; }
    if id "$username" &>/dev/null; then
        echo -e "${YELLOW}⚠️ El usuario '$username' ya existe.${NC}"
        pause; return
    fi
    read -p "Contraseña: " password
    [[ -z "$password" ]] && { pause; return; }
    read -p "Días de validez (ejemplo: 30): " days
    [[ -z "$days" || ! "$days" =~ ^[0-9]+$ ]] && days=30
    read -p "Límite de conexiones simultáneas (ejemplo: 2): " maxlogins
    [[ -z "$maxlogins" || ! "$maxlogins" =~ ^[0-9]+$ ]] && maxlogins=2

    useradd -m "$username" && echo "$username:$password" | chpasswd

    # Establecer fecha de expiración
    exp_date=$(date -d "+$days days" +%Y-%m-%d)
    chage -E "$exp_date" "$username"

    # Establecer límite de conexiones en limits.conf
    sed -i "/^$username /d" "$LIMITS_FILE"
    echo "$username hard maxlogins $maxlogins" >> "$LIMITS_FILE"

    echo -e "${GREEN}✅ Usuario '$username' creado con éxito.${NC}"
    echo -e "📅 Expiración: $exp_date ($days días)"
    echo -e "🔒 Límite conexiones: $maxlogins simultáneas"
    pause
}

change_user_expiration() {
    echo -e "${CYAN}=== MODIFICAR DÍAS DE EXPIRACIÓN ===${NC}"
    read -p "Nombre de usuario: " username
    if ! id "$username" &>/dev/null; then
        echo -e "${RED}❌ El usuario '$username' no existe.${NC}"
        pause; return
    fi
    read -p "Nuevos días de validez desde hoy (ejemplo: 30): " days
    if [[ "$days" =~ ^[0-9]+$ ]]; then
        exp_date=$(date -d "+$days days" +%Y-%m-%d)
        chage -E "$exp_date" "$username"
        echo -e "${GREEN}✅ Usuario '$username' actualizado. Expira el $exp_date ($days días restantes).${NC}"
    else
        echo -e "${RED}❌ Días no válidos.${NC}"
    fi
    pause
}

change_user_connections() {
    echo -e "${CYAN}=== MODIFICAR LÍMITE DE CONEXIONES ===${NC}"
    read -p "Nombre de usuario: " username
    if ! id "$username" &>/dev/null; then
        echo -e "${RED}❌ El usuario '$username' no existe.${NC}"
        pause; return
    fi
    read -p "Nuevo límite de conexiones simultáneas (ejemplo: 2): " maxlogins
    if [[ "$maxlogins" =~ ^[0-9]+$ ]]; then
        sed -i "/^$username /d" "$LIMITS_FILE"
        echo "$username hard maxlogins $maxlogins" >> "$LIMITS_FILE"
        echo -e "${GREEN}✅ Límite de '$username' establecido a $maxlogins conexiones simultáneas.${NC}"
    else
        echo -e "${RED}❌ Límite no válido.${NC}"
    fi
    pause
}

change_password() {
    echo -e "${CYAN}=== CAMBIAR CONTRASEÑA ===${NC}"
    read -p "Nombre de usuario: " username
    if ! id "$username" &>/dev/null; then
        echo -e "${RED}❌ El usuario '$username' no existe.${NC}"
        pause; return
    fi
    read -p "Nueva Contraseña: " password
    echo "$username:$password" | chpasswd
    echo -e "${GREEN}✅ Contraseña de '$username' actualizada.${NC}"
    pause
}

delete_user() {
    echo -e "${CYAN}=== ELIMINAR USUARIO ===${NC}"
    read -p "Nombre de usuario a eliminar: " username
    if id "$username" &>/dev/null; then
        userdel -r "$username" 2>/dev/null || userdel "$username"
        sed -i "/^$username /d" "$LIMITS_FILE"
        echo -e "${GREEN}✅ Usuario '$username' eliminado.${NC}"
    else
        echo -e "${RED}❌ El usuario '$username' no existe.${NC}"
    fi
    pause
}

list_users() {
    echo -e "${BLUE}====================================================================================================${NC}"
    echo -e "${LBLUE} 👤 USUARIOS REGISTRADOS | 📅 FECHA EXPIRACIÓN | ⏳ CRONÓMETRO (RESTA) | 🔒 LÍMITE CONEXIONES ${NC}"
    echo -e "${BLUE}====================================================================================================${NC}"
    now_sec=$(date +%s)
    awk -F: '$3 >= 1000 && $3 < 60000 {print $1}' /etc/passwd | while read -r user; do
        exp_str=$(chage -l "$user" 2>/dev/null | grep 'Account expires' | cut -d: -f2 | xargs || echo "Never")
        max_log=$(grep -E "^$user " "$LIMITS_FILE" 2>/dev/null | awk '{print $NF}' || echo "Sin Límite")
        if [[ "$exp_str" == "never" || "$exp_str" == "Never" ]]; then
            printf " 👤 %-15s | 📅 %-17s | ⏳ %-21s | 🔒 %s\n" "$user" "Sin Expiración" "Ilimitado" "$max_log"
        else
            exp_sec=$(date -d "$exp_str" +%s 2>/dev/null || echo "0")
            if [[ "$exp_sec" -gt 0 ]]; then
                diff_sec=$(( exp_sec - now_sec ))
                diff_days=$(( diff_sec / 86400 ))
                if [[ "$diff_days" -lt 0 ]]; then
                    status_days="${RED}❌ EXPIRADO (${diff_days}d)${NC}"
                else
                    status_days="${GREEN}🟢 ${diff_days} días restantes${NC}"
                fi
                printf " 👤 %-15s | 📅 %-17s | ⏳ %-28b | 🔒 %s\n" "$user" "$exp_str" "$status_days" "$max_log"
            else
                printf " 👤 %-15s | 📅 %-17s | ⏳ %-28b | 🔒 %s\n" "$user" "$exp_str" "Desconocido" "$max_log"
            fi
        fi
    done
    echo -e "${BLUE}====================================================================================================${NC}"
    pause
}

update_from_github() {
    echo -e "${CYAN}=== ACTUALIZAR MENÚ Y SERVICIOS DESDE GITHUB (08kenneth/BHTTP) ===${NC}"
    echo "⬇️ Descargando la última versión del instalador setup.sh desde BHTTP..."

    # Auto-actualizar setup.sh desde BHTTP y reinstalar ktun automáticamente
    curl -sSL "https://raw.githubusercontent.com/08kenneth/BHTTP/main/setup.sh" -o /tmp/setup.sh || curl -sSL "https://raw.githubusercontent.com/08kenneth/BHTTP/master/setup.sh" -o /tmp/setup.sh
    chmod +x /tmp/setup.sh
    bash /tmp/setup.sh

    echo -e "${GREEN}✅ Menú 'ktun' y servicios actualizados exitosamente desde BHTTP.${NC}"
    pause
}

reset_local_changes() {
    echo -e "${CYAN}=== REINICIAR / DESCARTAR CAMBIOS LOCALES ===${NC}"
    read -p "¿Descartar todos los cambios locales y restaurar estado de Git? (s/n): " confirm
    if [[ "$confirm" =~ ^[Ss]$ ]]; then
        cd "$REPO_DIR"
        git reset --hard HEAD
        git clean -fd
        echo -e "${GREEN}✅ Cambios locales descartados. Repositorio limpio.${NC}"
    else
        echo "Operación cancelada."
    fi
    pause
}

status_services() {
    echo -e "${CYAN}=== ESTADO DE LOS SERVICIOS ===${NC}"
    systemctl status btun-protocol btun-bhttp x-ui --no-pager || true
    echo ""
    echo -e "${CYAN}=== ÚLTIMOS LOGS DE ERRORES EN BTUN ===${NC}"
    journalctl -u btun-protocol -n 15 --no-pager || true
    pause
}

restart_services() {
    echo -e "${CYAN}🔄 Reiniciando todos los servicios...${NC}"
    systemctl daemon-reload
    systemctl restart btun-protocol btun-routing btun-bhttp btun-xhttp x-ui 2>/dev/null || systemctl restart btun-bhttp
    echo -e "${GREEN}✅ Todos los servicios reiniciados correctamente.${NC}"
    pause
}

while true; do
    show_menu
    case "$option" in
        1) add_bhttp_ports ;;
        2) toggle_bhttp_target ;;
        3) change_btun_port ;;
        4) show_active_ports ;;
        5) add_user ;;
        6) change_user_expiration ;;
        7) change_user_connections ;;
        8) change_password ;;
        9) delete_user ;;
        10) list_users ;;
        11) install_xui_v2ray ;;
        12) manage_xui_credentials ;;
        13) update_from_github ;;
        14) reset_local_changes ;;
        15) status_services ;;
        16) restart_services ;;
        0) echo -e "${GREEN}👋 ¡Hasta luego!${NC}"; exit 0 ;;
        *) echo -e "${RED}❌ Opción no válida.${NC}"; pause ;;
    esac
done
MENU_EOF

chmod +x /usr/local/bin/ktun
ln -sf /usr/local/bin/menu-bhttp

# Iniciar los servicios
systemctl daemon-reload
systemctl enable --now btun-protocol btun-routing btun-bhttp btun-xhttp

echo ""
echo "================================================================="
echo "  🎉 ¡INSTALACIÓN COMPLETADA CON ÉXITO!                          "
echo "  🎮 Para gestionar tu servidor (puertos, usuarios) escribe:     "
echo "      ktun                                                       "
echo "================================================================="
