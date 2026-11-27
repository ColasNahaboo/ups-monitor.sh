#!/bin/bash
# ups-monitor.sh (c)2026 Colas Nahaboo. MIT license.
# Source: https://github.com/ColasNahaboo/ups-monitor.sh
# shellcheck disable=SC2155
export VERSION=1.3.3

# Monitor UPS. On a power cut event:
# at 90% battery, shutdown first servers: e.g: store and backup
# at 80% battery, shutdown extra servers: e.g: colas
# at 20% battery, shutdown self, and put UPS in sleep mode
# These settings (and others) can be changed locally in /etc/ups-monitor.conf
# If the file /tmp/NOUPSMON exists just print actions but do not perform them
# logs into /var/log/ups-monitor/
#   - last.status: the last complete status triggering a mail alert
#   - YYYY-MM.log: the log of status changes
# with a "clean" argument performs daily cleanup in the log dir
# Trigger it by a root crontab daily entry:
# 01 00 * * * ups-monitor.sh clean

# started via config in /etc/systemd/system/ups-logic.service and
#   sudo systemctl enable ups-logic.service
# check service is running: sudo journalctl -u ups-logic.service -f
# then (redo after each change in this file)
#   sudo systemctl restart ups-logic.service

#====================== CONFIGURATION ======================
UPS_NAME="eaton5sc@localhost"         # UPS device USB location
UPS_DESC="Eaton 5SC UPS on $HOSTNAME" # Used in the subjects of the email alerts
# thresholds in battery charge in %
LOW_BATT_FIRST=90
LOW_BATT_XTRA=80
LOW_BATT_SELF=20
# servers names to shutdown when thresholds reached. Bash arrays.
# Can be empty (), one server (foo), or many (foo bar gee)

SERVERS_FIRST=(store backup wh:colas@games)
SERVERS_XTRA=(colas)

CHECK_DELAY=5                   # 5s is the sweet spot. Do not go higher.
SSH_TIMEOUT=10                  # do no wait forever shutdowning servers
ERROR_DELAY=300                 # wait longer when error detected
UPS_ADMIN_PASS="admin"          # the password on the UPS unit
MAILTO="root"                   # where to mail alerts
LOG="/var/log/ups-monitor"      # where to log
RETRIES=100                     # retries on "Data stale"
KEEP_LOGS=365                   # remove logs older than KEEP_LOGS days
# Safety against partial/corrupt reads: a flaky USB link can deliver e.g.
# ups.status=OB with no battery.charge, and bash arithmetic then evaluates the
# empty $BATT as 0%, tripping every threshold at once. See readups() below.
OB_CONFIRM=3                    # consecutive valid OB reads required before any action
BAD_ALERT=12                    # alert every N consecutive invalid/incomplete reads

# Utilities
# Note that these too can be redefined in the config file

# once the power is back, reset to a "normal" state of the variables
resetvars(){
    DOIT=                       # can be empty(undefined) / true / false
    PREV_STATUS=                # previous value of STATUS
    POWER_LOST=false            # booleans: true/false
    FIRST_DONE=false
    XTRA_DONE=false
    BATT_DONE=false
    STALE_DONE=false
    OVER_DONE=false
    OB_COUNT=0                  # consecutive valid "On Battery" reads
    BAD_COUNT=0                 # consecutive invalid/incomplete reads
}

# non-blocking remote shutdown of servers in arguments.
# servers can be host names or user@host
# Must be able to ssh to them as root without a password
# prefix with h: for hibernate, e.g: h:myserver
# for windows servers, prefix the name by wh: (hibernate) or ws: (shutdown)
# e.g: wh:colas@games
# Or your-bash-function:comma,separated,params
remoteshut(){
    local shutcom="shutdown -h now" params
    $DOIT && for host in "$@"; do
        if [[ $host =~ ^h:(.*)$ ]]; then
            shutcom="systemctl hibernate || shutdown -h now"
            host="${BASH_REMATCH[1]}"
        elif [[ $host =~ ^wh:(.*)$ ]]; then
            shutcom="shutdown /h || shutdown /s /f /t 0"
            host="${BASH_REMATCH[1]}"
        elif [[ $host =~ ^ws:(.*)$ ]]; then
            shutcom="shutdown /s /f /t 0"
            host="${BASH_REMATCH[1]}"
        elif  [[ $host =~ ^([-[:alnum:]]+):(.*)$ ]]; then
            IFS=',' read -ra params <<<"${BASH_REMATCH[2]}"
            "${BASH_REMATCH[1]}" "${params[@]}"
            continue
        fi
        ssh -t -o "$SSHTO" "$host" "$shutcom"&
    done
}

# email message to the admin (stdin as body, args as subject), and log subject
info(){
    local isodate=$(date '+%Y-%m-%d %H:%M:%S')
    mail -s "$UPS_DESC: $*" $MAILTO
    echo "$isodate $*" >>"$LOG/$(date +%Y-%m).log"
}

log(){
    local isodate=$(date '+%Y-%m-%d %H:%M:%S')
    echo "$isodate $*" >>"$LOG/$(date +%Y-%m).log"
}

# Read ups.status + battery.charge and VALIDATE them. Returns non-zero if the
# read is incomplete or nonsensical, in which case the caller must take no
# action at all. Without this, a partial read from a flaky USB link (status
# present, battery missing) makes (( BATT < LOW_BATT_* )) true for every
# threshold and shuts the whole farm down on a healthy mains supply.
readups(){
    STATUS=$(upsc "$UPS_NAME" ups.status 2>/dev/null || echo 'Data stale')
    BATT=$(upsc "$UPS_NAME" battery.charge 2>/dev/null)
    # status: only space separated upper-case flags, never empty
    [[ "$STATUS" =~ ^[A-Z]+(\ [A-Z]+)*$ ]] || return 1
    # battery: a real percentage, not empty / not a float / not out of range
    [[ "$BATT" =~ ^[0-9]{1,3}$ ]] && (( BATT <= 100 )) || return 1
    return 0
}

#====================== END OF CONFIGURATION ======================
# local configuration (bash syntax) overriding the above vars or functions
# shellcheck disable=SC1091
[[ -e /etc/ups-monitor.conf ]] && . /etc/ups-monitor.conf

# Internal Vars Inits
SSHTO="ConnectTimeout=$SSH_TIMEOUT"
NODOIT=/tmp/NOUPSMON
[[ -f "$LOG" ]] && rm -f "$LOG"
[[ -d "$LOG" ]] || mkdir -p "$LOG"
resetvars

# Daily cleanup mode: clean and exit
if [[ "$1" == clean ]]; then
    find "$LOG" -type f -mtime +"$KEEP_LOGS" -delete # remove old logs
    upsc "$UPS_NAME" 2>/dev/null >"$LOG"/daily.status
    exit 0
fi

PREV_STATUS="OL CHRG"           # avoid creating a log entry if UPS is OK
log "STARTING ups-monitor.sh v$VERSION"

# Main infinite loop
while true; do
    # Get UPS Status and Battery Level
    # We use 'ups.status' and 'battery.charge'
    RAW_STATUS=$(upsc "$UPS_NAME" ups.status 2>/dev/null || echo 'Data stale')
    n=0
    while [[ "$RAW_STATUS" == *"Data stale"* ]]; do
        if ((n++ >= RETRIES)); then
            upsc "$UPS_NAME" 2>/dev/null >$LOG/last.status
            $STALE_DONE || info "Error! Data stale or driver busy." <$LOG/last.status
            STALE_DONE=true
            sleep $ERROR_DELAY
            break
        fi
        sleep 2
    done
    STATUS="$RAW_STATUS"
    # Ignore OVER in this case, normal operation, avoid irrelevant log entries
    [[ "$STATUS" == "OL CHRG OVER" ]] && STATUS="OL CHRG"

    # ---- Validity gate: never act on an incomplete or nonsensical read ----
    if ! readups; then
        OB_COUNT=0
        BAD_COUNT=$((BAD_COUNT + 1))
        if (( BAD_COUNT == 1 )) || (( BAD_COUNT % BAD_ALERT == 0 )); then
            upsc "$UPS_NAME" 2>/dev/null >"$LOG"/last.status
            info "Incomplete UPS data ($BAD_COUNT reads in a row): status='$STATUS' battery='$BATT' - monitoring degraded, NO action taken" <"$LOG"/last.status
        fi
        sleep $CHECK_DELAY
        continue
    fi
    BAD_COUNT=0
    # log any status changes, record values of over- and under- voltages 
    if [[ "$STATUS" != "$PREV_RAW_STATUS" ]]; then
        # Trim / boost are no actual problems, but log them just for info
        if [[ "$STATUS" =~ (TRIM|BOOST) ]]; then
            voltage=' input: '$(upsc "$UPS_NAME" input.voltage 2>/dev/null)'V'
        else
            voltage=
        fi
        log "$STATUS$voltage"
        PREV_RAW_STATUS="$STATUS"
    fi
    # check if battery flagged as "To Replace" internally by the UPS. Just warn
    if [[ "$STATUS" == *' RB'* ]] && ! $BATT_DONE; then
        info "*** REPLACE BATTERY! ***" <$LOG/last.status
        BATT_DONE=true
    fi
    # Check if we are On Battery (OB)
    if [[ "$STATUS" == OB* ]]; then
        # One OB read is not enough: require OB_CONFIRM consecutive *valid*
        # reads before anything destructive. BATT comes from readups() and is
        # deliberately NOT re-read here - an empty re-read is what tripped
        # every threshold at once and shut the farm down on 2026-11-27.
        OB_COUNT=$((OB_COUNT + 1))
        if (( OB_COUNT < OB_CONFIRM )); then
            (( OB_COUNT == 1 )) && log "On Battery: confirming over $OB_CONFIRM valid reads (1/$OB_CONFIRM)"
            sleep $CHECK_DELAY
            continue
        fi
        if [[ -z "$DOIT" ]]; then
            POWER_LOST=true
            info "Power lost, battery $BATT%" <<<"Power Lost! Status: $STATUS, Battery: $BATT%"
            DOIT=true
            [[ -e "$NODOIT" ]] && DOIT=false
            $DOIT || echo "### Dry run mode, no actions taken"
        fi
        
        # now gradually shutdown servers as the battery declines
        # 1. First shutdown
        if (( BATT < LOW_BATT_FIRST )); then
            if ! $FIRST_DONE; then
                info "Battery $BATT%, shutting down FIRST servers: ${SERVERS_FIRST[*]}" <<<"Battery=$BATT% < ${LOW_BATT_FIRST}%."
                remoteshut "${SERVERS_FIRST[@]}"
                FIRST_DONE=true
            fi
        fi
        # 2. Xtra shutdown
        if (( BATT < LOW_BATT_XTRA )); then
            if ! $XTRA_DONE; then
                info "Battery $BATT%, shutting down XTRA servers: ${SERVERS_XTRA[*]}" <<<"Battery=$BATT% < ${LOW_BATT_XTRA}%."
                remoteshut "${SERVERS_XTRA[@]}"
                XTRA_DONE=true
            fi
        fi
        # 3. ALL shutdown if battery % is low or the LB (Low Battery) status
        if (( BATT < LOW_BATT_SELF ))  || [[ "$STATUS" == *' LB'* ]]; then
            info "Shutting down $HOSTNAME, and putting the UPS in standby" <<<"Battery=$BATT% < ${LOW_BATT_SELF}% ==> Final shutdown sequence..."
            sleep 10            # let the email get out
            sync
            # Kill UPS power and shutdown this local host
            # Note that the UPS will wait 30s before actually shutting down
            # Last corroboration before cutting UPS output: re-read and still
            # require a valid On Battery reading.
            if readups && [[ "$STATUS" == OB* ]]; then
                $DOIT && upscmd -u admin -p "$UPS_ADMIN_PASS" "$UPS_NAME" shutdown.return
            else
                log "No valid OB read on re-check - NOT putting the UPS in standby"
            fi
            sync
            $DOIT && shutdown -h now
        fi
    elif [[ "$STATUS" == OL* ]]; then
        OB_COUNT=0
        # Back on Line Power (OL)
        if $POWER_LOST; then
            if $XTRA_DONE; then
                TODO="Please restart ${SERVERS_FIRST[*]} ${SERVERS_XTRA[*]}"
            elif $FIRST_DONE; then
                TODO="Please restart ${SERVERS_FIRST[*]}"
            else
                TODO="No servers to restart"
            fi
            info "Power restored at battery $BATT%" <<<"$TODO"
            upsc "$UPS_NAME" 2>/dev/null >$LOG/last.status
            resetvars
        fi
        # sub-states of OL
        if [[ "$STATUS" == OL*OFF* ]]; then # no connected servers, ignore
            :
        elif [[ "$STATUS" == OL*OVER* ]]; then # too much demanded power
            OVERLOAD=$(upsc "$UPS_NAME" ups.load 2>/dev/null)
            if ! $OVER_DONE; then
                info "UPS overloaded at $OVERLOAD!" <<<'Please remove equipments'
                OVER_DONE=true
            fi
            log "$STATUS at $OVERLOAD"
        fi
    elif [[ "$STATUS" == WAIT* ]]; then # busy self-test, ignore
        OB_COUNT=0
    else
        OB_COUNT=0
        if [[ "$STATUS" != "$PREV_STATUS" ]]; then
            upsc "$UPS_NAME" 2>/dev/null >$LOG/last.status
            info "Unknown status: $STATUS" <$LOG/last.status
            PREV_STATUS="$STATUS"   # mail only once
        fi
        sleep $ERROR_DELAY
    fi

    sleep $CHECK_DELAY
done
