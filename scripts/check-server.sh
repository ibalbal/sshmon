#!/bin/bash
set -euo pipefail
# Run from a normal macOS Terminal. SSH reads its password from the terminal;
# passwords are never accepted as arguments or written to a file by this script.
server_host="${1:-}"
server_user="${2:-root}"
server_port="${3:-22}"
if [[ -z "$server_host" ]]; then read -r -p '服务器地址: ' server_host; fi
if [[ ! "$server_host" =~ ^[a-zA-Z0-9._:%-]+$ || "$server_host" == -* ]]; then
  printf '%s\n' '服务器地址格式无效。' >&2; exit 2
fi
if [[ ! "$server_user" =~ ^[a-zA-Z0-9._-]+$ || "$server_user" == -* ]]; then
  printf '%s\n' 'SSH 用户名格式无效。' >&2; exit 2
fi
if [[ ! "$server_port" =~ ^[0-9]{1,5}$ ]] || ((10#$server_port < 1 || 10#$server_port > 65535)); then
  printf '%s\n' '端口范围应为 1–65535。' >&2; exit 2
fi
printf '%s\n' '只读诊断：首次主机指纹与密码由系统 SSH 提示，不安装或修改服务器。'
ssh -T -p "$server_port" -l "$server_user" \
  -o ConnectTimeout=30 -o NumberOfPasswordPrompts=1 -o StrictHostKeyChecking=ask \
  -o ForwardAgent=no -o ClearAllForwardings=yes -o PermitLocalCommand=no \
  "$server_host" 'LC_ALL=C sh -s' <<'REMOTE'
set -eu
if [ "$(uname -s)" != Linux ]; then printf '需要 Linux 服务器。\n'; exit 3; fi
printf '\n[系统]\n'; uname -srmo
if [ -r /etc/os-release ]; then sed -n '/^PRETTY_NAME=/p' /etc/os-release; fi
printf '\n[CPU 两次采样]\n'
first=$(head -n 1 /proc/stat)
sleep 1
awk -v old="$first" '/^cpu / {
  split(old,a," "); for(i=2;i<=9;i++){previous+=a[i]; current+=$i}
  total=current-previous; idle=($5+$6)-(a[5]+a[6]);
  if(total>0) printf "CPU: %.1f%%\n",100*(total-idle)/total; else print "CPU: 等待有效差分";
  exit
}' /proc/stat
printf '\n[内存]\n'
awk '/^MemTotal:/{t=$2}/^MemAvailable:/{a=$2; has=1}/^MemFree:/{f=$2}/^Buffers:/{b=$2}/^Cached:/{c=$2}
END{if(!has)a=f+b+c; if(t>0)printf "已用 %.0f MiB / 总计 %.0f MiB (%.1f%%)\n",(t-a)/1024,t/1024,100*(t-a)/t}' /proc/meminfo
printf '\n[磁盘容量]\n'
if command -v timeout >/dev/null 2>&1; then timeout 5 df -hP || true; else df -hP; fi
printf '\n[网卡累计收发计数]\n'; cat /proc/net/dev
printf '\n[磁盘累计读写扇区，最多 32 项]\n'
awk 'NR<=32{printf "%s read=%s write=%s\n",$3,$6,$10}' /proc/diskstats
printf '\n[温度，原始毫摄氏度/传感器标签]\n'
found=0
for sensor in /sys/class/hwmon/hwmon*/temp*_input; do
  [ -r "$sensor" ] || continue
  found=1; printf '%s: ' "$sensor"; cat "$sensor"
done
[ "$found" -eq 1 ] || printf '没有可读传感器；云机/虚拟机常见。\n'
printf '\n[进程，ps 的 CPU 平均口径]\n'
ps -eo pid,comm,pcpu,rss --sort=-pcpu | head -n 11
printf '\n[Docker]\n'
if command -v docker >/dev/null 2>&1; then
  if command -v timeout >/dev/null 2>&1; then
    timeout 5 docker ps -a --format '{{.Names}} {{.Status}}' || true
    timeout 6 docker stats --no-stream --format '{{.Name}} CPU={{.CPUPerc}} MEM={{.MemUsage}}' || true
  else printf '未找到 timeout，跳过可能阻塞的容器查询。\n'; fi
else printf '未安装 Docker。\n'; fi
printf '\n只读诊断结束。这验证系统指标可读性，App 的连接与协议仍需单独实机验证。\n'
REMOTE
