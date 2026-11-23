import Foundation

/// These fixed scripts are sent through SSH stdin. They create no server files,
/// daemons, or network listeners. Separate mux sessions isolate slow collection.
public enum LinuxCollectorScript {
    public static var basic: String { preamble + "\n" + #"""
    seq=0
    while :; do
      awk -v seq="$seq" -v boot="$boot" -v host="$host" -v os="$os" -v kernel="$kernel" -v hz="$hz" -v page="$page" '
    """# + awkFunctions + #"""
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
    """# + awkFunctions + #"""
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
    """# }

    public static var slow: String { preamble + "\n" + #"""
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
      # Sensor collection is a separate bounded task. All strings are JSON-escaped.
      temp=$(timeout 3 awk -v seq="$seq" -v boot="$boot" '
    """# + awkFunctions + #"""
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

      # Pass proc paths over stdin rather than exec argv. cap prevents huge
      # hosts from generating an unbounded frame; truncation is explicit.
      procs=$(printf '%s\n' /proc/[0-9]*/stat | timeout 3 awk -v seq="$seq" -v boot="$boot" '
    """# + awkFunctions + #"""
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
    """# + awkFunctions + #"""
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
    """# + awkFunctions + #"""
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
    """# }

    private static let preamble = #"""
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
    """# + awkFunctions + #"""
      BEGIN {getline up < "/proc/uptime";split(up,u," ");printf "SM2\t{\"kind\":%s,\"sequence\":%d,\"uptime\":%s,\"bootID\":%s,\"state\":%s,\"message\":%s}\n",q(kind),seq,u[1],q(boot),q(state),q(message);}'
    }
    """#

    static let awkFunctions = #"""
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
    """# + "\n"
}

/// Choose on the remote host, rather than inferring its OS from an address.
enum RemoteCollectorScript {
    static var preferDarwinNetd: Bool {
        UserDefaults.standard.object(forKey: DarwinCollectorScript.preferNetdDefaultsKey) as? Bool ?? true
    }
    static var basic: String { basic(preferDarwinNetd: preferDarwinNetd) }
    static var slow: String { slow(preferDarwinNetd: preferDarwinNetd) }
    static func basic(preferDarwinNetd: Bool) -> String {
        dispatch(linux: LinuxCollectorScript.basic, darwin: DarwinCollectorScript.remoteBasic(preferNetd: preferDarwinNetd))
    }
    static func slow(preferDarwinNetd: Bool) -> String {
        dispatch(linux: LinuxCollectorScript.slow, darwin: DarwinCollectorScript.remoteSlow(preferNetd: preferDarwinNetd))
    }
    private static func dispatch(linux: String, darwin: String) -> String {
        "case $(uname -s) in\nDarwin)\n" + darwin + "\n;;\nLinux)\n" + linux + "\n;;\n*) printf '%s\\n' 'Unsupported monitoring OS' >&2; exit 65;;\nesac\n"
    }
}
