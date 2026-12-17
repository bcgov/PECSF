#
# Build Composer Base Image
#
FROM composer as composer


ENV COMPOSER_MEMORY_LIMIT=-1
ENV COMPOSER_PROCESS_TIMEOUT=2000

WORKDIR /app
COPY . /app

RUN composer install --no-dev --no-scripts --ignore-platform-reqs

RUN chgrp -R 0 /app && \
    chmod -R g=u /app


#
# Build Server Deployment Image
#
# Floats to the latest 8.3.x patch release. It only updates when the image is rebuilt with
# a fresh base layer (docker build --pull), so the check below fails the build if the base is stale.
# Minimum PHP is 8.3.38 (2026-12-17 release: mod_php CVE-2026-150630 / CVE-2026-151113).
# See docs/security/php-cve-tracking.md.
FROM php:8.3-apache

ARG MIN_PHP_VERSION=8.3.38
RUN php -r 'exit(version_compare(PHP_VERSION, getenv("MIN_PHP_VERSION"), ">=") ? 0 : 1);' \
    || { echo "PHP $(php -r 'echo PHP_VERSION;') is older than required ${MIN_PHP_VERSION}. Rebuild with --pull --no-cache." >&2; exit 1; }

WORKDIR /

# Local proxy config (remove for server deployment)
# ENV http_proxy=http://198.161.14.25:8080

RUN apt-get update -y && apt -y upgrade && apt-get install -y \
    openssl \
    ssh-client \
    zip \
    unzip \
    vim \
	sudo \
	wget


RUN ln -sf /proc/self/fd/1 /var/log/apache2/access.log && \
    ln -sf /proc/self/fd/1 /var/log/apache2/error.log && \
	apt-get update -y && \
	apt-get upgrade -y --fix-missing && \
	apt-get dist-upgrade -y && \
	dpkg --configure -a && \
	apt-get -f install && \
	apt-get install -y zlib1g-dev libicu-dev g++ && \
	apt-get install rsync grsync && \
	apt-get install tar && \
	set -eux; \
	\
	if command -v a2enmod; then \
		a2enmod rewrite; \
	fi; \
	\
	savedAptMark="$(apt-mark showmanual)"; \
	\
	docker-php-ext-install -j "$(nproc)" \
	; \
	\
# reset apt-mark's "manual" list so that "purge --auto-remove" will remove all build dependencies
	apt-mark auto '.*' > /dev/null; \
	apt-mark manual $savedAptMark; \
	ldd "$(php -r 'echo ini_get("extension_dir");')"/*.so \
		| awk '/=>/ { print $3 }' \
		| sort -u \
		| xargs -r dpkg-query -S \
		| cut -d: -f1 \
		| sort -u \
		| xargs -rt apt-mark manual; \
	\
	apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false;

# RUN echo "deb https://packages.sury.org/php/ bullseye main" | tee /etc/apt/sources.list.d/php.list
RUN docker-php-ext-install pdo pdo_mysql opcache

RUN apt-get install -y \
        libzip-dev \
        zip \
    && docker-php-ext-install zip

# RUN apt-get install -y apt-transport-https lsb-release ca-certificates 
# RUN wget -4 -O /etc/apt/trusted.gpg.d/php.gpg https://packages.sury.org/php/apt.gpg 
COPY --chown=www-data:www-data server_files/apt.gpg /etc/apt/trusted.gpg.d/php.gpg

RUN apt-get update && apt-get install -y \
        libfreetype6-dev \
        libjpeg62-turbo-dev \
        libpng-dev \
    && docker-php-ext-configure gd --with-freetype --with-jpeg \
    && docker-php-ext-install -j$(nproc) gd

# Override PHP's bundled tz database for BC's permanent UTC-7 change
RUN apt-get update && apt-get install -y $PHPIZE_DEPS \
    && pecl install timezonedb-2026.5 \
    && docker-php-ext-enable timezonedb \
    && apt-get purge -y --auto-remove $PHPIZE_DEPS \
    && rm -rf /var/lib/apt/lists/* /tmp/pear

# Trust SwissSign RSA TLS Root CA 2022 - 1, the root behind the ODS API's
# (analytics-api.psa.gov.bc.ca) certificate. Debian 13's ca-certificates
# (20250419+deb13u1) lacks it, so PHP curl fails with cURL error 60.
# SHA-256 19:31:44:F4:31:E0:FD:DB:74:07:17:D4:DE:92:6A:57:11:33:88:4B:43:60:D3:0E:27:29:13:CB:E6:60:CE:41
# Remove once the base image's ca-certificates includes this root.
COPY server_files/certs/swisssign-rsa-tls-root-ca-2022-1.crt /usr/local/share/ca-certificates/
RUN update-ca-certificates

COPY --chown=www-data:www-data --from=composer /app /var/www/html


# Copy Server Config files (Apache / PHP)
COPY --chown=www-data:www-data server_files/apache2.conf /etc/apache2/apache2.conf
COPY --chown=www-data:www-data server_files/ports.conf /etc/apache2/ports.conf
COPY --chown=www-data:www-data server_files/.htaccess /var/www/html/public/.htaccess
COPY --chown=www-data:www-data server_files/php.ini /usr/local/etc/php/php.ini
COPY --chown=www-data:www-data server_files/opcache.ini /usr/local/etc/php/conf.d/opcache.ini
COPY --chown=www-data:www-data server_files/mods-enabled/expires.load /etc/apache2/mods-enabled/expires.load
COPY --chown=www-data:www-data server_files/mods-enabled/headers.load /etc/apache2/mods-enabled/headers.load
COPY --chown=www-data:www-data server_files/mods-enabled/rewrite.load /etc/apache2/mods-enabled/rewrite.load
COPY --chown=www-data:www-data server_files/start.sh /usr/local/bin/start
COPY --chown=www-data:www-data server_files/laravel-schedule.sh /usr/local/bin/laravel-schedule.sh

RUN chmod +x /usr/local/bin/start
RUN chmod +x /usr/local/bin/laravel-schedule.sh
RUN chmod +x /var/www/html/entrypoint.sh

# Create cache and session storage structure
# chgrp 0 + chmod g=u is the OpenShift pattern: the pod runs as a random UID
# in group 0 (root group), so group-write access lets it write regardless of UID.
RUN mkdir -p /var/www/html/storage/app \
             /var/www/html/storage/framework \
             /var/www/html/storage/logs \
             /var/www/html/bootstrap/cache && \
    chown -R www-data:root /var/www/html/storage /var/www/html/bootstrap/cache && \
    chmod -R 775 /var/www/html/storage /var/www/html/bootstrap/cache

RUN chmod -R 755 /var/log/apache2
RUN chown -R www-data:www-data /var/log/apache2

RUN chmod 4111 /usr/bin/sudo
COPY ./php-memory-limits.ini /usr/local/etc/php/conf.d/php-memory-limits.ini



EXPOSE 8000



# Add a command to base-image entrypont script
#CMD /usr/local/bin/apache2-foreground
CMD ["/var/www/html/entrypoint.sh"]
