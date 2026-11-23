import Foundation

/// Native, unprivileged macOS fallback. No installed helper or background agent.
/// The SM2 envelope is shared with Linux; unsupported modules stay explicit.
enum DarwinCollectorScript {
    static let preamble = #"""
    LC_ALL=C
    export LC_ALL
    trap 'exit 0' HUP INT TERM
    boot=$(sysctl -n kern.boottime | awk '{gsub(/,/, "", $4);print $4}')
    host=$(uname -n)
    kernel=$(uname -r)
    os="macOS $(sw_vers -productVersion)"
    cores=$(sysctl -n hw.ncpu)
    total=$(sysctl -n hw.memsize)
    page=$(sysctl -n hw.pagesize)
    for required in "$boot" "$cores" "$total" "$page"; do
      case "$required" in ''|*[!0-9]*) printf '%s\n' 'Unable to read macOS system counters' >&2; exit 65;; esac
    done
    emit_status() {
      awk -v kind="$1" -v state="$2" -v message="$3" -v boot="$boot" -v seq="${seq:-0}" -v up="$(($(date +%s) - boot))" '
    """# + LinuxCollectorScript.awkFunctions + #"""
      BEGIN {
        printf "SM2\t{\"kind\":%s,\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,\"state\":%s",q(kind),seq,up,q(boot),q(state);
        if(message!="") printf ",\"message\":%s",q(message);
        printf "}\n";
      }'
    }
    run_bounded() {
      _t="$1"; shift
      if command -v timeout >/dev/null 2>&1; then
        timeout "$_t" "$@" 2>/dev/null
        return $?
      fi
      (
        "$@" 2>/dev/null &
        _cpid=$!
        ( sleep "$_t" >/dev/null 2>&1; kill -TERM "$_cpid" >/dev/null 2>&1 ) >/dev/null 2>&1 &
        _wpid=$!
        wait "$_cpid" 2>/dev/null
        _rc=$?
        kill -TERM "$_wpid" >/dev/null 2>&1
        exit "$_rc"
      )
    }
    """#

    static var basic: String { preamble + "\n" + #"""
    seq=0
    while :; do
      # The second sample reports the interval, rather than lifetime CPU usage.
      cpu=$(top -l 2 -n 0 -s 1 | awk '/^CPU usage:/ {for(i=1;i<=NF;i++) if($i ~ /^idle/) {g=$(i-1); gsub(/%/,"",g); v=100-g; if(v<0) v=0; if(v>100) v=100}} END {if(v!="") printf "%.2f\n", v; else print 0}')
      case "$cpu" in ''|*[!0-9.]*) printf '%s\n' 'Unable to read macOS CPU sample' >&2; exit 65;; esac
      load=$(sysctl -n vm.loadavg | tr -d '{}')
      memory=$(vm_stat | awk -v total="$total" -v page="$page" '
        /Pages free:/ {free=$NF+0}
        /Pages inactive:/ {inactive=$NF+0}
        /Pages speculative:/ {speculative=$NF+0}
        /File-backed pages:/ {cached=$NF+0}
        END {
          available=(free+inactive+speculative)*page;
          if(available>total)available=total;
          printf "MemTotal: %.0f kB\nMemAvailable: %.0f kB\nCached: %.0f kB\n",total/1024,available/1024,cached*page/1024;
        }')
      swap=$(sysctl -n vm.swapusage | awk '
        function kb(s,n,u){n=s+0;u=substr(s,length(s));return n*(u=="G"?1048576:u=="M"?1024:u=="K"?1:1/1024)}
        {printf "SwapTotal: %.0f kB\nSwapFree: %.0f kB\n",kb($3),kb($9)}')
      network=$(netstat -ibn | awk '
        function u(off, v){if(off<0 || NF<=off)return "0";v=$(NF-off);return (v ~ /^[0-9]+$/)?v:"0"}
        NR==1 {
          rOff=-1;tOff=-1;rpOff=-1;tpOff=-1;reOff=-1;teOff=-1;
          for(i=1;i<=NF;i++){
            if($i=="Ibytes")rIdx=i;
            if($i=="Obytes")tIdx=i;
            if($i=="Ipkts")rpIdx=i;
            if($i=="Opkts")tpIdx=i;
            if($i=="Ierrs")reIdx=i;
            if($i=="Oerrs")teIdx=i;
          }
          if(rIdx && tIdx){
            rOff=NF-rIdx; tOff=NF-tIdx;
            if(rpIdx)rpOff=NF-rpIdx;
            if(tpIdx)tpOff=NF-tpIdx;
            if(reIdx)reOff=NF-reIdx;
            if(teIdx)teOff=NF-teIdx;
          }
          next
        }
        rOff>=0 && tOff>=0 && NF>=9 && $3 ~ /^<Link#/ {
          name=$1; sub(/\*$/, "", name);
          if(name!="" && !seen[name]++) {
            printf "%s: %s %s %s 0 0 0 0 0 %s %s %s 0 0 0 0 0\n",name,u(rOff),u(rpOff),u(reOff),u(tOff),u(tpOff),u(teOff);
          }
        }')
      diskstats=$(ioreg -c IOBlockStorageDriver -r -l -w0 2>/dev/null | awk '
        function statval(s, k,   pos,rest) {
          pos=index(s, "\"" k "\"");
          if(pos==0) return "";
          rest=substr(s, pos + length(k) + 2);
          if(match(rest, /^[[:space:]]*=[[:space:]]*[0-9]+/)) {
            rest=substr(rest, RSTART, RLENGTH);
            sub(/^[[:space:]]*=[[:space:]]*/, "", rest);
            return rest;
          }
          return "";
        }
        function ns2ms(s) {
          if(s=="" || length(s)<=6) return "0";
          return substr(s, 1, length(s)-6);
        }
        (substr($0, 1, 4) == "+-o ") || ($0 ~ /<class [^>]*(BlockStorageDriver|DiskImageDriver)/) {
          drv++; inStats=0;
        }
        drv > 0 {
          if(index($0, "\"Statistics\"") > 0) {
            hasStats[drv]=1;
            if(index($0, "{") > 0 && index($0, "}") == 0) inStats=1;
          }
          if(hasStats[drv] && (index($0, "\"Statistics\"") > 0 || inStats)) {
            v=statval($0, "Bytes (Read)"); if(v!="") br[drv]=v;
            v=statval($0, "Bytes (Write)"); if(v!="") bw[drv]=v;
            v=statval($0, "Operations (Read)"); if(v!="") ops_r[drv]=v;
            v=statval($0, "Operations (Write)"); if(v!="") ops_w[drv]=v;
            v=statval($0, "Total Time (Read)"); if(v!="") tr[drv]=v;
            v=statval($0, "Total Time (Write)"); if(v!="") tw[drv]=v;
            if(inStats && index($0, "}") > 0) inStats=0;
          }
          if(whole_bsd[drv]=="" && index($0, "\"BSD Name\"") > 0) {
            pos=index($0, "\"BSD Name\"");
            rest=substr($0, pos + 10);
            if(match(rest, /^[[:space:]]*=[[:space:]]*"[^"]+"/)) {
              rest=substr(rest, RSTART, RLENGTH);
              sub(/^[[:space:]]*=[[:space:]]*"/, "", rest);
              sub(/"$/, "", rest);
              if(rest != "" && rest !~ /[[:space:]\/]/) {
                if(rest ~ /^disk[0-9]+$/) whole_bsd[drv]=rest;
                else if(fb_bsd[drv]=="") fb_bsd[drv]=rest;
              }
            }
          }
        }
        END {
          active=0;
          for(i=1;i<=drv;i++) {
            if(!hasStats[i]) continue;
            if(whole_bsd[i]!="") bsd[i]=whole_bsd[i];
            else bsd[i]=fb_bsd[i];
            if((br[i]+0)>0 || (bw[i]+0)>0) active=1;
          }
          for(i=1;i<=drv;i++) {
            if(!hasStats[i]) continue;
            if(active && (br[i]+0)==0 && (bw[i]+0)==0) continue;
            if(bsd[i]!="") used[bsd[i]]=1;
          }
          idx=0; fb=0;
          for(i=1;i<=drv;i++) {
            if(!hasStats[i]) continue;
            if(active && (br[i]+0)==0 && (bw[i]+0)==0) continue;
            name=bsd[i];
            while(name=="") {
              cand="disk" fb; fb++;
              if(!used[cand]) { name=cand; used[cand]=1; }
            }
            sr=int((br[i]+0)/512); sw=int((bw[i]+0)/512);
            opsR=(ops_r[i]!="")?ops_r[i]:"0"; opsW=(ops_w[i]!="")?ops_w[i]:"0";
            printf "1 %d %s %s 0 %.0f %s %s 0 %.0f %s 0 0 0\n",idx,name,opsR,sr,ns2ms(tr[i]),opsW,sw,ns2ms(tw[i]);
            idx++;
          }
        }')
      printf '@MEMORY\n%s\n%s\n@NETWORK\n%s\n@DISKSTATS\n%s\n' "$memory" "$swap" "$network" "$diskstats" |
      awk -v seq="$seq" -v up="$(($(date +%s) - boot))" -v boot="$boot" -v host="$host" -v os="$os" -v kernel="$kernel" -v cores="$cores" -v cpu="$cpu" -v load="$load" '
    """# + LinuxCollectorScript.awkFunctions + #"""
        BEGIN {
          printf "SM2\t{\"kind\":\"basic\",\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,",seq,up,q(boot);
          printf "\"hostname\":%s,\"operatingSystem\":%s,\"kernel\":%s,\"coreCount\":%d,\"cpuPercent\":%.2f,\"load\":%s,\"memory\":[",q(host),q(os),q(kernel),cores,cpu,q(load);n=0;
        }
        /^@MEMORY$/ {next}
        /^@NETWORK$/ {printf "],\"network\":[";n=0;next}
        /^@DISKSTATS$/ {printf "],\"diskstats\":[";n=0;next}
        NF {if(n++)printf ",";printf "%s",q($0)}
        END {printf "]}\n";}'
      if [ $((seq % 30)) -eq 0 ]; then
        df -Pk / /System/Volumes/Data 2>/dev/null |
        awk -v seq="$seq" -v up="$(($(date +%s) - boot))" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
          BEGIN {printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,\"volumeLines\":[",seq,up,q(boot);n=0}
          NF {if(n++)printf ",";printf "%s",q($0)}
          END {printf "]}\n";}'
      fi
      seq=$((seq + 1))
    done
    """# }

    static var slow: String { preamble + "\n" + #"""
    seq=0
    while :; do
      df -Pk / /System/Volumes/Data 2>/dev/null |
      awk -v seq="$seq" -v up="$(($(date +%s) - boot))" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
        BEGIN {printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,\"volumeLines\":[",seq,up,q(boot);n=0}
        NF {if(n++)printf ",";printf "%s",q($0)}
        END {printf "]}\n";}'

      emit_status temperatures unavailable 'macOS 未开放免权限温度传感器'

      ps_out=$(ps -axo pid=,stat=,%cpu=,rss=,comm= 2>/dev/null)
      if [ "$?" -eq 0 ] && [ -n "$ps_out" ]; then
        printf '%s\n' "$ps_out" |
        awk -v seq="$seq" -v up="$(($(date +%s) - boot))" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
          BEGIN { cnt=0 }
          {
            if (NF < 5) next;
            if ($1 !~ /^[0-9]+$/) next;
            pid = $1 + 0;
            if (pid <= 0) next;
            st = $2;
            cpu = ($3 ~ /^[0-9]+(\.[0-9]+)?$/) ? ($3 + 0) : 0;
            rss = ($4 ~ /^[0-9]+$/) ? $4 : "0";
            rssNum = rss + 0;
            comm = $0;
            sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "", comm);
            sub(/[[:space:]]+$/, "", comm);
            if (substr(comm, 1, 1) != "[") {
              sub(/\/+$/, "", comm);
              sub(/^.*\//, "", comm);
            }
            if (comm == "") comm = $5;
            if (cnt == 64 && (cpu < cCpu[64] || (cpu == cCpu[64] && rssNum <= cRssNum[64]))) next;
            pos = cnt + 1;
            if (pos > 64) pos = 64;
            else cnt = pos;
            while (pos > 1 && (cpu > cCpu[pos-1] || (cpu == cCpu[pos-1] && rssNum > cRssNum[pos-1]))) {
              cPid[pos]=cPid[pos-1]; cSt[pos]=cSt[pos-1]; cCpu[pos]=cCpu[pos-1]; cRss[pos]=cRss[pos-1]; cRssNum[pos]=cRssNum[pos-1]; cName[pos]=cName[pos-1];
              pos--;
            }
            cPid[pos]=pid; cSt[pos]=st; cCpu[pos]=cpu; cRss[pos]=rss; cRssNum[pos]=rssNum; cName[pos]=comm;
          }
          END {
            printf "SM2\t{\"kind\":\"processes\",\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,\"state\":\"available\",\"directProcesses\":[",seq,up,q(boot);
            for(i=1;i<=cnt;i++) {
              if(i>1) printf ",";
              printf "{\"pid\":%d,\"name\":%s,\"state\":%s,\"cpuPercent\":%.2f,\"rssKilobytes\":%s}",cPid[i],q(cName[i]),q(cSt[i]),cCpu[i],cRss[i];
            }
            printf "]}\n";
          }'
      else
        emit_status processes unavailable '无法读取进程列表'
      fi

      cli=""
      if command -v docker >/dev/null 2>&1; then cli=$(command -v docker)
      elif command -v podman >/dev/null 2>&1; then cli=$(command -v podman)
      elif [ -z "${SSHMON_NO_FALLBACK_PATHS:-}" ]; then
        for cand in /usr/local/bin/docker /opt/homebrew/bin/docker "$HOME/.orbstack/bin/docker" "$HOME/.docker/bin/docker" "$HOME/.rd/bin/docker" /Applications/Docker.app/Contents/Resources/bin/docker /usr/local/bin/podman /opt/homebrew/bin/podman; do
          if [ -x "$cand" ]; then cli="$cand"; break; fi
        done
      fi
      if [ -z "$cli" ]; then
        emit_status containers notInstalled '未安装 Docker / OrbStack'
      else
        dhost="${DOCKER_HOST:-}"
        clist=$(run_bounded 2 "$cli" ps -a --no-trunc --format '{{json .}}')
        rc=$?
        if [ "$rc" -ne 0 ] && [ -z "$dhost" ]; then
          case "$cli" in
            *podman*) ;;
            *)
              for sock in "$HOME/.docker/run/docker.sock" "$HOME/.orbstack/run/docker.sock" "$HOME/.colima/default/docker.sock" "$HOME/.config/colima/default/docker.sock" "$HOME/.rd/docker.sock" /var/run/docker.sock; do
                if [ -S "$sock" ] || [ -e "$sock" ]; then
                  clist=$(run_bounded 2 env "DOCKER_HOST=unix://$sock" "$cli" ps -a --no-trunc --format '{{json .}}')
                  if [ "$?" -eq 0 ]; then
                    dhost="unix://$sock"
                    rc=0
                    break
                  fi
                fi
              done
              ;;
          esac
        fi
        if [ "$rc" -ne 0 ]; then
          emit_status containers unavailable '容器引擎未运行'
        elif [ -z "$(printf '%s' "$clist" | tr -d ' \t\r\n')" ]; then
          awk -v seq="$seq" -v up="$(($(date +%s) - boot))" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
            BEGIN {printf "SM2\t{\"kind\":\"containers\",\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,\"state\":\"available\",\"containerList\":[]}\n",seq,up,q(boot)}'
        else
          if [ -n "$dhost" ]; then
            cstats=$(run_bounded 2.5 env "DOCKER_HOST=$dhost" "$cli" stats --no-stream --no-trunc --format '{{json .}}')
          else
            cstats=$(run_bounded 2.5 "$cli" stats --no-stream --no-trunc --format '{{json .}}')
          fi
          [ "$?" -eq 0 ] || cstats=""
          printf '@LIST\n%s\n@STATS\n%s\n' "$clist" "$cstats" |
          awk -v seq="$seq" -v up="$(($(date +%s) - boot))" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
            BEGIN {
              printf "SM2\t{\"kind\":\"containers\",\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,\"state\":\"available\",\"containerList\":[",seq,up,q(boot);n=0;
            }
            /^@LIST$/ {next}
            /^@STATS$/ {printf "],\"containerStats\":[";n=0;next}
            NF {if(n++)printf ",";printf "%s",q($0)}
            END {printf "]}\n";}'
        fi
      fi

      seq=$((seq + 1))
      sleep 5 || exit
    done
    """# }
}
