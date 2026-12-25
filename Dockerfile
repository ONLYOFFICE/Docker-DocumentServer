# syntax=docker/dockerfile:1
FROM ubuntu:24.04 AS base
LABEL maintainer="Ascensio System SIA <support@onlyoffice.com>"

ENV LC_ALL=en_US.UTF-8 LANGUAGE=en_US:en DEBIAN_FRONTEND=noninteractive

# Install base OS dependencies: locale, cron, supervisor, network tools. The standalone systemd tools satisfy cron without the whole systemd.
RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && \
    apt-get -y update && apt-get -yq install --no-install-recommends \
        $(: tools) ca-certificates curl locales sudo cron certbot python3-certbot-nginx netcat-openbsd supervisor \
        $(: for cron) systemd-standalone-sysusers systemd-standalone-tmpfiles && \
    locale-gen ${LC_ALL} && rm -rf /usr/share/i18n/charmaps /usr/share/i18n/locales /var/lib/apt/lists/*

ARG COMPANY_NAME=onlyoffice
ARG PRODUCT_NAME=documentserver
ARG PRODUCT_EDITION=
ENV COMPANY_NAME=$COMPANY_NAME PRODUCT_NAME=$PRODUCT_NAME PRODUCT_EDITION=$PRODUCT_EDITION \
    DS_PLUGIN_INSTALLATION=false DS_DOCKER_INSTALLATION=true

RUN curl -fsSLo /usr/share/keyrings/onlyoffice.asc https://download.onlyoffice.com/GPG-KEY-ONLYOFFICE && \
    echo "deb [signed-by=/usr/share/keyrings/onlyoffice.asc] https://download.onlyoffice.com/repo/debian squeeze main" > /etc/apt/sources.list.d/onlyoffice.list

FROM base AS package
ARG PACKAGE_VERSION=
ARG TARGETARCH
ARG DEFAULT_PACKAGE_BASEURL="https://download.onlyoffice.com/install/documentserver/linux"
ARG PACKAGE_BASEURL=$DEFAULT_PACKAGE_BASEURL
# Optional sha256 of the package; for the default PACKAGE_BASEURL it is taken from the signed apt repository.
ARG PACKAGE_SHA256=

# Installed only to split the files by how often they change: clients do not pull an unchanged layer again.
# Fonts and dictionaries get a date from their content: a release does not change it, an edited file does.
# A non-public base URL comes as the package_baseurl build secret, which stays out of the image history and provenance.
RUN --mount=type=secret,id=package_baseurl,env=PACKAGE_BASEURL_SECRET \
    PACKAGE_BASEURL="${PACKAGE_BASEURL_SECRET:-$PACKAGE_BASEURL}" && \
    PACKAGE_FILE="${COMPANY_NAME}-${PRODUCT_NAME}${PRODUCT_EDITION}${PACKAGE_VERSION:+_$PACKAGE_VERSION}_${TARGETARCH:-$(dpkg --print-architecture)}.deb" && \
    test -z "$PRODUCT_EDITION" || { echo "ERROR: PRODUCT_EDITION is set - community package requires an empty edition suffix"; exit 1; } && \
    curl -fsSLo /package.deb "$PACKAGE_BASEURL/$PACKAGE_FILE" && \
    apt-get -y update && \
    if [ -z "$PACKAGE_SHA256" ] && [ "$PACKAGE_BASEURL" = "$DEFAULT_PACKAGE_BASEURL" ]; then \
        PACKAGE_SHA256=$(apt-cache show "$(dpkg-deb -f /package.deb Package)=$(dpkg-deb -f /package.deb Version)" 2>/dev/null | sed -n 's/^SHA256: //p' | head -n 1); \
        test -n "$PACKAGE_SHA256" || echo "WARNING: $PACKAGE_FILE is not listed in the signed ONLYOFFICE repository, set PACKAGE_SHA256 to verify it"; \
    fi && \
    if [ -n "$PACKAGE_SHA256" ]; then \
        echo "$PACKAGE_SHA256  /package.deb" | sha256sum --check --strict - || { echo "ERROR: $PACKAGE_FILE does not match the expected sha256"; exit 1; }; \
    else \
        echo "WARNING: $PACKAGE_FILE is not verified, set PACKAGE_SHA256 (custom PACKAGE_BASEURL or a version missing from the signed repository)"; \
    fi && \
    apt-get -yq install --no-install-recommends /package.deb && \
    cd /var/www/$COMPANY_NAME && \
    hardlink --ignore-time documentserver/server/FileConverter/bin/cmap.bin documentserver/sdkjs/pdf/src/engine/cmap.bin && \
    { [ documentserver/server/FileConverter/bin/cmap.bin -ef documentserver/sdkjs/pdf/src/engine/cmap.bin ] || echo 'WARNING: the two copies of cmap.bin are not hard linked'; } && \
    mkdir -p /layers/fonts/$PWD/documentserver /layers/dictionaries/$PWD/documentserver /layers/help/$PWD /layers/rest/$PWD && \
    mv documentserver/core-fonts /layers/fonts/$PWD/documentserver/ && \
    mv documentserver/dictionaries /layers/dictionaries/$PWD/documentserver/ && \
    find documentserver/web-apps -type d -path '*/resources/help' -prune -exec sh -ec \
        'for dir do mkdir -p "/layers/help/$PWD/${dir%/*}"; mv "$dir" "/layers/help/$PWD/$dir"; done' sh {} + && \
    mv documentserver /layers/rest/$PWD/ && { [ ! -d documentserver-example ] || mv documentserver-example /layers/rest/$PWD/; } && \
    find /layers/fonts /layers/dictionaries -type f -exec sh -ec \
        'for file do sum=$(md5sum < "$file"); touch -d "@$((0x${sum%"${sum#???????}"}))" "$file"; done' sh {} + && \
    find /layers -type d -exec touch -d @0 {} +

FROM base

# Copy fonts, supervisor configs, and entrypoint scripts.
COPY fonts/ /usr/share/fonts/truetype/
COPY --exclude=ds-adminpanel.conf --exclude=ds.conf.enterprise config/supervisor/ /etc/supervisor/conf.d/
COPY run-document-server.sh /app/ds/run-document-server.sh

# Install the document server package, drop its build-time JWT secret, verify msttcorefonts.
RUN --mount=type=bind,from=package,source=/package.deb,target=/tmp/package.deb \
    echo ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true | debconf-set-selections && \
    apt-get -y update && \
    apt-get -yq install --no-install-recommends /tmp/package.deb && \
    /var/www/$COMPANY_NAME/documentserver/npm/json -q -I -f /etc/$COMPANY_NAME/documentserver/local.json -e "this.services ||= {}; this.services.CoAuthoring ||= {}; this.services.CoAuthoring.secret ||= {}; ['inbox', 'outbox', 'session'].forEach(name => { this.services.CoAuthoring.secret[name] ||= {}; this.services.CoAuthoring.secret[name].string = ''; })" && \
    { [ ! -f /etc/$COMPANY_NAME/documentserver-example/local.json ] || /var/www/$COMPANY_NAME/documentserver/npm/json -q -I -f /etc/$COMPANY_NAME/documentserver-example/local.json -e "this.server ||= {}; this.server.token ||= {}; this.server.token.secret = ''"; } && \
    rm -f /etc/nginx/sites-enabled/default && \
    sed -i "s/COMPANY_NAME/${COMPANY_NAME}/g" /etc/supervisor/conf.d/*.conf && \
    [ "$(find /usr/share/fonts/truetype/msttcorefonts -maxdepth 1 -type f -iname '*.ttf' | wc -l)" -ge 30 ] || \
        { echo 'msttcorefonts failed to download'; exit 1; } && \
    rm -rf /var/www/$COMPANY_NAME/documentserver /var/www/$COMPANY_NAME/documentserver-example /var/log/$COMPANY_NAME /var/lib/apt/lists/*

# The rest goes last: it holds the owners and modes of the directories that the other layers share.
COPY --link --from=package /layers/fonts/ /
COPY --link --from=package /layers/dictionaries/ /
COPY --link --from=package /layers/help/ /
COPY --link --from=package /layers/rest/ /

EXPOSE 80 443
VOLUME /var/log/$COMPANY_NAME /var/lib/$COMPANY_NAME /var/www/$COMPANY_NAME/Data /usr/share/fonts/truetype/custom /etc/letsencrypt

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=5 \
    CMD if [ "$ONLYOFFICE_DATA_CONTAINER" != "true" ]; then [ "$(curl -fs http://127.0.0.1/healthcheck)" = "true" ]; else curl -fso /dev/null http://127.0.0.1/; fi

ENTRYPOINT ["/app/ds/run-document-server.sh"]
