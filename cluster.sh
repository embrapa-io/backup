#!/bin/sh

# Cópia diária de cortesia de um cluster de aplicações do Embrapa I/O.
#
# O que faz: grava a configuração dos contêineres das builds da plataforma e um .tar de cada volume delas, tudo num
#            único arquivo io_cluster_AAAA-MM-DD_HH-MM-SS.tar.gz em /var/opt/embrapa.io/backup.
# O que entra: só as builds, reconhecidas pelo nome 'projeto_app_estágio' (estágio: alpha, beta ou release) no
#            projeto do Compose, no nome do contêiner ou no nome do volume. Painéis e serviços do próprio cluster
#            (Portainer, Arcane, terminal, agentes) ficam de fora e são listados no manifesto.
#            Para copiar tudo, rode com BACKUP_ALL=1.
# O que NÃO faz: não para contêineres nem faz dump de banco. Banco de dados copiado em uso pode não abrir na
#            restauração. O backup consistente de cada aplicação é o dela (serviço 'backup' do stack, Backup S3).
#            Também não copia pastas montadas diretamente do servidor (bind mounts): só as lista no manifesto.
#
# Usa só o Docker e o tar do sistema (funciona com qualquer versão do Docker).
# Como restaurar um volume: veja o LEIAME.txt dentro do arquivo gerado.

HOSTNAME=$(hostname)

echo "Starting embrapa.io backup process to $HOSTNAME..."

type docker > /dev/null 2>&1 || { echo >&2 "Command 'docker' has not found! Aborting."; exit 1; }

set -e

# Pasta deste repositório, resolvida antes de qualquer 'cd' (usada no envio ao S3, no fim).
SELF_DIR=$(cd "$(dirname "$0")" && pwd)

# Opções: --no-s3 faz só o backup local, sem o envio ao S3 (backup rápido antes de um deploy ou de uma atualização).
for ARG in "$@"; do
  case "$ARG" in
    --no-s3) S3_SKIP=1 ;;
    *) echo >&2 "WARNING: opção desconhecida '$ARG' ignorada (uso: $0 [--no-s3])" ;;
  esac
done

# Backups contêm segredos (dumps de DB, .env, configs) — não podem ficar
# world-readable. Restringe a permissão dos arquivos/pastas criados a seguir.
umask 077

BKP_PATH="/var/opt/embrapa.io/backup"

# Nome de uma build da plataforma: projeto_app_estágio.
BUILD_PATTERN='^[a-z0-9-]+_[a-z0-9-]+_(alpha|beta|release)'

mkdir -p $BKP_PATH

[ ! -d $BKP_PATH ] && echo "$BKP_PATH does not exist." && exit 1

# Arquivos e pastas gerados antes do umask acima podem ter ficado legíveis por
# qualquer usuário do servidor. Restringe a permissão dos que já existem.
find "$BKP_PATH" -maxdepth 1 -name 'io_cluster_*' -type f ! -perm 600 -exec chmod 600 {} + 2>/dev/null || true
find "$BKP_PATH" -maxdepth 1 -name 'io_cluster_*' -type d ! -perm 700 -exec chmod 700 {} + 2>/dev/null || true

BKP_FOLDER="io_cluster_$(date +%Y-%m-%d_%H-%M-%S)"

# Registra o resultado no journal (etiqueta 'io-backup'), de onde o Grafana lê para alertar.
report () {
  logger -t io-backup -p "$1" "$2" 2>/dev/null || true
}

# Se o script falhar antes de compactar, remove a pasta de trabalho parcial
# (evita acúmulo de diretórios órfãos io_cluster_* quando o backup aborta).
# Guarda contra BKP_FOLDER vazio para nunca apagar o BKP_PATH inteiro.
trap '[ -n "$BKP_FOLDER" ] && rm -rf "$BKP_PATH/$BKP_FOLDER"' EXIT

# O Docker precisa responder: sem ele não há o que copiar, e isso é erro, não backup vazio.
if ! docker info > /dev/null 2>&1; then
  MSG="cluster backup FAILED on $HOSTNAME: o Docker não respondeu"
  echo >&2 "ERROR: $MSG"
  report user.err "$MSG"
  exit 1
fi

echo "Cleaning up old backups (keeping last 7 days + last 4 Sundays)..."

# Política de retenção:
#   - mantém todos os backups dos últimos 7 dias;
#   - mantém o backup de cada um dos 4 últimos domingos (retenção semanal);
#   - remove o restante.
# Trata tanto os .tar.gz concluídos quanto diretórios io_cluster_* órfãos.
# A data é lida do nome do item: io_cluster_AAAA-MM-DD_HH-MM-SS[.tar.gz]

# Janela diária: últimos 7 dias = hoje + 6 anteriores (meia-noite de 6 dias atrás)
CUTOFF_EPOCH=$(date -d "today -6 days 00:00:00" +%s)

# Os 4 últimos domingos (inclui hoje, caso hoje seja domingo)
DOW=$(date +%w)                                  # 0=domingo .. 6=sábado
BASE_SUNDAY=$(date -d "today -$DOW days" +%Y-%m-%d)
KEEP_SUNDAYS=""
for W in 0 1 2 3; do
  KEEP_SUNDAYS="$KEEP_SUNDAYS $(date -d "$BASE_SUNDAY -$((W * 7)) days" +%Y-%m-%d)"
done

for ENTRY in "$BKP_PATH"/io_cluster_*; do
  [ -e "$ENTRY" ] || continue
  NAME=$(basename "$ENTRY")

  # extrai AAAA-MM-DD do nome; nomes fora do padrão são preservados
  FDATE=$(echo "$NAME" | sed -n 's/^io_cluster_\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\)_.*/\1/p')
  if [ -z "$FDATE" ]; then
    continue
  fi

  KEEP=0

  # mantém se estiver dentro dos últimos 7 dias
  FEPOCH=$(date -d "$FDATE" +%s 2>/dev/null || echo 0)
  if [ "$FEPOCH" -ge "$CUTOFF_EPOCH" ]; then
    KEEP=1
  fi

  # mantém se a data for um dos 4 últimos domingos
  for S in $KEEP_SUNDAYS; do
    if [ "$FDATE" = "$S" ]; then
      KEEP=1
    fi
  done

  if [ "$KEEP" -eq 0 ]; then
    echo "  - removing old backup: $NAME"
    rm -rf "$ENTRY"
  fi
done

echo "Creating backup folder: '$BKP_FOLDER'..."

WORK="$BKP_PATH/$BKP_FOLDER/$HOSTNAME"

mkdir -p "$WORK/volumes"

# A partir daqui uma falha isolada não aborta: cada volume tem seu resultado no manifesto.
set +e

echo "Saving the configuration of containers, volumes and networks..."

ALL_VOLUMES=$(docker volume ls -q)
NETWORKS=$(docker network ls -q)

# Contêineres das builds: o projeto do Compose (ou, na falta dele, o nome do contêiner) segue o padrão.
docker ps -a --format '{{.ID}}|{{.Label "com.docker.compose.project"}}|{{.Names}}' > "$WORK/.containers" 2> /dev/null

if [ "$BACKUP_ALL" = "1" ]; then
  CONTAINERS=$(cut -d'|' -f1 "$WORK/.containers")
else
  CONTAINERS=$(awk -F'|' -v p="$BUILD_PATTERN" '$2 ~ (p "$") || $3 ~ (p "[-_]") { print $1 }' "$WORK/.containers")
  awk -F'|' -v p="$BUILD_PATTERN" '!($2 ~ (p "$") || $3 ~ (p "[-_]")) { print $3 }' "$WORK/.containers" | sort > "$WORK/excluded-containers.txt"
fi

rm -f "$WORK/.containers"

N_CONTAINERS=$(echo "$CONTAINERS" | grep -c .)
N_EXCLUDED=0
[ -f "$WORK/excluded-containers.txt" ] && N_EXCLUDED=$(grep -c . "$WORK/excluded-containers.txt")

# Volumes das builds: os montados pelos contêineres acima (inclusive anônimos) e os que têm nome no padrão,
# mesmo sem contêiner (build removida ou parada com 'down').
: > "$WORK/.volumes-in-use"
if [ -n "$CONTAINERS" ]; then
  # shellcheck disable=SC2086
  docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{println}}{{end}}{{end}}' $CONTAINERS 2> /dev/null \
    | grep . | sort -u > "$WORK/.volumes-in-use"
fi

VOLUMES=""
EXCLUDED_VOLUMES=""
for VOLUME in $ALL_VOLUMES; do
  if [ "$BACKUP_ALL" = "1" ] || echo "$VOLUME" | grep -Eq "${BUILD_PATTERN}_" || grep -qxF "$VOLUME" "$WORK/.volumes-in-use"; then
    VOLUMES="$VOLUMES $VOLUME"
  else
    EXCLUDED_VOLUMES="$EXCLUDED_VOLUMES $VOLUME"
  fi
done

rm -f "$WORK/.volumes-in-use"

# shellcheck disable=SC2086
[ -n "$CONTAINERS" ] && docker inspect $CONTAINERS > "$WORK/containers.json" 2> /dev/null
# shellcheck disable=SC2086
[ -n "$VOLUMES" ] && docker volume inspect $VOLUMES > "$WORK/volumes.json" 2> /dev/null
# shellcheck disable=SC2086
[ -n "$NETWORKS" ] && docker network inspect $NETWORKS > "$WORK/networks.json" 2> /dev/null

# Pastas do servidor montadas direto em contêineres (bind mounts): só a lista, sem cópia.
if [ -n "$CONTAINERS" ]; then
  # shellcheck disable=SC2086
  docker inspect --format '{{$n := .Name}}{{range .Mounts}}{{if eq .Type "bind"}}{{$n}}|{{.Source}}|{{.Destination}}{{println}}{{end}}{{end}}' $CONTAINERS 2> /dev/null \
    | grep . | sort -u > "$WORK/bind-mounts.txt"
fi

MANIFEST="$WORK/manifest.txt"

echo "# volume|origem dos dados|bytes do .tar|resultado" > "$MANIFEST"

V_OK=0
V_CHANGED=0
V_SKIPPED=0
V_FAILED=0
V_EXCLUDED=0

for VOLUME in $EXCLUDED_VOLUMES; do
  echo "$VOLUME||0|fora do backup (não é de build da plataforma)" >> "$MANIFEST"
  V_EXCLUDED=$((V_EXCLUDED + 1))
done

echo "Copying volumes..."

for VOLUME in $VOLUMES; do
  INFO=$(docker volume inspect --format '{{.Driver}}|{{.Mountpoint}}|{{with .Options}}{{index . "type"}}{{end}}|{{with .Options}}{{index . "device"}}{{end}}' "$VOLUME" 2> /dev/null)

  DRIVER=$(echo "$INFO" | cut -d'|' -f1)
  MOUNTPOINT=$(echo "$INFO" | cut -d'|' -f2)
  VTYPE=$(echo "$INFO" | cut -d'|' -f3)
  DEVICE=$(echo "$INFO" | cut -d'|' -f4)

  # Volume da plataforma em disco local: 'type=none' com 'device' apontando a pasta real dos dados.
  # Nos demais casos (volume comum do Docker, NFS em uso), os dados estão no ponto de montagem do volume.
  SRC="$MOUNTPOINT"
  if [ "$VTYPE" = "none" ] && [ -n "$DEVICE" ] && [ -d "$DEVICE" ]; then
    SRC="$DEVICE"
  fi

  if [ "$DRIVER" != "local" ] || [ -z "$SRC" ] || [ ! -d "$SRC" ]; then
    echo "$VOLUME|$SRC|0|ignorado (driver '$DRIVER' ou pasta inexistente)" >> "$MANIFEST"
    V_SKIPPED=$((V_SKIPPED + 1))
    continue
  fi

  # Volume em NFS que não está montado no momento: a pasta local está vazia e os dados ficam no servidor NFS.
  if [ "$VTYPE" = "nfs" ] && ! mountpoint -q "$SRC" 2> /dev/null; then
    echo "$VOLUME|$SRC|0|ignorado (NFS não montado; os dados estão no servidor NFS)" >> "$MANIFEST"
    V_SKIPPED=$((V_SKIPPED + 1))
    continue
  fi

  # O tar do sistema tolera arquivo que muda ou some durante a leitura (banco em uso): sai com código 1 e segue.
  tar --numeric-owner --sparse --warning=no-file-changed --warning=no-file-removed --ignore-failed-read \
      -cf "$WORK/volumes/$VOLUME.tar" -C "$SRC" . 2> "$WORK/volumes/$VOLUME.err"
  RC=$?

  SIZE=$(stat -c %s "$WORK/volumes/$VOLUME.tar" 2> /dev/null || echo 0)

  if [ "$RC" -eq 0 ]; then
    echo "$VOLUME|$SRC|$SIZE|ok" >> "$MANIFEST"
    V_OK=$((V_OK + 1))
    rm -f "$WORK/volumes/$VOLUME.err"
  elif [ "$RC" -eq 1 ]; then
    echo "$VOLUME|$SRC|$SIZE|copiado com arquivos alterados durante a leitura" >> "$MANIFEST"
    V_CHANGED=$((V_CHANGED + 1))
    rm -f "$WORK/volumes/$VOLUME.err"
  else
    echo "$VOLUME|$SRC|$SIZE|FALHOU (tar saiu com código $RC; veja volumes/$VOLUME.err)" >> "$MANIFEST"
    echo >&2 "WARNING: falha ao copiar o volume '$VOLUME' (tar saiu com código $RC)."
    V_FAILED=$((V_FAILED + 1))
  fi
done

cat > "$WORK/LEIAME.txt" << EOF
Cópia de cortesia do cluster $HOSTNAME, gerada em $(date '+%Y-%m-%d %H:%M %Z').

Entram só as builds da plataforma (nome 'projeto_app_estágio'). Painéis e serviços do próprio cluster ficam de fora.

Conteúdo:
  containers.json          configuração dos contêineres das builds (docker inspect)
  volumes.json             definição dos volumes copiados (driver, opções, pasta dos dados)
  networks.json            definição das redes
  bind-mounts.txt          pastas do servidor montadas direto nesses contêineres (NÃO copiadas)
  excluded-containers.txt  contêineres que ficaram de fora
  manifest.txt             um volume por linha: origem dos dados, tamanho e resultado (inclusive os de fora)
  volumes/NOME.tar         os arquivos de cada volume copiado

Atenção: os volumes foram copiados com os contêineres em execução. Arquivos comuns voltam íntegros; banco de
dados copiado em uso pode precisar de recuperação ao subir, ou não abrir. Sempre que houver, prefira o backup
da própria aplicação (serviço 'backup' do stack ou Backup S3).

Para restaurar um volume:
  1. Pare os contêineres que usam o volume.
  2. Descubra a pasta dos dados em volumes.json: o campo Options.device, quando existir; senão, o Mountpoint.
     Se o volume não existir mais, recrie-o pelo deploy da plataforma (ou com 'docker volume create').
  3. Esvazie a pasta e extraia, como root:
       tar --numeric-owner -xpf volumes/NOME.tar -C /pasta/dos/dados
  4. Suba os contêineres de novo.
EOF

set -e

# Backup vazio não é backup: se não há contêiner nem volume de build, algo está errado (Docker ou padrão de nomes).
if [ "$N_CONTAINERS" -eq 0 ] && [ $((V_OK + V_CHANGED)) -eq 0 ]; then
  MSG="cluster backup FAILED on $HOSTNAME: nenhum contêiner nem volume de build encontrado ($N_EXCLUDED contêineres fora do padrão)"
  echo >&2 "ERROR: $MSG"
  report user.err "$MSG"
  exit 1
fi

echo "Compressing backup folder..."

cd /tmp

tar -czf $BKP_PATH/$BKP_FOLDER.tar.gz -C $BKP_PATH $BKP_FOLDER

rm -rf $BKP_PATH/$BKP_FOLDER

echo "All done! Backup file at: $BKP_PATH/$BKP_FOLDER.tar.gz"

BKP_SIZE=$(stat -c %s "$BKP_PATH/$BKP_FOLDER.tar.gz" 2>/dev/null || echo 0)

SUMMARY="$N_CONTAINERS contêineres de builds ($N_EXCLUDED fora do backup), volumes: $V_OK ok, $V_CHANGED alterados durante a cópia, $V_SKIPPED ignorados, $V_FAILED com falha, $V_EXCLUDED fora do backup; $BKP_SIZE bytes"

echo "Result: $SUMMARY"

if [ "$V_FAILED" -gt 0 ]; then
  report user.warning "cluster backup INCOMPLETE on $HOSTNAME: $SUMMARY"
else
  report user.info "cluster backup OK on $HOSTNAME: $SUMMARY"
fi

# Cópia para fora do servidor: destinos no .env deste repositório (sem ele, nada é enviado).
# A falha do envio não desfaz o backup local; o resultado vai para o journal (etiqueta 'io-backup').
if [ -r "$SELF_DIR/lib/s3.sh" ]; then
  . "$SELF_DIR/lib/s3.sh"
  s3_copy "$BKP_PATH/$BKP_FOLDER.tar.gz" || true
else
  echo "S3 copy: '$SELF_DIR/lib/s3.sh' not found, skipping."
fi

echo "Clean up unused images..."

docker builder prune -af --filter "until=24h" || true

docker image prune -af --filter "until=24h" || true
