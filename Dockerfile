FROM registry.access.redhat.com/ubi9/httpd-24:latest

LABEL name="emergency-shield"
LABEL description="Emergency HTTP hardening reverse proxy"

USER 0

# Aplica correcoes de seguranca que ainda nao entraram na imagem base.
RUN dnf -y update --nodocs --setopt=install_weak_deps=0 && \
    dnf clean all && \
    rm -rf /var/cache/dnf /var/cache/yum

COPY shield.conf /etc/httpd/conf.d/00-shield.conf

RUN chmod 644 /etc/httpd/conf.d/00-shield.conf && \
    echo "OK" > /var/www/html/shield-health.txt

USER 1001

EXPOSE 8080
