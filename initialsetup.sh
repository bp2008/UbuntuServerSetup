#!/bin/bash
#
# UbuntuServerSetup: initial configuration for a new Ubuntu Server.
#
# Every choice is made up front in an interactive menu, and nothing changes until you
# confirm. The network change runs last, as a background systemd job, so an SSH
# disconnect can't interrupt it or any other step.
#
# Usage: sudo ./initialsetup.sh [--dry-run]
#   --dry-run   Show the menu and print what would be done, without changing anything.

# ---- Defaults: what the menu starts with -----------------------------------------------
DEFAULT_TIMEZONE="America/Denver"
DEFAULT_UPGRADE_TIME="02:30"     # when the daily unattended upgrade runs
DEFAULT_UPGRADE_DELAY="15"       # random delay after DEFAULT_UPGRADE_TIME, in minutes
DEFAULT_REBOOT_TIME="03:30"      # when to reboot if an update requires it

# ---- Files this script manages ---------------------------------------------------------
UU_PACKAGE_CONF=/etc/apt/apt.conf.d/50unattended-upgrades       # owned by the package
UU_AUTO_CONF=/etc/apt/apt.conf.d/20auto-upgrades                # written by the package
UU_LOCAL_CONF=/etc/apt/apt.conf.d/52unattended-upgrades-local   # ours
UPGRADE_TIMER_DROPIN=/etc/systemd/system/apt-daily-upgrade.timer.d/initialsetup.conf

# The systemd jobs that run automatic updates: apt-daily refreshes the package lists and
# apt-daily-upgrade runs unattended-upgrades. The timers start the services.
APT_TIMERS=(apt-daily.timer apt-daily-upgrade.timer)
APT_UNITS=(apt-daily.timer apt-daily.service apt-daily-upgrade.timer apt-daily-upgrade.service)
BACKUP_DIR=/var/backups/initialsetup

DRY_RUN=0
NETPLAN_APPLY_PENDING=0
IN_ALT_SCREEN=0
CURRENT_TZ=""
BACKUP_PATH=""
WARNINGS=()
ERRORS=()

# ---- Output helpers --------------------------------------------------------------------
C_BOLD="" C_DIM="" C_REV="" C_RED="" C_YEL="" C_GRN="" C_OFF=""
if [[ -t 1 ]]; then
    C_BOLD=$'\e[1m' C_DIM=$'\e[2m' C_REV=$'\e[7m'
    C_RED=$'\e[31m' C_YEL=$'\e[33m' C_GRN=$'\e[32m' C_OFF=$'\e[0m'
fi

heading() { printf '\n%s== %s ==%s\n' "$C_BOLD" "$1" "$C_OFF"; }
info()    { printf '%s\n' "$*"; }
warn()    { printf '%sWarning:%s %s\n' "$C_YEL" "$C_OFF" "$*"; WARNINGS+=("$*"); }
error()   { printf '%sError:%s %s\n' "$C_RED" "$C_OFF" "$*"; ERRORS+=("$*"); }

# Runs a command, or only prints it in dry-run mode.
run() {
    if (( DRY_RUN )); then
        printf '  %s[dry run]%s %s\n' "$C_DIM" "$C_OFF" "$*"
        return 0
    fi
    "$@"
}

# write_file PATH: writes stdin to PATH (creating its directory).
write_file() {
    local path=$1 content
    content=$(cat)
    if (( DRY_RUN )); then
        printf '  %s[dry run]%s write %s:\n' "$C_DIM" "$C_OFF" "$path"
        printf '%s\n' "$content" | sed 's/^/      /'
        return 0
    fi
    mkdir -p "$(dirname "$path")" && printf '%s\n' "$content" > "$path"
}

remove_file() {
    [[ -e $1 ]] && run rm -f "$1"
    return 0
}

# backup_file PATH: copies PATH into BACKUP_DIR and sets BACKUP_PATH to the copy.
backup_file() {
    BACKUP_PATH="$BACKUP_DIR/$(basename "$1").$(date +%Y%m%d-%H%M%S)"
    run mkdir -p "$BACKUP_DIR" && run cp -p "$1" "$BACKUP_PATH" &&
        info "Backed up $1 to $BACKUP_PATH"
}

# ---- Value helpers ---------------------------------------------------------------------
trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# Prints a time as HH:MM, accepting H:MM or HH:MM. Fails if it isn't a valid 24-hour time.
normalize_time() {
    [[ $1 =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] || return 1
    printf '%02d:%s' "$((10#${BASH_REMATCH[1]}))" "${BASH_REMATCH[2]}"
}

to_minutes() {
    local h=${1%%:*} m=${1##*:}
    echo $(( 10#$h * 60 + 10#$m ))
}

list_timezones() {
    if command -v timedatectl >/dev/null 2>&1 && timedatectl list-timezones 2>/dev/null; then
        return 0
    fi
    [[ -d /usr/share/zoneinfo ]] || return 0
    (cd /usr/share/zoneinfo && find . -type f | sed 's|^\./||' |
        grep -E '^[A-Z]' | grep -vE '^(posix|right)/' | sort)
}

current_timezone() {
    local tz
    tz=$(timedatectl show -p Timezone --value 2>/dev/null)
    [[ -z $tz && -f /etc/timezone ]] && tz=$(< /etc/timezone)
    printf '%s' "${tz:-unknown}"
}

# Prints the first netplan file that enables DHCPv4, or fails.
find_netplan_file() {
    local f
    for f in /etc/netplan/*.yaml; do
        [[ -f $f ]] || continue
        if grep -qE '^[[:space:]]*dhcp4:[[:space:]]*(true|yes)[[:space:]]*(#.*)?$' "$f"; then
            printf '%s' "$f"
            return 0
        fi
    done
    return 1
}

netplan_has_mac_identifier() {
    grep -qE '^[[:space:]]*dhcp-identifier:[[:space:]]*mac[[:space:]]*(#.*)?$' "$1"
}

# True if cloud-init generates this machine's network config. Cloud images usually
# regenerate it from the provider's metadata at every boot, so editing it is pointless at
# best. Installs from the Ubuntu Server ISO turn cloud-init's networking off.
cloud_init_manages_network() {
    local f
    [[ -f /etc/netplan/50-cloud-init.yaml ]] || return 1
    command -v cloud-init >/dev/null 2>&1 || return 1
    [[ -e /etc/cloud/cloud-init.disabled ]] && return 1
    grep -qE '(^| )(cloud-init|network-config)=disabled( |$)' /proc/cmdline 2>/dev/null && return 1
    for f in /etc/cloud/cloud.cfg /etc/cloud/cloud.cfg.d/*.cfg; do
        [[ -f $f ]] || continue
        # network: {config: disabled}, in flow or block style
        if grep -q 'network' "$f" && grep -qE '^[^#]*config:[[:space:]]*disabled' "$f"; then
            return 1
        fi
    done
    return 0
}

# Prints why the DHCP option can't be used on this machine, or nothing if it can.
dhcp_unavailable_reason() {
    if cloud_init_manages_network; then
        echo "Not available: cloud-init manages this machine's network config (/etc/netplan/50-cloud-init.yaml) and would overwrite changes. Change DHCP settings through cloud-init or your provider."
    elif ! find_netplan_file >/dev/null; then
        echo "Not available: no file in /etc/netplan has 'dhcp4: true', so this machine doesn't seem to use DHCP through netplan."
    fi
}

# ---- Menu items ------------------------------------------------------------------------
# KIND is toggle, timezone, time or minutes. PARENT is the item this one depends on: it is
# only shown as active, and only applied, while every parent is on. UNAVAILABLE holds why
# an item can't be used on this machine; such an item stays off.
ORDER=(timezone updates regular cleanup upgrade_time upgrade_delay reboot dhcp)
declare -A LABEL KIND PARENT ON VALUE HELP UNAVAILABLE

define_items() {
    local cur_tz
    cur_tz=$(current_timezone)
    CURRENT_TZ=$cur_tz

    LABEL[timezone]="Set time zone"
    KIND[timezone]=timezone; PARENT[timezone]=""; ON[timezone]=1
    VALUE[timezone]=$DEFAULT_TIMEZONE
    HELP[timezone]="Enter to choose a zone. Currently $cur_tz. Off leaves it unchanged."

    LABEL[updates]="Automatic updates (unattended-upgrades)"
    KIND[updates]=toggle; PARENT[updates]=""; ON[updates]=1
    HELP[updates]="Installs security updates daily. Off leaves the current update setup untouched."

    LABEL[regular]="Include non-security updates"
    KIND[regular]=toggle; PARENT[regular]=updates; ON[regular]=1
    HELP[regular]="Bug fixes from the -updates pocket (Ubuntu's reviewed stable updates). Off = security updates only."

    LABEL[cleanup]="Remove unused kernels and dependencies"
    KIND[cleanup]=toggle; PARENT[cleanup]=updates; ON[cleanup]=1
    HELP[cleanup]="Stops old kernels and orphaned packages from slowly filling the disk."

    LABEL[upgrade_time]="Run the daily upgrade at"
    KIND[upgrade_time]=time; PARENT[upgrade_time]=updates; ON[upgrade_time]=1
    VALUE[upgrade_time]=$DEFAULT_UPGRADE_TIME
    HELP[upgrade_time]="Enter to change the time. Off = Ubuntu's default, 06:00 plus up to 60 minutes."

    LABEL[upgrade_delay]="Random delay of up to"
    KIND[upgrade_delay]=minutes; PARENT[upgrade_delay]=upgrade_time; ON[upgrade_delay]=1
    VALUE[upgrade_delay]=$DEFAULT_UPGRADE_DELAY
    HELP[upgrade_delay]="Enter to change. Off = run at exactly the set time."

    LABEL[reboot]="Reboot when an update requires it, at"
    KIND[reboot]=time; PARENT[reboot]=updates; ON[reboot]=1
    VALUE[reboot]=$DEFAULT_REBOOT_TIME
    HELP[reboot]="Only reboots if an update (e.g. a kernel) needs it. Off = you reboot manually."

    LABEL[dhcp]="Use MAC address as DHCP client identifier"
    KIND[dhcp]=toggle; PARENT[dhcp]=""; ON[dhcp]=1
    HELP[dhcp]="Keeps DHCP reservations tied to the MAC. Applied last: the IP may change and SSH may drop."
    UNAVAILABLE[dhcp]=$(dhcp_unavailable_reason)
    if [[ -n ${UNAVAILABLE[dhcp]} ]]; then
        ON[dhcp]=0
        HELP[dhcp]=${UNAVAILABLE[dhcp]}
    fi
}

is_on() { [[ ${ON[$1]} == 1 ]]; }

# True if every parent of the item is on.
is_active() {
    local p=${PARENT[$1]}
    while [[ -n $p ]]; do
        is_on "$p" || return 1
        p=${PARENT[$p]}
    done
    return 0
}

# True if the item is on and active, i.e. it will be applied.
is_enabled() { is_on "$1" && is_active "$1"; }

item_depth() {
    local d=0 p=${PARENT[$1]}
    while [[ -n $p ]]; do d=$((d + 1)); p=${PARENT[$p]}; done
    echo "$d"
}

format_value() {
    case ${KIND[$1]} in
        minutes) printf '%s min' "${VALUE[$1]}" ;;
        time)    show_time "${VALUE[$1]}" ;;
        *)       printf '%s' "${VALUE[$1]}" ;;
    esac
}

# The time zone the schedule times are in: the one being set, or else the current one.
schedule_tz() {
    local tz=$CURRENT_TZ
    is_on timezone && tz=${VALUE[timezone]}
    printf '%s' "${tz#Etc/}"
}

# show_time HH:MM: prints the time with its time zone, e.g. "03:30 UTC"
show_time() {
    printf '%s %s' "$1" "$(schedule_tz)"
}

# validate_value KEY INPUT: prints the normalized value, or explains the problem on stderr.
validate_value() {
    local key=$1 v=$2 matches=()
    case ${KIND[$key]} in
        time)
            normalize_time "$v" && return 0
            echo "  '$v' is not a 24-hour time such as 03:30." >&2
            ;;
        minutes)
            if [[ $v =~ ^[0-9]+$ ]] && (( 10#$v >= 1 && 10#$v <= 720 )); then
                echo $(( 10#$v ))
                return 0
            fi
            echo "  Enter whole minutes from 1 to 720 (turn the option off for no delay)." >&2
            ;;
        timezone)
            if [[ -z $(list_timezones | head -n 1) ]]; then
                echo "$v"   # no time zone list available to check against (dry run off Linux)
                return 0
            fi
            # An exact match (ignoring case) wins; otherwise accept a unique partial match,
            # so "denver" or "New_York" is enough.
            mapfile -t matches < <(list_timezones | awk -v v="$v" 'tolower($0) == tolower(v)')
            (( ${#matches[@]} == 0 )) && mapfile -t matches < <(list_timezones |
                awk -v v="$v" 'index(tolower($0), tolower(v))')
            if (( ${#matches[@]} == 1 )); then
                echo "${matches[0]}"
                return 0
            fi
            if (( ${#matches[@]} == 0 )); then
                echo "  No time zone matches '$v'." >&2
            else
                echo "  '$v' matches ${#matches[@]} time zones:" >&2
                printf '    %s\n' "${matches[@]:0:20}" >&2
                (( ${#matches[@]} > 20 )) && echo "    ..." >&2
            fi
            ;;
    esac
    return 1
}

# ---- Interactive menu ------------------------------------------------------------------
NAV=()
CURSOR=0
KEY=""

hide_cursor() { printf '\e[?25l'; }
show_cursor() { printf '\e[?25h'; }

selectable() {
    local key=${NAV[$1]}
    [[ $key == __* ]] || is_active "$key"
}

move_cursor() {
    local dir=$1 i=$CURSOR n=${#NAV[@]} tries=0
    while (( tries++ < n )); do
        i=$(( (i + dir + n) % n ))
        if selectable "$i"; then
            CURSOR=$i
            return
        fi
    done
}

toggle_item() {
    [[ -n ${UNAVAILABLE[$1]} ]] && return
    if is_on "$1"; then ON[$1]=0; else ON[$1]=1; fi
}

read_key() {
    local k rest=""
    if ! IFS= read -rsn1 k; then
        KEY=quit
        return
    fi
    case $k in
        $'\e')
            IFS= read -rsn2 -t 0.1 rest
            case $rest in
                '[A'|'OA') KEY=up ;;
                '[B'|'OB') KEY=down ;;
                *)         KEY=other ;;
            esac
            ;;
        '')   KEY=enter ;;
        ' ')  KEY=space ;;
        k|K)  KEY=up ;;
        j|J)  KEY=down ;;
        a|A)  KEY=apply ;;
        q|Q)  KEY=quit ;;
        *)    KEY=other ;;
    esac
}

# draw_menu [snapshot]: draws the menu screen. With "snapshot", prints just the options as
# they were chosen (no cursor, keys or buttons), so they stay in the terminal's scrollback.
draw_menu() {
    local snapshot=0 buf="" i key text box style line_style help cursor=$CURSOR
    [[ $1 == snapshot ]] && snapshot=1 cursor=-1
    (( snapshot )) || buf+=$'\e[H\e[2J'
    buf+="${C_BOLD}Ubuntu Server Setup${C_OFF}"
    (( DRY_RUN )) && buf+="  ${C_YEL}(dry run: nothing will be changed)${C_OFF}"
    if (( snapshot )); then
        buf+=" - options chosen:"$'\n\n'
    else
        buf+=$'\n'"${C_DIM}Up/Down: move   Space: on/off   Enter: edit value   a: review and apply   q: quit${C_OFF}"$'\n\n'
    fi

    for i in "${!NAV[@]}"; do
        key=${NAV[$i]}
        style=""
        (( snapshot )) && [[ $key == __* ]] && continue
        case $key in
            __apply) buf+=$'\n'; text="[ Review and apply ]" ;;
            __quit)  text="[ Quit without changes ]" ;;
            *)
                if [[ -n ${UNAVAILABLE[$key]} ]]; then box="[-]"
                elif is_on "$key"; then box="[x]"
                else box="[ ]"
                fi
                printf -v text '%*s%s %s' $(( $(item_depth "$key") * 4 )) "" "$box" "${LABEL[$key]}"
                if [[ -n ${UNAVAILABLE[$key]} ]]; then
                    printf -v text '%-48s %s' "$text" "(not available)"
                elif [[ ${KIND[$key]} != toggle ]]; then
                    printf -v text '%-48s %s' "$text" "$(format_value "$key")"
                fi
                if [[ -n ${UNAVAILABLE[$key]} ]] || ! is_active "$key"; then style=$C_DIM; fi
                ;;
        esac
        if (( i == cursor )); then line_style=$C_REV; else line_style=$style; fi
        # Make automatic reboots hard to miss
        if [[ $key == reboot ]] && is_enabled reboot; then
            text=${text/Reboot/${C_BOLD}${C_YEL}Reboot${C_OFF}${line_style}}
        fi
        if (( i == cursor )); then
            buf+="${line_style}> ${text} ${C_OFF}"$'\n'
        else
            buf+="  ${line_style}${text}${C_OFF}"$'\n'
        fi
    done

    if (( snapshot )); then
        for key in "${ORDER[@]}"; do
            [[ -n ${UNAVAILABLE[$key]} ]] && buf+=$'\n'"  ${LABEL[$key]}: ${UNAVAILABLE[$key]}"$'\n'
        done
        printf '%s' "$buf"
        return
    fi

    key=${NAV[$CURSOR]}
    case $key in
        __apply) help="Shows everything that will change and asks before doing anything." ;;
        __quit)  help="Exit without changing anything." ;;
        *)       help=${HELP[$key]} ;;
    esac
    buf+=$'\n'"${help}"$'\n'
    printf '%s' "$buf"
}

edit_value() {
    local key=$1 input result prompt
    case ${KIND[$key]} in
        timezone) prompt="Time zone (e.g. America/Denver, Europe/London, UTC): " ;;
        time)     prompt="Time in $(schedule_tz), 24-hour HH:MM: " ;;
        minutes)  prompt="Minutes (1-720): " ;;
    esac
    show_cursor
    printf '\nBlank to cancel.\n'
    while IFS= read -r -e -i "${VALUE[$key]}" -p "$prompt" input; do
        input=$(trim "$input")
        [[ -z $input ]] && break
        if result=$(validate_value "$key" "$input"); then
            VALUE[$key]=$result
            ON[$key]=1
            break
        fi
    done
    hide_cursor
}

# Returns 0 to apply, 1 to quit.
run_menu() {
    local rc
    NAV=("${ORDER[@]}" __apply __quit)
    selectable "$CURSOR" || CURSOR=0
    # Draw on the terminal's alternate screen, like nano or less do, so the redraws don't
    # fill the scrollback and the shell's screen comes back when the menu closes.
    enter_alt_screen
    hide_cursor
    menu_loop
    rc=$?
    show_cursor
    leave_alt_screen
    return $rc
}

enter_alt_screen() { printf '\e[?1049h'; IN_ALT_SCREEN=1; }
leave_alt_screen() {
    (( IN_ALT_SCREEN )) && printf '\e[?1049l'
    IN_ALT_SCREEN=0
}

menu_loop() {
    local key
    while true; do
        draw_menu
        read_key
        key=${NAV[$CURSOR]}
        case $KEY in
            up)    move_cursor -1 ;;
            down)  move_cursor 1 ;;
            space) [[ $key != __* ]] && toggle_item "$key" ;;
            enter)
                case $key in
                    __apply) return 0 ;;
                    __quit)  return 1 ;;
                    *)
                        if [[ ${KIND[$key]} == toggle ]]; then
                            toggle_item "$key"
                        else
                            edit_value "$key"
                        fi
                        ;;
                esac
                ;;
            apply) return 0 ;;
            quit)  return 1 ;;
        esac
    done
}

# ---- Plan ------------------------------------------------------------------------------
# Prints a note if the reboot time doesn't fit well after the daily upgrade.
reboot_timing_note() {
    local start delay reboot gap
    if is_enabled upgrade_time; then
        start=$(to_minutes "${VALUE[upgrade_time]}")
        delay=0
        is_enabled upgrade_delay && delay=${VALUE[upgrade_delay]}
    else
        start=360   # Ubuntu default: 06:00
        delay=60    # plus up to 60 minutes
    fi
    reboot=$(to_minutes "${VALUE[reboot]}")
    gap=$(( (reboot - start + 1440) % 1440 ))   # minutes from upgrade start to reboot
    if (( gap < delay + 30 )); then
        echo "The reboot time is less than 30 minutes after the latest possible upgrade start. If the upgrade finishes after $(show_time "${VALUE[reboot]}"), its reboot waits a day."
    elif (( gap > 12 * 60 )); then
        echo "The reboot happens about $(( gap / 60 )) hours after the daily upgrade. Setting the upgrade time an hour or so before the reboot time gets updates applied sooner."
    fi
}

reboot_warning() {
    printf '%s%sAUTOMATIC REBOOTS:%s%s this server will reboot itself at %s whenever an update requires it%s' \
        "$C_BOLD" "$C_YEL" "$C_OFF" "$C_YEL" "$(show_time "${VALUE[reboot]}")" "$C_OFF"
}

show_plan() {
    local cur_tz f note
    cur_tz=$(current_timezone)
    heading "Planned changes"
    (( DRY_RUN )) && info "${C_YEL}Dry run: nothing will actually be changed.${C_OFF}"
    echo

    if ! is_on timezone; then
        info "Time zone: leave as $cur_tz"
    elif [[ $cur_tz == "${VALUE[timezone]}" ]]; then
        info "Time zone: already ${VALUE[timezone]}, no change"
    else
        info "Time zone: change from $cur_tz to ${VALUE[timezone]}"
    fi

    if ! is_on updates; then
        info "Automatic updates: leave the current setup untouched"
    else
        info "Automatic updates: enable unattended-upgrades"
        local problems line
        problems=$(apt_unit_problems)
        if [[ -n $problems ]]; then
            info "  - ${C_YEL}turn the update jobs back on. They're switched off, so automatic updates aren't running now:${C_OFF}"
            while IFS= read -r line; do info "      $line"; done <<< "$problems"
        fi
        if is_on regular; then
            info "  - install security and non-security (-updates) updates"
        else
            info "  - install security updates only"
        fi
        if is_on cleanup; then
            info "  - remove unused kernels and dependencies"
        else
            info "  - don't remove unused kernels or dependencies"
        fi
        if is_on upgrade_time; then
            if is_on upgrade_delay; then
                info "  - run daily at $(show_time "${VALUE[upgrade_time]}"), plus a random delay of up to ${VALUE[upgrade_delay]} minutes"
            else
                info "  - run daily at exactly $(show_time "${VALUE[upgrade_time]}")"
            fi
        else
            info "  - run daily at Ubuntu's default time ($(show_time 06:00), plus up to 60 minutes)"
        fi
        if is_on reboot; then
            info "  - $(reboot_warning)"
            note=$(reboot_timing_note)
            [[ -n $note ]] && info "    ${C_YEL}Note:${C_OFF} $note"
        else
            info "  - never reboot automatically"
        fi
    fi

    if [[ -n ${UNAVAILABLE[dhcp]} ]]; then
        info "Network: no change. The DHCP client identifier option isn't available: ${UNAVAILABLE[dhcp]#Not available: }"
    elif ! is_on dhcp; then
        info "Network: no change"
    elif ! f=$(find_netplan_file); then
        info "Network: ${C_YEL}no file in /etc/netplan has 'dhcp4: true', so the DHCP step will be skipped${C_OFF}"
    elif netplan_has_mac_identifier "$f"; then
        info "Network: $f already uses the MAC address as DHCP client identifier, no change"
    else
        info "Network (done last): set the DHCP client identifier to the MAC address in $f,"
        info "  then apply it. ${C_YEL}This machine may get a new IP address and your SSH session may drop.${C_OFF}"
    fi
    echo
}

# ---- Apply -----------------------------------------------------------------------------
apply_timezone() {
    local tz=${VALUE[timezone]}
    heading "Time zone"
    if [[ $(current_timezone) == "$tz" ]]; then
        info "Already $tz"
        return 0
    fi
    run timedatectl set-timezone "$tz" && info "Time zone set to $tz" ||
        error "Could not set the time zone to $tz"
}

# Older versions of this script edited 50unattended-upgrades, which belongs to the
# unattended-upgrades package. A modified copy makes dpkg ask what to do when the package
# updates it, and unattended-upgrades won't upgrade a package that would ask, so the
# package gets held back. All our settings now live in UU_LOCAL_CONF instead.
restore_package_conffile() {
    local expected actual
    [[ -f $UU_PACKAGE_CONF ]] || return 0

    if grep -q '^Unattended-Upgrade::Remove-Unused-Dependencies "true";' "$UU_PACKAGE_CONF"; then
        info "Undoing the edit older versions of this script made to $UU_PACKAGE_CONF"
        run sed -i 's|^Unattended-Upgrade::Remove-Unused-Dependencies "true";|//Unattended-Upgrade::Remove-Unused-Dependencies "false";|' "$UU_PACKAGE_CONF"
    fi
    (( DRY_RUN )) && return 0

    # If it still doesn't match the package's copy (other edits, or a modified copy was
    # kept through a package upgrade), put the package's copy back.
    expected=$(dpkg-query -W -f='${Conffiles}\n' unattended-upgrades 2>/dev/null |
        awk -v f="$UU_PACKAGE_CONF" '$1 == f { print $2 }')
    actual=$(md5sum "$UU_PACKAGE_CONF" | awk '{ print $1 }')
    [[ -z $expected || $expected == "$actual" ]] && return 0

    info "$UU_PACKAGE_CONF differs from the package's copy; restoring the package's copy"
    backup_file "$UU_PACKAGE_CONF" || { error "Could not back up $UU_PACKAGE_CONF"; return 1; }
    rm -f "$UU_PACKAGE_CONF"
    if apt-get update -qq && apt-get install -qq -y --reinstall \
            -o Dpkg::Options::=--force-confmiss unattended-upgrades; then
        info "Restored the package's copy of $UU_PACKAGE_CONF"
    else
        cp -p "$BACKUP_PATH" "$UU_PACKAGE_CONF"
        warn "Could not restore the package's copy of $UU_PACKAGE_CONF, so updates to unattended-upgrades may be held back. Put the old file back for now."
    fi
}

apply_updates() {
    local conf delay=0
    heading "Automatic updates"

    if ! dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q 'install ok installed'; then
        info "Installing unattended-upgrades"
        if ! { run apt-get update -qq && run apt-get install -qq -y unattended-upgrades; }; then
            error "Could not install unattended-upgrades"
            return 1
        fi
    fi

    # The same as answering Yes in 'dpkg-reconfigure unattended-upgrades', without the prompt
    info "Enabling daily unattended upgrades"
    run debconf-set-selections <<< 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean true'
    run dpkg-reconfigure -f noninteractive unattended-upgrades
    if (( ! DRY_RUN )) && ! grep -qs 'APT::Periodic::Unattended-Upgrade "1"' "$UU_AUTO_CONF"; then
        warn "$UU_AUTO_CONF doesn't enable unattended upgrades; check it after setup."
    fi

    restore_package_conffile

    conf="// Managed by UbuntuServerSetup/initialsetup.sh. Re-run the script to change these."
    if is_on regular; then
        conf+=$'\n\n'"// Also install non-security updates (the -updates pocket)"
        conf+=$'\nUnattended-Upgrade::Allowed-Origins {\n        "${distro_id}:${distro_codename}-updates";\n};'
    fi
    local remove=false
    if is_on cleanup; then
        remove=true
        conf+=$'\n\n'"// Remove old kernels and unused dependencies so the disk doesn't fill up"
    else
        conf+=$'\n\n'"// Keep old kernels and unused dependencies"
    fi
    conf+=$'\n'"Unattended-Upgrade::Remove-Unused-Kernel-Packages \"$remove\";"
    conf+=$'\n'"Unattended-Upgrade::Remove-New-Unused-Dependencies \"$remove\";"
    conf+=$'\n'"Unattended-Upgrade::Remove-Unused-Dependencies \"$remove\";"
    if is_on reboot; then
        conf+=$'\n\n'"// Reboot automatically when an upgrade leaves /var/run/reboot-required"
        conf+=$'\n'"Unattended-Upgrade::Automatic-Reboot \"true\";"
        conf+=$'\n'"Unattended-Upgrade::Automatic-Reboot-WithUsers \"true\";"
        conf+=$'\n'"Unattended-Upgrade::Automatic-Reboot-Time \"${VALUE[reboot]}\";"
    else
        conf+=$'\n\n'"// Never reboot automatically"
        conf+=$'\n'"Unattended-Upgrade::Automatic-Reboot \"false\";"
    fi
    info "Writing $UU_LOCAL_CONF"
    write_file "$UU_LOCAL_CONF" <<< "$conf" || error "Could not write $UU_LOCAL_CONF"

    # When the daily upgrade runs. Without this drop-in, Ubuntu's default applies.
    if is_on upgrade_time; then
        is_on upgrade_delay && delay=${VALUE[upgrade_delay]}
        info "Scheduling the daily upgrade"
        write_file "$UPGRADE_TIMER_DROPIN" <<EOF || error "Could not write $UPGRADE_TIMER_DROPIN"
# Managed by UbuntuServerSetup/initialsetup.sh. Re-run the script to change this.
[Timer]
OnCalendar=
OnCalendar=*-*-* ${VALUE[upgrade_time]}
RandomizedDelaySec=${delay}m
EOF
    elif [[ -e $UPGRADE_TIMER_DROPIN ]]; then
        info "Returning the daily upgrade to Ubuntu's default time"
        remove_file "$UPGRADE_TIMER_DROPIN"
    fi
    enable_apt_units
}

# Prints systemd's enabled state for a unit: enabled, disabled, static, masked, ...
unit_state() {
    systemctl is-enabled "$1" 2>/dev/null
}

# Prints one line for each update job that is switched off, or nothing if all are on.
apt_unit_problems() {
    local unit state
    command -v systemctl >/dev/null 2>&1 || return 0
    for unit in "${APT_UNITS[@]}"; do
        state=$(unit_state "$unit")
        case $state in
            masked|masked-runtime)
                echo "$unit is masked (switched off completely)" ;;
            enabled|static|indirect|generated|alias|"")
                ;;   # fine, or not installed (reported later if a timer is missing)
            *)
                [[ $unit == *.timer ]] && echo "$unit is $state (won't start at boot)" ;;
        esac
    done
}

# Unmasks and enables the update jobs, then checks that both timers are really running.
enable_apt_units() {
    local unit state timer was_off=()
    for unit in "${APT_UNITS[@]}"; do
        state=$(unit_state "$unit")
        case $state in
            masked)         info "Unmasking $unit"; run systemctl unmask "$unit" ;;
            masked-runtime) info "Unmasking $unit"; run systemctl unmask --runtime "$unit" ;;
        esac
        [[ $unit == *.timer && $state != enabled ]] && was_off+=("$unit")
    done

    # A timer that was off has missed runs, and systemd starts a missed run as soon as the
    # timer is turned on. Mark the upgrade timer as just run, so the first upgrade (and any
    # reboot it needs) happens at the scheduled time instead of right now.
    if [[ " ${was_off[*]} " == *" apt-daily-upgrade.timer "* ]]; then
        run mkdir -p /var/lib/systemd/timers
        run touch /var/lib/systemd/timers/stamp-apt-daily-upgrade.timer
    fi

    run systemctl daemon-reload
    (( ${#was_off[@]} )) && info "Enabling ${was_off[*]}"
    run systemctl enable --now "${APT_TIMERS[@]}" ||
        error "Could not enable ${APT_TIMERS[*]}"
    # Pick up any change to the schedule
    run systemctl restart apt-daily-upgrade.timer ||
        error "Could not restart apt-daily-upgrade.timer"
    (( DRY_RUN )) && return 0

    for timer in "${APT_TIMERS[@]}"; do
        state=$(unit_state "$timer")
        if [[ $state != enabled ]] || ! systemctl is-active --quiet "$timer"; then
            error "$timer is ${state:-missing} and $(systemctl is-active "$timer" 2>/dev/null), so automatic updates won't run. Check it with: systemctl status $timer"
        fi
    done
    info "Next runs:"
    systemctl list-timers "${APT_TIMERS[@]}" --no-pager 2>/dev/null | sed 's/^/  /'
}

# Edits netplan and validates it. The change is applied later by schedule_netplan_apply.
apply_dhcp() {
    local f
    heading "DHCP client identifier"
    if ! f=$(find_netplan_file); then
        error "No file in /etc/netplan has 'dhcp4: true', so the DHCP client identifier wasn't changed."
        return 1
    fi
    if netplan_has_mac_identifier "$f"; then
        info "$f already uses the MAC address"
        return 0
    fi

    backup_file "$f" || { error "Could not back up $f"; return 1; }
    if grep -qE '^[[:space:]]*dhcp-identifier:' "$f"; then
        run sed -i -E 's/^([[:space:]]*dhcp-identifier:).*$/\1 mac/' "$f"
    else
        # Add the setting under each "dhcp4: true", at the same indentation
        run sed -i -E 's/^([[:space:]]*)(dhcp4:[[:space:]]*(true|yes)[[:space:]]*(#.*)?)$/\1\2\n\1dhcp-identifier: mac/' "$f"
    fi
    # netplan warns about configs that other users can read
    run chmod 600 "$f"

    if (( ! DRY_RUN )) && ! netplan generate; then
        cp -p "$BACKUP_PATH" "$f"
        error "netplan rejected the edited $f, so it was restored from the backup."
        return 1
    fi
    info "Updated $f"
    NETPLAN_APPLY_PENDING=1
}

# Runs 'netplan apply' as a background systemd job a few seconds from now, so it finishes
# even if the SSH session running this script drops.
schedule_netplan_apply() {
    local unit="initialsetup-netplan-apply-$(date +%s)"
    heading "Applying the network change"
    info "Current addresses and MAC addresses, to find this machine again if its IP changes:"
    ip -br -4 addr show scope global 2>/dev/null | sed 's/^/  /'
    ip -br link 2>/dev/null | grep -v '^lo ' | sed 's/^/  /'
    echo
    if run systemd-run --quiet --collect --unit="$unit" --on-active=5 "$(command -v netplan || echo /usr/sbin/netplan)" apply; then
        info "'netplan apply' runs in 5 seconds in the background. If your SSH session drops, reconnect"
        info "(possibly at a new IP). To see how it went: journalctl -u $unit"
    else
        error "Could not schedule 'netplan apply'. Run 'sudo netplan apply' yourself."
    fi
}

print_summary() {
    heading "Done"
    local item
    if (( ${#ERRORS[@]} )); then
        info "${C_RED}Finished with errors:${C_OFF}"
        for item in "${ERRORS[@]}"; do info "  - $item"; done
    fi
    if (( ${#WARNINGS[@]} )); then
        info "${C_YEL}Warnings:${C_OFF}"
        for item in "${WARNINGS[@]}"; do info "  - $item"; done
    fi
    (( ${#ERRORS[@]} + ${#WARNINGS[@]} == 0 )) && info "${C_GRN}Setup completed.${C_OFF}"
    if is_enabled reboot; then
        echo
        info "$(reboot_warning)."
    fi
}

# ---- Main ------------------------------------------------------------------------------
usage() {
    sed -n '3,10p' "$0" | sed 's/^# \{0,1\}//'
}

main() {
    local arg answer id=""
    for arg in "$@"; do
        case $arg in
            --dry-run) DRY_RUN=1 ;;
            -h|--help) usage; exit 0 ;;
            *) echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
        esac
    done

    if (( ! DRY_RUN )) && [[ $EUID -ne 0 ]]; then
        echo "This script must be run as superuser (using sudo), or with --dry-run."
        exit 1
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
        echo "This script is interactive; run it from a terminal."
        exit 1
    fi
    [[ -r /etc/os-release ]] && id=$(. /etc/os-release && echo "$ID")
    if [[ $id != ubuntu ]]; then
        read -r -p "This doesn't look like Ubuntu. Continue anyway? [y/N] " answer
        [[ $answer =~ ^[Yy] ]] || exit 1
    fi

    trap 'show_cursor; leave_alt_screen; stty echo 2>/dev/null' EXIT
    trap 'exit 130' INT TERM

    define_items
    while true; do
        if ! run_menu; then
            echo "No changes made."
            exit 0
        fi
        draw_menu snapshot   # the menu itself vanishes with the alternate screen
        show_plan
        read -r -p "Apply these changes? [y/N] " answer
        [[ $answer =~ ^[Yy] ]] && break
    done

    export DEBIAN_FRONTEND=noninteractive
    is_on timezone && apply_timezone
    is_on updates && apply_updates
    is_on dhcp && apply_dhcp       # network last: everything else is done before it applies
    print_summary
    (( NETPLAN_APPLY_PENDING )) && schedule_netplan_apply
    exit 0
}

# Run main unless the file is being sourced (for testing).
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
