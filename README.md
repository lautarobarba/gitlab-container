# GitLab Container (Homelab)

Stack de [GitLab CE](https://about.gitlab.com/) (imagen Omnibus oficial) corriendo con Docker Compose, pensado para uso en homelab: repositorios git, CI/CD con runners y container registry propio.

Servicios:

- `gitlab`: GitLab CE (imagen `gitlab/gitlab-ce:19.5.5-ce.0`), contenedor `gitlab`. Incluye puma, sidekiq, gitaly, workhorse, nginx, redis y el container registry.

Servicios externos que usa (no se levantan en este stack):

- **PostgreSQL central** ([postgres-database-container](https://github.com/lautarobarba/postgres-database-container)): base `gitlabhq_production` (usuario `gitlab`) y base `registry` para los metadatos del container registry (usuario `registry`). Los dos usuarios son dueños de su base y no son superusuarios. El PostgreSQL embebido de la imagen está deshabilitado.
- **RustFS** ([rustfs-container](https://github.com/lautarobarba/rustfs-container)): bucket `gitlab-prod` con uploads, artifacts de CI, LFS, packages, imágenes del registry, etc.
- **Zitadel** ([zitadel-container](https://github.com/lautarobarba/zitadel-container)): login único (SSO) por OpenID Connect.
- **Servidor SMTP**: notificaciones por email.

Volúmenes/datos persistentes (bind mounts):

- `./config` → `/etc/gitlab`: `gitlab.rb` y **`gitlab-secrets.json`** (claves con las que se cifran datos de la base)
- `./data` → `/var/opt/gitlab`: repositorios git (gitaly), redis y archivos temporales
- `./logs` → `/var/log/gitlab`
- `./certs`: certificado del dominio del registry
- `./backups`: backups locales generados por `backup_local.sh`

> ⚠️ **`config/gitlab-secrets.json` es imprescindible**: sin él, las variables de CI, los secretos de 2FA, los tokens de runners y otros datos cifrados de la base no se pueden leer después de un restore. Se incluye en el backup de configuración.

## Requisitos

- Docker y Docker Compose Plugin (`docker compose`)
- PostgreSQL 17 o 18 alcanzable desde el contenedor (en este homelab, `postgres_db` publicado en el puerto `6001` del host)
- Un bucket S3 (RustFS) con su usuario y política
- Al menos 4 GB de RAM libres para GitLab

## Levantar el proyecto

1. Crear las bases de datos y sus usuarios en el PostgreSQL central (una sola vez). Las extensiones necesitan superusuario, por eso se crean como `postgres` antes del primer arranque:

   ```bash
   cd ../postgres-database-container
   PASS1=$(openssl rand -hex 24)   # va en PG_PASS
   PASS2=$(openssl rand -hex 24)   # va en REGISTRY_PG_PASS
   docker compose exec -T postgres_db psql -U postgres <<SQL
   CREATE ROLE gitlab LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '$PASS1';
   CREATE DATABASE gitlabhq_production OWNER gitlab ENCODING 'UTF8' TEMPLATE template0;
   REVOKE ALL ON DATABASE gitlabhq_production FROM PUBLIC;
   CREATE ROLE registry LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '$PASS2';
   CREATE DATABASE registry OWNER registry ENCODING 'UTF8' TEMPLATE template0;
   REVOKE ALL ON DATABASE registry FROM PUBLIC;
   \c gitlabhq_production
   CREATE EXTENSION IF NOT EXISTS pg_trgm;
   CREATE EXTENSION IF NOT EXISTS btree_gist;
   CREATE EXTENSION IF NOT EXISTS amcheck;
   SQL
   ```

2. Crear el bucket en RustFS:

   ```bash
   cd ../rustfs-container
   sudo ./nuevo_proyecto.sh gitlab prod
   sudo cat credenciales/gitlab-prod.env    # S3_ACCESS_KEY / S3_SECRET_KEY van al .env de GitLab
   ```

3. Copiar el archivo de variables de entorno de ejemplo y dejarlo legible solo por root:

   ```bash
   cp .env.example .env
   chmod 600 .env
   ```

4. Editar `.env` y completar todas las variables (base, S3, SMTP y SSO).

   > ⚠️ Sin comillas: los valores se interpolan dentro de la configuración Ruby (`GITLAB_OMNIBUS_CONFIG`). Las contraseñas no pueden tener comillas ni barras invertidas: usá valores hex (`openssl rand -hex 24`).

5. Generar el certificado del registry (ver [Certificado del registry](#certificado-del-registry)).

6. Levantar el stack. El primer arranque (o cualquier cambio de configuración) corre `gitlab-ctl reconfigure` y las migraciones: tarda varios minutos y mientras tanto la web responde 502.

   ```bash
   docker compose up -d
   docker compose logs -f gitlab     # esperar "Running handlers complete"
   docker compose exec gitlab gitlab-ctl status
   ```

   > ℹ️ El estado `healthy` de Docker puede aparecer antes de que termine el reconfigure. GitLab está listo cuando `gitlab-ctl status` muestra `puma`, `sidekiq`, `nginx`, `gitlab-workhorse` y `registry` en `run`.

7. La contraseña inicial de `root` (instalación nueva) está en `config/initial_root_password` durante 24 horas.

## Publicarlo con un dominio (SafeLine + Nginx Proxy Manager)

La cadena de este homelab es: Internet → Cloudflare → **SafeLine** (WAF, termina TLS) → **Nginx Proxy Manager** → GitLab.

- **Nginx Proxy Manager**: dos *Proxy Hosts* hacia `https://192.168.0.21:8001` (GitLab escucha HTTPS en el contenedor): `gitlab.desarrollosur.com.ar` y `registry.desarrollosur.com.ar`, con *Websockets Support* activado.
- **SafeLine**: los dos dominios con certificado Let's Encrypt y upstream de NPM `http://172.20.0.2:80`.

Git por SSH no está publicado: se usa git por HTTPS con un *Personal Access Token*.

## Certificado del registry

```bash
openssl req -newkey rsa:4096 -nodes -sha256 -addext "subjectAltName = DNS:*.desarrollosur.com.ar" \
  -keyout registry.desarrollosur.com.ar.key -x509 -days 3650 -out registry.desarrollosur.com.ar.crt
# Country Name: AR | State: TDF | Locality: Ushuaia | Organization: Desarrollo Sur | Common Name: *.desarrollosur.com.ar
mkdir -p certs
mv registry.desarrollosur.com.ar.* certs/
chmod 600 certs/*
```

## Archivos en RustFS (object storage)

Se usa la configuración *consolidada* de GitLab con **un solo bucket** (`S3_BUCKET`) y un prefijo por tipo de objeto: `artifacts/`, `uploads/`, `lfs/`, `packages/`, `external-diffs/`, `dependency-proxy/`, `terraform-state/`, `pages/`, `ci-secure-files/`, `ci-catalog-bundles/`, `duo-session-capsules/` y `registry/` (imágenes del container registry).

- `proxy_download = true` y el registry con `redirect disable`: RustFS es solo LAN, así que GitLab entrega los archivos y nadie de afuera necesita acceso al bucket.
- El registry usa el driver `s3_v2` con `rootdirectory = /registry`.
- Base de metadatos del registry en modo `prefer`: hoy el registry guarda los metadatos en el storage. Para pasar a la base (garbage collection online) hay que hacer el [import de metadatos](https://docs.gitlab.com/administration/packages/container_registry_metadata_database/#existing-registries) antes de poner `'enabled' => true`; si no, el registry se niega a arrancar (`registry filesystem metadata in use`).

Para mover a object storage datos que todavía estén en disco (por ejemplo después de un restore):

```bash
docker compose exec gitlab gitlab-rake gitlab:artifacts:migrate
docker compose exec gitlab gitlab-rake gitlab:lfs:migrate
docker compose exec gitlab gitlab-rake gitlab:uploads:migrate:all
docker compose exec gitlab gitlab-rake gitlab:packages:migrate
```

## Login único (SSO) con Zitadel

### 1. En Zitadel

1. Proyecto `Gitlab`: en `General`, activá **Only authorized users can authenticate** y creá el rol `user` en `Roles`.
2. `New Application`: tipo **Web**, autenticación **Code**.
   - Redirect URI: `https://gitlab.desarrollosur.com.ar/users/auth/openid_connect/callback`
   - Post Logout URI: `https://gitlab.desarrollosur.com.ar`
   - Anotá el **Client ID** y el **Client Secret** (se muestra una sola vez).
3. `Authorizations`: dale el rol `user` a cada persona que vaya a usar GitLab.

### 2. En `.env`

```bash
OIDC_ISSUER=https://auth.desarrollosur.com.ar
OIDC_CLIENT_ID=<client id>
OIDC_CLIENT_SECRET=<client secret>
```

### Notas

- La identidad se vincula por `sub` (ID inmutable del usuario en Zitadel), no por `preferred_username`: así nadie puede tomar una cuenta registrándose con el mismo nombre.
- En el primer login, si ya existe una cuenta de GitLab con el mismo email, se vincula a ella (`omniauth_auto_link_user`). Si no existe, se crea.
- El registro abierto está **deshabilitado** (`Admin > Settings > General > Sign-up restrictions`): las cuentas se crean solo por SSO.
- Para vincular a mano una cuenta existente con otro email: `Identity` en la consola de Rails (`gitlab-rails console`), `extern_uid` = ID del usuario en Zitadel.

## Backups

| Parte | Qué | Cómo |
| --- | --- | --- |
| Base de datos | `gitlabhq_production` y `registry` | `postgres-database-container/backup_local.sh` (diario, todas las bases) |
| Archivos | repositorios git + bucket `gitlab-prod` de RustFS | `backup_local.sh` de este repo (diario) |
| Configuración | `config/` (**`gitlab-secrets.json`**, `gitlab.rb`), `certs/`, `.env`, `compose.yaml` | `backup_local.sh` de este repo (diario) |

### Hacer un backup

```bash
sudo ./backup_local.sh
sudo ../postgres-database-container/backup_local.sh
```

Deja en `backups/` (600, solo root): `gitlab-repos-<fecha>.tar`, `gitlab-config-<fecha>.tar.gz` y `gitlab-objects-<fecha>.tar.gz`. Corre todos los días desde `/etc/cron.d/desarrollosur-backups` (07:00 UTC) y conserva 14 días. El log queda en `backup.log`.

### Restaurar un backup

Con GitLab detenido (`docker compose stop`):

1. **Configuración**: `sudo tar -xzf backups/gitlab-config-<fecha>.tar.gz -C .` y `chmod 600 .env`.
2. **Base de datos** (si el rol no existe, crearlo como en [Levantar el proyecto](#levantar-el-proyecto) con la misma contraseña del `.env` restaurado):

   ```bash
   cd ../postgres-database-container
   zcat backups/gitlabhq_production-<fecha>.sql.gz | docker compose exec -T postgres_db psql -U postgres -d gitlabhq_production
   zcat backups/registry-<fecha>.sql.gz | docker compose exec -T postgres_db psql -U postgres -d registry
   ```

3. **Objetos**: extraer `gitlab-objects-<fecha>.tar.gz` en un directorio y subirlo al bucket con `aws s3 sync <dir> s3://gitlab-prod` (endpoint de RustFS).
4. **Repositorios**: levantar GitLab, copiar `gitlab-repos-<fecha>.tar` a `data/backups/` con el nombre original (`<id>_gitlab_backup.tar`) y correr:

   ```bash
   docker compose exec gitlab gitlab-backup restore BACKUP=<id> SKIP=db
   docker compose restart gitlab
   docker compose exec gitlab gitlab-rake gitlab:check SANITIZE=true
   ```

## Actualizar la versión de GitLab

1. Revisá la [ruta de actualización](https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/): GitLab exige pasar por ciertas versiones intermedias.
2. Hacé un backup completo (base + archivos + configuración).
3. Cambiá el tag de la imagen en `compose.yaml` y recreá el contenedor:

   ```bash
   docker compose pull
   docker compose up -d
   docker compose logs -f gitlab
   ```

4. Verificá que no queden migraciones en segundo plano: `Admin > Monitoring > Background migrations`.

## Mantenimiento

```bash
# Garbage collection de imágenes borradas del registry (pone el registry en solo lectura mientras corre)
docker compose exec gitlab gitlab-ctl registry-garbage-collect
```

## Troubleshooting

- **502 durante varios minutos después de `up -d`**: el reconfigure y las migraciones siguen corriendo. Mirá `docker compose logs -f gitlab` hasta `Running handlers complete`.
- **No conecta a la base**: verificá `PG_*` en `.env`, que `postgres_db` esté arriba y que el contenedor resuelva `host.docker.internal` (`extra_hosts` en `compose.yaml`).
- **El registry no arranca con `registry filesystem metadata in use`**: la base de metadatos está en `'enabled' => true` sin haber importado los metadatos. Volvé a `'prefer'`.
- **`Object storage for <tipo> must have a bucket specified`**: una versión nueva de GitLab agregó un tipo de objeto; agregá su línea `gitlab_rails['object_store']['objects']['<tipo>']['bucket']`.
- **SSO: `Invalid credentials` o vuelve al login**: el usuario no tiene el rol del proyecto `Gitlab` en Zitadel, o `OIDC_ISSUER` no coincide exactamente con el `issuer` de `https://auth.desarrollosur.com.ar/.well-known/openid-configuration`.
