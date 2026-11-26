import Foundation

/// Native, unprivileged macOS fallback. No installed helper or background agent is required;
/// when `sshmon-netd` (>= 0.7.7) is available on the remote Mac, `RemoteCollectorScript`
/// prefers `sshmon-netd stream-metrics --local` (Mach host_processor_info) and falls back here.
enum DarwinCollectorScript {
    static let preferNetdDefaultsKey = "debug.darwin.preferNetd.v1"

    static func netdTryExecSnippet(mode: String) -> String {
        #"""
        if [ "${SSHMON_DISABLE_REMOTE_NETD:-0}" != "1" ]; then
          _netd=""
          if command -v sshmon-netd >/dev/null 2>&1; then
            _netd=$(command -v sshmon-netd)
          else
            for _cand in /usr/local/bin/sshmon-netd /opt/homebrew/bin/sshmon-netd "$HOME/.local/bin/sshmon-netd" "/Applications/SSH Mon.app/Contents/Helpers/sshmon-netd"; do
              if [ -x "$_cand" ]; then _netd="$_cand"; break; fi
            done
          fi
          if [ -n "$_netd" ]; then
            "$_netd" stream-metrics --local --mode \#(mode) 2>/dev/null
            _rc=$?
            if [ "$_rc" -eq 0 ] || [ "$_rc" -eq 130 ] || [ "$_rc" -eq 143 ]; then
              exit 0
            fi
          fi
        fi
        """#
    }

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
    has_perl_hires=0
    if [ -x /usr/bin/perl ] && /usr/bin/perl -MTime::HiRes=time -e 'exit 0' >/dev/null 2>&1; then
      has_perl_hires=1
    fi
    now_uptime() {
      if [ "$has_perl_hires" -eq 1 ]; then
        /usr/bin/perl -MTime::HiRes=time -e 'my $u = time() - $ARGV[0]; $u = 0 if $u < 0; printf "%.3f\n", $u' "$boot"
      else
        printf '%d\n' "$(($(date +%s) - boot))"
      fi
    }
    emit_status() {
      awk -v kind="$1" -v state="$2" -v message="$3" -v boot="$boot" -v seq="${seq:-0}" -v up="$(now_uptime)" '
    """# + LinuxCollectorScript.awkFunctions + #"""
      BEGIN {
        printf "SM2\t{\"kind\":%s,\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"state\":%s",q(kind),seq,up,q(boot),q(state);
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
    sysctl_legacy_basic() {
      for _oid in vm.loadavg vm.swapusage kern.memorystatus_vm_pressure_level; do
        _v=$(sysctl -n "$_oid" 2>/dev/null)
        [ -n "$_v" ] && printf '%s: %s\n' "$_oid" "$_v"
      done
    }
    """#

    static var basic: String { preamble + "\n" + #"""
    seq=0
    gpu_cache=""
    while :; do
      # -F -R skips shared-library and Mach VM region walks so sampling stays lightweight (<1% CPU).
      top_out=$(top -l 2 -n 0 -F -R -s 1 2>/dev/null)
      sys_raw=$(sysctl vm.loadavg vm.swapusage kern.memorystatus_vm_pressure_level 2>/dev/null)
      case "$sys_raw" in
        *vm.loadavg:*|*vm.swapusage:*|*kern.memorystatus_vm_pressure_level:*) ;;
        *) sys_raw=$(sysctl_legacy_basic) ;;
      esac
      vm_out=$(vm_stat 2>/dev/null)
      net_out=$(netstat -ibn 2>/dev/null)
      if [ "$seq" -le 1 ] || [ $((seq % 3)) -eq 0 ]; then
        gpu_cache=$(ioreg -r -d 1 -w 0 -c IOAccelerator 2>/dev/null)
      fi
      gpu_out="$gpu_cache"
      sample_disk=0
      ioreg_out=""
      if [ "$seq" -le 1 ] || [ $((seq % 5)) -eq 0 ]; then
        sample_disk=1
        ioreg_out=$(ioreg -c IOBlockStorageDriver -r -l -w0 2>/dev/null)
      fi
      up=$(now_uptime)
      printf '@TOP\n%s\n@SYSCTL\n%s\n@VMSTAT\n%s\n@NETSTAT\n%s\n@GPU\n%s\n@IOREG\n%s\n' \
        "$top_out" "$sys_raw" "$vm_out" "$net_out" "$gpu_out" "$ioreg_out" |
      awk -v seq="$seq" -v up="$up" -v boot="$boot" -v host="$host" -v os="$os" -v kernel="$kernel" \
          -v cores="$cores" -v total="$total" -v page="$page" -v sample_disk="$sample_disk" '
    """# + LinuxCollectorScript.awkFunctions + #"""
        function kb(s, n, u) {
          n = s + 0;
          u = substr(s, length(s));
          return n * (u == "G" ? 1048576 : u == "M" ? 1024 : u == "K" ? 1 : 1 / 1024);
        }
        function ucol(off, v) {
          if (off < 0 || NF <= off) return "0";
          v = $(NF - off);
          return (v ~ /^[0-9]+$/) ? v : "0";
        }
        function statval(s, k, pos, rest) {
          pos = index(s, "\"" k "\"");
          if (pos == 0) return "";
          rest = substr(s, pos + length(k) + 2);
          if (match(rest, /^[[:space:]]*=[[:space:]]*[0-9]+/)) {
            rest = substr(rest, RSTART, RLENGTH);
            sub(/^[[:space:]]*=[[:space:]]*/, "", rest);
            return rest;
          }
          return "";
        }
        function ns2ms(s) {
          if (s == "" || length(s) <= 6) return "0";
          return substr(s, 1, length(s) - 6);
        }
        BEGIN {
          sec = ""; cpu = ""; has_cpu = 0; load = "";
          free = 0; inactive = 0; speculative = 0; cached = 0;
          swap_total = 0; swap_free = 0;
          has_press = 0; mem_press = 0;
          has_gpu = 0; gpu_pct = 0; has_gpu_mem = 0; gpu_mem = "0"; inGPUStats = 0;
          net_hdr = 0; rOff = -1; tOff = -1; rpOff = -1; tpOff = -1; reOff = -1; teOff = -1; net_cnt = 0;
          drv = 0; inStats = 0;
        }
        /^@TOP$/     { sec = "top"; next }
        /^@SYSCTL$/  { sec = "sys"; next }
        /^@LOAD$/    { sec = "load"; next }
        /^@VMSTAT$/  { sec = "vm"; next }
        /^@SWAP$/    { sec = "swap"; next }
        /^@PRESS$/   { sec = "press"; next }
        /^@NETSTAT$/ { sec = "net"; next }
        /^@GPU$/     { sec = "gpu"; next }
        /^@IOREG$/   { sec = "io"; next }

        sec == "sys" {
          if (/^vm\.loadavg:/) {
            line = $0;
            sub(/^vm\.loadavg:[[:space:]]*/, "", line);
            gsub(/[{}]/, "", line);
            sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line);
            if (line != "") load = line;
          } else if (/^vm\.swapusage:/) {
            sub(/^vm\.swapusage:[[:space:]]*/, "");
            if (NF >= 9) {
              swap_total = kb($3);
              swap_free = kb($9);
            }
          } else if (/^kern\.memorystatus_vm_pressure_level:/) {
            line = $0;
            sub(/^kern\.memorystatus_vm_pressure_level:[[:space:]]*/, "", line);
            sub(/[[:space:]]+$/, "", line);
            if (line ~ /^[0-9]+$/) {
              pv = line + 0;
              if (pv > 0) { mem_press = pv; has_press = 1; }
            }
          }
          next
        }

        sec == "top" && /^CPU usage:/ {
          for (i = 1; i <= NF; i++) {
            if ($i ~ /^idle/) {
              g = $(i - 1); gsub(/%/, "", g);
              if (g ~ /^[0-9]+(\.[0-9]+)?$/) {
                v = 100 - (g + 0);
                if (v < 0) v = 0;
                if (v > 100) v = 100;
                cpu = v; has_cpu = 1;
              }
            }
          }
          next
        }
        sec == "load" && NF {
          line = $0; gsub(/[{}]/, "", line);
          sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line);
          if (line != "") load = line;
          next
        }
        sec == "vm" {
          if (/Pages free:/) free = $NF + 0;
          else if (/Pages inactive:/) inactive = $NF + 0;
          else if (/Pages speculative:/) speculative = $NF + 0;
          else if (/File-backed pages:/) cached = $NF + 0;
          next
        }
        sec == "swap" && NF >= 9 {
          swap_total = kb($3);
          swap_free = kb($9);
          next
        }
        sec == "press" && $1 ~ /^[0-9]+$/ {
          pv = $1 + 0;
          if (pv > 0) { mem_press = pv; has_press = 1; }
          next
        }
        sec == "gpu" {
          if (index($0, "\"PerformanceStatistics\"") > 0) {
            if (index($0, "{") > 0 && index($0, "}") == 0) inGPUStats = 1;
          }
          if (index($0, "\"PerformanceStatistics\"") > 0 || inGPUStats) {
            gv = statval($0, "Device Utilization %");
            if (gv == "") gv = statval($0, "Renderer Utilization %");
            if (gv != "") {
              gn = gv + 0;
              if (gn < 0) gn = 0;
              if (gn > 100) gn = 100;
              if (!has_gpu || gn > gpu_pct) { gpu_pct = gn; has_gpu = 1; }
            }
            gm = statval($0, "In use system memory");
            if (gm == "") gm = statval($0, "Alloc system memory");
            if (gm != "" && (gm + 0) > (gpu_mem + 0)) { gpu_mem = gm; has_gpu_mem = 1; }
            if (inGPUStats && index($0, "}") > 0) inGPUStats = 0;
          }
          next
        }
        sec == "net" && NF {
          if (!net_hdr) {
            net_hdr = 1;
            rIdx = 0; tIdx = 0; rpIdx = 0; tpIdx = 0; reIdx = 0; teIdx = 0;
            for (i = 1; i <= NF; i++) {
              if ($i == "Ibytes") rIdx = i;
              if ($i == "Obytes") tIdx = i;
              if ($i == "Ipkts") rpIdx = i;
              if ($i == "Opkts") tpIdx = i;
              if ($i == "Ierrs") reIdx = i;
              if ($i == "Oerrs") teIdx = i;
            }
            if (rIdx && tIdx) {
              rOff = NF - rIdx; tOff = NF - tIdx;
              if (rpIdx) rpOff = NF - rpIdx;
              if (tpIdx) tpOff = NF - tpIdx;
              if (reIdx) reOff = NF - reIdx;
              if (teIdx) teOff = NF - teIdx;
            }
            next
          }
          if (rOff >= 0 && tOff >= 0 && NF >= 9 && $3 ~ /^<Link#/) {
            name = $1; sub(/\*$/, "", name);
            if (name != "" && !seen_net[name]++) {
              net_lines[++net_cnt] = sprintf("%s: %s %s %s 0 0 0 0 0 %s %s %s 0 0 0 0 0",
                name, ucol(rOff), ucol(rpOff), ucol(reOff), ucol(tOff), ucol(tpOff), ucol(teOff));
            }
          }
          next
        }
        sec == "io" && sample_disk == 1 {
          if ((substr($0, 1, 4) == "+-o ") || ($0 ~ /<class [^>]*(BlockStorageDriver|DiskImageDriver)/)) {
            drv++; inStats = 0;
            next
          }
          if (drv > 0) {
            if (index($0, "\"Statistics\"") > 0) {
              hasStats[drv] = 1;
              if (index($0, "{") > 0 && index($0, "}") == 0) inStats = 1;
            }
            if (hasStats[drv] && (index($0, "\"Statistics\"") > 0 || inStats)) {
              v = statval($0, "Bytes (Read)"); if (v != "") br[drv] = v;
              v = statval($0, "Bytes (Write)"); if (v != "") bw[drv] = v;
              v = statval($0, "Operations (Read)"); if (v != "") ops_r[drv] = v;
              v = statval($0, "Operations (Write)"); if (v != "") ops_w[drv] = v;
              v = statval($0, "Total Time (Read)"); if (v != "") tr[drv] = v;
              v = statval($0, "Total Time (Write)"); if (v != "") tw[drv] = v;
              if (inStats && index($0, "}") > 0) inStats = 0;
            }
            if (whole_bsd[drv] == "" && index($0, "\"BSD Name\"") > 0) {
              pos = index($0, "\"BSD Name\"");
              rest = substr($0, pos + 10);
              if (match(rest, /^[[:space:]]*=[[:space:]]*"[^"]+"/)) {
                rest = substr(rest, RSTART, RLENGTH);
                sub(/^[[:space:]]*=[[:space:]]*"/, "", rest);
                sub(/"$/, "", rest);
                if (rest != "" && rest !~ /[[:space:]\/]/) {
                  if (rest ~ /^disk[0-9]+$/) whole_bsd[drv] = rest;
                  else if (fb_bsd[drv] == "") fb_bsd[drv] = rest;
                }
              }
            }
          }
          next
        }
        END {
          if (!has_cpu) {
            printf "Unable to read macOS CPU sample\n" > "/dev/stderr";
            exit 65;
          }
          available = (free + inactive + speculative) * page;
          if (available > total) available = total;

          printf "SM2\t{\"kind\":\"basic\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,", seq, up, q(boot);
          printf "\"hostname\":%s,\"operatingSystem\":%s,\"kernel\":%s,\"coreCount\":%d,\"cpuPercent\":%.2f,\"load\":%s,", q(host), q(os), q(kernel), cores, cpu, q(load);
          printf "\"memory\":[%s,%s,%s,%s,%s],",
            q(sprintf("MemTotal: %.0f kB", total / 1024)),
            q(sprintf("MemAvailable: %.0f kB", available / 1024)),
            q(sprintf("Cached: %.0f kB", cached * page / 1024)),
            q(sprintf("SwapTotal: %.0f kB", swap_total)),
            q(sprintf("SwapFree: %.0f kB", swap_free));

          printf "\"network\":[";
          for (i = 1; i <= net_cnt; i++) {
            if (i > 1) printf ",";
            printf "%s", q(net_lines[i]);
          }
          printf "]";

          if (sample_disk == 1) {
            active = 0;
            for (i = 1; i <= drv; i++) {
              if (!hasStats[i]) continue;
              if (whole_bsd[i] != "") bsd[i] = whole_bsd[i];
              else bsd[i] = fb_bsd[i];
              if ((br[i] + 0) > 0 || (bw[i] + 0) > 0) active = 1;
            }
            for (i = 1; i <= drv; i++) {
              if (!hasStats[i]) continue;
              if (active && (br[i] + 0) == 0 && (bw[i] + 0) == 0) continue;
              if (bsd[i] != "") used[bsd[i]] = 1;
            }
            printf ",\"diskstats\":[";
            idx = 0; fb = 0;
            for (i = 1; i <= drv; i++) {
              if (!hasStats[i]) continue;
              if (active && (br[i] + 0) == 0 && (bw[i] + 0) == 0) continue;
              name = bsd[i];
              while (name == "") {
                cand = "disk" fb; fb++;
                if (!used[cand]) { name = cand; used[cand] = 1; }
              }
              sr = int((br[i] + 0) / 512); sw = int((bw[i] + 0) / 512);
              opsR = (ops_r[i] != "") ? ops_r[i] : "0";
              opsW = (ops_w[i] != "") ? ops_w[i] : "0";
              if (idx > 0) printf ",";
              printf "%s", q(sprintf("1 %d %s %s 0 %.0f %s %s 0 %.0f %s 0 0 0", idx, name, opsR, sr, ns2ms(tr[i]), opsW, sw, ns2ms(tw[i])));
              idx++;
            }
            printf "]";
          }
          if (has_gpu) printf ",\"gpuPercent\":%.2f", gpu_pct;
          if (has_gpu_mem && (gpu_mem + 0) > 0) printf ",\"gpuMemoryBytes\":%s", gpu_mem;
          if (has_press) printf ",\"memoryPressure\":%d", mem_press;
          printf "}\n";
        }' || exit $?

      if [ $((seq % 30)) -eq 0 ]; then
        df -Pk / /System/Volumes/Data 2>/dev/null |
        awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
          BEGIN {printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"volumeLines\":[",seq,up,q(boot);n=0}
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
      awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
        BEGIN {printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"volumeLines\":[",seq,up,q(boot);n=0}
        NF {if(n++)printf ",";printf "%s",q($0)}
        END {printf "]}\n";}'

      emit_status temperatures unavailable 'macOS 未开放免权限温度传感器'

      ps_out=$(ps -axo pid=,stat=,%cpu=,rss=,comm= 2>/dev/null)
      if [ "$?" -eq 0 ] && [ -n "$ps_out" ]; then
        printf '%s\n' "$ps_out" |
        awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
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
            printf "SM2\t{\"kind\":\"processes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"state\":\"available\",\"directProcesses\":[",seq,up,q(boot);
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
          awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
            BEGIN {printf "SM2\t{\"kind\":\"containers\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"state\":\"available\",\"containerList\":[]}\n",seq,up,q(boot)}'
        else
          if [ -n "$dhost" ]; then
            cstats=$(run_bounded 4.5 env "DOCKER_HOST=$dhost" "$cli" stats --no-stream --no-trunc --format '{{json .}}')
          else
            cstats=$(run_bounded 4.5 "$cli" stats --no-stream --no-trunc --format '{{json .}}')
          fi
          [ "$?" -eq 0 ] || cstats=""
          printf '@LIST\n%s\n@STATS\n%s\n' "$clist" "$cstats" |
          awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
    """# + LinuxCollectorScript.awkFunctions + #"""
            BEGIN {
              printf "SM2\t{\"kind\":\"containers\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"state\":\"available\",\"containerList\":[",seq,up,q(boot);n=0;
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

    static func remoteBasic(preferNetd: Bool) -> String {
        preferNetd ? (netdTryExecSnippet(mode: "basic") + "\n" + basic) : basic
    }

    static func remoteSlow(preferNetd: Bool) -> String {
        preferNetd ? (netdTryExecSnippet(mode: "slow") + "\n" + slow) : slow
    }
}
