#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

#
# Скрипт для создания шаблона Ubuntu/Debian/AlmaLinux Cloud-Init VM в Proxmox

###############################################################################
# Общие настройки
# Трассировка (set -x) включается ниже, после чтения .env: иначе CIPASSWORD
# и остальные значения из .env попадают в stderr и логи.
set -euo pipefail

# Создаём временную директорию для безопасной работы с временными файлами
# (не TMPDIR: это имя читают дочерние процессы, например libguestfs)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

###############################################################################
# 1. Чтение .env

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -f "${SCRIPT_DIR}/.env" ]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/.env"
elif [ -f .env ]; then
    # shellcheck disable=SC1091
    source .env
else
    echo "Error: .env file not found!" >&2
    exit 1
fi

# Преобразуем USERS в массив
IFS=' ' read -r -a USERS_ARRAY <<< "${USERS:-}"

# Значения по умолчанию для критических переменных
VMMEM="${VMMEM:-512}"
CIUSER="${CIUSER:-admin}"
CIPASSWORD="${CIPASSWORD:-}"
VMSETTINGS="${VMSETTINGS:-}"

# Проверка обязательных переменных
if [ -z "$CIPASSWORD" ]; then
    echo "Error: CIPASSWORD must be set in .env" >&2
    exit 1
fi

# Секреты прочитаны и проверены, дальше команды можно трассировать
set -x

###############################################################################
# 2. Функция для определения подходящего storage

detect_storage() {
    local storage_name=""
    local storage_type=""

    echo "Detecting suitable storage for VM images..." >&2

    # Получаем список storage, которые поддерживают content type 'images'
    while IFS= read -r line; do
        # Заголовок уже отрезан tail, ошибки уходят в stderr; по префиксу имени
        # не фильтруем, иначе пропадут storage с именами вроде "storage1"
        if [[ -z "$line" ]]; then
            continue
        fi

        # Парсим первое слово (имя storage) и второе (тип)
        storage_name=$(echo "$line" | awk '{print $1}')
        storage_type=$(echo "$line" | awk '{print $2}')
        storage_status=$(echo "$line" | awk '{print $3}')

        # Проверяем, что storage активен
        if [[ "$storage_status" == "active" ]]; then
            echo "Found suitable storage: $storage_name (type: $storage_type)" >&2
            echo "$storage_name:$storage_type"
            return 0
        fi
    done < <(pvesm status -content images 2>/dev/null | tail -n +2)

    # Если ничего не найдено, пробуем без фильтра и ищем вручную
    echo "Warning: No active storage found via pvesm status." >&2
    echo "Attempting to parse /etc/pve/storage.cfg..." >&2

    # Парсим storage.cfg напрямую
    local current_storage=""
    local has_images=0
    local is_disabled=0
    # Заголовок секции — любая строка "<type>: <name>" без отступа. Список типов
    # не перечисляем: иначе content незнакомого типа приписывается предыдущему storage
    local header_re='^([a-z0-9]+):[[:space:]]+([^[:space:]]+)[[:space:]]*$'
    local content_re='^[[:space:]]+content[[:space:]]+(.*[,[:space:]])?images([,[:space:]].*)?$'
    local disable_re='^[[:space:]]+disable([[:space:]]+1)?[[:space:]]*$'

    while IFS= read -r line; do
        # Начало нового storage
        if [[ "$line" =~ $header_re ]]; then
            # Если предыдущий storage поддерживал images и не отключён, возвращаем его
            if [[ $has_images -eq 1 ]] && [[ $is_disabled -eq 0 ]] && [[ -n "$current_storage" ]]; then
                echo "$current_storage:$storage_type"
                return 0
            fi

            storage_type="${BASH_REMATCH[1]}"
            current_storage="${BASH_REMATCH[2]}"
            has_images=0
            is_disabled=0
            continue
        fi

        # Проверяем content и disable
        if [[ "$line" =~ $content_re ]]; then
            has_images=1
        elif [[ "$line" =~ $disable_re ]]; then
            is_disabled=1
        fi
    done < /etc/pve/storage.cfg

    # Проверяем последний storage
    if [[ $has_images -eq 1 ]] && [[ $is_disabled -eq 0 ]] && [[ -n "$current_storage" ]]; then
        echo "$current_storage:$storage_type"
        return 0
    fi

    echo "Error: No suitable storage found for VM images!" >&2
    exit 1
}

###############################################################################
# 3. Проверка наличия необходимых инструментов

for cmd in aria2c virt-customize qm; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Error: '$cmd' not found, install it before running this script." >&2
    exit 1
  }
done

###############################################################################
# 4. Парсим и валидируем аргументы

if [ "$#" -ne 4 ]; then
    echo "Usage: $0 <image_name> <image_url> <vm_name> <vm_id>" >&2
    echo "" >&2
    echo "Arguments:" >&2
    echo "  image_name  - Name of the cloud image file (e.g., debian-12-generic-amd64.qcow2)" >&2
    echo "  image_url   - Base URL to download the image from" >&2
    echo "  vm_name     - Name for the VM template" >&2
    echo "  vm_id       - Numeric VM ID (must be >= 100)" >&2
    exit 1
fi

IMAGENAME=$1
IMAGEURL=$2
VMNAME=$3
VMID=$4

# Валидация VMID
if ! [[ "$VMID" =~ ^[0-9]+$ ]]; then
    echo "Error: VMID must be a positive integer, got: $VMID" >&2
    exit 1
fi

if [ "$VMID" -lt 100 ]; then
    echo "Error: VMID must be >= 100 (Proxmox reserves 0-99), got: $VMID" >&2
    exit 1
fi

CURRENT_DATE=$(date +"%Y%m%d-%H%M%S")
TEMPIMAGE="${IMAGENAME}.new"

###############################################################################
# 5. Определяем подходящий storage

STORAGE_INFO=$(detect_storage)
STORAGE=$(echo "$STORAGE_INFO" | cut -d: -f1)
STORAGE_TYPE=$(echo "$STORAGE_INFO" | cut -d: -f2)

echo "Using storage: $STORAGE (type: $STORAGE_TYPE)" >&2

###############################################################################
# 6. Загрузка образа

# Остатки прерванной загрузки удаляем: по control-файлу aria2c докачивает старый
# файл, а образ по ссылке latest/current за это время мог смениться
rm -f "${TEMPIMAGE}" "${TEMPIMAGE}.aria2"

aria2c --allow-overwrite=true \
       --auto-file-renaming=false \
       --summary-interval=360 \
       -x 6 \
       -o "${TEMPIMAGE}" \
       "${IMAGEURL}/${IMAGENAME}"

###############################################################################
# 7. Дополнительные настройки на основе дистрибутива

imagelower=$(echo "$IMAGENAME" | tr '[:upper:]' '[:lower:]')

# Дефолтные значения (Ubuntu/Debian)
PACKAGES="qemu-guest-agent,mc,cron,avahi-daemon,htop"
SUDOGROUP="sudo"
SELINUX_RELABEL=0

# Специфичные настройки для AlmaLinux/RHEL и совместимых
# (образы RHEL называются rhel-*, поэтому одного "red" недостаточно)
if [[ "$imagelower" == *"alma"* || "$imagelower" == *"red"* || "$imagelower" == *"rhel"* \
      || "$imagelower" == *"rocky"* || "$imagelower" == *"centos"* ]]; then
    PACKAGES="qemu-guest-agent,mc,avahi-tools"
    SUDOGROUP="wheel"
    SELINUX_RELABEL=1
fi

###############################################################################
# 8. Подготовка команд для virt-customize

VIRT_COMMANDS=()

# Установка пакетов
VIRT_COMMANDS+=("--install" "${PACKAGES}")

# Включение qemu-guest-agent
VIRT_COMMANDS+=("--run-command" "systemctl enable qemu-guest-agent")

###############################################################################
# 9. Создание пользователей и вставка SSH-ключей

# Переменная цикла не USER: это экспортированная переменная окружения,
# её значение унаследовали бы virt-customize и qm
for username in "${USERS_ARRAY[@]}"; do
    # Создание пользователя
    VIRT_COMMANDS+=("--run-command" "useradd -m -d /home/${username} -s /bin/bash -G ${SUDOGROUP} ${username} || true")

    # Создание директории .ssh
    VIRT_COMMANDS+=("--run-command" "mkdir -p /home/${username}/.ssh")

    # Проверяем наличие публичного ключа
    if [ -f "${SCRIPT_DIR}/${username}.pub" ]; then
        VIRT_COMMANDS+=("--ssh-inject" "${username}:file:${SCRIPT_DIR}/${username}.pub")
    elif [ -f "${username}.pub" ]; then
        VIRT_COMMANDS+=("--ssh-inject" "${username}:file:${username}.pub")
    else
        echo "Warning: SSH key file '${username}.pub' not found, user '${username}' will have no SSH access" >&2
    fi

    # Установка правильных прав
    VIRT_COMMANDS+=("--run-command" "chown -R ${username}:${username} /home/${username}")
done

###############################################################################
# 10. Настройка sudo без пароля

SUDOERS_FILE="${WORK_DIR}/sudoers-nopasswd"
echo "%${SUDOGROUP} ALL=(ALL) NOPASSWD:ALL" > "$SUDOERS_FILE"
chmod 440 "$SUDOERS_FILE"

VIRT_COMMANDS+=("--copy-in" "${SUDOERS_FILE}:/etc/sudoers.d/")
VIRT_COMMANDS+=("--run-command" "chmod 440 /etc/sudoers.d/sudoers-nopasswd")

###############################################################################
# 11. Отключаем парольную аутентификацию в SSH

VIRT_COMMANDS+=("--run-command" 'sed -i "s/#PasswordAuthentication yes/PasswordAuthentication no/g" /etc/ssh/sshd_config')
VIRT_COMMANDS+=("--run-command" 'sed -i "s/PasswordAuthentication yes/PasswordAuthentication no/g" /etc/ssh/sshd_config')
VIRT_COMMANDS+=("--run-command" 'sed -i "s/#PermitRootLogin prohibit-password/PermitRootLogin no/g" /etc/ssh/sshd_config')

###############################################################################
# 12. Настройка постоянных маршрутов через cron-задачу

if [ -n "${ROUTES:-}" ]; then
    echo "Configuring static routes via cron job" >&2

    ROUTES_SCRIPT="${WORK_DIR}/ensure_routes.sh"
    cat << 'EOF' > "$ROUTES_SCRIPT"
#!/bin/bash
declare -a ROUTES=(
EOF

    # Обработка ROUTES как строки с разделителем или массива
    if declare -p ROUTES 2>/dev/null | grep -q 'declare -a'; then
        # ROUTES это массив
        for route in "${ROUTES[@]}"; do
            echo "\"$route\"" >> "$ROUTES_SCRIPT"
        done
    else
        # ROUTES это строка - разбиваем по точке с запятой
        IFS=';' read -r -a ROUTES_TMP <<< "$ROUTES"
        for route in "${ROUTES_TMP[@]}"; do
            route=$(echo "$route" | xargs)  # trim whitespace
            [ -n "$route" ] && echo "\"$route\"" >> "$ROUTES_SCRIPT"
        done
    fi

    # replace идемпотентен. Сверять вывод "ip route show" с текстом маршрута нельзя:
    # ip нормализует запись (10.0.0.5/32 печатается как 10.0.0.5), а grep ищет
    # подстроку-регулярку, так что add либо падал бы каждую минуту, либо пропускался
    cat << 'EOF' >> "$ROUTES_SCRIPT"
)

for route in "${ROUTES[@]}"; do
  ip route replace $route
done
EOF

    chmod +x "$ROUTES_SCRIPT"

    VIRT_COMMANDS+=("--copy-in" "${ROUTES_SCRIPT}:/usr/local/bin/")
    VIRT_COMMANDS+=("--run-command" "chown root:root /usr/local/bin/ensure_routes.sh && chmod 755 /usr/local/bin/ensure_routes.sh")

    CRON_FILE="${WORK_DIR}/ensure-routes"
    echo "* * * * * root /usr/local/bin/ensure_routes.sh" > "$CRON_FILE"

    VIRT_COMMANDS+=("--copy-in" "${CRON_FILE}:/etc/cron.d/")
    VIRT_COMMANDS+=("--run-command" "chown root:root /etc/cron.d/ensure-routes && chmod 644 /etc/cron.d/ensure-routes")
fi

###############################################################################
# 13. Очищаем machine-id и SSH host keys для уникальности клонов

VIRT_COMMANDS+=("--run-command" "truncate -s 0 /etc/machine-id")
VIRT_COMMANDS+=("--run-command" "rm -f /var/lib/dbus/machine-id")
VIRT_COMMANDS+=("--run-command" "rm -f /etc/ssh/ssh_host_*")

# Гости с SELinux: созданные здесь файлы (passwd, authorized_keys, sudoers) нужно
# перемаркировать, иначе sshd в enforcing-режиме их не прочитает. В guestfs-tools
# 1.50+ это происходит само, там опция ничего не делает
if [ "$SELINUX_RELABEL" -eq 1 ]; then
    VIRT_COMMANDS+=("--selinux-relabel")
fi

###############################################################################
# 14. Выполняем все команды virt-customize за один раз (оптимизация)

echo "Customizing image with ${#VIRT_COMMANDS[@]} operations..." >&2
virt-customize -a "${TEMPIMAGE}" "${VIRT_COMMANDS[@]}"

###############################################################################
# 15. Удаляем старую VM в Proxmox (если была)

# Удаляем только то, что похоже на наш прежний шаблон: либо это шаблон, либо VM
# с тем же именем (остаток упавшего запуска). Чужую VM с таким ID не трогаем
if EXISTING_CONF=$(qm config "${VMID}" 2>/dev/null); then
    EXISTING_NAME=$(awk -F': ' '$1 == "name" && !found {print $2; found=1}' <<< "$EXISTING_CONF")
    if ! grep -q '^template: 1$' <<< "$EXISTING_CONF" && [ "$EXISTING_NAME" != "$VMNAME" ]; then
        echo "Error: VM ${VMID} ('${EXISTING_NAME}') exists, is not a template and is not named '${VMNAME}'. Refusing to destroy it." >&2
        exit 1
    fi
fi

qm destroy "${VMID}" --destroy-unreferenced-disks 1 --purge 1 || true

###############################################################################
# 16. Создаём новую VM и импортируем диск

qm create "${VMID}" --name "${VMNAME}" --memory "${VMMEM}" ${VMSETTINGS}
qm set   "${VMID}" --description "Template date: ${CURRENT_DATE}"
qm set   "${VMID}" --cpu host

# Импортируем диск в указанный datastore
qm importdisk "${VMID}" "${TEMPIMAGE}" "${STORAGE}"

# Привязываем диск к SCSI
# importdisk оставляет диск в конфиге как unusedN, имя тома берём оттуда: оно
# зависит от типа storage и формата по умолчанию, и номер диска не всегда 0
DISK_VOLUME=$(qm config "${VMID}" | awk '$1 ~ /^unused[0-9]+:$/ && !found {print $2; found=1}')

if [ -z "$DISK_VOLUME" ]; then
    # В конфиге диска нет, угадываем имя по типу storage
    case "$STORAGE_TYPE" in
        dir|nfs|cifs|glusterfs|btrfs)
            # Файловые storage: storage:VMID/vm-VMID-disk-0.raw
            DISK_VOLUME="${STORAGE}:${VMID}/vm-${VMID}-disk-0.raw"
            ;;
        *)
            # LVM/LVMthin, ZFS и прочие блочные: storage:vm-VMID-disk-0
            DISK_VOLUME="${STORAGE}:vm-${VMID}-disk-0"
            ;;
    esac
    echo "Warning: imported disk not found in VM config, guessing ${DISK_VOLUME} (storage type: ${STORAGE_TYPE})" >&2
fi

qm set "${VMID}" \
    --scsihw virtio-scsi-single \
    --scsi0 "${DISK_VOLUME}"

qm set "${VMID}" --ide2 "${STORAGE}:cloudinit"
qm set "${VMID}" --boot c --bootdisk scsi0

# Cloud-Init опции (на время команды с паролем трассировку отключаем)
{ set +x; } 2>/dev/null
qm set "${VMID}" --ciuser="${CIUSER}" --cipassword="${CIPASSWORD}"
set -x
qm set "${VMID}" --ipconfig0 ip=dhcp
qm set "${VMID}" --agent 1
qm set "${VMID}" --serial0 socket --vga std

# Обновляем cloudinit
qm cloudinit update "${VMID}"

###############################################################################
# 17. Преобразуем VM в шаблон

qm template "${VMID}"

###############################################################################
# 18. Удаляем старый образ и переименовываем временный

rm -f "${IMAGENAME}"
mv "${TEMPIMAGE}" "${IMAGENAME}"

###############################################################################
# 19. Финальное сообщение

echo "==========================================" >&2
echo "TEMPLATE CREATED SUCCESSFULLY!" >&2
echo "==========================================" >&2
echo "VM Name:    ${VMNAME}" >&2
echo "VM ID:      ${VMID}" >&2
echo "Storage:    ${STORAGE} (${STORAGE_TYPE})" >&2
echo "Date:       ${CURRENT_DATE}" >&2
echo "==========================================" >&2
echo "Now create a clone of this VM in the Proxmox Webinterface (or via CLI)." >&2
