#!/bin/sh

# Teste de integração do lib/s3.sh: envio a um S3 descartável (Silo, o mesmo servidor do s3.embrapa.io).
#
# O que faz: sobe um Silo de teste, cria o bucket com trava e as regras de expiração descritas no README, cria uma
#            chave por servidor com a política de s3/policy.json e, de um contêiner Ubuntu com o rclone do apt,
#            confere: sem .env nada é enviado; .env legível por outros é recusado; a classe de cada arquivo
#            (yearly, monthly, weekly, daily); envio em partes; dois destinos com um deles falhando; e que a chave
#            do servidor não apaga, não lê o prefixo de outro servidor e que nem o administrador apaga uma versão
#            travada.
# Não toca em nada da máquina além do que ele mesmo cria (prefixo 's3t-'). As chaves são geradas na hora.
#
# Uso: ./test/test-s3.sh [versão do Ubuntu, padrão 22.04]      (ex.: ./test/test-s3.sh 24.04)

set -u

UBUNTU="${1:-22.04}"
SILO_IMAGE="pgsty/silo:RELEASE.2026-10-18T00-00-00Z"
HERE=$(cd "$(dirname "$0")/.." && pwd)
FAIL=0

rand () { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

ROOT_USER="root$(rand | cut -c1-6)"
ROOT_PASS=$(rand)
CORE_KEY="core$(rand | cut -c1-8)"
CORE_SECRET=$(rand)
GIT_KEY="gitlab$(rand | cut -c1-8)"
GIT_SECRET=$(rand)

M="docker exec -e MC_HOST_silo=http://$ROOT_USER:$ROOT_PASS@127.0.0.1:9000 s3t-silo mc"
C="docker exec s3t-client"

cleanup () {
  docker rm -fv s3t-silo s3t-client > /dev/null 2>&1
  docker network rm s3t-net > /dev/null 2>&1
}

check () {   # check "descrição" "obtido" "esperado"
  if [ "$2" = "$3" ]; then
    echo "  ok     $1"
  else
    echo "  FALHA  $1 (obtido: '$2'; esperado: '$3')"
    FAIL=$((FAIL + 1))
  fi
}

has () {   # has "descrição" "texto" "trecho esperado"
  case "$2" in
    *"$3"*) echo "  ok     $1" ;;
    *) echo "  FALHA  $1 (não achei '$3' em: $(printf '%s' "$2" | tail -n 3 | cut -c1-200))"; FAIL=$((FAIL + 1)) ;;
  esac
}

exists () {   # exists "classe/servidor/arquivo" → sim|não
  if $M stat "silo/platform/$1" > /dev/null 2>&1; then echo sim; else echo não; fi
}

write_env () {   # write_env ARQUIVO SERVIDOR CHAVE SEGREDO [destinos extras já no formato do .env]
  printf '%s\n' "S3_SERVER=$2" "S3_TARGETS=${6:-SEDE}" \
    "S3_SEDE_ENDPOINT=http://s3t-silo:9000" "S3_SEDE_BUCKET=platform" \
    "S3_SEDE_ACCESS_KEY=$3" "S3_SEDE_SECRET_KEY=$4" "S3_CHUNK_SIZE=5M" ${5:-} \
    | docker exec -i s3t-client sh -c "umask 077; cat > $1"
}

copy () {   # copy ARQUIVO_ENV ARQUIVO → saída e 'rc=N'
  $C sh -c "SELF_DIR=/repo; export S3_ENV_FILE=$1; . /repo/lib/s3.sh; s3_copy $2; echo rc=\$?" 2>&1
}

make () {   # make NOME [bytes]
  $C sh -c "head -c ${2:-2048} /dev/urandom > /w/$1"
}

trap cleanup EXIT
cleanup

echo "== Ambiente: Silo e Ubuntu $UBUNTU"
docker network create s3t-net > /dev/null
docker run -d --name s3t-silo --network s3t-net -e MINIO_ROOT_USER="$ROOT_USER" -e MINIO_ROOT_PASSWORD="$ROOT_PASS" \
  "$SILO_IMAGE" server /data > /dev/null || { echo "não subiu o Silo de teste"; exit 1; }
docker run -d --name s3t-client --network s3t-net -v "$HERE:/repo:ro" "ubuntu:$UBUNTU" sleep 3600 > /dev/null \
  || { echo "não subiu o cliente de teste"; exit 1; }
$C sh -c "apt-get update -qq > /dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq rclone > /dev/null 2>&1; mkdir -p /w"
echo "  rclone: $($C rclone version 2> /dev/null | head -n 1)"

i=0
until $M ready silo > /dev/null 2>&1; do
  i=$((i + 1)); [ "$i" -gt 30 ] && { echo "o Silo de teste não ficou pronto"; exit 1; }
  sleep 1
done

echo "== Bucket, trava, expiração e chaves (os comandos do README)"
$M mb --with-lock --with-versioning silo/platform > /dev/null
$M retention set --default governance 14d silo/platform > /dev/null
$M ilm rule add --prefix "daily/" --expire-days 7 --noncurrent-expire-days 7 silo/platform > /dev/null
$M ilm rule add --prefix "weekly/" --expire-days 35 --noncurrent-expire-days 30 silo/platform > /dev/null
$M ilm rule add --prefix "monthly/" --expire-days 100 --noncurrent-expire-days 30 silo/platform > /dev/null
$M ilm rule add --prefix "yearly/" --expire-days 740 --noncurrent-expire-days 30 silo/platform > /dev/null
$M ilm rule add --expire-delete-marker silo/platform > /dev/null
check "cinco regras de expiração no bucket" "$($M ilm rule ls --json silo/platform 2> /dev/null | grep -o '"ID"' | wc -l | tr -d ' ')" "5"

for S in core.embrapa.io git.embrapa.io; do
  sed -e "s/BUCKET/platform/g" -e "s/SERVER/$S/g" "$HERE/s3/policy.json" \
    | docker exec -i s3t-silo sh -c "cat > /tmp/$S.json"
  $M admin policy create silo "platform-${S%%.*}" "/tmp/$S.json" > /dev/null
done
$M admin user add silo "$CORE_KEY" "$CORE_SECRET" > /dev/null
$M admin user add silo "$GIT_KEY" "$GIT_SECRET" > /dev/null
$M admin policy attach silo platform-core --user "$CORE_KEY" > /dev/null
$M admin policy attach silo platform-git --user "$GIT_KEY" > /dev/null

echo "== Sem configuração e configuração insegura"
make io_test_2026-12-02_06-25-01.tar.gz
OUT=$(copy /w/none.env /w/io_test_2026-12-02_06-25-01.tar.gz)
has "sem .env: nada é enviado" "$OUT" "not configured"
has "sem .env: não é erro" "$OUT" "rc=0"

write_env /w/core.env core.embrapa.io "$CORE_KEY" "$CORE_SECRET"
$C chmod 644 /w/core.env
OUT=$(copy /w/core.env /w/io_test_2026-12-02_06-25-01.tar.gz)
has ".env legível por outros é recusado" "$OUT" "com modo 644"
check ".env recusado: nada foi enviado" "$(exists yearly/core.embrapa.io/io_test_2026-12-02_06-25-01.tar.gz)" "não"
$C chmod 600 /w/core.env

$C sh -c "cp /repo/.env.example /w/blank.env && chmod 600 /w/blank.env"
OUT=$(copy /w/blank.env /w/io_test_2026-12-02_06-25-01.tar.gz)
has ".env sem nenhuma chave: nada é enviado" "$OUT" "no target configured"
has ".env sem nenhuma chave: não é erro" "$OUT" "rc=0"

write_env /w/one.env core.embrapa.io "$CORE_KEY" "$CORE_SECRET" \
  "S3_CNPGC_ENDPOINT=http://s3t-silo:9000 S3_CNPGC_BUCKET=platform S3_CNPGC_ACCESS_KEY= S3_CNPGC_SECRET_KEY=" "SEDE,CNPGC"
make io_one_2025-06-10_06-25-01.tar.gz
OUT=$(copy /w/one.env /w/io_one_2025-06-10_06-25-01.tar.gz)
has "um destino com chave e outro sem: envia ao configurado" "$OUT" "to SEDE ("
has "um destino com chave e outro sem: o outro fica de fora" "$OUT" "target CNPGC not configured"
has "um destino com chave e outro sem: não é erro" "$OUT" "rc=0"

write_env /w/badname.env ../core "$CORE_KEY" "$CORE_SECRET"
OUT=$(copy /w/badname.env /w/io_test_2026-12-02_06-25-01.tar.gz)
has "S3_SERVER com caminho é recusado" "$OUT" "S3_SERVER vazio ou inválido"

OUT=$($C sh -c "SELF_DIR=/repo; export S3_ENV_FILE=/w/core.env; S3_SKIP=1; . /repo/lib/s3.sh; s3_copy /w/io_test_2026-12-02_06-25-01.tar.gz; echo rc=\$?" 2>&1)
has "--no-s3: nada é enviado, mesmo com destino configurado" "$OUT" "skipped by --no-s3"
check "--no-s3: o arquivo não foi ao bucket" "$(exists yearly/core.embrapa.io/io_test_2026-12-02_06-25-01.tar.gz)" "não"

echo "== Classe de cada arquivo"
for PAIR in 2026-12-02:yearly 2026-12-03:daily 2026-12-07:weekly 2026-12-08:daily 2027-01-01:yearly \
            2027-01-02:daily 2027-01-04:weekly 2027-02-01:monthly 2027-02-02:daily; do
  D=${PAIR%%:*}; K=${PAIR##*:}
  F="io_test_${D}_06-25-01.tar.gz"
  make "$F"
  OUT=$(copy /w/core.env "/w/$F")
  has "$D: envio registrado como OK" "$OUT" "s3 copy OK on"
  check "$D vai para $K" "$(exists "$K/core.embrapa.io/$F")" "sim"
done

echo "== Classe pelo calendário quando a listagem falha"
CAL=$($C sh -c '. /repo/lib/s3.sh; s3_list () { return 1; }; for d in 2027-01-01 2027-03-01 2026-12-06 2026-12-02; do printf "%s " "$(s3_class $d)"; done')
check "1º de janeiro, dia 1º, domingo e dia comum" "$CAL" "yearly monthly weekly daily "

echo "== Envio em partes (12 MB, partes de 5 MB)"
make io_test_2027-02-03_06-25-01.tar.gz 12582912
OUT=$(copy /w/core.env /w/io_test_2027-02-03_06-25-01.tar.gz)
has "arquivo em partes: OK com o tamanho conferido" "$OUT" "12582912 bytes"
has "padrão de 4 conexões" "$OUT" "parts of 5M, 4 connections"

echo "== Conexões em paralelo (S3_UPLOAD_CONCURRENCY)"
write_env /w/conc.env core.embrapa.io "$CORE_KEY" "$CORE_SECRET" "S3_UPLOAD_CONCURRENCY=16"
make io_test_2027-02-04_06-25-01.tar.gz 31457280
OUT=$(copy /w/conc.env /w/io_test_2027-02-04_06-25-01.tar.gz)
has "16 conexões: usadas no envio" "$OUT" "parts of 5M, 16 connections"
has "16 conexões: OK com o tamanho conferido" "$OUT" "31457280 bytes"
write_env /w/conc.env core.embrapa.io "$CORE_KEY" "$CORE_SECRET" "S3_UPLOAD_CONCURRENCY=muitas"
make io_test_2027-02-05_06-25-01.tar.gz
OUT=$(copy /w/conc.env /w/io_test_2027-02-05_06-25-01.tar.gz)
has "valor inválido: avisa e usa 4" "$OUT" "inválido (use de 1 a 99); usando 4"
has "valor inválido: o envio acontece" "$OUT" "s3 copy OK"

echo "== Dois destinos, um deles com a chave errada"
write_env /w/two.env core.embrapa.io "$CORE_KEY" "$CORE_SECRET" \
  "S3_BAD_ENDPOINT=http://s3t-silo:9000 S3_BAD_BUCKET=platform S3_BAD_ACCESS_KEY=$CORE_KEY S3_BAD_SECRET_KEY=errada" "BAD,SEDE"
make io_test_2027-02-04_06-25-01.tar.gz
OUT=$(copy /w/two.env /w/io_test_2027-02-04_06-25-01.tar.gz)
has "destino com chave errada: FAILED" "$OUT" "s3 copy FAILED on"
has "o outro destino recebe mesmo assim" "$OUT" "to SEDE (daily"
has "o resultado geral é erro" "$OUT" "rc=1"

echo "== O que a chave do servidor não pode"
R="env RCLONE_CONFIG=/dev/null RCLONE_CONFIG_T_TYPE=s3 RCLONE_CONFIG_T_PROVIDER=Other RCLONE_CONFIG_T_ENDPOINT=http://s3t-silo:9000 RCLONE_CONFIG_T_REGION=us-east-1 RCLONE_CONFIG_T_ACCESS_KEY_ID=$CORE_KEY RCLONE_CONFIG_T_SECRET_ACCESS_KEY=$CORE_SECRET RCLONE_S3_NO_CHECK_BUCKET=true rclone"
$C sh -c "$R deletefile T:platform/yearly/core.embrapa.io/io_test_2026-12-02_06-25-01.tar.gz" > /dev/null 2>&1
check "apagar com a chave do servidor: recusado" "$(exists yearly/core.embrapa.io/io_test_2026-12-02_06-25-01.tar.gz)" "sim"

write_env /w/gitlab.env git.embrapa.io "$GIT_KEY" "$GIT_SECRET"
make io_gitlab_2026-12-02_06-25-01.tar.gz
OUT=$(copy /w/gitlab.env /w/io_gitlab_2026-12-02_06-25-01.tar.gz)
has "outro servidor envia com a própria chave" "$OUT" "s3 copy OK on"
if $C sh -c "$R cat T:platform/yearly/git.embrapa.io/io_gitlab_2026-12-02_06-25-01.tar.gz" > /dev/null 2>&1; then X=leu; else X=recusado; fi
check "ler o prefixo de outro servidor: recusado" "$X" "recusado"
if $C sh -c "$R lsf T:platform/yearly/git.embrapa.io/" > /dev/null 2>&1; then X=listou; else X=recusado; fi
check "listar o prefixo de outro servidor: recusado" "$X" "recusado"
$C sh -c "head -c 64 /dev/urandom > /w/x; $R copyto /w/x T:platform/yearly/git.embrapa.io/x" > /dev/null 2>&1
check "gravar no prefixo de outro servidor: recusado" "$(exists yearly/git.embrapa.io/x)" "não"

echo "== Trava: nem o administrador apaga a versão"
$M rm --versions --force silo/platform/yearly/core.embrapa.io/io_test_2026-12-02_06-25-01.tar.gz > /dev/null 2>&1
VERS=$($M ls --versions silo/platform/yearly/core.embrapa.io/ 2> /dev/null | grep "io_test_2026-12-02_06-25-01.tar.gz" | grep -c "PUT" | tr -d ' ')
check "a versão travada continua no bucket" "$([ "$VERS" -ge 1 ] && echo sim || echo não)" "sim"

echo
if [ "$FAIL" -eq 0 ]; then
  echo "TUDO OK (Ubuntu $UBUNTU)"
else
  echo "$FAIL FALHA(S) (Ubuntu $UBUNTU)"
fi
exit "$FAIL"
