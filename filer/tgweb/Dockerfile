# 基础镜像锁到具体版本+digest：重建时拉到的就是这一份，不会悄悄换底座。
# 升级 Python 小版本时改 tag 并同步换 digest（Docker Hub 上查对应 tag 的 digest）。
FROM python:3.12.12-slim@sha256:f3fa41d74a768c2fce8016b98c191ae8c1bacd8f1152870a3f9f87d350920b7c
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
# sw.js 也要进镜像：播放器的加密流全靠它拦截 /media/ 并本地解密（漏了它视频就放不了）
COPY app.py index.html sw.js ./
# 非 root 运行：建专用用户 10001。入口先以 root 把 data 属主转给它（老部署的 session
# 是 root 属主 600，不转就读不了），再用 setpriv 降权并丢掉全部 capability 跑 uvicorn。
# compose 里 cap_drop ALL 后只补回 chown/降权需要的 CHOWN/SETUID/SETGID/DAC_READ_SEARCH
#（最后一个让 chown 能穿进 root 属主 700 的 data 目录，不然 session 属主转不过去）。
RUN groupadd -g 10001 tgweb && useradd -u 10001 -g 10001 -M -s /usr/sbin/nologin tgweb \
    && mkdir -p data && chown -R tgweb:tgweb /app
EXPOSE 9393
ENTRYPOINT ["/bin/sh", "-c", "chown -R 10001:10001 /app/data 2>/dev/null; exec setpriv --reuid=10001 --regid=10001 --clear-groups --no-new-privs uvicorn app:app --host 0.0.0.0 --port 9393"]
