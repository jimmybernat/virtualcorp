(
read -r -s -p "Contraseña común: " PASS; echo
HASH=$(printf '%s' "$PASS" | openssl passwd -6 -stdin)
unset PASS

KEY="$HOME/.ssh/vcorp_sysadmin"
SSH=(-i "$KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o LogLevel=ERROR)

targets=(conserge2)
for n in {01..10}; do targets+=("dev1-$n" "dev2-$n"); done
for n in {1..7}; do targets+=("corp-$n"); done
for n in {1..3}; do targets+=("direccion-$n"); done

OK=0
FAIL=0

for VM in "${targets[@]}"; do
    echo "===== $VM ====="

    STATE=$(VBoxManage showvminfo "$VM" --machinereadable |
        sed -n 's/^VMState="\(.*\)"/\1/p')

    STARTED=0
    if [[ "$STATE" != "running" ]]; then
        VBoxManage startvm "$VM" --type headless >/dev/null
        STARTED=1
    fi

    MAC=$(VBoxManage showvminfo "$VM" --machinereadable |
        sed -n 's/^macaddress1="\(.*\)"/\1/p' |
        sed 's/../&:/g;s/:$//' | tr A-F a-f)

    IP=""
    for intento in {1..20}; do
        LEASE=$(timeout 8s ssh -o BatchMode=yes -o ConnectTimeout=3 \
            -J mikrotik0 -i "$KEY" root@10.21.0.133 \
            "pct exec 201 -- grep -a -i '$MAC' /var/lib/kea/kea-leases4.csv | tail -n1" \
            2>/dev/null || true)

        IP=${LEASE%%,*}
        [[ "$IP" =~ ^10\.21\. ]] && break
        sleep 3
    done

    if [[ ! "$IP" =~ ^10\.21\. ]]; then
        echo "ERROR: sin DHCP"
        ((FAIL++))
        VBoxManage controlvm "$VM" acpipowerbutton 2>/dev/null || true
        continue
    fi

    CONNECTED=false
    for intento in {1..20}; do
        if timeout 8s ssh "${SSH[@]}" "sysadmin@$IP" true 2>/dev/null; then
            CONNECTED=true
            break
        fi
        sleep 3
    done

    if [[ "$CONNECTED" != true ]]; then
        echo "ERROR: sin SSH en $IP"
        ((FAIL++))
        VBoxManage controlvm "$VM" acpipowerbutton 2>/dev/null || true
        continue
    fi

    if printf 'sysadmin:%s\n' "$HASH" |
        timeout 10s ssh "${SSH[@]}" "sysadmin@$IP" 'sudo chpasswd -e'; then
        timeout 8s ssh "${SSH[@]}" "sysadmin@$IP" 'sudo passwd -S sysadmin'
        echo "CORRECTO: $VM ($IP)"
        ((OK++))
    else
        echo "ERROR cambiando contraseña: $VM"
        ((FAIL++))
    fi

    if [[ "$STARTED" == 1 || "$VM" == "conserge2" ]]; then
        timeout 8s ssh "${SSH[@]}" "sysadmin@$IP" 'sudo poweroff' \
            >/dev/null 2>&1 || true
    fi
done

unset HASH
echo "RESULTADO DESDE CONSERGE2: correctos=$OK errores=$FAIL"
)
