#!/bin/sh

# https://matomo.org/faq/how-to/how-do-i-backup-and-restore-the-matomo-data/

echo "Starting embrapa.io backup process to Matomo..."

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

MATOMO_PATH="/root/matomo"

[ ! -d $MATOMO_PATH ] && echo "$MATOMO_PATH does not exist." && exit 1

BKP_PATH="/var/opt/embrapa.io/backup"

mkdir -p $BKP_PATH

[ ! -d $BKP_PATH ] && echo "$BKP_PATH does not exist." && exit 1

BKP_FOLDER="io_matomo_$(date +%Y-%m-%d_%H-%M-%S)"

# Se o script falhar antes de compactar, remove a pasta de trabalho parcial
# (evita acúmulo de diretórios órfãos io_matomo_* quando o backup aborta).
# Guarda contra BKP_FOLDER vazio para nunca apagar o BKP_PATH inteiro.
trap '[ -n "$BKP_FOLDER" ] && rm -rf "$BKP_PATH/$BKP_FOLDER"' EXIT

echo "Cleaning up old backups (keeping last 7 days + last 4 Sundays)..."

# Política de retenção: mantém os últimos 7 dias + o backup de cada um dos 4
# últimos domingos. Trata tanto os .tar.gz concluídos quanto diretórios
# io_matomo_* órfãos (de execuções que abortaram antes de compactar).
# A data é lida do nome do item: io_matomo_AAAA-MM-DD_HH-MM-SS[.tar.gz]

# Janela diária: últimos 7 dias = hoje + 6 anteriores (meia-noite de 6 dias atrás)
CUTOFF_EPOCH=$(date -d "today -6 days 00:00:00" +%s)

# Os 4 últimos domingos (inclui hoje, caso hoje seja domingo)
DOW=$(date +%w)                                  # 0=domingo .. 6=sábado
BASE_SUNDAY=$(date -d "today -$DOW days" +%Y-%m-%d)
KEEP_SUNDAYS=""
for W in 0 1 2 3; do
  KEEP_SUNDAYS="$KEEP_SUNDAYS $(date -d "$BASE_SUNDAY -$((W * 7)) days" +%Y-%m-%d)"
done

for ENTRY in "$BKP_PATH"/io_matomo_*; do
  [ -e "$ENTRY" ] || continue
  NAME=$(basename "$ENTRY")

  # extrai AAAA-MM-DD do nome; nomes fora do padrão são preservados
  FDATE=$(echo "$NAME" | sed -n 's/^io_matomo_\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\)_.*/\1/p')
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

mkdir -p $BKP_PATH/$BKP_FOLDER/matomo

echo "Running Docker Compose backup process..."

cd $MATOMO_PATH

docker compose exec archive /usr/local/bin/php /app/console --matomo-domain=hit.embrapa.io core:archive

docker compose build --force-rm --no-cache backup

docker compose run --rm --no-deps backup

echo "Copying backup and config files..."

mv $MATOMO_PATH/backup/matomo_*.tar.gz $BKP_PATH/$BKP_FOLDER/matomo/

cp $MATOMO_PATH/.env $BKP_PATH/$BKP_FOLDER/matomo/

# When Matomo is running in dedicated server:

# if ! type docker-backup &> /dev/null; then
#     set +e

#     echo "Starting Docker backup process with 'docker-backup' to all containers..."

#     mkdir -p $BKP_PATH/$BKP_FOLDER/docker

#     cd $BKP_PATH/$BKP_FOLDER/docker

#     docker-backup backup --all --stopped --tar --verbose

#     set -e
# else
#     echo "Command 'docker-backup' has not found! See: https://github.com/muesli/docker-backup"
# fi

echo "Compressing backup folder..."

cd /tmp

tar -czvf $BKP_PATH/$BKP_FOLDER.tar.gz -C $BKP_PATH $BKP_FOLDER

rm -rf $BKP_PATH/$BKP_FOLDER

echo "All done! Backup file at: $BKP_PATH/$BKP_FOLDER.tar.gz"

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
