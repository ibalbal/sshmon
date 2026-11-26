import Foundation

extension DarwinCollectorScript {
    package static var slow: String { preamble + "\n" + #"""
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

    package static func remoteBasic(preferNetd: Bool) -> String {
        preferNetd ? (netdTryExecSnippet(mode: "basic") + "\n" + basic) : basic
    }

    package static func remoteSlow(preferNetd: Bool) -> String {
        preferNetd ? (netdTryExecSnippet(mode: "slow") + "\n" + slow) : slow
    }
}
