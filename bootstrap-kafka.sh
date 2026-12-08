#!/usr/bin/env bash
#
# DigitalFix - arranque de la instancia kafka-ec2
#
#   Deja Docker, el plugin compose y la swap listos para levantar
#   los 3 Zookeeper, los 3 brokers y kafka-ui.
#
#   NO levanta los contenedores: eso se hace despues, con los
#   docker-compose del repo y el .env con la IP privada correcta.
#
# Uso:  sudo bash bootstrap-kafka.sh
#
# Es idempotente: se puede correr dos veces sin romper nada.
#
set -euo pipefail

USUARIO="ec2-user"
SWAP_GIB=2

log() { printf '\n== %s\n' "$*"; }

if [[ $EUID -ne 0 ]]; then
    echo "Hay que correrlo con sudo." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
log "Actualizando paquetes"
dnf -y update

# ---------------------------------------------------------------------------
log "Instalando Docker"
# Amazon Linux 2023 no trae Docker instalado.
dnf install -y docker
systemctl enable --now docker

# Para no tener que escribir sudo en cada docker.
# El cambio de grupo recien aplica en la PROXIMA sesion SSH.
usermod -aG docker "$USUARIO"

# ---------------------------------------------------------------------------
log "Instalando el plugin docker compose"
# En AL2023 compose v2 no es un paquete: es un binario que se
# deja en la carpeta de plugins del CLI de Docker.
PLUGINS=/usr/local/lib/docker/cli-plugins
mkdir -p "$PLUGINS"

if [[ ! -x "$PLUGINS/docker-compose" ]]; then
    curl -SL \
      https://github.com/docker/compose/releases/latest/download/docker-compose-linux-x86_64 \
      -o "$PLUGINS/docker-compose"
    chmod +x "$PLUGINS/docker-compose"
fi

docker compose version

# ---------------------------------------------------------------------------
log "Creando swap de ${SWAP_GIB} GiB"
# Seis contenedores JVM en la misma maquina: sin swap, el primer
# pico de memoria mata un broker y el cluster queda a medias.
if ! swapon --show | grep -q /swapfile; then
    dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_GIB * 1024)) status=none
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

free -h

# ---------------------------------------------------------------------------
log "Listo"
cat <<'FIN'

Falta, y va a mano:

  1. Cerrar la sesion SSH y volver a entrar.
     Sin eso, docker sigue pidiendo sudo.

  2. Copiar al home los dos compose del repo digitalfix-infra:
       docker-compose.kafka.yml
       docker-compose.kafka-ui.yml

  3. Crear ~/.env con permisos 600:

       KAFKA_HOST=<IP PRIVADA de esta instancia>
       KAFKA_UI_USER=<usuario>
       KAFKA_UI_PASSWORD=<password fuerte>

     KAFKA_HOST tiene que ser la IP PRIVADA, nunca la publica.
     Ese valor es lo que el broker le responde a un cliente cuando
     le pregunta donde conectarse: con la publica, los microservicios
     saldrian a internet y volverian a entrar, y habria que abrir
     los puertos 9092-9094 al mundo. Kafka aqui va en PLAINTEXT,
     sin autenticacion, asi que un puerto abierto deja publicar,
     leer y borrar topicos a cualquiera.

     La IP privada se ve con:  hostname -I

  4. Levantar:

       chmod 600 ~/.env
       docker compose -f docker-compose.kafka.yml --env-file .env up -d
       docker compose -f docker-compose.kafka-ui.yml --env-file .env up -d

  5. Comprobar que se crearon los 4 topicos:

       docker exec digitalfix-kafka1 \
         kafka-topics --bootstrap-server kafka1:29092 --list

     SI LA LISTA SALE VACIA: el primer "up" aborta a veces aunque
     este todo bien. Los seis contenedores pelean por CPU y disco,
     los brokers tardan mas que los 125 segundos que compose espera,
     y el contenedor kafka-init queda en "Created" sin crear nada.
     Como auto.create.topics.enable esta en false, sin topicos no
     funciona nada.

     La solucion es repetir el "up". No hay que investigar mas.

FIN
