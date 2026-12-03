# backup

Scripts de backup dos servidores do Embrapa I/O. Cada script gera um arquivo
`io_<serviço>_AAAA-MM-DD_HH-MM-SS.tar.gz` em `/var/opt/embrapa.io/backup`, com retenção local de 7 dias mais 4
domingos.

| Script | Servidor |
| --- | --- |
| `core.sh` | servidor central |
| `gitlab.sh` | GitLab |
| `matomo.sh` | Matomo |
| `sentry.sh` | Sentry |
| `cluster.sh` | clusters de aplicações (cópia de cortesia) |

## Cópia para fora do servidor (S3)

Todos os scripts enviam o arquivo do dia aos destinos S3 do `.env` deste repositório, pelo `lib/s3.sh`.

- **Nenhum destino configurado** (sem `.env`, ou `.env` sem chave): fazem só o backup local.
- **Um destino com chave:** o envio vai para ele.
- **Dois ou mais:** um depois do outro, na ordem de `S3_TARGETS`. A falha de um não impede o seguinte.

- **Só o backup local, mesmo com destinos configurados:** `sh core.sh --no-s3`. Serve para o backup rápido antes de
  um deploy ou de uma atualização; o envio fica para a execução agendada.

- **Quem envia:** o próprio script, com o `rclone` do sistema. Não há contêiner.
- **Onde fica:** `<bucket>/<classe>/<servidor>/<arquivo>`, com o nome completo do servidor (`git.embrapa.io`).
- **Classe:** o primeiro backup do ano vai para `yearly`, o primeiro do mês para `monthly`, o primeiro da semana ISO
  para `weekly` e os demais para `daily`. Cada arquivo sobe uma vez só.
- **Quem apaga:** o próprio S3, pela regra de expiração de cada classe. O script nunca apaga, e a chave do servidor
  não tem essa permissão.
- **Falha no envio:** não desfaz o backup local. Cada destino grava uma linha no journal, etiqueta `io-backup`:
  `s3 copy OK on <host>: ...` ou `s3 copy FAILED on <host>: ...`.

### Retenção no bucket

| Classe | Fica visível | Some do disco |
| --- | --- | --- |
| `daily` | 7 dias | em 14 dias (a trava do bucket) |
| `weekly` | 35 dias | em 65 dias |
| `monthly` | 100 dias | em 130 dias |
| `yearly` | 740 dias | em 770 dias |

A diferença entre as duas colunas é o prazo das versões antigas: um arquivo expirado ou sobrescrito ainda pode ser
recuperado nesse intervalo.

### 1. Em cada S3, uma vez (administrador)

Com o `mc` apontado para o servidor (apelido `silo`):

```sh
mc mb --with-lock --with-versioning silo/platform
mc retention set --default governance 14d silo/platform
mc ilm rule add --prefix "daily/"   --expire-days 7   --noncurrent-expire-days 7  silo/platform
mc ilm rule add --prefix "weekly/"  --expire-days 35  --noncurrent-expire-days 30 silo/platform
mc ilm rule add --prefix "monthly/" --expire-days 100 --noncurrent-expire-days 30 silo/platform
mc ilm rule add --prefix "yearly/"  --expire-days 740 --noncurrent-expire-days 30 silo/platform
mc ilm rule add --expire-delete-marker silo/platform
```

Pelo console, o equivalente às duas primeiras linhas é criar o bucket com **Versioning**, **Object Locking** e
**Retention** ligados, modo **Governance**, validade de 14 dias. Sem a retenção padrão, a trava existe no bucket,
mas nenhum arquivo nasce travado. As regras de expiração são mais simples pelo `mc`: no console, cada classe pede
duas regras (versão corrente e versões antigas).

O bucket é próprio (`platform`), separado do bucket das aplicações, porque o serviço de inicialização do Silo regrava
as regras de expiração do bucket dele.

### 2. Em cada S3, uma chave por servidor

A política de `s3/policy.json` deixa o servidor listar, ler e gravar só no próprio prefixo. Não apaga, não mexe na
trava e não enxerga os outros servidores. Troque `BUCKET` e `SERVER` e crie a política e o usuário:

```sh
sed -e 's/BUCKET/platform/g' -e 's/SERVER/git.embrapa.io/g' s3/policy.json > /tmp/platform-git.json
mc admin policy create silo platform-git /tmp/platform-git.json
mc admin user add silo            # pede a chave e o segredo, sem deixá-los no histórico
mc admin policy attach silo platform-git --user <chave>
```

### 3. Em cada servidor

```sh
apt install rclone
cd /root/embrapa.io/backup && git pull
cp .env.example .env && chmod 600 .env    # preencher S3_SERVER (nome completo do servidor) e as chaves dos destinos que for usar
```

Arquivo maior que uma parte (`S3_CHUNK_SIZE`, 64 MB por padrão) vai em partes, com `S3_UPLOAD_CONCURRENCY` conexões em
paralelo (4 por padrão). Em enlace com perda de pacotes, mais conexões aumentam a velocidade; a memória usada é o
número de conexões vezes o tamanho da parte, então suba um e desça o outro (`S3_UPLOAD_CONCURRENCY=16` com
`S3_CHUNK_SIZE=16M` usa 256 MB).

O script recusa um `.env` que não seja do próprio usuário ou que outros possam ler. Para conferir sem esperar o
agendamento, rode o script do servidor e veja a linha `s3 copy OK` de cada destino:

```sh
sh gitlab.sh
journalctl -t io-backup --since today
```

### Restaurar

Com uma chave que leia o prefixo (a do próprio servidor serve):

```sh
rclone lsf  remoto:platform/daily/git.embrapa.io/
rclone copy remoto:platform/daily/git.embrapa.io/io_gitlab_AAAA-MM-DD_HH-MM-SS.tar.gz /var/opt/embrapa.io/backup/
```

## Testes

Rodam em Docker e não tocam em nada além do que criam.

```sh
./test/test-s3.sh 22.04      # envio ao S3, com o rclone do Ubuntu 22.04 (ou 24.04)
./test/test-cluster.sh       # backup e restauração do cluster.sh
```
