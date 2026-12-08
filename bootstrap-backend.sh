#!/usr/bin/env bash
#
# DigitalFix - arranque de la instancia digitalfix-backend
#
#   Deja Java, /opt/digitalfix, las 8 unidades de systemd y nginx
#   listos. Los JAR y el digitalfix.env se suben aparte.
#
#   NO arranca los servicios: sin el archivo de entorno no
#   levantarian, y el archivo de entorno lleva contrasenas que
#   este script no tiene ni debe tener.
#
# Uso:
#   sudo bash bootstrap-backend.sh
#   sudo bash bootstrap-backend.sh abc123.execute-api.us-east-1.amazonaws.com
#
#   El argumento es el host del API Gateway. Si todavia no existe,
#   correr el script sin el y volver a correrlo despues: nginx se
#   reconfigura sola.
#
# Es idempotente.
#
set -euo pipefail

USUARIO="ec2-user"
DESTINO="/opt/digitalfix"
GATEWAY_HOST="${1:-}"
SWAP_GIB=2

# servicio : heap : prefijo del JAR
# El nombre de la unidad queda como digitalfix-<servicio>.
SERVICIOS=(
    "bff:192m:ms-digitalfix-bff"
    "workorders:192m:ms-digitalfix-workorders"
    "catalog:256m:ms-digitalfix-catalog"
    "audit:256m:ms-digitalfix-audit"
    "notify:192m:ms-digitalfix-notify"
    "report:256m:ms-digitalfix-report"
    "kafka-admin:256m:ms-digitalfix-kafka-admin"
    "admin:192m:ms-digitalfix-rabbitmq-admin"
)

log() { printf '\n== %s\n' "$*"; }

if [[ $EUID -ne 0 ]]; then
    echo "Hay que correrlo con sudo." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
log "Actualizando paquetes"
dnf -y update

# ---------------------------------------------------------------------------
log "Instalando Java 17 y nginx"
dnf install -y java-17-amazon-corretto-headless nginx openssl
java -version

# ---------------------------------------------------------------------------
log "Creando swap de ${SWAP_GIB} GiB"
# Ocho JVM en la misma maquina. Sin swap, el primer pico de memoria
# hace que el OOM killer mate un servicio entero, y systemd lo
# reinicia en bucle. Con swap el sistema se pone lento, que es
# preferible a que un microservicio desaparezca a mitad de una
# demostracion. (Una JVM que swapea su heap sufre: esto es un
# colchon de emergencia, no una forma de correr con menos memoria.)
if ! swapon --show | grep -q /swapfile; then
    dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_GIB * 1024)) status=none
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

free -h

# ---------------------------------------------------------------------------
log "Preparando $DESTINO"
install -d -o "$USUARIO" -g "$USUARIO" -m 755 "$DESTINO"

# ---------------------------------------------------------------------------
log "Escribiendo las unidades de systemd"

faltantes=()

for entrada in "${SERVICIOS[@]}"; do
    IFS=: read -r nombre heap prefijo <<< "$entrada"

    # El JAR puede no estar todavia. La unidad se escribe igual,
    # pero dejamos constancia de cual falta.
    coincidencias=( "$DESTINO/$prefijo"-*.jar )
    if [[ ! -e "${coincidencias[0]}" ]]; then
        faltantes+=("$prefijo-*.jar")
        jar="$DESTINO/$prefijo-0.0.1-SNAPSHOT.jar"
    elif [[ ${#coincidencias[@]} -gt 1 ]]; then
        echo "  ! $nombre: hay mas de un JAR que empieza con $prefijo." >&2
        printf '    %s\n' "${coincidencias[@]}" >&2
        echo "    Dejar solo uno y volver a correr el script." >&2
        continue
    else
        jar="${coincidencias[0]}"
    fi

    cat > "/etc/systemd/system/digitalfix-$nombre.service" <<UNIDAD
[Unit]
Description=DigitalFix - $nombre
After=network-online.target
Wants=network-online.target

[Service]
User=$USUARIO
EnvironmentFile=$DESTINO/digitalfix.env
Environment=SPRING_PROFILES_ACTIVE=prod
ExecStart=/usr/bin/java -Xmx$heap -jar $jar
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIDAD

    echo "  + digitalfix-$nombre  (-Xmx$heap)"
done

systemctl daemon-reload

# Quedan habilitadas para que vuelvan solas cuando se encienda la
# instancia, pero NO se arrancan: falta el digitalfix.env.
for entrada in "${SERVICIOS[@]}"; do
    systemctl enable "digitalfix-${entrada%%:*}" >/dev/null 2>&1 || true
done

# ---------------------------------------------------------------------------
log "Configurando nginx"

# IP publica, por IMDSv2 (la plantilla deja HttpTokens en required).
TOKEN=$(curl -sX PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 300" || true)
IP_PUBLICA=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" \
    http://169.254.169.254/latest/meta-data/public-ipv4 || echo "127.0.0.1")

# Certificado autofirmado. El navegador va a avisar; es lo esperado.
if [[ ! -f /etc/nginx/digitalfix.crt ]]; then
    openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
        -keyout /etc/nginx/digitalfix.key \
        -out /etc/nginx/digitalfix.crt \
        -subj "/CN=$IP_PUBLICA" \
        -addext "subjectAltName=IP:$IP_PUBLICA" 2>/dev/null
    chmod 600 /etc/nginx/digitalfix.key
fi

# El bloque /api/ solo se escribe si sabemos el host del Gateway:
# nginx resuelve el nombre de un proxy_pass al arrancar, y con un
# host inventado el servicio no levanta.
if [[ -n "$GATEWAY_HOST" ]]; then
    BLOQUE_API=$(cat <<BLOQUE

    location /api/ {
        proxy_pass https://$GATEWAY_HOST/api/;
        proxy_set_header Host $GATEWAY_HOST;
        proxy_set_header Authorization \$http_authorization;
        proxy_ssl_server_name on;
    }
BLOQUE
)
else
    BLOQUE_API=""
fi

cat > /etc/nginx/conf.d/digitalfix.conf <<CONF
server {
    listen 80;
    listen 443 ssl;
    server_name _;

    ssl_certificate     /etc/nginx/digitalfix.crt;
    ssl_certificate_key /etc/nginx/digitalfix.key;

    root /usr/share/nginx/html;
    index index.html;
$BLOQUE_API
    # El frontend es una SPA: cualquier ruta que no sea un archivo
    # real la resuelve Angular, no nginx.
    location / {
        try_files \$uri \$uri/ /index.html;
    }
}
CONF

# El server por defecto de la instalacion choca con este.
[[ -f /etc/nginx/nginx.conf.orig ]] || cp /etc/nginx/nginx.conf /etc/nginx/nginx.conf.orig
# Las dos formas: AL2023 trae "listen 80;" y "listen [::]:80;" en el
# mismo bloque. Comentar solo la primera deja el servidor por defecto
# escuchando en IPv6, y ahi sigue respondiendo la pagina de bienvenida
# de nginx en vez del frontend.
sed -i '/^\s*server\s*{/,/^\s*}/ {
    s/^\(\s*listen\s\+80;\)/#\1/
    s/^\(\s*listen\s\+\[::\]:80;\)/#\1/
}' /etc/nginx/nginx.conf 2>/dev/null || true

nginx -t
systemctl enable --now nginx
systemctl reload nginx

# ---------------------------------------------------------------------------
log "Listo"

if [[ ${#faltantes[@]} -gt 0 ]]; then
    echo
    echo "JAR que todavia no estan en $DESTINO:"
    printf '  %s\n' "${faltantes[@]}"
    echo "La unidad quedo escrita apuntando al nombre -0.0.1-SNAPSHOT.jar."
    echo "Si el nombre real es otro, corregir el ExecStart y hacer"
    echo "systemctl daemon-reload."
fi

cat <<FIN

Falta, y va a mano:

  1. Subir los 8 JAR a $DESTINO

       En la maquina local, por cada repo:
         ./mvnw clean package -DskipTests
       y despues:
         scp -i labsuser.pem target/*.jar ec2-user@<IP>:$DESTINO/

  2. Crear $DESTINO/digitalfix.env con estas doce variables, que son
     las unicas que los application.yaml leen del entorno:

       DB_HOST=<IP PRIVADA de digitalfix-mq>
       DB_PORT=5432
       DB_NAME=          iguales a los del .env de digitalfix-mq
       DB_USER=
       DB_PASSWORD=

       RABBIT_ADDRESSES=<IP PRIVADA de digitalfix-mq>:5672,<la misma>:5673
       RABBIT_USER=      iguales a los del .env de digitalfix-mq
       RABBIT_PASS=

       KAFKA_BOOTSTRAP_SERVERS=<IP PRIVADA de kafka-ec2>:9092,<...>:9093,<...>:9094

       CATALOG_URL=http://localhost:8082
       MENSAJERIA_HABILITADA=true
       KAFKA_HABILITADA=true

     NO es SPRING_RABBITMQ_HOST. Los servicios leen RABBIT_ADDRESSES,
     con los dos nodos separados por coma. Cuando "addresses" esta
     definida, Spring ignora "host" y "port" del todo: poner
     SPRING_RABBITMQ_HOST no hace nada y addresses se queda en su
     valor por omision, localhost.

     En KAFKA_BOOTSTRAP_SERVERS van los TRES puertos, no uno: si el
     unico que figurara estuviera caido al arrancar, el servicio no
     encontraria el cluster.

     Ninguna puede quedar vacia. "DB_PASSWORD=" sin valor no activa
     el valor por defecto del YAML: Spring lo lee como contrasena
     vacia e intenta conectarse con ella.

     Aqui NO va ninguna variable de tenant, issuer ni audience: el
     tenant vive en los application.yaml, y una variable de entorno
     le gana al YAML, asi que agregarla anularia en silencio lo que
     dice el codigo. Comprobarlo:

       grep -cE "ISSUER|AUDIENCE" $DESTINO/digitalfix.env    # debe dar 0

  3. Arrancar:

       sudo systemctl start digitalfix-{bff,workorders,catalog,audit,notify,report,kafka-admin,admin}

  4. Comprobar los ocho:

       for p in 8080 8081 8082 8083 8084 8086 8087 8090; do
         printf "%s: " \$p
         curl -s -o /dev/null -w "%{http_code}\n" localhost:\$p/api/health
       done

     catalog (8082) devuelve 401 y es un defecto conocido: le falta
     el HealthController. No es sintoma de un despliegue mal hecho.

     Si alguno falla:  journalctl -u digitalfix-<servicio> -n 50 --no-pager

  5. Subir el frontend compilado:

       npm run build
       scp -r dist/frontend-dc-digitalfix/browser/* ec2-user@<IP>:/tmp/web/
       sudo cp -r /tmp/web/* /usr/share/nginx/html/

     Va el CONTENIDO de browser/, no la carpeta. Si se sube un nivel
     de mas, nginx devuelve 404 en todo y parece que el build fallo.

     No hay que reiniciar nginx: lee del disco en cada peticion.

FIN

if [[ -z "$GATEWAY_HOST" ]]; then
cat <<FIN
  6. Cuando exista el API Gateway, volver a correr este script con
     su host para que nginx empiece a reenviar /api/:

       sudo bash bootstrap-backend.sh abc123.execute-api.us-east-1.amazonaws.com

     Hasta entonces el frontend carga pero no trae datos.

FIN
fi
