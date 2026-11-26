namespace SSHMon.Core.Collectors;

/// <summary>
/// Agentless remote shell scripts sent via SSH stdin for Linux and macOS (Darwin),
/// emitting framed <c>SM2\t{json}\n</c> telemetry without installing daemons or writing remote files.
/// Mirrors macOS <c>LinuxCollectorScript</c>, <c>DarwinCollectorScript</c>, and <c>RemoteCollectorScript</c>.
/// </summary>
public static class RemoteCollectorScripts
{
    private static readonly string CachedLinuxBasic = NormalizeLf(LinuxPreamble + "\n" + LinuxBasicBody);
    private static readonly string CachedLinuxSlow = NormalizeLf(LinuxPreamble + "\n" + LinuxSlowBody);
    private static readonly string CachedDarwinBasic = NormalizeLf(DarwinPreamble + "\n" + DarwinBasicBody);
    private static readonly string CachedDarwinSlow = NormalizeLf(DarwinPreamble + "\n" + DarwinSlowBody);
    private static readonly string CachedDarwinRemoteBasicWithNetd = NormalizeLf(BuildNetdTryExecSnippet("basic") + "\n" + CachedDarwinBasic);
    private static readonly string CachedDarwinRemoteSlowWithNetd = NormalizeLf(BuildNetdTryExecSnippet("slow") + "\n" + CachedDarwinSlow);
    private static readonly string CachedBasicScriptPreferNetd = Dispatch(CachedLinuxBasic, CachedDarwinRemoteBasicWithNetd);
    private static readonly string CachedBasicScriptNoNetd = Dispatch(CachedLinuxBasic, CachedDarwinBasic);
    private static readonly string CachedSlowScriptPreferNetd = Dispatch(CachedLinuxSlow, CachedDarwinRemoteSlowWithNetd);
    private static readonly string CachedSlowScriptNoNetd = Dispatch(CachedLinuxSlow, CachedDarwinSlow);

    public static string LinuxBasic => CachedLinuxBasic;
    public static string LinuxSlow => CachedLinuxSlow;
    public static string DarwinBasic => CachedDarwinBasic;
    public static string DarwinSlow => CachedDarwinSlow;

    public static string GetBasicScript(bool preferDarwinNetd = true) =>
        preferDarwinNetd ? CachedBasicScriptPreferNetd : CachedBasicScriptNoNetd;

    public static string GetSlowScript(bool preferDarwinNetd = true) =>
        preferDarwinNetd ? CachedSlowScriptPreferNetd : CachedSlowScriptNoNetd;

    public static string GetDarwinRemoteBasic(bool preferNetd = true) =>
        preferNetd ? CachedDarwinRemoteBasicWithNetd : CachedDarwinBasic;

    public static string GetDarwinRemoteSlow(bool preferNetd = true) =>
        preferNetd ? CachedDarwinRemoteSlowWithNetd : CachedDarwinSlow;

    private static string Dispatch(string linux, string darwin) =>
        NormalizeLf(
            "case $(uname -s) in\n" +
            "Darwin)\n" + darwin + "\n;;\n" +
            "Linux)\n" + linux + "\n;;\n" +
            "*) printf '%s\\n' 'Unsupported monitoring OS' >&2; exit 65;;\n" +
            "esac\n");

    private static string NormalizeLf(string text) => text.Replace("\r\n", "\n");

    private static string BuildNetdTryExecSnippet(string mode) =>
        $$"""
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
            "$_netd" stream-metrics --local --mode {{mode}} 2>/dev/null
            _rc=$?
            if [ "$_rc" -eq 0 ] || [ "$_rc" -eq 130 ] || [ "$_rc" -eq 143 ]; then
              exit 0
            fi
          fi
        fi
        """;

    private const string AwkFunctions = """
      function q(s, out,i,c,j) {
        out="\"";
        for(i=1;i<=length(s);i++) {
          c=substr(s,i,1);
          if(c=="\\") out=out "\\\\";
          else if(c=="\"") out=out "\\\"";
          else if(c=="\n") out=out "\\n";
          else if(c=="\r") out=out "\\r";
          else if(c=="\t") out=out "\\t";
          else if(c < " ") {
            for(j=1;j<32;j++) if(c==sprintf("%c",j)) {out=out sprintf("\\u%04x",j);break;}
          } else out=out c;
        }
        return out "\"";
      }
      function arrayfile(path, n,line) {
        n=0; printf "[";
        while((getline line < path)>0) {if(n++)printf ","; printf "%s",q(line);}
        close(path);printf "]";
      }
    """ + "\n";

    private const string LinuxPreamble = """
    LC_ALL=C
    export LC_ALL
    trap 'exit 0' HUP INT TERM
    host=$(uname -n 2>/dev/null)
    kernel=$(uname -r 2>/dev/null)
    os=$(awk -F= '$1=="PRETTY_NAME" {v=substr($0,index($0,"=")+1);sub(/^"/,"",v);sub(/"$/,"",v);print v;exit}' /etc/os-release 2>/dev/null)
    [ -n "$os" ] || os=Linux
    boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    [ -n "$boot" ] || boot=$(awk '$1=="btime" {print $2;exit}' /proc/stat)
    hz=$(getconf CLK_TCK 2>/dev/null)
    page=$(getconf PAGESIZE 2>/dev/null)
    case "$hz" in ''|*[!0-9]*) hz=0;; esac
    case "$page" in ''|*[!0-9]*) page=0;; esac
    emit_error() {
      awk -v kind="$1" -v state="$2" -v message="$3" -v boot="$boot" -v seq="${seq:-0}" '
    """ + AwkFunctions + """
      BEGIN {getline up < "/proc/uptime";split(up,u," ");printf "SM2\t{\"kind\":%s,\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"state\":%s,\"message\":%s}\n",q(kind),seq,u[1],q(boot),q(state),q(message);}'
    }
    """;

    private const string LinuxBasicBody = """
    seq=0
    while :; do
      awk -v seq="$seq" -v boot="$boot" -v host="$host" -v os="$os" -v kernel="$kernel" -v hz="$hz" -v page="$page" '
    """ + AwkFunctions + """
      BEGIN {
        if ((getline up < "/proc/uptime") <= 0) exit 1;
        split(up, u, " ");
        printf "SM2\t{\"kind\":\"basic\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,", seq, u[1], q(boot);
        printf "\"hostname\":%s,\"operatingSystem\":%s,\"kernel\":%s,\"clockTicks\":%d,\"pageSize\":%d,", q(host), q(os), q(kernel), hz, page;
        c=0; n=0; printf "\"cpu\":[";
        while ((getline line < "/proc/stat") > 0) if (line ~ /^cpu([0-9]+)? /) {
          if (n++) printf ","; printf "%s", q(line); if (line ~ /^cpu[0-9]+ /) c++;
        }
        close("/proc/stat"); printf "],\"coreCount\":%d,", c;
        getline load < "/proc/loadavg"; close("/proc/loadavg"); printf "\"load\":%s,", q(load);
        printf "\"memory\":"; arrayfile("/proc/meminfo");
        printf ",\"network\":"; arrayfile("/proc/net/dev");
        printf ",\"diskstats\":"; arrayfile("/proc/diskstats");
        printf ",\"partitionNames\":[";
        n=0; while ((getline line < "/proc/diskstats") > 0) {
          split(line, f, " "); path="/sys/class/block/" f[3] "/partition";
          if ((getline p < path) > 0) { if(n++) printf ","; printf "%s", q(f[3]); } close(path);
        }
        close("/proc/diskstats"); printf "]}\n";
      }' || exit
      if [ $((seq % 30)) -eq 0 ]; then
        if command -v timeout >/dev/null 2>&1; then
          volumes=$(timeout 2 df -Pk 2>/dev/null)
          volume_status=$?
          ips=''
          if command -v ip >/dev/null 2>&1; then ips=$(timeout 2 ip -o address show 2>/dev/null); fi
        else
          volumes=$(df -Pk -l 2>/dev/null || df -Pk 2>/dev/null)
          volume_status=$?
          ips=''
          if command -v ip >/dev/null 2>&1; then ips=$(ip -o address show 2>/dev/null); fi
        fi
        if [ "$volume_status" -eq 0 ] && [ -n "$volumes" ]; then
          printf '@VOLUMES\n%s\n@ADDRESSES\n%s\n' "$volumes" "$ips" | awk -v seq="$seq" -v boot="$boot" '
    """ + AwkFunctions + """
          BEGIN {
            getline up < "/proc/uptime";split(up,u," ");
            printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"volumeLines\":[",seq,u[1],q(boot);n=0;
          }
          /^@VOLUMES$/ {next}
          /^@ADDRESSES$/ {printf "],\"interfaceLines\":[";n=0;next}
          NF {if(n++)printf ",";printf "%s",q($0)}
          END {printf "]}\n";}'
        fi
      fi
      seq=$((seq + 1))
      sleep 1 || exit
    done
    """;

    private const string LinuxSlowBody = """
    seq=0
    last_volume=-1000
    if ! command -v timeout >/dev/null 2>&1; then
      emit_error temperatures notInstalled '需要系统 timeout 工具以限制慢采集耗时'
      emit_error processes notInstalled '需要系统 timeout 工具以限制慢采集耗时'
      emit_error containers notInstalled '需要系统 timeout 工具以限制慢采集耗时'
      emit_error volumes notInstalled '需要系统 timeout 工具以限制慢采集耗时'
      exit 0
    fi
    while :; do
      temp=$(timeout 3 awk -v seq="$seq" -v boot="$boot" '
    """ + AwkFunctions + """
      BEGIN {
        getline up < "/proc/uptime"; split(up,u," ");
        printf "SM2\t{\"kind\":\"temperatures\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"temperatures\":[", seq,u[1],q(boot);
        n=0;
        for(i=1;i<ARGC;i++) {
          path=ARGV[i]; if(path ~ /\*/) continue;
          if ((getline value < path) <= 0) { close(path); continue; } close(path);
          dir=path; sub(/\/temp[0-9]+_input$/, "", dir);
          device=""; getline device < (dir "/name"); close(dir "/name");
          labelpath=path; sub(/_input$/, "_label", labelpath);
          label=""; getline label < labelpath; close(labelpath);
          if(label=="") { label=path; sub(/^.*\//,"",label); }
          faultpath=path; sub(/_input$/,"_fault",faultpath); fault=""; getline fault < faultpath; close(faultpath);
          if(fault=="1") continue;
          if(n++) printf ",";
          printf "{\"id\":%s,\"device\":%s,\"label\":%s,\"value\":%s}",q(path),q(device),q(label),q(value);
        }
        printf "]}\n"; exit;
      }' /sys/class/hwmon/hwmon*/temp*_input 2>/dev/null)
      if [ "$?" -eq 0 ]; then printf '%s\n' "$temp"; else emit_error temperatures error '温度采集超时或失败'; fi

      procs=$(printf '%s\n' /proc/[0-9]*/stat | timeout 3 awk -v seq="$seq" -v boot="$boot" '
    """ + AwkFunctions + """
      BEGIN {
        getline up < "/proc/uptime"; split(up,u," ");
        printf "SM2\t{\"kind\":\"processes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"processes\":[",seq,u[1],q(boot); n=0; truncated=0;
      }
      {
        if(n>=4096) {truncated=1; next;}
        path=$0; value=""; count=0;
        while ((getline line < path)>0) { if(count++) value=value "\n"; value=value line; }
        close(path); if(value=="") next;
        if(n++) printf ","; printf "%s",q(value);
      }
      END { printf "],\"truncated\":%s}\n",truncated?"true":"false"; }' 2>/dev/null)
      if [ "$?" -eq 0 ]; then printf '%s\n' "$procs"; else emit_error processes error '进程采集超过 3 秒或失败'; fi

      if command -v docker >/dev/null 2>&1; then
        list=$(timeout 3 docker ps -a --no-trunc --format '{{json .}}' 2>&1)
        list_status=$?
        if [ "$list_status" -eq 0 ]; then
          stats=$(timeout 5 docker stats --no-stream --no-trunc --format '{{json .}}' 2>/dev/null)
          stats_status=$?
          if [ "$stats_status" -eq 0 ]; then
            printf '@LIST\n%s\n@STATS\n%s\n' "$list" "$stats" | awk -v seq="$seq" -v boot="$boot" '
    """ + AwkFunctions + """
            BEGIN {
              getline up < "/proc/uptime";split(up,u," ");
              printf "SM2\t{\"kind\":\"containers\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"containerList\":[",seq,u[1],q(boot); n=0;
            }
            /^@LIST$/ {next}
            /^@STATS$/ {printf "],\"containerStats\":[";n=0;next}
            NF {if(n++) printf ",";printf "%s",q($0)}
            END {printf "]}\n";}'
          else
            emit_error containers error '容器资源采集超时或失败，基础指标仍持续更新'
          fi
        else
          case "$list" in
            *'permission denied'*|*'Permission denied'*) emit_error containers permissionDenied '当前账号没有访问 Docker 的权限';;
            *) emit_error containers error '无法读取 Docker：服务未运行、连接失败或采集超时';;
          esac
        fi
      else
        emit_error containers notInstalled '未检测到 Docker 命令'
      fi

      read now rest < /proc/uptime
      now=${now%.*}
      if [ $((now - last_volume)) -ge 30 ]; then
        volumes=$(timeout 3 df -Pk 2>/dev/null)
        volume_status=$?
        ips=''
        if command -v ip >/dev/null 2>&1; then ips=$(timeout 2 ip -o address show 2>/dev/null); fi
        if [ "$volume_status" -eq 0 ]; then
          printf '@VOLUMES\n%s\n@ADDRESSES\n%s\n' "$volumes" "$ips" | awk -v seq="$seq" -v boot="$boot" '
    """ + AwkFunctions + """
          BEGIN {
            getline up < "/proc/uptime";split(up,u," ");
            printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"volumeLines\":[",seq,u[1],q(boot);n=0;
          }
          /^@VOLUMES$/ {next}
          /^@ADDRESSES$/ {printf "],\"interfaceLines\":[";n=0;next}
          NF {if(n++)printf ",";printf "%s",q($0)}
          END {printf "]}\n";}'
        else emit_error volumes error '磁盘容量采集超时或失败'; fi
        last_volume=$now
      fi
      seq=$((seq + 1))
      sleep 5 || exit
    done
    """;

    private const string DarwinPreamble = """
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
    """ + AwkFunctions + """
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
    """;

    private const string DarwinBasicBody = """
    seq=0
    while :; do
      top_out=$(top -l 2 -n 0 -F -R -s 1 2>/dev/null)
      load_raw=$(sysctl -n vm.loadavg 2>/dev/null)
      vm_out=$(vm_stat 2>/dev/null)
      swap_raw=$(sysctl -n vm.swapusage 2>/dev/null)
      net_out=$(netstat -ibn 2>/dev/null)
      sample_disk=0
      ioreg_out=""
      if [ "$seq" -le 1 ] || [ $((seq % 5)) -eq 0 ]; then
        sample_disk=1
        ioreg_out=$(ioreg -c IOBlockStorageDriver -r -l -w0 2>/dev/null)
      fi
      up=$(now_uptime)
      printf '@TOP\n%s\n@LOAD\n%s\n@VMSTAT\n%s\n@SWAP\n%s\n@NETSTAT\n%s\n@IOREG\n%s\n' \
        "$top_out" "$load_raw" "$vm_out" "$swap_raw" "$net_out" "$ioreg_out" |
      awk -v seq="$seq" -v up="$up" -v boot="$boot" -v host="$host" -v os="$os" -v kernel="$kernel" \
          -v cores="$cores" -v total="$total" -v page="$page" -v sample_disk="$sample_disk" '
    """ + AwkFunctions + """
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
          net_hdr = 0; rOff = -1; tOff = -1; rpOff = -1; tpOff = -1; reOff = -1; teOff = -1; net_cnt = 0;
          drv = 0; inStats = 0;
        }
        /^@TOP$/     { sec = "top"; next }
        /^@LOAD$/    { sec = "load"; next }
        /^@VMSTAT$/  { sec = "vm"; next }
        /^@SWAP$/    { sec = "swap"; next }
        /^@NETSTAT$/ { sec = "net"; next }
        /^@IOREG$/   { sec = "io"; next }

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
          printf "}\n";
        }' || exit $?

      if [ $((seq % 30)) -eq 0 ]; then
        df -Pk / /System/Volumes/Data 2>/dev/null |
        awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
    """ + AwkFunctions + """
          BEGIN {printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"volumeLines\":[",seq,up,q(boot);n=0}
          NF {if(n++)printf ",";printf "%s",q($0)}
          END {printf "]}\n";}'
      fi
      seq=$((seq + 1))
    done
    """;

    private const string DarwinSlowBody = """
    seq=0
    while :; do
      df -Pk / /System/Volumes/Data 2>/dev/null |
      awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
    """ + AwkFunctions + """
        BEGIN {printf "SM2\t{\"kind\":\"volumes\",\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"volumeLines\":[",seq,up,q(boot);n=0}
        NF {if(n++)printf ",";printf "%s",q($0)}
        END {printf "]}\n";}'

      emit_status temperatures unavailable 'macOS 未开放免权限温度传感器'

      ps_out=$(ps -axo pid=,stat=,%cpu=,rss=,comm= 2>/dev/null)
      if [ "$?" -eq 0 ] && [ -n "$ps_out" ]; then
        printf '%s\n' "$ps_out" |
        awk -v seq="$seq" -v up="$(now_uptime)" -v boot="$boot" '
    """ + AwkFunctions + """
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
    """ + AwkFunctions + """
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
    """ + AwkFunctions + """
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
    """;
}
