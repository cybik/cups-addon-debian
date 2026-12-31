# Gods this is bad
FROM ghcr.io/home-assistant/base-debian:latest

# Add env
ENV LANG=C.UTF-8
# Set CUPS' persistent configuration directory to the Supervisor-managed
# app config folder. Cache, logs, state and the spool stay in the container.
ENV CUPS_SERVERROOT=/config

# First update
RUN apt update

# Add Samsung Unified
RUN \
    bash -c 'echo "deb https://www.bchemnet.com/suldr/ debian extra" >> /etc/apt/sources.list' && \
    curl https://www.bchemnet.com/suldr/pool/debian/extra/su/suldr-keyring_4_all.deb -o "/tmp/keyring.deb" \
        && apt install -y "/tmp/keyring.deb" && rm -f "/tmp/keyring.deb"

# Install all the things
RUN apt update && apt install -y suldr-keyring
RUN apt update && \
    apt install -y \
        printer-driver-all cups-filters cups-ppdc bluez-cups cups cups-bsd hplip \
        openprinting-ppds scdaemon rng-tools gpm gutenprint-locales hpijs-ppds \
        magicfilter psutils avahi-autoipd printer-driver-cups-pdf \
        suld-driver2-1.00.39 suld-ppd-4 suld-driver2-common-1 \
        cups-backend-bjnp cups-x2go

# I refuse to not ZSH and oh-my-zsh available
# Change shell because reasons
# Default because a further pft
RUN apt update && apt install -y zsh git nano \
    sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended && \
    usermod --shell /bin/zsh root && \
    sed -i "s|/bin/sh|/bin/zsh|g" /etc/default/useradd

# Copy data
COPY rootfs /

# Expose CUPS web interface port
EXPOSE 631

HEALTHCHECK \
    CMD lpstat -r || exit 1
