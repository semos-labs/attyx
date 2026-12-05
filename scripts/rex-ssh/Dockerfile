FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 TERM=xterm-256color
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates python3 openssh-server curl less vim-tiny procps htop && rm -rf /var/lib/apt/lists/*
COPY fetch-rex.py /tmp/fetch-rex.py
RUN python3 /tmp/fetch-rex.py /usr/local/bin && rm /tmp/fetch-rex.py && useradd -m -s /bin/bash dev && passwd -d dev
COPY sshd_config /etc/ssh/sshd_config
COPY start.sh /usr/local/bin/start-rex-demo
EXPOSE 22
ENTRYPOINT ["/bin/bash", "/usr/local/bin/start-rex-demo"]
