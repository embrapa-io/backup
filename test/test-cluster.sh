#!/bin/sh

# Teste de integração do cluster.sh: backup e restauração num Docker isolado (Docker dentro de contêiner).
#
# O que faz: sobe um daemon Docker descartável, cria volumes nos formatos que a plataforma usa (pasta local com
#            'type=none', volume comum, anônimo, NFS não montado) e um PostgreSQL recebendo escrita, roda o
#            cluster.sh, apaga tudo, restaura pelos passos do LEIAME.txt e confere os dados.
# Não toca nos contêineres, volumes nem imagens do Docker da máquina além dos que ele mesmo cria (prefixo 'cbt-').
#
# Uso: ./test/test-cluster.sh [versão do Docker, padrão 29]      (ex.: ./test/test-cluster.sh 26)

set -u

VER="${1:-29}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
FAIL=0

D="docker exec cbt-dind docker"
C="docker exec cbt-client"

cleanup () {
  docker rm -fv cbt-dind cbt-client > /dev/null 2>&1
  docker volume rm cbt-run cbt-io cbt-out > /dev/null 2>&1
  docker network rm cbt-net > /dev/null 2>&1
  rm -rf "$TMP"
}

check () {   # check "descrição" "obtido" "esperado"
  if [ "$2" = "$3" ]; then
    echo "  ok     $1"
  else
    echo "  FALHA  $1 (obtido: '$2'; esperado: '$3')"
    FAIL=$((FAIL + 1))
  fi
}

trap cleanup EXIT
cleanup
mkdir -p "$TMP"

echo "== Ambiente: Docker $VER"
docker network create cbt-net > /dev/null
docker run -d --name cbt-dind --privileged --network cbt-net -e DOCKER_TLS_CERTDIR="" \
  -v cbt-run:/var/run -v cbt-io:/var/io "docker:$VER-dind" > /dev/null || { echo "não subiu o daemon de teste"; exit 1; }
for _ in $(seq 1 40); do $D info > /dev/null 2>&1 && break; sleep 2; done
$D version --format '  daemon {{.Server.Version}} (API {{.Server.APIVersion}}, mínima {{.Server.MinAPIVersion}})'

# Cliente: Ubuntu (mesmas ferramentas dos clusters) com o binário do Docker do próprio daemon de teste.
docker cp cbt-dind:/usr/local/bin/docker "$TMP/docker" > /dev/null
printf '#!/bin/sh\necho "JOURNAL: $*" >> /out/journal.log\n' > "$TMP/logger"
chmod +x "$TMP/logger"
docker run -d --name cbt-client --network cbt-net --volumes-from cbt-dind -v cbt-run:/var/run -v cbt-io:/var/io \
  -v cbt-out:/out -v "$TMP/docker:/usr/local/bin/docker:ro" -v "$TMP/logger:/usr/local/sbin/logger:ro" \
  -v "$HERE/cluster.sh:/cluster.sh:ro" ubuntu:24.04 sleep 100000 > /dev/null 2>&1 || { echo "não subiu o cliente de teste"; exit 1; }

echo "== Dados de teste"
# 1. Volume no formato da plataforma: pasta local com type=none (dono 999, link simbólico, arquivo esparso).
docker exec cbt-dind sh -c 'mkdir -p /var/io/proj_app_alpha_data'
$D volume create --driver local --opt type=none --opt device=/var/io/proj_app_alpha_data --opt o=bind proj_app_alpha_data > /dev/null
$D run -d --name proj_app_alpha-web-1 --label com.docker.compose.project=proj_app_alpha -v proj_app_alpha_data:/data alpine sh -c 'echo conteudo > /data/a.txt; mkdir -p /data/sub; echo 123 > /data/sub/b.txt; ln -s a.txt /data/link; chown 999:999 /data/sub/b.txt; truncate -s 50M /data/esparso; sleep 100000' > /dev/null 2>&1
# 2. Banco em volume comum, recebendo escrita durante a cópia.
$D run -d --name proj_app_alpha-db-1 --label com.docker.compose.project=proj_app_alpha -e POSTGRES_PASSWORD=test -v proj_app_alpha_db:/var/lib/postgresql/data postgres:16-alpine > /dev/null 2>&1
# 3. Contêiner parado com volume, volume anônimo, bind mount e volume NFS que não está montado.
$D run --name proj_old_beta-job-1 --label com.docker.compose.project=proj_old_beta -v proj_old_beta_files:/d alpine sh -c 'echo antigo > /d/x.txt' > /dev/null 2>&1
$D run -d --name proj_app_alpha-tmp-1 --label com.docker.compose.project=proj_app_alpha -v /anon -v /etc/hostname:/h:ro alpine sh -c 'echo anonimo > /anon/y.txt; sleep 100000' > /dev/null 2>&1
$D volume create --driver local --opt type=nfs --opt o=addr=10.255.255.1,rw --opt device=:/x proj_nfs_release_unused > /dev/null
# 4. Painel do cluster (fora do padrão de nomes) e volume órfão de uma build: o primeiro fica de fora, o segundo entra.
$D run -d --name portainer -v portainer_data:/data alpine sh -c 'echo painel > /data/p.txt; sleep 100000' > /dev/null 2>&1
$D volume create proj_gone_release_uploads > /dev/null
for _ in $(seq 1 40); do $D exec proj_app_alpha-db-1 psql -U postgres -qtc "select 1" > /dev/null 2>&1 && break; sleep 2; done; sleep 4
$D exec proj_app_alpha-db-1 psql -U postgres -qc "create table t as select g as id, md5(g::text) as v from generate_series(1,300000) g; alter table t add primary key (id); create table marca (momento timestamptz); insert into marca values (now());"
$D exec -d proj_app_alpha-db-1 sh -c 'while true; do psql -U postgres -qc "insert into t select 1000000+(random()*1e9)::int, md5(random()::text) from generate_series(1,3000) on conflict do nothing; update t set v=md5(random()::text) where id % 40 = 0;" > /dev/null 2>&1; done'
sleep 3
echo "  $($D ps -a --format '{{.Names}}' | wc -l | tr -d ' ') contêineres, $($D volume ls -q | wc -l | tr -d ' ') volumes"

echo "== Backup"
STATE_BEFORE=$($D ps -a --format '{{.Names}}={{.State}}' | sort | tr '\n' ' ')
$C sh /cluster.sh > "$TMP/backup.log" 2>&1
check "cluster.sh termina com código 0" "$?" "0"
# Contêiner parado continua parado e contêiner em execução continua em execução (sem reinício).
check "estado dos contêineres não mudou" "$($D ps -a --format '{{.Names}}={{.State}}' | sort | tr '\n' ' ')" "$STATE_BEFORE"
check "nenhum contêiner foi reiniciado" "$($D inspect --format '{{.RestartCount}}' proj_app_alpha-web-1 proj_app_alpha-db-1 proj_app_alpha-tmp-1 | tr '\n' ' ')" "0 0 0 "
echo "  estados: $STATE_BEFORE"
grep -E '^(Result|ERROR|WARNING)' "$TMP/backup.log" | sed 's/^/  /'
$C sh -c 'cat /out/journal.log 2>/dev/null' | sed 's/^/  /'
ARCHIVE=$($C sh -c 'ls /var/opt/embrapa.io/backup/io_cluster_*.tar.gz 2>/dev/null | tail -1')
check "gerou um arquivo io_cluster_*.tar.gz" "$([ -n "$ARCHIVE" ] && echo sim || echo não)" "sim"
check "arquivo com permissão 600" "$($C stat -c %a "$ARCHIVE")" "600"
$C sh -c "mkdir -p /out/x && tar -xzf '$ARCHIVE' -C /out/x && mv /out/x/io_cluster_*/* /out/x/r"
echo "  manifesto:"; $C sh -c 'grep -v "^#" /out/x/r/manifest.txt' | sed -E 's/^([0-9a-f]{12})[0-9a-f]{52}/\1…/; s/^/    /'
check "configuração dos contêineres gravada" "$($C sh -c 'grep -c "\"Id\"" /out/x/r/containers.json')" "4"
check "bind mount listado, não copiado" "$($C sh -c 'grep -c "/etc/hostname" /out/x/r/bind-mounts.txt')" "1"
check "volume NFS não montado foi ignorado" "$($C sh -c 'grep -c "^proj_nfs_release_unused|.*ignorado" /out/x/r/manifest.txt')" "1"
check "volume do painel ficou fora do backup" "$($C sh -c 'grep -c "^portainer_data|.*fora do backup" /out/x/r/manifest.txt; ls /out/x/r/volumes | grep -c portainer' | tr '\n' ' ')" "1 0 "
check "contêiner do painel listado como excluído" "$($C sh -c 'cat /out/x/r/excluded-containers.txt' | tr '\n' ' ')" "portainer "
check "configuração do painel não foi gravada" "$($C sh -c 'grep -c portainer /out/x/r/containers.json')" "0"
check "volume anônimo de uma build entrou" "$($C sh -c 'ls /out/x/r/volumes | grep -cE "^[0-9a-f]{64}\.tar$"')" "1"
check "volume órfão com nome de build entrou" "$($C sh -c 'ls /out/x/r/volumes | grep -c proj_gone_release_uploads')" "1"
check "nenhum volume com falha" "$($C sh -c 'grep -c "FALHOU" /out/x/r/manifest.txt')" "0"
ROWS_AFTER_BACKUP=$($D exec proj_app_alpha-db-1 psql -U postgres -qtAc 'select count(*) from t')

echo "== Apaga tudo"
$D rm -f proj_app_alpha-web-1 proj_app_alpha-db-1 proj_old_beta-job-1 proj_app_alpha-tmp-1 portainer > /dev/null 2>&1
$D volume rm proj_app_alpha_data proj_app_alpha_db proj_old_beta_files > /dev/null 2>&1
docker exec cbt-dind sh -c 'rm -rf /var/io/proj_app_alpha_data'
check "contêineres removidos" "$($D ps -aq | wc -l | tr -d ' ')" "0"

echo "== Restauração (passos do LEIAME.txt)"
docker exec cbt-dind sh -c 'mkdir -p /var/io/proj_app_alpha_data'
$D volume create --driver local --opt type=none --opt device=/var/io/proj_app_alpha_data --opt o=bind proj_app_alpha_data > /dev/null
$D volume create proj_app_alpha_db > /dev/null
$D volume create proj_old_beta_files > /dev/null
$C sh -c 'tar --numeric-owner -xpf /out/x/r/volumes/proj_app_alpha_data.tar -C /var/io/proj_app_alpha_data
          tar --numeric-owner -xpf /out/x/r/volumes/proj_app_alpha_db.tar -C /var/lib/docker/volumes/proj_app_alpha_db/_data
          tar --numeric-owner -xpf /out/x/r/volumes/proj_old_beta_files.tar -C /var/lib/docker/volumes/proj_old_beta_files/_data'
$D run -d --name proj_app_alpha-web-1 --label com.docker.compose.project=proj_app_alpha -v proj_app_alpha_data:/data alpine sleep 100000 > /dev/null 2>&1
check "arquivo comum restaurado" "$($D exec proj_app_alpha-web-1 cat /data/a.txt)" "conteudo"
check "subpasta restaurada" "$($D exec proj_app_alpha-web-1 cat /data/sub/b.txt)" "123"
check "dono numérico preservado" "$($D exec proj_app_alpha-web-1 stat -c %u:%g /data/sub/b.txt)" "999:999"
check "link simbólico preservado" "$($D exec proj_app_alpha-web-1 readlink /data/link)" "a.txt"
check "arquivo esparso com o tamanho certo" "$($D exec proj_app_alpha-web-1 stat -c %s /data/esparso)" "52428800"
check "volume de contêiner parado restaurado" "$($D run --rm -v proj_old_beta_files:/d alpine cat /d/x.txt)" "antigo"
$D run -d --name proj_app_alpha-db-1 --label com.docker.compose.project=proj_app_alpha -e POSTGRES_PASSWORD=test -v proj_app_alpha_db:/var/lib/postgresql/data postgres:16-alpine > /dev/null 2>&1
for _ in $(seq 1 45); do $D exec proj_app_alpha-db-1 psql -U postgres -qtc "select 1" > /dev/null 2>&1 && break; sleep 2; done
ROWS=$($D exec proj_app_alpha-db-1 psql -U postgres -qtAc 'select count(*) from t' 2> /dev/null)
SCAN=$($D exec proj_app_alpha-db-1 psql -U postgres -qtAc 'select count(*) from (select md5(string_agg(v, chr(10))) from t) s' 2> /dev/null)
echo "  banco copiado em uso: $($D logs proj_app_alpha-db-1 2>&1 | grep -c 'automatic recovery') recuperação automática ao subir"
check "banco abriu depois da restauração" "$([ -n "$ROWS" ] && echo sim || echo não)" "sim"
check "tabela lida por inteiro sem erro" "$SCAN" "1"
check "linhas restauradas: pelo menos as 300 mil iniciais e no máximo as do fim do backup" \
  "$([ "${ROWS:-0}" -ge 300000 ] && [ "${ROWS:-0}" -le "$ROWS_AFTER_BACKUP" ] && echo sim || echo "não ($ROWS de $ROWS_AFTER_BACKUP)")" "sim"
echo "  linhas no banco restaurado: $ROWS (no fim do backup havia $ROWS_AFTER_BACKUP)"

echo "== BACKUP_ALL=1 copia também o que está fora do padrão"
$D run -d --name portainer -v portainer_data:/data alpine sleep 100000 > /dev/null 2>&1
$C sh -c 'rm -f /var/opt/embrapa.io/backup/io_cluster_*.tar.gz; BACKUP_ALL=1 sh /cluster.sh > /out/all.log 2>&1; rm -rf /out/y; mkdir -p /out/y && tar -xzf /var/opt/embrapa.io/backup/io_cluster_*.tar.gz -C /out/y'
check "volume do painel copiado com BACKUP_ALL=1" "$($C sh -c 'ls /out/y/io_cluster_*/*/volumes | grep -c portainer_data')" "1"

echo "== Docker fora do ar vira erro"
docker exec cbt-dind sh -c 'kill $(cat /var/run/docker.pid) 2>/dev/null'; sleep 4
$C sh /cluster.sh > "$TMP/down.log" 2>&1
check "cluster.sh sai com código 1" "$?" "1"
check "não deixou arquivo novo" "$($C sh -c 'ls /var/opt/embrapa.io/backup | wc -l' | tr -d ' ')" "1"
$C sh -c 'tail -1 /out/journal.log' | sed 's/^/  /'

echo
if [ "$FAIL" -eq 0 ]; then echo "TUDO CERTO (Docker $VER)"; else echo "$FAIL verificação(ões) com FALHA (Docker $VER)"; fi
exit "$FAIL"
