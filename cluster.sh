#!/bin/sh

HOSTNAME=$(hostname)

echo "Starting embrapa.io backup process to $HOSTNAME..."

type docker > /dev/null 2>&1 || { echo >&2 "Command 'docker' has not found! Aborting."; exit 1; }

type docker-backup > /dev/null 2>&1 || { echo >&2 "Command 'docker-backup' has not found! See: https://github.com/muesli/docker-backup. Aborting."; exit 1; }

set -e

# Backups contêm segredos (dumps de DB, .env, configs) — não podem ficar
# world-readable. Restringe a permissão dos arquivos/pastas criados a seguir.
umask 077

BKP_PATH="/var/opt/embrapa.io/backup"

mkdir -p $BKP_PATH

[ ! -d $BKP_PATH ] && echo "$BKP_PATH does not exist." && exit 1

# Arquivos e pastas gerados antes do umask acima podem ter ficado legíveis por
# qualquer usuário do servidor. Restringe a permissão dos que já existem.
find "$BKP_PATH" -maxdepth 1 -name 'io_cluster_*' -type f ! -perm 600 -exec chmod 600 {} + 2>/dev/null || true
find "$BKP_PATH" -maxdepth 1 -name 'io_cluster_*' -type d ! -perm 700 -exec chmod 700 {} + 2>/dev/null || true

BKP_FOLDER="io_cluster_$(date +%Y-%m-%d_%H-%M-%S)"

# Se o script falhar antes de compactar, remove a pasta de trabalho parcial
# (evita acúmulo de diretórios órfãos io_cluster_* quando o backup aborta).
# Guarda contra BKP_FOLDER vazio para nunca apagar o BKP_PATH inteiro.
trap '[ -n "$BKP_FOLDER" ] && rm -rf "$BKP_PATH/$BKP_FOLDER"' EXIT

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

mkdir -p $BKP_PATH/$BKP_FOLDER/$HOSTNAME

set +e

echo "Starting Docker backup process with 'docker-backup' to all containers..."

cd $BKP_PATH/$BKP_FOLDER/$HOSTNAME

docker-backup backup --all --stopped --tar --verbose
DOCKER_BACKUP_RC=$?

set -e

# Avisa (sem abortar) se o docker-backup falhou — evita empacotar um .tar.gz
# "válido" porém incompleto sem ninguém perceber.
if [ "$DOCKER_BACKUP_RC" -ne 0 ]; then
  echo >&2 "WARNING: 'docker-backup' saiu com código $DOCKER_BACKUP_RC — o backup pode estar incompleto!"
fi

# Backup vazio não é backup: se o 'docker-backup' não gravou nenhum arquivo
# (binário incompatível com a versão do Docker, daemon fora do ar etc.), aborta
# com erro em vez de empacotar um .tar.gz de poucos bytes. As linhas com a
# etiqueta 'io-backup' vão para o journal, de onde o Grafana as lê para alertar.
BKP_ITEMS=$(find "$BKP_PATH/$BKP_FOLDER/$HOSTNAME" -type f | wc -l)

if [ "$BKP_ITEMS" -eq 0 ]; then
  MSG="cluster backup FAILED on $HOSTNAME: 'docker-backup' não gerou nenhum arquivo (código $DOCKER_BACKUP_RC)"
  echo >&2 "ERROR: $MSG"
  logger -t io-backup -p user.err "$MSG" 2>/dev/null || true
  exit 1
fi

echo "Compressing backup folder..."

cd /tmp

tar -czvf $BKP_PATH/$BKP_FOLDER.tar.gz -C $BKP_PATH $BKP_FOLDER

rm -rf $BKP_PATH/$BKP_FOLDER

echo "All done! Backup file at: $BKP_PATH/$BKP_FOLDER.tar.gz"

BKP_SIZE=$(stat -c %s "$BKP_PATH/$BKP_FOLDER.tar.gz" 2>/dev/null || echo 0)

if [ "$DOCKER_BACKUP_RC" -ne 0 ]; then
  logger -t io-backup -p user.warning "cluster backup INCOMPLETE on $HOSTNAME: $BKP_ITEMS arquivos, $BKP_SIZE bytes, 'docker-backup' saiu com código $DOCKER_BACKUP_RC" 2>/dev/null || true
else
  logger -t io-backup "cluster backup OK on $HOSTNAME: $BKP_ITEMS arquivos, $BKP_SIZE bytes" 2>/dev/null || true
fi

echo "Clean up unused images..."

docker builder prune -af --filter "until=24h" || true

docker image prune -af --filter "until=24h" || true
