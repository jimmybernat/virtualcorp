#!/usr/bin/env bash

set +x
set +a
set -uo pipefail

targets=(expo{1..4} conserge{1..2} dev1-{01..10} dev2-{01..10} corp-{1..7} direccion-{1..3})
parallelism=${VCORP_JOBS:-2}
[[ $parallelism =~ ^[1-8]$ ]] || exit 2
# Solo permite excluir nombres de la lista cerrada.
for omit in ${VCORP_SKIP:-}; do
    for i in "${!targets[@]}"; do
        if [[ ${targets[i]} == "$omit" ]]; then
            unset 'targets[i]'
        fi
    done
done
(( ${#targets[@]} )) || exit 2
printf 'Máximo de escritorios simultáneos: %d\n' "$parallelism"

if [[ ${1:-} == --plan && $# == 1 ]]; then
    cat <<'PLAN'
Se solicitará dos veces la contraseña oculta y se generará un hash SHA-512 crypt en memoria.
VBoxManage showvminfo leerá el estado y la MAC de cada escritorio.
VBoxManage startvm VM --type headless arrancará solo las VMs apagadas.
SSH vía mikrotik0 a root@10.21.0.133 ejecutará la consulta de solo lectura:
  pct exec 201 -- cat /var/lib/kea/kea-leases4.csv
Se seleccionará una concesión activa por MAC y se comprobará esa MAC en el invitado.
SSH como sysadmin ejecutará sudo -n chpasswd -e, con sysadmin:HASH por stdin,
que sustituye también el bloqueo. Se verificarán sysadmin, grupo sudo,
una nueva conexión por clave y con sudo -n passwd -S sysadmin que la cuenta tiene contraseña activa.
VBoxManage controlvm VM acpipowerbutton solicitará el apagado solo si
el script arrancó esa VM. Se comprobará que se apague, sin apagado forzado.
Se limitarán las esperas de DHCP y SSH. Cada fallo se incluirá en el resumen.
PLAN
    printf '\nEscritorios (%s): %s\n' "${#targets[@]}" "${targets[*]}"
    exit 0
fi
if [[ ${1:-} != --apply && ${1:-} != --gui || $# != 1 ]]; then
    printf 'Uso: %s --plan | --apply | --gui\n' "$0" >&2
    exit 2
fi

vbox=${VBOXMANAGE_BIN:-VBoxManage}
key="$HOME/.ssh/vcorp_sysadmin"
for dependency in "$vbox" openssl python3 ssh timeout; do
    command -v "$dependency" >/dev/null || exit 2
done
if [[ ! -r $key ]]; then
    printf 'Clave SSH inaccesible: %s\n' "$key" >&2
    exit 2
fi
if ! registered=$(timeout 20s "$vbox" list vms); then
    printf 'No se pudo leer el inventario de VirtualBox.\n' >&2
    exit 2
fi
for vm in "${targets[@]}"; do
    if [[ $registered == *"\"$vm\" {"* ]]; then
        break
    fi
done
if [[ $registered != *"\"$vm\" {"* ]]; then
    printf 'VirtualBox no muestra ninguno de los %s escritorios solicitados.\n' "${#targets[@]}" >&2
    exit 2
fi

ulimit -c 0
ssh_options=(-i "$key" -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=4
    -o PreferredAuthentications=publickey -o ControlPath=none -o UpdateHostKeys=no)

read_leases() {
    timeout -k 2s 8s ssh -n "${ssh_options[@]}" -J mikrotik0 root@10.21.0.133 \
        'pct exec 201 -- cat /var/lib/kea/kea-leases4.csv' 2>/dev/null
}
if ! read_leases | python3 -c '
import csv,sys
reader=csv.DictReader(sys.stdin)
ok={"address","hwaddr","expire","state"} <= set(reader.fieldnames or [])
for row in reader: pass
sys.exit(not ok)'; then
    echo "Kea inaccesible o CSV inválido. No se ha iniciado ningún escritorio." >&2
    printf '%-14s %-16s %-10s %-10s %-10s %s\n' VM IP Cambio Activa SSH Final
    for vm in "${targets[@]}"; do
        state=$(timeout 5s "$vbox" showvminfo "$vm" --machinereadable |
            sed -n 's/^VMState="\([^"]*\)"$/\1/p')
        printf '%-14s %-16s %-10s %-10s %-10s %s\n' "$vm" - No '?' '?' "${state:-?}"
    done
    exit 2
fi

unset password confirmation hash
prompt_secret() {
    if [[ $mode == --gui ]]; then
        zenity --password --title="$1" 2>/dev/null
    else
        local secret
        IFS= read -r -s -p "$1: " secret </dev/tty || return 1
        printf '\n' >&2
        printf %s "$secret"
    fi
}
mode=$1
password=$(prompt_secret 'VirtualCorp · Nueva contraseña de sysadmin') || exit 2
confirmation=$(prompt_secret 'VirtualCorp · Repite la contraseña de sysadmin') || exit 2
if [[ -z $password || $password != "$confirmation" || ${#password} -gt 255 ]]; then
    echo "Contraseña vacía, demasiado larga o distinta. Sin cambios." >&2
    exit 2
fi
unset confirmation
lease_ip() {
    read_leases |
        python3 -c '
import csv, ipaddress, sys, time

leases = {row["address"]: row for row in csv.DictReader(sys.stdin) if row.get("address")}
now = time.time()
ips = []
for address, row in leases.items():
    if (row.get("hwaddr") or "").lower() != sys.argv[1] or row.get("state", "0") != "0":
        continue
    try:
        ip = ipaddress.IPv4Address(address)
        if ip in ipaddress.IPv4Network("10.21.0.0/16") and int(row["expire"]) > now:
            ips.append(str(ip))
    except (ValueError, TypeError, KeyError):
        continue
if len(ips) == 1:
    print(ips[0])
' "$1"
}

vm_state() {
    sed -n 's/^VMState="\([^"]*\)"$/\1/p'
}

process_vm() (
    local vm=$1 info state mac ip attempt
    local started=0 connected=0 initial=- updated=? unlocked=? verified=? ip=-
    local -a guest_options

    cleanup() {
        local result=$? state attempt
        if (( started )); then
            state=$(timeout 10s "$vbox" showvminfo "$vm" --machinereadable | vm_state)
            if [[ $state != poweroff ]]; then
                timeout 10s "$vbox" controlvm "$vm" acpipowerbutton >/dev/null || true
                for attempt in {1..15}; do
                    state=$(timeout 4s "$vbox" showvminfo "$vm" --machinereadable | vm_state)
                    [[ $state == poweroff ]] && break
                    sleep 2
                done
            fi
            if [[ $state != poweroff ]]; then
                printf '%s: apagado ACPI sin confirmar\n' "$vm" >&2
                ((result |= 2))
            fi
        fi
        state=$(timeout 5s "$vbox" showvminfo "$vm" --machinereadable | vm_state)
        printf '%-14s %-16s %-10s %-10s %-10s %-12s %s\n' "$vm" "${ip:--}" "$updated" "$unlocked" "$verified" "$initial" "${state:-?}"
        exit "$result"
    }
    trap cleanup EXIT
    trap 'exit 1' INT TERM

    for attempt in 1 2 3; do
        info=$(timeout 12s "$vbox" showvminfo "$vm" --machinereadable 2>/dev/null) && break
        info=
        sleep 1
    done
    if [[ -z $info ]]; then
        printf '%s: no se pudo consultar en VirtualBox\n' "$vm" >&2
        return 1
    fi
    mac=$(sed -n 's/^macaddress1="\([[:xdigit:]]\{12\}\)"$/\1/p' <<< "$info")
    if [[ ! $mac =~ ^[[:xdigit:]]{12}$ ]]; then
        printf '%s: MAC de la primera interfaz inválida\n' "$vm" >&2
        return 1
    fi
    mac=$(sed 's/../&:/g;s/:$//' <<< "${mac,,}")
    state=$(vm_state <<< "$info")
    initial=$state
    case "$state" in
        running) ;;
        poweroff)
            if ! "$vbox" startvm "$vm" --type headless >/dev/null; then
                printf '%s: el arranque falló\n' "$vm" >&2
                return 1
            fi
            started=1
            printf '%s: arranque headless confirmado\n' "$vm" >&2
            ;;
        *)
            printf '%s: estado de VirtualBox no procesable (%s)\n' "$vm" "$state" >&2
            return 1
            ;;
    esac

    for attempt in {1..15}; do
        ip=$(lease_ip "$mac") && [[ -n $ip ]] && break
        ip=
        sleep 2
    done
    if [[ -z $ip ]]; then
        printf '%s: sin concesión DHCP activa y única\n' "$vm" >&2
        return 1
    fi

    guest_options=("${ssh_options[@]}" -o StrictHostKeyChecking=accept-new -o "HostKeyAlias=vcorp-$vm")
    local check_mac="grep -Fqx -- '$mac' /sys/class/net/*/address"
    check_mac+=" && id sysadmin >/dev/null && id -nG sysadmin | tr ' ' '\\n' | grep -Fxq sudo && sudo -n true"
    for attempt in {1..15}; do
        if timeout -k 2s 8s ssh -n "${guest_options[@]}" "sysadmin@$ip" "$check_mac" 2>/dev/null; then
            connected=1
            break
        fi
        sleep 2
    done
    if (( ! connected )); then
        printf '%s: SSH, sudo o MAC del invitado sin verificar (%s)\n' "$vm" "$ip" >&2
        return 1
    fi

    local hash
    hash=$(printf '%s\n' "$password" | openssl passwd -6 -stdin 2>/dev/null) &&
        [[ $hash == '$6$'* ]] || return 1
    if printf 'sysadmin:%s\n' "$hash" |
        timeout -k 2s 12s ssh "${guest_options[@]}" "sysadmin@$ip" \
            "$check_mac && sudo -n chpasswd -e" 2>/dev/null; then
        updated=Sí
    else
        printf '%s: cambio sin confirmar\n' "$vm" >&2
    fi
    unset hash
    local status
    if status=$(timeout -k 2s 12s ssh -n "${guest_options[@]}" "sysadmin@$ip" \
        "$check_mac && LC_ALL=C sudo -n passwd -S sysadmin" 2>/dev/null); then
        verified=Sí
        case "$status" in
            "sysadmin P "*) unlocked=Sí ;;
            "sysadmin L "*) unlocked=No ;;
        esac
    fi
    if [[ $updated != Sí || $unlocked != Sí ]]; then
        printf '%s: verificación incompleta\n' "$vm" >&2
        return 1
    fi
)

run_all() {
updated=()
failures=()
shutdown_failures=()
declare -A active=()
collect_one() {
    local pid result=0 name
    wait -n -p pid "${!active[@]}" || result=$?
    name=${active[$pid]}
    unset 'active[$pid]'
    if (( result & 1 || result > 3 )); then
        failures+=("$name")
    else
        updated+=("$name")
    fi
    if (( result & 2 )); then
        shutdown_failures+=("$name")
    fi
}
for vm in "${targets[@]}"; do
    while (( ${#active[@]} >= parallelism )); do collect_one; done
    process_vm "$vm" &
    active[$!]=$vm
done
while (( ${#active[@]} )); do collect_one; done
unset password

printf 'Contraseña activa (%s): %s\n' "${#updated[@]}" "${updated[*]}"
printf 'Cambios fallidos o sin confirmar (%s): %s\n' "${#failures[@]}" "${failures[*]}"
printf 'Apagados sin confirmar (%s): %s\n' "${#shutdown_failures[@]}" "${shutdown_failures[*]}"
(( ${#failures[@]} == 0 && ${#shutdown_failures[@]} == 0 ))
}
run_all | awk 'BEGIN {print "VM             IP               Cambio     Activa     SSH        Inicial      Final"}
{print; fflush()}'
