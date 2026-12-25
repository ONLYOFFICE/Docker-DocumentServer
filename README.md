* [Overview](#overview)
* [Functionality](#functionality)
* [Recommended System Requirements](#recommended-system-requirements)
* [Running Docker Image](#running-docker-image)
* [Updating Docker Container](#updating-docker-container)
* [Stopping Docker Container](#stopping-docker-container)
* [Configuring Docker Image](#configuring-docker-image)
    - [Storing Data](#storing-data)
    - [Running ONLYOFFICE Document Server on Different Port](#running-onlyoffice-document-server-on-different-port)
    - [Running ONLYOFFICE Document Server using HTTPS](#running-onlyoffice-document-server-using-https)
        + [Using the automatically generated Let's Encrypt SSL Certificates](#using-the-automatically-generated-lets-encrypt-ssl-certificates)
        + [Generation of Self Signed Certificates](#generation-of-self-signed-certificates)
        + [Strengthening the Server Security](#strengthening-the-server-security)
        + [Installation of the SSL Certificates](#installation-of-the-ssl-certificates)
        + [Available Configuration Parameters](#available-configuration-parameters)
* [Installing ONLYOFFICE Document Server using Docker Compose](#installing-onlyoffice-document-server-using-docker-compose)
* [Installing ONLYOFFICE Document Server as a part of ONLYOFFICE Workspace](#installing-onlyoffice-document-server-as-a-part-of-onlyoffice-workspace)
* [ONLYOFFICE Document Server ipv6 setup](#onlyoffice-document-server-ipv6-setup)
* [Issues](#issues)
    - [Docker Issues](#docker-issues)
    - [Document Server usage Issues](#document-server-usage-issues)
* [Project Information](#project-information)
* [User Feedback and Support](#user-feedback-and-support)

## Overview

ONLYOFFICE Docs (Document Server) is an open-source office suite that comprises all the tools you need to work with documents, spreadsheets, presentations, PDFs, and PDF forms. The suite supports office files of all popular formats (DOCX, ODT, XLSX, ODS, CSV, PPTX, ODP, etc.) and enables collaborative editing in real time.

Starting from version 6.0, Document Server is distributed as ONLYOFFICE Docs. It has [three editions](https://github.com/ONLYOFFICE/DocumentServer#onlyoffice-docs-editions). With this image, you will install the free Community version. 

ONLYOFFICE Docs can be used as a part of [ONLYOFFICE DocSpace](https://www.onlyoffice.com/docspace.aspx) and ONLYOFFICE Workspace, or with [third-party sync&share solutions](https://www.onlyoffice.com/all-connectors.aspx) (e.g. Odoo, Moodle, Nextcloud, ownCloud, Seafile, etc.) to enable collaborative editing within their interface.

***Important*** Since version 10.1 the image needs Docker Engine 23.0 or later. Check your version with `docker version --format '{{.Server.Version}}'` before you install or update; on an older one the pull fails, see [Docker Issues](#docker-issues). Other runtimes need support for zstd layers too, for example containerd 1.5 or later.

## Functionality ##

Take advantage of the powerful editors included in ONLYOFFICE Docs:

* [ONLYOFFICE Document Editor](https://www.onlyoffice.com/document-editor.aspx)
* [ONLYOFFICE Spreadsheet Editor](https://www.onlyoffice.com/spreadsheet-editor.aspx)
* [ONLYOFFICE Presentation Editor](https://www.onlyoffice.com/presentation-editor.aspx)
* [ONLYOFFICE Form Creator](https://www.onlyoffice.com/form-creator.aspx)
* [ONLYOFFICE PDF Editor](https://www.onlyoffice.com/pdf-editor.aspx)
* [ONLYOFFICE Diagram Viewer](https://www.onlyoffice.com/diagram-viewer.aspx) 

The editors empower you to create, edit, save, and export text docs, sheets, presentations, PDFs, create and fill out PDF forms, open diagrams, all while offering additional advanced features such as:

* Collaborative editing (review & track changes, comments, chat)
* [AI-powered assistants](https://www.onlyoffice.com/ai-assistants.aspx) 
* Spell-checking 
* Scalable UI options (including dark mode)
* [Security tools & services](https://www.onlyoffice.com/security.aspx)

ONLYOFFICE Docs offer support for plugins allowing you to add specific features to the editors that are not directly related to the OOXML format. For more details, see [our API](https://api.onlyoffice.com/docs/plugin-and-macros/get-started/overview/) or visit the [plugins repo](https://github.com/ONLYOFFICE/onlyoffice.github.io). Would like to explore the existing plugins? Open the [Marketplace](https://www.onlyoffice.com/app-directory).

## Recommended System Requirements

* **RAM**: 4 GB or more
* **CPU**: dual-core 2 GHz or higher
* **Swap**: at least 2 GB
* **HDD**: at least 5 GB of free space for the image, plus the space for your documents. An update needs room for both images
* **Distribution**: 64-bit Red Hat, CentOS or other compatible distribution with kernel version 3.8 or later, 64-bit Debian, Ubuntu or other compatible distribution with kernel version 3.8 or later
* **Docker**: version 23.0 or later

## Running Docker Image

    sudo docker run -i -t -d -p 80:80 --stop-timeout 60 onlyoffice/documentserver

Use this command if you wish to install ONLYOFFICE Document Server separately. To install ONLYOFFICE Document Server integrated with Community and Mail Servers, refer to the corresponding instructions below.

## Updating Docker Container

1. Pull the new image first: if the pull fails, the old container keeps running. For the Enterprise and Developer Editions the image is `onlyoffice/documentserver-ee` or `onlyoffice/documentserver-de`.

        sudo docker pull onlyoffice/documentserver

2. Up to version 10.0.4 the generated JWT secret and `/etc/letsencrypt` are not on a volume. If you use them, print the secret and copy the certificates now, and add `-e JWT_SECRET=<SECRET>` and `-v "$PWD/letsencrypt:/etc/letsencrypt"` to the options of the new container.

        sudo docker exec <CONTAINER> documentserver-jwt-status.sh
        sudo docker cp <CONTAINER>:/etc/letsencrypt ./letsencrypt

3. Save the open documents. First check that the server is healthy, and go on only if this prints `true`:

        sudo docker exec <CONTAINER> curl -s --noproxy 127.0.0.1 --max-time 30 http://127.0.0.1:8000/healthcheck

   Then disconnect the editors and wait for the saves. This may take a long time and must print `true` too:

        sudo docker exec <CONTAINER> curl -s --noproxy 127.0.0.1 --max-time 2100 -X PUT http://127.0.0.1:8000/internal/cluster/inactive

   Since version 10.0.0 also check the report of the documents that were not saved earlier: it must contain `"clean":true`.

        sudo docker exec <CONTAINER> curl -s --noproxy 127.0.0.1 http://127.0.0.1:8000/internal/cluster/inactive

   If one of the checks fails, some documents may be not saved: find the reason in the logs and repeat the step.

   Then stop the old container.

        sudo docker stop -t 60 <CONTAINER>

4. Start the new container under another name, with the same `docker run` options as the old one and `--volumes-from <CONTAINER>`: it takes over all volumes of the old container, also those that you did not mount yourself. When it works, remove the old one with `sudo docker rm <CONTAINER>`.

With Docker Compose first select the file of the Enterprise or Developer Edition, for example `export COMPOSE_FILE=docker-compose.enterprise.yml`: without it the commands start the Community Edition. To update from version 10.0.4 or earlier, follow "Upgrading from the previous Compose files" in [Installing ONLYOFFICE Document Server using Docker Compose](#installing-onlyoffice-document-server-using-docker-compose). Later versions keep the data in named volumes. Run `docker compose pull`, save the open documents as in step 3 with `onlyoffice-documentserver` as the container name, then recreate the container:

    docker compose stop && docker compose up -d

## Stopping Docker Container

When the container gets a stop signal (`docker stop`, `docker compose down`, an update that recreates the container), it disconnects the editors and saves the documents that are open for editing, then exits. This takes at least 30 seconds plus the time to save each open document. Docker waits only 10 seconds by default and then kills the container: the documents that are not saved by then do not get the edits.

Give the container a longer stop timeout:

* `--stop-timeout 60` in `docker run`, or `docker stop -t 60 <CONTAINER>`;
* `stop_grace_period: 60s` in Docker Compose (the compose files of this repository set it).

With many documents open, 60 seconds may not be enough. Save them before you stop such a container, as in step 3 of [Updating Docker Container](#updating-docker-container).

## Configuring Docker Image

### Storing Data

All the data are stored in the specially-designated directories, **data volumes**, at the following location:
* **/var/log/onlyoffice** for ONLYOFFICE Document Server logs
* **/var/www/onlyoffice/Data** for certificates
* **/var/lib/onlyoffice** for file cache
* **/var/lib/postgresql** for database
* **/var/lib/rabbitmq** for message broker
* **/var/lib/redis** for cache

The `/var/www/onlyoffice/Data` volume also keeps the generated JWT and secure link secrets and the release marker that tells an upgrade from a first start; do not lose it, or mount it as a named volume or a directory.

To get access to your data from outside the container, you need to mount the volumes. It can be done by specifying the '-v' option in the docker run command.

**Community Edition:**

```bash
    sudo docker run -i -t -d -p 80:80 --stop-timeout 60 \
        -v /app/onlyoffice/DocumentServer/logs:/var/log/onlyoffice  \
        -v /app/onlyoffice/DocumentServer/data:/var/www/onlyoffice/Data  \
        -v /app/onlyoffice/DocumentServer/lib:/var/lib/onlyoffice \
        onlyoffice/documentserver
```

**Enterprise/Developer Edition** — PostgreSQL, RabbitMQ and Redis are bundled in the image:

```bash
    sudo docker run -i -t -d -p 80:80 --stop-timeout 60 \
        -v /app/onlyoffice/DocumentServer/logs:/var/log/onlyoffice \
        -v /app/onlyoffice/DocumentServer/data:/var/www/onlyoffice/Data \
        -v /app/onlyoffice/DocumentServer/lib:/var/lib/onlyoffice \
        -v /app/onlyoffice/DocumentServer/db:/var/lib/postgresql \
        -v /app/onlyoffice/DocumentServer/rabbitmq:/var/lib/rabbitmq \
        -v /app/onlyoffice/DocumentServer/redis:/var/lib/redis \
        onlyoffice/documentserver-ee  # or onlyoffice/documentserver-de for Developer Edition
```

Normally, you do not need to store container data because the container's operation does not depend on its state. Saving data will be useful:
* For easy access to container data, such as logs
* To remove the limit on the size of the data inside the container
* When using services launched outside the container such as PostgreSQL, Redis, RabbitMQ

### Verifying the Document Server package

The image build checks the downloaded `.deb` package against the SHA256 listed in the signed ONLYOFFICE apt repository and stops when the checksum differs. A package version that is not listed there yet, and a custom `--build-arg PACKAGE_BASEURL=<url>`, build with a warning instead. Pass `--build-arg PACKAGE_SHA256=<sha256>` to verify such a package; a wrong value always stops the build. For a multi-platform build do not set `PACKAGE_SHA256`, because the SHA256 differs per architecture. A build argument is recorded in the image metadata, so pass a non-public base URL as a build secret instead: `PACKAGE_BASEURL=<url> docker build --secret id=package_baseurl,env=PACKAGE_BASEURL .` (`docker buildx bake` reads it from the `PACKAGE_BASEURL` environment variable).

### Running ONLYOFFICE Document Server on Different Port

To change the port, use the -p command. E.g.: to make your portal accessible via port 8080 execute the following command:

    sudo docker run -i -t -d -p 8080:80 --stop-timeout 60 onlyoffice/documentserver

### Running ONLYOFFICE Document Server using HTTPS

        sudo docker run -i -t -d -p 443:443 --stop-timeout 60 \
        -v /app/onlyoffice/DocumentServer/data:/var/www/onlyoffice/Data  onlyoffice/documentserver

Access to the ONLYOFFICE application can be secured using SSL so as to prevent unauthorized access. While a CA certified SSL certificate allows for verification of trust via the CA, a self-signed certificate can also provide an equal level of trust verification as long as each client takes some additional steps to verify the identity of your website. Below the instructions on achieving this are provided.

To secure the application via SSL basically two things are needed:

- **Private key (.key)**
- **SSL certificate (.crt)**

So you need to create and install the following files:

        /app/onlyoffice/DocumentServer/data/certs/tls.key
        /app/onlyoffice/DocumentServer/data/certs/tls.crt

When using CA certified certificates (e.g. [Let's Encrypt](https://letsencrypt.org)), these files are provided to you by the CA. If you are using self-signed certificates you need to generate these files [yourself](#generation-of-self-signed-certificates).

#### Using the automatically generated Let's Encrypt SSL Certificates

        sudo docker run -i -t -d -p 80:80 -p 443:443 --stop-timeout 60 \
        -v /app/onlyoffice/DocumentServer/letsencrypt:/etc/letsencrypt \
        -e LETS_ENCRYPT_DOMAIN=your_domain -e LETS_ENCRYPT_MAIL=your_mail  onlyoffice/documentserver

If you want to get and extend Let's Encrypt SSL Certificates automatically just set LETS_ENCRYPT_DOMAIN and LETS_ENCRYPT_MAIL variables.

Keep `/etc/letsencrypt` on a volume as shown above: it holds the issued certificate and the Certbot account, so a recreated container reuses them instead of requesting a new certificate and hitting the Let's Encrypt rate limits.

#### Generation of Self Signed Certificates

Generation of self-signed SSL certificates involves a simple 3 step procedure.

**STEP 1**: Create the server private key

```bash
openssl genrsa -out tls.key 2048
```

**STEP 2**: Create the certificate signing request (CSR)

```bash
openssl req -new -key tls.key -out tls.csr
```

**STEP 3**: Sign the certificate using the private key and CSR

```bash
openssl x509 -req -days 365 -in tls.csr -signkey tls.key -out tls.crt
```

You have now generated an SSL certificate that's valid for 365 days.

#### Strengthening the server security

This section provides you with instructions to [strengthen your server security](https://raymii.org/s/tutorials/Strong_SSL_Security_On_nginx.html).
To achieve this you need to generate stronger DHE parameters.

```bash
openssl dhparam -out dhparam.pem 2048
```

#### Installation of the SSL Certificates

Out of the four files generated above, you need to install the `tls.key`, `tls.crt` and `dhparam.pem` files at the ONLYOFFICE server. The CSR file is not needed, but do make sure you safely backup the file (in case you ever need it again).

The default path that the ONLYOFFICE application is configured to look for the SSL certificates is at `/var/www/onlyoffice/Data/certs`, this can however be changed using the `SSL_KEY_PATH`, `SSL_CERTIFICATE_PATH` and `SSL_DHPARAM_PATH` configuration options.

The `/var/www/onlyoffice/Data/` path is the path of the data store, which means that you have to create a folder named certs inside `/app/onlyoffice/DocumentServer/data/` and copy the files into it and as a measure of security you will update the permission on the `tls.key` file to only be readable by the owner.

```bash
mkdir -p /app/onlyoffice/DocumentServer/data/certs
cp tls.key /app/onlyoffice/DocumentServer/data/certs/
cp tls.crt /app/onlyoffice/DocumentServer/data/certs/
cp dhparam.pem /app/onlyoffice/DocumentServer/data/certs/
chmod 400 /app/onlyoffice/DocumentServer/data/certs/tls.key
```

You are now just one step away from having our application secured.

#### Available Configuration Parameters

*Please refer the docker run command options for the `--env-file` flag where you can specify all required environment variables in a single file. This will save you from writing a potentially long docker run command.*

Below is the complete list of parameters that can be set using environment variables.

- **ONLYOFFICE_HTTPS_HSTS_ENABLED**: Advanced configuration option for turning off the HSTS configuration. Applicable only when SSL is in use. Defaults to `true`.
- **ONLYOFFICE_HTTPS_HSTS_MAXAGE**: Advanced configuration option for setting the HSTS max-age in the ONLYOFFICE nginx vHost configuration. Applicable only when SSL is in use. Defaults to `31536000`.
- **SSL_CERTIFICATE_PATH**: The path to the SSL certificate to use. Defaults to `/var/www/onlyoffice/Data/certs/tls.crt`.
- **SSL_KEY_PATH**: The path to the SSL certificate's private key. Defaults to `/var/www/onlyoffice/Data/certs/tls.key`.
- **SSL_DHPARAM_PATH**: The path to the Diffie-Hellman parameter. Defaults to `/var/www/onlyoffice/Data/certs/dhparam.pem`.
- **SSL_VERIFY_CLIENT**: Controls client certificate verification using the `CA_CERTIFICATES_PATH` file. Accepts `on`, `off`, `optional`, or `optional_no_ca`. Defaults to `off`.
- **NODE_EXTRA_CA_CERTS**: The [NODE_EXTRA_CA_CERTS](https://nodejs.org/api/cli.html#node_extra_ca_certsfile "Node.js documentation") to extend CAs with the extra certificates for Node.js. Defaults to `/var/www/onlyoffice/Data/certs/extra-ca-certs.pem`.
- **NGINX_WORKER_PROCESSES**: Defines the number of nginx worker processes.
- **NGINX_WORKER_CONNECTIONS**: Sets the maximum number of simultaneous connections that can be opened by a nginx worker process. Defaults to the soft limit from `ulimit -n`.
- **NGINX_ACCESS_LOG**: Defines whether filtered JSON access logging is enabled. Defaults to `true`.
- **SECURE_LINK_SECRET**: Defines secret for the nginx config directive [secure_link_md5](https://nginx.org/en/docs/http/ngx_http_secure_link_module.html#secure_link_md5). Defaults to a random string that is generated once and kept in `/var/www/onlyoffice/Data/.private`, so it survives restarts when the `Data` volume is kept.
- **JWT_ENABLED**: Specifies the enabling the JSON Web Token validation by the ONLYOFFICE Document Server. Accepts `true`/`false` (or `1`/`0`, `yes`/`no`, `on`/`off`, in any case); any other value stops the container. Defaults to `true`.
- **JWT_SECRET**: Defines the secret key to validate the JSON Web Token in the request to the ONLYOFFICE Document Server. Defaults to a random value that is generated once and kept in `/var/www/onlyoffice/Data/.private`, so it survives restarts when the `Data` volume is kept. Set it explicitly when the integration is configured by hand.
- **JWT_HEADER**: Defines the http header that will be used to send the JSON Web Token. Defaults to `Authorization`.
- **JWT_IN_BODY**: Specifies the enabling the token validation in the request body to the ONLYOFFICE Document Server. Defaults to `false`.
- **WOPI_ENABLED**: Specifies the enabling the wopi handlers. Defaults to `false`.
- **IP_FILTER_RULES**: Configures ordered rules that allow or deny hosts and IP addresses, using semicolon-separated `allow <address>`/`deny <address>` values. Replaces existing rules when set and preserves them when unset. WOPI requires a matching `allow` rule for each host, e.g. `allow wopi.example.com`. CIDR is not supported.
- **ALLOW_META_IP_ADDRESS**: Defines if it is allowed to connect meta IP address or not. Defaults to `false`.
- **ALLOW_PRIVATE_IP_ADDRESS**: Defines if it is allowed to connect private IP address or not. Defaults to `false`.
- **USE_UNAUTHORIZED_STORAGE**: Set to `true` if using self-signed certificates for your storage server e.g. Nextcloud. Defaults to `false`
- **GENERATE_FONTS**: When 'true' regenerates fonts list and the fonts thumbnails etc. at each start. Defaults to `true`
- **WELCOME_PAGE_ENABLED**: Specifies whether the Welcome page is enabled. Defaults to `true`.
- **EXAMPLE_ENABLED**: Enables example service autostart. Defaults to `false`.
- **METRICS_ENABLED**: Specifies the enabling StatsD for ONLYOFFICE Document Server. Defaults to `false`.
- **METRICS_HOST**: Defines StatsD listening host. Defaults to `localhost`.
- **METRICS_PORT**: Defines StatsD listening port. Defaults to `8125`.
- **METRICS_PREFIX**: Defines StatsD metrics prefix for backend services. Defaults to `ds.`.
- **LETS_ENCRYPT_DOMAIN**: Defines the domain for Let's Encrypt certificate.
- **LETS_ENCRYPT_MAIL**: Defines the domain administrator mail address for Let's Encrypt certificate.
- **PLUGINS_ENABLED**: Defines whether to enable default plugins. Defaults to `true`.
- **WAIT_TIMEOUT**: The number of seconds to wait for each dependency (database, message broker, Redis) before the container stops the services it has started and exits with an error. `0` waits forever. Defaults to `600`.
- **DS_DB_UPGRADE**: Enterprise and Developer editions. The database tables (external or bundled PostgreSQL) are recreated (the schema is upgraded, unsaved document changes stored in them are lost) when the image is upgraded, which is detected by the release marker in `/var/www/onlyoffice/Data/.private`. If the `Data` volume is not kept, there is no marker and the tables are left untouched; set `DS_DB_UPGRADE=true` to recreate them on such a start. The variable has no effect while the marker exists, so a restart of the same container never drops tables. Defaults to `false`. For PostgreSQL, MySQL and MariaDB the schema script is idempotent; for MSSQL, Oracle and Dameng it is a plain `CREATE TABLE` whose errors on existing tables are ignored, so an existing schema is never altered without the upgrade. The MSSQL schema changed in 9.0 (decimal columns became integers, the primary key became `NONCLUSTERED`, tables use page data compression), so an MSSQL database created by an older version needs `DS_DB_UPGRADE=true` after the image upgrade. Without a marker a notice is printed when the tables already exist (PostgreSQL, MySQL, MariaDB, MSSQL and Oracle; Dameng is not checked).

#### Passing secrets through files

The `DB_PWD`, `JWT_SECRET`, `SECURE_LINK_SECRET`, `AMQP_URI` and `REDIS_SERVER_PASS` parameters can also be read from a file by setting the same name with the `_FILE` suffix, for example `JWT_SECRET_FILE=/run/secrets/jwt_secret`. The values are then not visible in `docker inspect` or in the image metadata; they still live in the process environment of the entrypoint and of its short-lived child processes. Trailing newlines are removed, and a value set directly in the environment takes precedence over the file.

#### Enterprise and Developer Edition Parameters

The following dependency parameters are supported only in Enterprise and Developer editions.

- **ADMINPANEL_ENABLED**: Enables admin panel service autostart. Defaults to `true`.
- **DB_TYPE**: The database type. Supported values are `postgres`, `mariadb`, `mysql`, `dameng`, `mssql` or `oracle`. Defaults to `postgres`. An Oracle database needs one of the character sets that the bundled Instant Client Light supports: AL32UTF8, UTF8, AL16UTF16, US7ASCII, WE8DEC, WE8ISO8859P1 or WE8MSWIN1252.
- **DB_HOST**: The IP address or the name of the host where the database server is running.
- **DB_PORT**: The database server port number.
- **DB_NAME**: The name of a database to use. Should be existing on container startup.
- **DB_USER**: The new user name with superuser permissions for the database account.
- **DB_PWD**: The password set for the database account.
- **DB_SCHEMA**: Database schema name (optional).
  - **PostgreSQL** — schema for [search_path](https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-PATH), default `public`.
  - **MSSQL** — schema to set as [DEFAULT_SCHEMA](https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-user-transact-sql?view=sql-server-ver17#default_schema---schema_name--null-), default `dbo`.
- **DB_TLS_MODE**: TLS mode for supported database connections, one of `disable`, `require`, `verify-ca` or `verify-full`. Defaults to `disable`.
- **REDIS_TLS_MODE**: TLS mode for Redis connections, one of `disable`, `require` or `verify-full`. Defaults to `disable`.
- **AMQP_TLS_MODE**: TLS mode for AMQP connections, one of `disable`, `require` or `verify-full`. Defaults to `disable`.
- **TLS_CA_CERT**: Path to the TLS CA certificate file.
- **TLS_CERT**: Path to the TLS client certificate file.
- **TLS_KEY**: Path to the TLS client private key file.
- **AMQP_URI**: The [AMQP URI](https://www.rabbitmq.com/uri-spec.html "RabbitMQ URI Specification") to connect to message broker server.
- **AMQP_TYPE**: The message broker type. Supported values are `rabbitmq` or `activemq`. Defaults to `rabbitmq`.
- **RABBIT_CONNECTIONS**: Sets the maximum number of simultaneous connections that can be opened to the RabbitMQ message broker. Defaults to the soft limit from `ulimit -n`.
- **REDIS_SERVER_HOST**: The IP address or the name of the host where the Redis server is running.
- **REDIS_SERVER_PORT**: The Redis server port number.
- **REDIS_SERVER_USER**: The Redis server username. The username is not set by default.
- **REDIS_SERVER_PASS**: The Redis server password. The password is not set by default.
- **REDIS_SERVER_DB**: The Redis database index number to select. Defaults to `0`.

## Installing ONLYOFFICE Document Server using Docker Compose

You can also install ONLYOFFICE Document Server using [docker-compose](https://docs.docker.com/compose/install "docker-compose"). 

First you need to clone this [GitHub repository](https://github.com/ONLYOFFICE/Docker-DocumentServer/):

```bash
git clone https://github.com/ONLYOFFICE/Docker-DocumentServer
```

After that switch to the repository folder:

```bash
cd Docker-DocumentServer
```

After that, assuming you have docker-compose installed, execute the following command:

**Community Edition**:

```bash
docker-compose up -d
```

**Enterprise Edition**:

```bash
docker compose -f docker-compose.enterprise.yml up -d
```

**Developer Edition**:

```bash
docker compose -f docker-compose.developer.yml up -d
```

The Enterprise and Developer Compose files have no default passwords: set `DB_PWD`, `RABBITMQ_PASSWORD` (URL-safe, for example `openssl rand -hex 16`) and `REDIS_SERVER_PASS` in the shell or in an `.env` file next to the Compose file, also for `docker compose down`. An existing `postgresql_data` volume keeps the password it was created with, so set `DB_PWD=onlyoffice` (the previous default) or your earlier value for it.

**Switching the edition.** Before you switch, save the open documents as in step 3 of [Updating Docker Container](#updating-docker-container). All three Compose files use the same named volumes (`onlyoffice_data`, `onlyoffice_logs`, `onlyoffice_cache`, `onlyoffice_example_files` and `onlyoffice_letsencrypt`, prefixed with the Compose project name), so running another edition file from the same directory (for example `docker-compose.enterprise.yml` after `docker-compose.yml`) keeps the certificates (including the Let's Encrypt ones), the JWT and secure link secrets and the documents cache. The bundled PostgreSQL of the Enterprise and Developer editions keeps its data in `postgresql_data`; its password is taken from `DB_PWD` and is applied only when this volume is created. A different edition has a different `docservice` build, so the next start is handled as an upgrade (see `DS_DB_UPGRADE` for a start without the `Data` volume). To run two editions side by side, use another directory or project name and also change the `container_name` values and the published ports in one of the Compose files, as all three use the same ones.

**Upgrading from the previous Compose files.** The Compose files now use named volumes (`onlyoffice_*`, prefixed with the Compose project name) instead of anonymous ones, and the old anonymous volumes are not reused. To keep the data, get the new Compose files (`git pull`) and copy the old volumes into the new ones before recreating the container. For the Enterprise and Developer Editions set `COMPOSE_FILE` first, see [Updating Docker Container](#updating-docker-container).

Up to version 10.0.4 the generated JWT secret is not on a volume. If you use it, print it and set it as `JWT_SECRET` in the Compose file:

```bash
docker exec onlyoffice-documentserver documentserver-jwt-status.sh
```

Run `docker compose pull` and save the open documents as in step 3 of [Updating Docker Container](#updating-docker-container). Then stop the container, so that nothing changes during the copy, find the old volumes and copy them:

```bash
docker stop -t 60 onlyoffice-documentserver
docker inspect onlyoffice-documentserver --format '{{range .Mounts}}{{.Name}} {{.Destination}}{{println}}{{end}}'
docker volume create <project>_onlyoffice_data
docker run --rm -v <old_volume_name>:/from -v <project>_onlyoffice_data:/to alpine cp -a /from/. /to/
```

If `/etc/letsencrypt` is not among the volumes, copy the certificates from the container:

```bash
docker cp onlyoffice-documentserver:/etc/letsencrypt ./letsencrypt
docker volume create <project>_onlyoffice_letsencrypt
docker run --rm -v "$PWD/letsencrypt:/from" -v <project>_onlyoffice_letsencrypt:/to alpine cp -a /from/. /to/
```

Repeat the copy of the volumes for each destination (`/var/www/onlyoffice/Data`, `/var/log/onlyoffice`, the document cache, the example files and the anonymous `/usr/share/fonts` volume, which holds your custom fonts) with the matching new volume (the fonts volume stays anonymous in the new files, so mount the copied fonts with `-v` or keep the old volume), then run `docker compose up -d` again. The release marker lives in the `Data` volume, so a lost or not migrated `Data` volume means that the next start is treated as a first start and the database tables are not recreated. If the database schema must be upgraded together with the image, set `DS_DB_UPGRADE=true` for that start. The same applies to the bundled local PostgreSQL of the Enterprise and Developer editions when its data volume (`/var/lib/postgresql`) is kept but the `Data` volume is not.

## Installing ONLYOFFICE Document Server as a part of ONLYOFFICE Workspace

ONLYOFFICE Document Server can be used as a part of ONLYOFFICE Workspace together with Community Server, Mail Server, and Control Panel.

For Workspace installation instructions, use the automatic installation script or Docker Compose files from the [ONLYOFFICE Workspace documentation](https://helpcenter.onlyoffice.com/workspace/installation/workspace-install-docker.aspx) and [Docker-CommunityServer repository](https://github.com/ONLYOFFICE/Docker-CommunityServer).

## ONLYOFFICE Document Server ipv6 setup

(Works and is supported only for Linux hosts)

Docker does not currently provide ipv6 addresses to containers by default. This function is experimental now.

To set up interaction via ipv6, you need to enable support for this feature in your Docker. For this you need:
- create the `/etc/docker/daemon.json` file with the following content:

```
{
"ipv6": true,
"fixed-cidr-v6": "2001:db8:abc1::/64"
}
```
- restart docker with the following command: `systemctl restart docker`

After that, all running containers receive an ipv6 address and have an inet6 interface.

You can check your default bridge network and see the field there
`EnableIPv6=true`. A new ipv6 subnet will also be added.

For more information, visit the official [Docker manual site](https://docs.docker.com/config/daemon/ipv6/)

## Issues

### Docker Issues

As a relatively new project Docker is being worked on and actively developed by its community. So it's recommended to use the latest version of Docker, because the issues that you encounter might have already been fixed with a newer Docker release.

**The image is not pulled: `failed to register layer: ... archive/tar: invalid tar header`.** The image layers are compressed with zstd, which Docker Engine before 23.0 cannot unpack. Some distributions ship such a version, for example `docker.io` 20.10 in Debian 11 and 12. [Install the current version](https://docs.docker.com/engine/install/) from the Docker repository. Before that save the open documents and stop the container (step 3 of [Updating Docker Container](#updating-docker-container)), after it run `sudo docker start <CONTAINER>`. This keeps the containers and volumes with the storage driver `overlay2`. Docker 25 and later does not start with `aufs`, `devicemapper` or `overlay`: check yours with `docker info --format '{{.Driver}}'`.

**An image built on top of this one misses a MySQL tool, the JIT of PostgreSQL or the sources of the locales.** They are left out to keep the image small. Remove `/etc/dpkg/dpkg.cfg.d/slim-image` (Enterprise and Developer Editions), run `apt-get update` and reinstall the packages with `apt-get install -y --reinstall`: `mysql-client-8.0 mysql-client-core-8.0`, `postgresql-16 libllvm17t64` or `locales`.

The known Docker issue with ONLYOFFICE Document Server with rpm-based distributives is that sometimes the processes fail to start inside Docker container. Fedora and RHEL/CentOS users should try disabling SELinux with setenforce 0. If it fixes the issue then you can either stick with SELinux disabled which is not recommended by Red Hat, or switch to using Ubuntu.

### Document Server usage issues

Due to the operational characteristic, **Document Server** saves a document only after the document has been closed by all the users who edited it. To avoid data loss, you must forcefully disconnect the **Document Server** users when you need to stop **Document Server** in cases of the application update, server reboot etc. To do that, follow step 3 of [Updating Docker Container](#updating-docker-container). A plain stop of the container also saves the open documents if its stop timeout is long enough, see [Stopping Docker Container](#stopping-docker-container).

## Project Information

Official website: [www.onlyoffice.com](https://www.onlyoffice.com/?utm_source=github&utm_medium=cpc&utm_campaign=GitHubDockerDS)

Code repository: [github.com/ONLYOFFICE/DocumentServer](https://github.com/ONLYOFFICE/DocumentServer "https://github.com/ONLYOFFICE/DocumentServer")

Docker Image: [github.com/ONLYOFFICE/Docker-DocumentServer](https://github.com/ONLYOFFICE/Docker-DocumentServer "https://github.com/ONLYOFFICE/Docker-DocumentServer")

License: [GNU AGPL v3.0](https://docspace.onlyoffice.com/s/wjQ94v2GWfm65wH)

Free version vs commercial builds comparison: https://github.com/ONLYOFFICE/DocumentServer#onlyoffice-docs-editions

## User Feedback and Support

If you face any issues or have questions about this image, visit our official forum: [forum.onlyoffice.com][1].

You are also welcome to ask and answer ONLYOFFICE development questions on [Stack Overflow][2], as well as share your suggestions on [feedback.onlyoffice.com](https://feedback.onlyoffice.com/forums/966080-your-voice-matters).

Join [our Discord community](https://discord.gg/Hcgtf5n4uF) for connecting with fellow developers.

  [1]: https://forum.onlyoffice.com
  [2]: https://stackoverflow.com/questions/tagged/onlyoffice
