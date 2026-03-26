FROM alpine:latest

RUN apk add --no-cache curl bash

RUN ARCH=$(uname -m) && \
    if [ "$ARCH" = "aarch64" ]; then ARCH="arm64"; else ARCH="amd64"; fi && \
    curl -L https://github.com/etcd-io/etcd/releases/download/v3.5.9/etcd-v3.5.9-linux-${ARCH}.tar.gz \
    | tar xzf - && \
    mv etcd-v3.5.9-linux-${ARCH}/etcd /usr/local/bin/ && \
    mv etcd-v3.5.9-linux-${ARCH}/etcdctl /usr/local/bin/ && \
    rm -rf etcd-v3.5.9-linux-${ARCH}

EXPOSE 2379 2380

CMD ["etcd"]
