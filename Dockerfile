FROM registry.access.redhat.com/ubi9/httpd-24:latest

LABEL name="emergency-shield"
LABEL description="Emergency HTTP hardening reverse proxy"

USER 0

# Aplica correcoes de seguranca que ainda nao entraram na imagem base.
RUN dnf -y update --nodocs --setopt=install_weak_deps=0 && \
    dnf clean all && \
    rm -rf /var/cache/dnf /var/cache/yum

COPY shield.conf /etc/httpd/conf.d/00-shield.conf

# Nao carrega mod_http2 / mod_proxy_http2: o shield so usa HTTP/1.1.
RUN rm -f /etc/httpd/conf.modules.d/10-h2.conf \
          /etc/httpd/conf.modules.d/10-proxy_h2.conf

# Remove a pagina de boas-vindas do httpd: o <LocationMatch "^/+$"> dela
# sequestra a URL raiz, servindo o "Test Page" 200 no lugar do proxy e
# ignorando o bloqueio de metodos (TRACE/TRACK) nesse caminho.
RUN rm -f /etc/httpd/conf.d/welcome.conf

# O s2i ajusta httpd.conf em tempo de execucao (config_non_privileged usa
# sed -i em /etc/httpd/conf/httpd.conf). Sem escrita no diretorio o pod morre
# com "sed: couldn't open temporary file ... Permission denied", o que acontece
# quando a imagem base vem com /etc/httpd/conf em 755 root:root.
RUN fix-permissions /etc/httpd

RUN chmod 644 /etc/httpd/conf.d/00-shield.conf && \
    echo "OK" > /var/www/html/shield-health.txt

USER 1001

EXPOSE 8080
