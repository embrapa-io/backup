#!/bin/sh

# Cópia do arquivo de backup do dia para um ou mais destinos S3 (cópias fora do servidor).
#
# O que faz: envia o .tar.gz recém-gerado a cada destino listado no .env do repositório, com o rclone, e confere o
#            tamanho gravado. Em cada destino o arquivo vai para <bucket>/<classe>/<servidor>/<arquivo>, em que a
#            classe é yearly, monthly, weekly ou daily: o primeiro backup do ano, do mês e da semana ISO sobe de
#            classe; os demais são daily. Quem apaga é o próprio S3, por regra de expiração de cada classe.
# O que NÃO faz: não apaga nada no bucket (a chave do servidor nem tem essa permissão), não interrompe o backup
#            local se o envio falhar e não faz nada se o .env não existir ou não tiver destino com chave.
# Destinos: nenhum configurado, nada é enviado; um, vai para ele; dois ou mais, um depois do outro, na ordem de
#            S3_TARGETS, e a falha de um não impede o seguinte.
# Resultado: uma linha por destino no journal, etiqueta 'io-backup' ("s3 copy OK|FAILED on <host>: ..."), de onde
#            o Grafana lê para alertar.
#
# Uso, no fim de um script de backup (POSIX sh), com SELF_DIR = pasta deste repositório:
#   . "$SELF_DIR/lib/s3.sh"
#   s3_copy "$BKP_PATH/$BKP_FOLDER.tar.gz" || true
# Com S3_SKIP=1 (opção --no-s3 dos scripts), nada é enviado.
#
# Configuração: .env na raiz do repositório (modelo em .env.example), do mesmo dono do processo e com modo 600.

s3_report () {
  logger -t io-backup -p "$1" "$2" 2> /dev/null || true
}

# Data (AAAA-MM-DD) no nome 'io_<serviço>_AAAA-MM-DD_HH-MM-SS.tar.gz'; vazio se o nome não segue o padrão.
s3_name_date () {
  printf '%s\n' "$1" | sed -n 's/.*_\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\)_[0-9][0-9]-[0-9][0-9]-[0-9][0-9]\.tar\.gz$/\1/p'
}

# rclone com o remote 'IOS3' só por variáveis de ambiente: nenhuma chave em arquivo do rclone nem em argumento.
s3_rclone () {
  env RCLONE_CONFIG=/dev/null \
      RCLONE_CONFIG_IOS3_TYPE=s3 \
      RCLONE_CONFIG_IOS3_PROVIDER=Other \
      RCLONE_CONFIG_IOS3_ENDPOINT="$S3C_ENDPOINT" \
      RCLONE_CONFIG_IOS3_REGION="${S3C_REGION:-us-east-1}" \
      RCLONE_CONFIG_IOS3_ACCESS_KEY_ID="$S3C_ACCESS" \
      RCLONE_CONFIG_IOS3_SECRET_ACCESS_KEY="$S3C_SECRET" \
      RCLONE_S3_NO_CHECK_BUCKET=true \
      rclone "$@"
}

# Nomes já gravados numa classe, um por linha. Código 0 também quando a pasta ainda não existe.
s3_list () {
  S3L_OUT=$(s3_rclone lsf --files-only "IOS3:$S3C_BUCKET/$1/$S3_SERVER/" 2> /dev/null)
  S3L_RC=$?
  if [ "$S3L_RC" -ne 0 ] && [ "$S3L_RC" -ne 3 ]; then
    return 1
  fi
  printf '%s\n' "$S3L_OUT"
}

# Classe do arquivo de data $1 no destino corrente: o primeiro do ano, do mês e da semana ISO sobe de classe.
# Se a listagem do bucket falhar, decide pelo calendário (1º de janeiro, dia 1º, domingo).
s3_class () {
  S3K_DATE="$1"
  S3K_YEAR=${S3K_DATE%%-*}
  S3K_MONTH=${S3K_DATE%-*}
  S3K_WEEK=$(date -d "$S3K_DATE" +%G-%V 2> /dev/null)

  if S3K_Y=$(s3_list yearly) && S3K_M=$(s3_list monthly) && S3K_W=$(s3_list weekly) && [ -n "$S3K_WEEK" ]; then
    if ! printf '%s\n' "$S3K_Y" | grep -q "_${S3K_YEAR}-"; then
      echo yearly
      return 0
    fi
    if ! printf '%s\n%s\n' "$S3K_Y" "$S3K_M" | grep -q "_${S3K_MONTH}-"; then
      echo monthly
      return 0
    fi
    for S3K_NAME in $S3K_Y $S3K_M $S3K_W; do
      S3K_D=$(s3_name_date "$S3K_NAME")
      [ -n "$S3K_D" ] || continue
      if [ "$(date -d "$S3K_D" +%G-%V 2> /dev/null)" = "$S3K_WEEK" ]; then
        echo daily
        return 0
      fi
    done
    echo weekly
    return 0
  fi

  case "$S3K_DATE" in
    *-01-01) echo yearly ;;
    *-01) echo monthly ;;
    *) if [ "$(date -d "$S3K_DATE" +%u 2> /dev/null)" = "7" ]; then echo weekly; else echo daily; fi ;;
  esac
}

s3_copy () {
  S3C_FILE="$1"
  S3C_ENV="${S3_ENV_FILE:-${SELF_DIR:-.}/.env}"
  S3C_HOST=$(hostname)

  if [ "${S3_SKIP:-0}" = "1" ]; then
    echo "S3 copy: skipped by --no-s3 (local backup only)."
    return 0
  fi

  if [ ! -f "$S3C_ENV" ]; then
    echo "S3 copy: not configured ('$S3C_ENV' not found), skipping."
    return 0
  fi

  # Tudo num subshell: as variáveis do .env não vazam para o script de backup, e nada aqui o interrompe.
  (
    set +e

    fail () {
      echo >&2 "ERROR: s3 copy FAILED on $S3C_HOST: $1"
      s3_report user.err "s3 copy FAILED on $S3C_HOST: $1"
    }

    # O .env guarda as chaves: só o dono do processo pode ler.
    S3C_PERM=$(stat -c '%a' "$S3C_ENV" 2> /dev/null)
    S3C_OWNER=$(stat -c '%u' "$S3C_ENV" 2> /dev/null)
    case "$S3C_PERM" in
      600|400) ;;
      *) fail "'$S3C_ENV' com modo $S3C_PERM (use chmod 600)"; exit 1 ;;
    esac
    if [ "$S3C_OWNER" != "$(id -u)" ]; then
      fail "'$S3C_ENV' pertence a outro usuário"
      exit 1
    fi

    # shellcheck disable=SC1090
    . "$S3C_ENV"

    S3C_NAME=$(basename "$S3C_FILE")
    S3C_DATE=$(s3_name_date "$S3C_NAME")
    [ -n "$S3C_DATE" ] || S3C_DATE=$(date +%Y-%m-%d)

    # Conexões em paralelo no envio em partes. Mais conexões compensam um enlace com perda de pacotes, ao custo de
    # memória (conexões x tamanho da parte).
    S3C_CONC="${S3_UPLOAD_CONCURRENCY:-4}"
    case "$S3C_CONC" in
      ''|*[!0-9]*|0*|???*)
        echo >&2 "WARNING: S3_UPLOAD_CONCURRENCY='$S3C_CONC' inválido (use de 1 a 99); usando 4."
        S3C_CONC=4
        ;;
    esac

    S3C_RC=0
    S3C_USED=0

    # Destinos separados por vírgula (espaço também é aceito).
    for S3C_TARGET in $(printf '%s' "${S3_TARGETS:-}" | tr ',' ' '); do
      case "$S3C_TARGET" in
        *[!A-Z0-9_]*) fail "destino '$S3C_TARGET' inválido em S3_TARGETS (use maiúsculas, dígitos e _)"; S3C_RC=1; continue ;;
      esac

      eval "S3C_ENDPOINT=\${S3_${S3C_TARGET}_ENDPOINT:-}"
      eval "S3C_BUCKET=\${S3_${S3C_TARGET}_BUCKET:-}"
      eval "S3C_REGION=\${S3_${S3C_TARGET}_REGION:-}"
      eval "S3C_ACCESS=\${S3_${S3C_TARGET}_ACCESS_KEY:-}"
      eval "S3C_SECRET=\${S3_${S3C_TARGET}_SECRET_KEY:-}"

      # Destino sem chave nem segredo não está configurado: fica de fora, sem erro.
      if [ -z "$S3C_ACCESS" ] && [ -z "$S3C_SECRET" ]; then
        echo "S3 copy: target $S3C_TARGET not configured, skipping."
        continue
      fi
      if [ -z "$S3C_ENDPOINT" ] || [ -z "$S3C_BUCKET" ] || [ -z "$S3C_ACCESS" ] || [ -z "$S3C_SECRET" ]; then
        fail "$S3C_TARGET: faltam variáveis S3_${S3C_TARGET}_* no .env"
        S3C_RC=1
        continue
      fi
      case "$S3C_BUCKET" in
        *[!a-z0-9.-]*) fail "$S3C_TARGET: nome de bucket inválido"; S3C_RC=1; continue ;;
      esac

      # A partir daqui há ao menos um destino configurado: o resto da configuração passa a ser obrigatório.
      if [ "$S3C_USED" -eq 0 ]; then
        S3C_USED=1
        case "${S3_SERVER:-}" in
          ''|*[!a-z0-9.-]*|.*|*.|*..*) fail "S3_SERVER vazio ou inválido (use o nome do servidor, como core.embrapa.io)"; exit 1 ;;
        esac
        if ! command -v rclone > /dev/null 2>&1; then
          fail "o comando 'rclone' não está instalado"
          exit 1
        fi
        if [ ! -s "$S3C_FILE" ]; then
          fail "arquivo '$S3C_FILE' ausente ou vazio"
          exit 1
        fi
        S3C_SIZE=$(stat -c '%s' "$S3C_FILE")
      fi

      S3C_CLASS=$(s3_class "$S3C_DATE")
      S3C_DEST="IOS3:$S3C_BUCKET/$S3C_CLASS/$S3_SERVER/$S3C_NAME"
      S3C_START=$(date +%s)

      echo "S3 copy: sending '$S3C_NAME' to $S3C_TARGET ($S3C_CLASS, parts of ${S3_CHUNK_SIZE:-64M}, $S3C_CONC connections)..."

      # O rclone mostra o andamento a cada minuto e os erros; as chaves vão por variável de ambiente e não aparecem.
      # Arquivo maior que uma parte vai em partes, com S3C_CONC conexões em paralelo.
      # shellcheck disable=SC2086
      if ! s3_rclone copyto "$S3C_FILE" "$S3C_DEST" \
          --s3-chunk-size "${S3_CHUNK_SIZE:-64M}" --s3-upload-cutoff "${S3_CHUNK_SIZE:-64M}" \
          --s3-upload-concurrency "$S3C_CONC" \
          --retries 3 --low-level-retries 10 --contimeout 30s --timeout 5m \
          --stats 1m --stats-one-line --stats-log-level NOTICE \
          ${S3_BWLIMIT:+--bwlimit "$S3_BWLIMIT"}; then
        fail "$S3C_TARGET: o envio de '$S3C_NAME' falhou"
        S3C_RC=1
        continue
      fi

      S3C_REMOTE=$(s3_rclone lsf --format s "$S3C_DEST" 2> /dev/null | head -n 1)
      if [ "$S3C_REMOTE" != "$S3C_SIZE" ]; then
        fail "$S3C_TARGET: tamanho gravado ('$S3C_REMOTE') difere do local ($S3C_SIZE) em '$S3C_NAME'"
        S3C_RC=1
        continue
      fi

      S3C_MSG="s3 copy OK on $S3C_HOST: $S3C_NAME to $S3C_TARGET ($S3C_CLASS, $S3C_SIZE bytes, $(( $(date +%s) - S3C_START ))s)"
      echo "$S3C_MSG"
      s3_report user.info "$S3C_MSG"
    done

    if [ "$S3C_USED" -eq 0 ] && [ "$S3C_RC" -eq 0 ]; then
      echo "S3 copy: no target configured in '$S3C_ENV', skipping."
    fi

    exit "$S3C_RC"
  )
}
