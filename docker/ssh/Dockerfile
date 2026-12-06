# Test-only OpenSSH server for the BucketeerSSH integration tests (compose profile "ssh").
FROM alpine:3.22
RUN apk add --no-cache openssh-server \
 && adduser -D -s /bin/sh tunnel && echo 'tunnel:tunnel-test-password' | chpasswd \
 && adduser -D -s /bin/sh nofwd && echo 'nofwd:tunnel-test-password' | chpasswd \
 && mkdir -p /etc/ssh/authorized_keys
COPY sshd_config /etc/ssh/sshd_config
COPY authorized_keys /etc/ssh/authorized_keys/tunnel
COPY authorized_keys /etc/ssh/authorized_keys/nofwd
CMD ["/bin/sh", "-c", "ssh-keygen -A && exec /usr/sbin/sshd -D -e"]
