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
    """#

    static var basic: String { preamble + "\n" + #"""
    seq=0
    while :; do
      # The second sample reports the interval, rather than lifetime CPU usage.
      cpu=$(top -l 2 -n 0 -s 1 | awk '/^CPU usage:/ {gsub(/%/,"",$7);v=100-$7} END {print v}')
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
        NR==1 {for(i=1;i<=NF;i++){if($i=="Ibytes")r=i;if($i=="Obytes")t=i};next}
        r && t && $3 ~ /^<Link#/ && !seen[$1]++ {
          printf "%s: %s 0 0 0 0 0 0 0 %s 0 0 0 0 0 0 0\n",$1,$r,$t;
        }')
      printf '@MEMORY\n%s\n%s\n@NETWORK\n%s\n' "$memory" "$swap" "$network" |
      awk -v seq="$seq" -v up="$(($(date +%s) - boot))" -v boot="$boot" -v host="$host" -v os="$os" -v kernel="$kernel" -v cores="$cores" -v cpu="$cpu" -v load="$load" '
    """# + LinuxCollectorScript.awkFunctions + #"""
        BEGIN {
          printf "SM2\t{\"kind\":\"basic\",\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,",seq,up,q(boot);
          printf "\"hostname\":%s,\"operatingSystem\":%s,\"kernel\":%s,\"coreCount\":%d,\"cpuPercent\":%.2f,\"load\":%s,\"memory\":[",q(host),q(os),q(kernel),cores,cpu,q(load);n=0;
        }
        /^@MEMORY$/ {next}
        /^@NETWORK$/ {printf "],\"network\":[";n=0;next}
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
        END {
          printf "]}\n";
          split("temperatures processes containers",modules," ");
          for(i=1;i<=3;i++)printf "SM2\t{\"kind\":%s,\"sequence\":%d,\"uptime\":%d,\"bootID\":%s,\"state\":\"unavailable\",\"message\":%s}\n",q(modules[i]),seq,up,q(boot),q("macOS 暂不支持此项采集");
        }'
      seq=$((seq + 1))
      sleep 5 || exit
    done
    """# }
}
