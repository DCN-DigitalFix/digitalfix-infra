# Replicar DigitalFix en otra cuenta de AWS

Guía para levantar el sistema completo en una cuenta del Learner Lab
distinta de aquella donde está hoy. Escrita para que Gonzalo pueda
seguirla sin tener que preguntar a cada paso.

Lee primero las dos advertencias del final: **Lo que depende de Jesús** y
**Apagar las instancias**. La primera es un bloqueo que no se puede
resolver desde esta cuenta; la segunda cuesta dinero.

---

## Qué hay en este paquete

| Archivo | Para qué |
|---|---|
| `digitalfix-infra.yaml` | Plantilla de CloudFormation: crea las 3 instancias, los 3 grupos de seguridad y la IP elástica |
| `bootstrap-backend.sh` | Instala Java 17, nginx y las 8 unidades de systemd en `digitalfix-backend` |
| `bootstrap-mq.sh` | Instala Docker en `digitalfix-mq`, para RabbitMQ y PostgreSQL |
| `bootstrap-kafka.sh` | Instala Docker y la swap en `kafka-ec2` |
| `digitalfix-api.json` | Exportación OpenAPI del API Gateway: rutas, integraciones y autorizador |

**Lo que no está aquí, y por qué:**

- **Los JAR y el código** → están en los repos de la organización
  `DCN-DigitalFix`. Se compilan en la máquina local.
- **Los `docker-compose`** → están en el repo `digitalfix-infra`.
- **El `digitalfix.env` y los `.env`** → llevan contraseñas. No viajan
  por repositorio ni por chat. Se escriben a mano en cada instancia, con
  contraseñas **nuevas**: las que circularon por las conversaciones donde
  se armó el despliegue ya no sirven como secreto.

**Lo que la plantilla no hace:** deja tres máquinas **vacías**. Sin
Docker, sin JAR, sin systemd, sin nginx. De eso se encargan los tres
scripts, y lo que queda después va a mano.

---

## El orden

Los pasos dependen unos de otros. Saltarse el orden lleva a dar vueltas:
el Gateway necesita la IP del backend, y nginx necesita la URL del
Gateway.

### 1. Desplegar la plantilla

CloudFormation → **Crear pila** → *Con recursos nuevos* → *Cargar un
archivo de plantilla* → `digitalfix-infra.yaml`.

Pide cinco parámetros. Tres ya vienen con el valor correcto; los otros
dos se eligen de un desplegable:

- **VpcId** → la VPC **predeterminada** de la cuenta. No crear una nueva:
  la predeterminada ya trae Internet Gateway y tabla de rutas, y sin eso
  las instancias quedan sin salida a internet.
- **SubnetId** → cualquier subred pública de esa VPC. Las tres instancias
  van en la misma, para que se vean entre sí por IP privada sin cruzar de
  zona.
- **VpcCidr** → tiene que coincidir con el CIDR real de la VPC elegida.
  El valor por omisión, `172.31.0.0/16`, es el de una VPC predeterminada
  típica, pero hay que **verificarlo** en la consola de VPC. Si no
  coincide, los puertos de datos quedan cerrados para las propias
  instancias y nada se conecta con nada.

Al terminar, la pestaña **Salidas** muestra cuatro datos que hacen falta
más adelante. Cópialos a un bloc de notas:

```
BackendPublicIp     la IP fija del backend
BackendPrivateIp
MqPrivateIp         va en digitalfix.env
KafkaPrivateIp      va en digitalfix.env
```

### 2. RabbitMQ y PostgreSQL

```bash
ssh -i labsuser.pem -o ServerAliveInterval=60 ec2-user@<IP de digitalfix-mq>
sudo bash bootstrap-mq.sh
```

Después hay que **salir y volver a entrar** por SSH: el script agrega el
usuario al grupo `docker`, y ese cambio solo aplica en la sesión
siguiente.

Copiar el `docker-compose` del repo, escribir el `.env` con contraseñas
nuevas, y levantar. El propio script imprime los comandos al terminar.

Comprobar que el clúster quedó con los **dos** nodos:

```bash
docker exec digitalfix-rabbit1 rabbitmqctl cluster_status
```

### 3. Kafka

```bash
ssh -i labsuser.pem -o ServerAliveInterval=60 ec2-user@<IP de kafka-ec2>
sudo bash bootstrap-kafka.sh
```

Salir y volver a entrar, copiar los dos compose, escribir el `.env`.

**`KAFKA_HOST` tiene que ser la IP privada**, la que dio la salida
`KafkaPrivateIp`. Ese valor es lo que el broker le responde a un cliente
cuando le pregunta dónde conectarse: con la pública, los microservicios
saldrían a internet y volverían a entrar, y habría que abrir los puertos
9092-9094 al mundo. Kafka aquí va en `PLAINTEXT`, sin autenticación, así
que un puerto abierto deja publicar, leer y borrar tópicos a cualquiera.

Al levantar, comprobar que se crearon los cuatro tópicos:

```bash
docker exec digitalfix-kafka1 kafka-topics --bootstrap-server kafka1:29092 --list
```

**Si la lista sale vacía, repetir el `up`.** El primer intento aborta a
veces aunque esté todo bien: los seis contenedores pelean por CPU y
disco, los brokers tardan más que los 125 segundos que compose espera, y
el contenedor `kafka-init` queda en `Created` sin crear nada. Como
`auto.create.topics.enable` está en `false`, sin tópicos no funciona
nada. No hay que investigar más que eso.

### 4. El backend

```bash
ssh -i labsuser.pem -o ServerAliveInterval=60 ec2-user@<BackendPublicIp>
sudo bash bootstrap-backend.sh
```

Sin argumento todavía: el API Gateway aún no existe.

Después, en la máquina local, compilar los nueve repos y subir los JAR:

```bash
./mvnw clean package -DskipTests
scp -i labsuser.pem target/*.jar ec2-user@<BackendPublicIp>:/opt/digitalfix/
```

> **En la primera instalación esto está bien. Para actualizar un
> servicio que ya corre, no.** Sobrescribir un JAR que la JVM todavía
> está leyendo deja al proceso viejo sin las clases que carga bajo
> demanda: el log se llena de `ClassNotFoundException`, el servicio se
> cuelga al apagarse y systemd acaba matándolo pasado el plazo. El
> reinicio, que debería tomar seis segundos, se va a un minuto y medio.
>
> Para actualizar, sube el JAR con otro nombre y renómbralo con el
> servicio detenido:
>
> ```bash
> scp -i labsuser.pem target/ms-digitalfix-notify-*.jar \
>     ec2-user@<BackendPublicIp>:/opt/digitalfix/notify.jar.new
>
> # en la instancia
> sudo systemctl stop digitalfix-notify
> mv /opt/digitalfix/notify.jar.new \
>    /opt/digitalfix/ms-digitalfix-notify-0.0.1-SNAPSHOT.jar
> sudo systemctl start digitalfix-notify
> ```

Y escribir `/opt/digitalfix/digitalfix.env`, con las 13 variables. Las
que cambian de una cuenta a otra:

```
DB_HOST=<MqPrivateIp>
DB_PORT=5432
DB_NAME=        ┐
DB_USER=        │ iguales a los del .env de digitalfix-mq
DB_PASSWORD=    ┘

RABBIT_ADDRESSES=<MqPrivateIp>:5672,<MqPrivateIp>:5673
RABBIT_USER=    ┐ iguales a los del .env de digitalfix-mq
RABBIT_PASS=    ┘

KAFKA_BOOTSTRAP_SERVERS=<KafkaPrivateIp>:9092,<KafkaPrivateIp>:9093,<KafkaPrivateIp>:9094

CATALOG_URL=http://localhost:8082
MENSAJERIA_HABILITADA=true
KAFKA_HABILITADA=true
```

Son **doce variables, y esas doce**: no hay ninguna de tenant, issuer ni
audience. El tenant vive en los `application.yaml`, y como una variable
de entorno le gana al YAML, agregar una aquí anularía en silencio lo que
dice el código.

> **No es `SPRING_RABBITMQ_HOST`.** Los servicios leen
> `RABBIT_ADDRESSES`, con los dos nodos separados por coma. Cuando
> `addresses` está definida, Spring ignora `host` y `port` por completo,
> así que poner `SPRING_RABBITMQ_HOST` no hace nada y `addresses` se
> queda en su valor por omisión, `localhost`. Los ocho servicios
> buscarían RabbitMQ dentro de la propia máquina del backend.

**Ninguna puede quedar vacía.** `DB_PASSWORD=` sin valor no activa el
valor por defecto del YAML: Spring lo toma como contraseña vacía e
intenta conectarse con ella.

En Kafka van **los tres puertos**, no uno: si el único que figurara
estuviera caído al arrancar, el servicio no encontraría el clúster.

> **Una variable de entorno le gana al `application.yaml`.** Un
> `digitalfix.env` con un valor viejo deja inútil un código nuevo, y no
> aparece ningún error: simplemente se comporta distinto a lo que dice el
> fuente. Antes de dar nada por bueno:
>
> ```bash
> grep -E "ISSUER|AUDIENCE|KAFKA|RABBIT" /opt/digitalfix/digitalfix.env
> ```

Arrancar los ocho y comprobar:

```bash
sudo systemctl start digitalfix-{bff,workorders,catalog,audit,notify,report,kafka-admin,admin}

for p in 8080 8081 8082 8083 8084 8086 8087 8090; do
  printf "%s: " $p
  curl -s -o /dev/null -w "%{http_code}\n" localhost:$p/api/health
done
```

**catalog (8082) devuelve 401, y es un defecto conocido**, no un
despliegue mal hecho: le falta el `HealthController`. Su `SecurityConfig`
tiene un `permitAll` para una ruta que nunca se escribió.

Si alguno falla: `journalctl -u digitalfix-<servicio> -n 50 --no-pager`.

### 5. El API Gateway

API Gateway → **Crear API** → *HTTP API* → *Importar* → `digitalfix-api.json`.

Después hay que corregir **dos cosas** en lo importado, porque la
exportación trae los valores de la cuenta original:

**a) Las integraciones apuntan a la IP vieja.** Cada una dice
`http://54.243.57.27:8080/...`. Hay que reemplazar esa IP por
`BackendPublicIp`.

La ruta comodín, que es la que cubre todo, queda así:

```
Ruta:        ANY  /api/v1/{proxy+}
Integración: URI HTTP, método ANY
             http://<BackendPublicIp>:8080/api/v1/{proxy}
Autorizador: entra-id-authorizer
```

Ojo con la asimetría, que es fácil de pasar por alto: en la **ruta** va
`{proxy+}` con el signo más, que significa "captura todo lo que siga"; en
la **URL de integración** va `{proxy}` sin él, que es la variable con lo
capturado.

**b) Hay que verificar que el autorizador quedó adjunto a la ruta.** Sin
él la ruta queda abierta y el Gateway deja de cumplir su función, que es
justamente uno de los puntos que evalúa la pauta.

La etapa es `$default` con implementación automática: los cambios quedan
en vivo sin desplegar a mano.

Para comprobar que el autorizador está activo:

```bash
curl -i https://<id>.execute-api.us-east-1.amazonaws.com/api/v1/workorders
```

Tiene que responder **`Unauthorized`**. Si responde
`{"message":"Not Found"}`, la ruta no existe o está mal escrita. Si
responde `Forbidden`, la API no existe. Los tres mensajes se parecen y
significan cosas distintas.

### 6. nginx, ahora que el Gateway existe

Volver a correr el script, esta vez con el host del Gateway:

```bash
sudo bash bootstrap-backend.sh <id>.execute-api.us-east-1.amazonaws.com
```

Reescribe la configuración de nginx agregando el reenvío de `/api/`. Lo
demás queda intacto.

### 7. El frontend

```bash
npm run build
scp -r -i labsuser.pem dist/frontend-dc-digitalfix/browser/* ec2-user@<BackendPublicIp>:/tmp/web/
```

Y en la instancia:

```bash
sudo cp -r /tmp/web/* /usr/share/nginx/html/
```

Va el **contenido** de `browser/`, no la carpeta. Si se sube un nivel de
más, nginx devuelve 404 en todo y parece que el build falló.

No hay que reiniciar nginx: lee del disco en cada petición.

El frontend llama **relativo** (`apiBaseUrl: ''`), así que todo pasa por
nginx y de ahí al Gateway. No hay ninguna IP que configurar en el
frontend.

---

## Las tres cosas que dependen de la IP

Esta es la parte donde se pierde más tiempo, porque dos de los tres
fallos **no dicen lo que pasa**.

### 1. El redirect URI de Entra ID

Entra ID → la aplicación SPA → *Authentication* → agregar
`https://<BackendPublicIp>` como redirect URI de tipo **SPA**.

Si falta: `AADSTS50011`, antes de pedir credenciales. **Este falla
claro**, se entiende a la primera.

Si la URI quedó registrada bajo la plataforma **Web** en vez de
**Single-page application**: `AADSTS9002326`, *cross-origin token
redemption*. El login llega hasta el final y falla al canjear el
código, con un mensaje que no se parece en nada al problema real. En
*Authentication* las URI aparecen agrupadas por plataforma, con un
encabezado: ahí se ve bajo cuál quedó.

### 2. Los seis `cors.allowed-origins`

En los `application.yaml` de los seis servicios que exponen HTTP. Hoy
dicen la IP de la cuenta original.

Si falta: el login funciona, entras, y después **no carga nada**. El
error solo aparece en la consola del navegador. Es el peor de los tres,
porque parece que el backend está caído y uno se va a revisar systemd.

### 3. Las integraciones del Gateway

Ya cubierto en el paso 5. Si falta: el frontend carga, el login
funciona, y toda llamada a la API muere.

---

## Lo que depende de Jesús

**El registro de aplicación de Entra ID es de su tenant.**

El redirect URI del punto 1 no se puede agregar desde esta cuenta de AWS
ni desde otro tenant: hay que pedirle a Jesús que agregue la nueva IP
como redirect URI de tipo SPA en el registro de la aplicación.

Mientras no lo haga, el login falla con `AADSTS50011` y **no hay nada que
tocar de este lado**. Conviene pedirlo al empezar, no al final.

---

## Verificación final

Una sola prueba cubre casi toda la cadena: entrar a
`https://<BackendPublicIp>`, iniciar sesión, y **asignar una orden con un
repuesto y una cantidad**.

Eso atraviesa Gateway → BFF → workorders → catalog, y el stock del
repuesto tiene que bajar en la cantidad indicada.

Para la parte de Kafka, mirar que el contador de **eventos de auditoría**
suba en la vista de Reportería: eso prueba el camino de dos saltos,
workorders → Kafka → audit → report.

Y la vista **Kafka** tiene que mostrar los cuatro tópicos con tres
particiones y tres réplicas cada uno.

---

## Apagar las instancias

Las tres juntas cuestan unos **$4,84 al día**. Los $50 del Learner Lab
duran diez días si quedan encendidas.

```
kafka-ec2            m7i-flex.large   $2,30/día
digitalfix-backend   c7i-flex.large   $2,04/día
digitalfix-mq        t3.small         $0,50/día
```

Encendidas solo mientras se trabaja, los mismos $50 duran dos meses.
Detenidas solo cobran el disco, unos pocos dólares al mes entre las tres.

**`docker compose down` no ahorra nada**: la instancia sigue encendida.
Hay que detenerla desde la consola de EC2.

Al volver a encenderlas todo vuelve solo: los servicios están `enabled`
en systemd y los contenedores tienen `restart: unless-stopped`. Lo único
que cambia son las IP públicas de `digitalfix-mq` y `kafka-ec2`, que no
son elásticas — y no importa, porque los microservicios las alcanzan por
la privada. La del backend sí es elástica y no se mueve.

---

## Dos fallos que cuestan tiempo si no se conocen

**El desfase de reloj rompe la consola de AWS.** Si el reloj de Windows
se atrasa más de cinco minutos, la consola firma las peticiones con una
hora que AWS rechaza. El síntoma es `Signature expired` y listas vacías:
parece que los recursos se borraron. Se arregla con `w32tm /resync` como
administrador. Ya costó media hora una vez.

**"BUILD SUCCESS" no prueba que el arreglo entró.** Un `clean` siempre
recompila, así que el build pasa igual aunque se haya compilado el
archivo equivocado. Conviene verificar que el cambio está en el fuente
antes de compilar.
