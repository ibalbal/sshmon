# 服务器直连采集器

Linux、Python 3.10+，仅标准库。只读 `/proc`、CPU 温度传感器和指定挂载路径；无需 root，不运行 Shell 命令，不提供运维写操作。采样间隔 2 秒，保存最近约 60 秒 CPU/内存曲线于内存中。

返回 CPU 整机百分比、内存使用率、单个网卡上下行速率、磁盘容量与可用的 CPU 温度。默认选默认路由网卡；可用 `--interface eth0` 固定网卡、`--disk-path /data` 选择磁盘路径。首次速率、计数器重置和无权限读取的指标均返回 null。

## 使用现有 HTTPS 反向代理

将 `server_monitor_agent.py` 放到服务器的应用目录，以运行服务的普通用户创建令牌文件：

```sh
python3 server_monitor_agent.py --token-file ./watch-token --init-token
python3 server_monitor_agent.py --token-file ./watch-token --name production-01
```

第一条只创建权限为 0600 的文件，不打印令牌，不覆盖已有文件。第二条默认仅监听 `127.0.0.1:18766`。用你现有的受信任 HTTPS 入口代理 `/v1/snapshots` 到该地址；保留 `Authorization` 请求头并关闭该路径缓存。不能将该 HTTP 端口直接发布到公网。

Nginx 的已有 HTTPS `server` 中可加入：

```nginx
location = /v1/snapshots {
    proxy_pass http://127.0.0.1:18766;
    proxy_set_header Authorization $http_authorization;
    proxy_buffering off;
    proxy_read_timeout 10s;
    add_header Cache-Control "no-store" always;
}
```

手表选择「服务器直连」，填 `https://你的域名`，访问令牌填令牌文件的完整内容。证书必须被 Apple Watch 信任，域名与证书匹配；客户端不会跳过证书验证或跟随重定向。

## 直接提供 TLS

若不使用反向代理，提供证书链及私钥：

```sh
python3 server_monitor_agent.py \
  --bind 0.0.0.0 --port 18766 \
  --token-file ./watch-token --name production-01 \
  --cert /path/to/fullchain.pem --key /path/to/privkey.pem
```

非本机回环监听必须提供 TLS。运行用户需要读取证书与密钥的权限；不要为了读取证书而将采集器整体提权。证书更新后重启服务以加载新证书。

长期运行可由你已有的 systemd/容器进程管理负责。服务不使用环境变量或命令参数传递令牌，不输出完整请求日志。只接受认证后的 `GET /v1/snapshots`；目录无凭据和服务器连接参数。最多同时处理 16 个连接，每个连接 5 秒超时。

## 验证

```sh
python3 -m unittest discover -s watch-agent -p test_agent.py -v
```

从仓库根目录运行，覆盖 Linux 计数器解析、初次采样、网卡切换/计数器重置、缺失指标、曲线长度、认证、重复头及只读路由。实际 Linux、反向代理、TLS 证书链及手表网络路径须在部署环境验收。
