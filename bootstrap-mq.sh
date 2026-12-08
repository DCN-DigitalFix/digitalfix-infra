#!/usr/bin/env bash
#
# DigitalFix - arranque de la instancia digitalfix-mq
#
#   Deja Docker y el plugin compose listos para levantar los dos
#   nodos de RabbitMQ en cluster y PostgreSQL.
#
#   NO levanta los contenedores ni inventa contrasenas.
#
# Uso:  sudo bash bootstrap-mq.sh
#
# Es idempotente.
#
set -euo pipefail

USUARIO="ec2-user"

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
dnf install -y docker
systemctl enable --now docker
usermod -aG docker "$USUARIO"

# ---------------------------------------------------------------------------
log "Instalando el plugin docker compose"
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
log "Preparando la carpeta de trabajo"
install -d -o "$USUARIO" -g "$USUARIO" -m 755 "/home/$USUARIO/digitalfix"

# ---------------------------------------------------------------------------
log "Listo"
cat <<'FIN'

Falta, y va a mano:

  1. Cerrar la sesion SSH y volver a entrar.

  2. Copiar a ~/digitalfix el docker-compose del repo digitalfix-infra
     (RabbitMQ en cluster + PostgreSQL).

  3. Crear ~/digitalfix/.env con permisos 600.

     Las contrasenas se INVENTAN NUEVAS aqui. No se copian de
     ningun chat, ni de ningun repo, ni del .env de la otra cuenta:
     las que circularon ya no sirven como secreto.

       chmod 600 ~/digitalfix/.env

     El .env real NUNCA se versiona. En el repo va .env.example,
     con los nombres de las variables y los valores vacios.

  4. Levantar y comprobar el cluster:

       cd ~/digitalfix
       docker compose up -d
       docker exec digitalfix-rabbit1 rabbitmqctl cluster_status

     Tienen que aparecer los DOS nodos. Si sale uno solo, el
     segundo no alcanzo a unirse: "docker compose restart" del
     nodo 2 y volver a mirar.

  5. Anotar la IP privada de esta instancia:  hostname -I

     Va en digitalfix.env de la maquina del backend, en
     SPRING_RABBITMQ_HOST y en la URL de PostgreSQL.

UN RECORDATORIO SOBRE LOS PUERTOS

  5432, 5672 y 5673 estan abiertos SOLO a 172.31.0.0/16 en el
  grupo de seguridad, y asi tienen que quedarse. El listener AMQP
  de este montaje no exige TLS y las credenciales viajan en claro:
  abierto a internet, cualquiera publica, lee o borra colas.

  15672 y 15673 (la interfaz de administracion) si estan abiertos,
  y por eso la contrasena tiene que ser fuerte de verdad.

  Cambiar la contrasena en el .env NO cambia la del servidor si el
  contenedor ya existia: RabbitMQ la guarda en su volumen la
  primera vez que arranca. Para cambiarla de verdad:

       docker exec digitalfix-rabbit1 \
         rabbitmqctl change_password digitalfix 'LA-NUEVA'

FIN
