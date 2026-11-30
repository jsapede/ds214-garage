#!/bin/sh
# Service Garage sur DS214 (DSM 7) : cycle de vie et surveillance.
#
# Installe dans /usr/local/etc/rc.d/garage.sh, appele par DSM au demarrage.
# DSM reeecrit /etc lors de ses mises a jour, /usr/local/etc survit : c'est la
# raison d'etre de ce script plutot qu'une unite systemd.
#
# Pourquoi une surveillance : apres une perte de lien RPC avec les pairs, les
# workers de synchronisation de Garage s'arretent sur erreur et ne redemarrent
# pas. Le process reste vivant, l'API repond, mais la file de resync ne bouge
# plus et le noeud ne replique plus rien. Seul un redemarrage du service
# relance les workers. Un controleur qui regarde si le process existe ne voit
# donc rien : il faut aussi regarder si la file progresse.

BIN=/volume1/garage/bin/garage
CFG=/volume1/garage/garage.toml
LOG=/var/log/garage.log
PID=/var/run/garage.pid
WD=/var/run/garage-watchdog.pid
LOCK=/var/run/garage-watchdog.lock
STATE=/var/run/garage.queue
CRASHES=/var/run/garage.crashes

THRESHOLD=${THRESHOLD:-500}   # file utile au-dela de laquelle une stagnation est anormale
INTERVAL=${INTERVAL:-600}     # secondes entre deux releves
MAXLOG=${MAXLOG:-20971520}    # 20 Mo

# Notification optionnelle : relais HTTP recevant {"title","message"} et un
# jeton dans l'en-tete X-Token. Laisser NOTIFY_URL vide pour desactiver.
NOTIFY_URL=${NOTIFY_URL:-}
NOTIFY_TOKEN_FILE=${NOTIFY_TOKEN_FILE:-/volume1/garage/.notify_token}

# pgrep est absent du DSM : passer par ps et cibler la ligne complete
is_running() { ps aux 2>/dev/null | awk '$11 ~ /bin\/garage$/ && $NF == "server"' | grep -q .; }
garage_pid() { ps aux 2>/dev/null | awk '$11 ~ /bin\/garage$/ && $NF == "server" {print $2; exit}'; }

# file utile = blocs a resynchroniser moins ceux deja en erreur
queue() {
	"$BIN" -c "$CFG" stats 2>/dev/null |
		awk '/resync queue length:/{q=$NF}
		     /blocks with resync errors:/{e=$NF}
		     END{if(q!="")print q-e+0}'
}

crashes() { grep -c 'Process garage.*dumped core' /var/log/messages 2>/dev/null || echo 0; }

notify() {
	[ -n "$NOTIFY_URL" ] || return 0
	[ -r "$NOTIFY_TOKEN_FILE" ] || return 0
	curl -fsS -m 10 -X POST -H "Content-Type: application/json" \
		-H "X-Token: $(cat "$NOTIFY_TOKEN_FILE")" \
		-d "{\"title\":\"Garage DS214\",\"message\":\"$1\"}" \
		"$NOTIFY_URL" >/dev/null 2>&1
}

start() {
	is_running && return 0
	# >> et non > : tronquer le log au demarrage efface la trace de l'incident
	"$BIN" -c "$CFG" server >>"$LOG" 2>&1 &
	echo $! >"$PID"
	sleep 3
	is_running
}

stop() {
	pid=$(garage_pid)
	if [ -n "$pid" ]; then
		kill "$pid" 2>/dev/null
		sleep 3
		is_running && kill -9 "$pid" 2>/dev/null
	fi
	rm -f "$PID"
}

restart() {
	echo "$(date -u +%FT%TZ) lifecycle: restart requested" >>"$LOG"
	stop
	start
	rm -f "$STATE"
}

watchdog() {
	# verrou atomique : mkdir reussit ou echoue, pas de course comme avec un pidfile
	[ -d "$LOCK" ] && return 0
	mkdir "$LOCK" 2>/dev/null || return 0
	trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM
	echo $$ >"$WD"

	while :; do
		sleep "$INTERVAL"

		if ! is_running; then
			echo "$(date -u +%FT%TZ) watchdog: process absent" >>"$LOG"
			notify "Process garage absent sur le DS214, redemarrage"
			restart
			continue
		fi

		if [ "$(wc -c <"$LOG" 2>/dev/null || echo 0)" -gt "$MAXLOG" ]; then
			mv -f "$LOG" "$LOG.1"
			restart
			continue
		fi

		# coredumps : le compteur peut baisser si /var/log/messages est rotate,
		# dans ce cas on se recale sans alerter
		c=$(crashes)
		prev=$(cat "$CRASHES" 2>/dev/null || echo "$c")
		if [ "$c" -gt "$prev" ]; then
			nd=$((c - prev))
			echo "$(date -u +%FT%TZ) crash: $nd nouveau(x) coredump(s), total $c" >>"$LOG"
			notify "Nouveau crash garage sur DS214 : $nd coredump(s), total $c"
		fi
		echo "$c" >"$CRASHES"

		q=$(queue)
		[ -z "$q" ] && continue
		prev_q=$(cat "$STATE" 2>/dev/null)
		echo "$q" >"$STATE"
		if [ "$q" -gt "$THRESHOLD" ] && [ "$q" = "$prev_q" ]; then
			echo "$(date -u +%FT%TZ) watchdog: file figee a $q, restart" >>"$LOG"
			notify "File de resync figee a $q sur le DS214, redemarrage du service"
			restart
		fi
	done
}

case "$1" in
start)
	stop
	start
	# setsid : le watchdog doit survivre a la fermeture de la session SSH
	setsid /usr/local/etc/rc.d/garage.sh watchdog >/dev/null 2>&1 &
	;;
stop)
	[ -f "$WD" ] && kill "$(cat "$WD")" 2>/dev/null
	rm -f "$WD" "$STATE"
	rmdir "$LOCK" 2>/dev/null
	stop
	;;
restart)
	restart
	;;
status)
	if is_running; then
		echo "running pid=$(garage_pid) file=$(queue)"
	else
		echo "stopped"
	fi
	;;
watchdog)
	watchdog
	;;
test-notify)
	notify "test depuis le DS214"
	echo "envoi tente"
	;;
*)
	echo "usage: $0 {start|stop|restart|status|watchdog|test-notify}" >&2
	exit 1
	;;
esac
exit 0
