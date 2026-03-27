FROM amazonlinux:2023

# --- SSM Agent ---
RUN yum install -y \
    https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent/latest/linux_amd64/amazon-ssm-agent.rpm \
    && yum clean all

# --- Core AWS & JSON tools ---
RUN yum install -y \
    aws-cli \
    jq \
    && yum clean all

# --- Networking utilities (dig, nslookup, ip, ss, netstat, nc, ping, tcpdump...) ---
RUN yum install -y --allowerasing \
    curl \
    wget \
    bind-utils \
    iproute \
    net-tools \
    nmap \
    nmap-ncat \
    telnet \
    traceroute \
    mtr \
    tcpdump \
    iputils \
    openssl \
    && yum clean all

# --- Developer & shell tools (git, vim, ps, tree, bash-completion...) ---
RUN yum install -y \
    git \
    vim \
    nano \
    less \
    tree \
    unzip \
    tar \
    gzip \
    make \
    which \
    procps-ng \
    hostname \
    sudo \
    shadow-utils \
    util-linux \
    bash-completion \
    && yum clean all

# --- Python for scripting / ad-hoc debugging ---
RUN yum install -y \
    python3 \
    python3-pip \
    && yum clean all \
    && pip3 install --no-cache-dir awscurl

# --- kubectl & helm ---
RUN curl -fsSL "https://dl.k8s.io/release/$(curl -fsSL https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl" \
    -o /usr/local/bin/kubectl \
    && chmod +x /usr/local/bin/kubectl

RUN curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh \
    && ln -s /usr/bin/ssm-session-worker /usr/sbin/ssm-session-worker 2>/dev/null || true

ENTRYPOINT ["/bin/bash", "/entrypoint.sh"]
